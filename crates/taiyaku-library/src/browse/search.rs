use std::collections::HashSet;
use std::sync::LazyLock;

use caseless::Caseless as _;
use rusqlite::{Connection, params_from_iter};
use unicode_normalization::{UnicodeNormalization as _, char::is_combining_mark};

use super::{
    KnownPositions, MEMBER_SCAN, SearchResults, member_clause, narrowed, prepare, root_clause,
    series_cards, unfiled_cards,
};
use crate::account::Access;

/// All visible matches in browse order. Series titles and aliases, visible
/// works' titles, and authors on visible members can match after Unicode
/// normalization. A filed work contributes its series rather than a separate
/// result. `library` narrows the search as it does [`super::series`] and
/// [`super::unfiled`].
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn search(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    q: &str,
    library: Option<i64>,
) -> Result<SearchResults, String> {
    let mut results = SearchResults {
        series: Vec::new(),
        unfiled: Vec::new(),
    };
    let query = q.trim();
    if query.is_empty() {
        return Ok(results);
    }
    let _snapshot = crate::one_snapshot(conn).map_err(|e| format!("starting a search: {e}"))?;
    let Some(listed) = narrowed(conn, access, library)? else {
        return Ok(results);
    };
    let hits = collect_hits(conn, &listed, query)?;

    if !hits.series.is_empty() {
        let ids = serde_json::to_string(&hits.series).map_err(|e| format!("encoding hits: {e}"))?;
        let newest = crate::finished::newest_positions(conn, user_id)?;
        let done = crate::finished::finished(conn, access, &newest)?;
        results.series = series_cards(conn, &listed, access, user_id, Some(&ids), Some(&done))?;
        if !hits.unfiled.is_empty() {
            let unfiled_ids =
                serde_json::to_string(&hits.unfiled).map_err(|e| format!("encoding hits: {e}"))?;
            results.unfiled = unfiled_cards(
                conn,
                &listed,
                access,
                user_id,
                Some(&unfiled_ids),
                Some(KnownPositions {
                    newest: &newest,
                    done: &done,
                }),
            )?;
        }
    } else if !hits.unfiled.is_empty() {
        let ids =
            serde_json::to_string(&hits.unfiled).map_err(|e| format!("encoding hits: {e}"))?;
        results.unfiled = unfiled_cards(conn, &listed, access, user_id, Some(&ids), None)?;
    }
    Ok(results)
}

#[derive(Default)]
struct Hits {
    series: HashSet<i64>,
    unfiled: HashSet<i64>,
}

impl Hits {
    fn bucket(&mut self, in_series: bool) -> &mut HashSet<i64> {
        if in_series {
            &mut self.series
        } else {
            &mut self.unfiled
        }
    }
}

/// Stream only the searchable text and ids. Keep the scope on each source of
/// text: visibility of a series or work does not make all its members visible.
fn collect_hits(conn: &Connection, access: &Access, query: &str) -> Result<Hits, String> {
    let mut hits = Hits::default();
    let mut needle = normalize(query);
    let ignores_separators = needle.chars().any(char::is_alphanumeric);
    if ignores_separators {
        needle.retain(|ch| !ignored(ch));
    }
    if needle.is_empty() {
        return Ok(hits);
    }
    let work_scope = root_clause(access);
    let author_scope = member_clause(access);
    let sql = format!(
        "WITH visible_works AS MATERIALIZED (
             SELECT w.id, w.series_id, w.title FROM work w
              WHERE w.missing_since IS NULL
                AND EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id{work_scope})
         )
         SELECT 1, s.id, COALESCE(st.title, s.sort_title)
           FROM series s LEFT JOIN series_title st ON st.series_id = s.id
          WHERE s.id IN (SELECT series_id FROM visible_works)
         UNION ALL
         SELECT w.series_id IS NOT NULL, COALESCE(w.series_id, w.id), w.title
           FROM visible_works w
         UNION ALL
         SELECT DISTINCT w.series_id IS NOT NULL, COALESCE(w.series_id, w.id), se.author
           FROM visible_works w JOIN edition e ON e.work_id = w.id
           JOIN member m ON m.edition_id = e.id
           {MEMBER_SCAN}
          WHERE se.author IS NOT NULL{author_scope}"
    );
    let params = access.bound().iter().chain(access.bound());
    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing text search: {e}"))?;
    let mut rows = stmt
        .query(params_from_iter(params))
        .map_err(|e| format!("searching text: {e}"))?;
    while let Some(row) = rows.next().map_err(|e| format!("searching text: {e}"))? {
        let read = |e| format!("reading search text: {e}");
        let bucket = hits.bucket(row.get(0).map_err(read)?);
        let id = row.get(1).map_err(read)?;
        if bucket.contains(&id) {
            continue;
        }
        let raw: String = row.get(2).map_err(read)?;
        let mut text = normalize(&raw);
        if ignores_separators {
            text.retain(|ch| !ignored(ch));
        }
        if text.contains(&needle) {
            bucket.insert(id);
        }
    }
    Ok(hits)
}

const TITLE_SEPARATORS: &str = "-_‐‑‒–—―·・.,:;!?'\"‘’“”()[]{}【】「」『』、。…";
static LATIN: LazyLock<regex::Regex> =
    LazyLock::new(|| regex::Regex::new(r"^\p{Latin}$").expect("valid Latin script pattern"));

fn ignored(ch: char) -> bool {
    ch.is_whitespace() || TITLE_SEPARATORS.contains(ch)
}

fn is_latin_base(ch: char) -> bool {
    if ch.is_ascii_alphabetic() {
        return true;
    }
    if ch.is_ascii() || ('\u{3040}'..='\u{30FF}').contains(&ch) {
        return false;
    }
    LATIN.is_match(ch.encode_utf8(&mut [0; 4]))
}

fn normalize(text: &str) -> String {
    if text.is_ascii() {
        return text.to_ascii_lowercase();
    }

    // Only fold accents on Latin letters. Removing all marks would turn ガ
    // into カ and would also erase meaningful marks in other scripts.
    let mut folded = String::with_capacity(text.len());
    let mut base = ' ';
    for ch in text.nfkc().default_case_fold().nfd() {
        if is_combining_mark(ch) {
            if is_latin_base(base) {
                continue;
            }
        } else {
            base = ch;
        }
        folded.push(ch);
    }
    folded.nfc().collect()
}
