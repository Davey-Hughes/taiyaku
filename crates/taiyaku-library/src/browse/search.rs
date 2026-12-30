use std::collections::HashMap;
use std::sync::LazyLock;

use caseless::Caseless as _;
use rusqlite::{Connection, params_from_iter};
use unicode_normalization::{UnicodeNormalization as _, char::is_combining_mark};

use super::{
    KnownPositions, MEMBER_SCAN, SERIES_TITLE, Scope, SearchHitRef, SearchResults, member_clause,
    narrowed, prepare, root_clause, series_cards, unfiled_cards,
};
use crate::account::Access;

/// All visible matches ranked by match tier, field priority, and natural title
/// order. Series titles and aliases, visible works' titles, and authors on
/// visible members can match after Unicode normalization. A filed work
/// contributes its series rather than a separate result. `scope` narrows the
/// search as it does [`super::series`] and [`super::unfiled`].
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn search(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    q: &str,
    scope: impl Into<Scope>,
) -> Result<SearchResults, String> {
    let mut results = SearchResults {
        series: Vec::new(),
        unfiled: Vec::new(),
        order: Vec::new(),
    };
    let query = q.trim();
    if query.is_empty() {
        return Ok(results);
    }
    let _snapshot = crate::one_snapshot(conn).map_err(|e| format!("starting a search: {e}"))?;
    let Some(listed) = narrowed(conn, access, scope.into())? else {
        return Ok(results);
    };
    let hits = collect_hits(conn, &listed, query)?;

    if !hits.series.is_empty() {
        let ids = encode_ids(hits.series.keys())?;
        let newest = crate::finished::newest_positions(conn, user_id)?;
        let done = crate::finished::finished(conn, access, &newest)?;
        results.series = series_cards(conn, &listed, access, user_id, Some(&ids), Some(&done))?;
        if !hits.unfiled.is_empty() {
            let unfiled_ids = encode_ids(hits.unfiled.keys())?;
            let part_read = crate::finished::part_read(hits.unfiled.keys(), &done);
            let places = crate::finished::places(conn, access, &newest, &part_read)?;
            results.unfiled = unfiled_cards(
                conn,
                &listed,
                access,
                user_id,
                Some(&unfiled_ids),
                Some(KnownPositions {
                    newest: &newest,
                    done: &done,
                    places: &places,
                }),
            )?;
        }
    } else if !hits.unfiled.is_empty() {
        let ids = encode_ids(hits.unfiled.keys())?;
        results.unfiled = unfiled_cards(conn, &listed, access, user_id, Some(&ids), None)?;
    }

    let mut ranked: Vec<(MatchRank, &str, bool, usize, SearchHitRef)> =
        Vec::with_capacity(results.series.len() + results.unfiled.len());
    for (idx, card) in results.series.iter().enumerate() {
        ranked.push((
            rank_of(&hits.series, card.id),
            &card.title,
            false,
            idx,
            SearchHitRef::Series(card.id),
        ));
    }
    for (idx, card) in results.unfiled.iter().enumerate() {
        ranked.push((
            rank_of(&hits.unfiled, card.id),
            &card.title,
            true,
            idx,
            SearchHitRef::Unfiled(card.slug.clone()),
        ));
    }
    ranked.sort_by(|a, b| {
        a.0.cmp(&b.0)
            .then_with(|| taiyaku_read::digit_run_cmp(a.1, b.1))
            .then_with(|| a.2.cmp(&b.2))
            .then_with(|| a.3.cmp(&b.3))
    });
    results.order = ranked.into_iter().map(|entry| entry.4).collect();
    // `series_cards` and `unfiled_cards` already sorted by `digit_run_cmp` with
    // SQL tiebreaks; stable sorting preserves that order within each rank.
    results
        .series
        .sort_by_key(|card| rank_of(&hits.series, card.id));
    results
        .unfiled
        .sort_by_key(|card| rank_of(&hits.unfiled, card.id));
    Ok(results)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct MatchRank {
    tier: u8,
    field: u8,
}

const BEST_POSSIBLE: MatchRank = MatchRank { tier: 0, field: 0 };
const WORST_RANK: MatchRank = MatchRank {
    tier: u8::MAX,
    field: u8::MAX,
};

fn rank_of(ranks: &HashMap<i64, MatchRank>, id: i64) -> MatchRank {
    ranks.get(&id).copied().unwrap_or(WORST_RANK)
}

fn encode_ids<'a>(ids: impl Iterator<Item = &'a i64>) -> Result<String, String> {
    let ids: Vec<i64> = ids.copied().collect();
    serde_json::to_string(&ids).map_err(|e| format!("encoding hits: {e}"))
}

#[derive(Default)]
struct Hits {
    series: HashMap<i64, MatchRank>,
    unfiled: HashMap<i64, MatchRank>,
}

impl Hits {
    fn bucket(&mut self, in_series: bool) -> &mut HashMap<i64, MatchRank> {
        if in_series {
            &mut self.series
        } else {
            &mut self.unfiled
        }
    }
}

struct PreparedQuery {
    literal: String,
    canonical: String,
    space_canonical: String,
    compact: String,
    ignores_separators: bool,
    /// Whether a `#` marks a number in the query.
    marks_a_number: bool,
    /// The widths to write a title's marked number in, so that it reads as the
    /// query may have it: 0 for as it is, and each one that a number in the
    /// query is padded to with zeros.
    number_widths: Vec<usize>,
}

/// The widest number that is matched with its leading zeros. Every title is
/// written anew for each width in the query, so the widths need a bound.
const WIDEST_PADDED: usize = 8;

/// How many ASCII digits `text` starts with.
fn digits_len(text: &str) -> usize {
    text.bytes().take_while(u8::is_ascii_digit).count()
}

impl PreparedQuery {
    fn new(query: &str) -> Option<Self> {
        let literal = normalize(query);
        let ignores_separators = literal.chars().any(char::is_alphanumeric);
        if !ignores_separators {
            if literal.is_empty() {
                return None;
            }
            return Some(Self {
                literal,
                canonical: String::new(),
                space_canonical: String::new(),
                compact: String::new(),
                ignores_separators: false,
                marks_a_number: false,
                number_widths: Vec::new(),
            });
        }
        let tokens: Vec<&str> = literal.split(ignored).filter(|t| !t.is_empty()).collect();
        if tokens.is_empty() {
            return None;
        }
        let canonical = tokens.join(" ");
        let space_canonical = format!(" {canonical}");
        let compact = tokens.concat();
        let marks_a_number = tokens
            .iter()
            .any(|t| t.strip_prefix('#').is_some_and(|n| digits_len(n) > 0));
        // A query without a digit cannot hold a marked number, and one that
        // marks its number writes it as titles do, but for the zeros.
        let mut number_widths = Vec::new();
        if !marks_a_number && compact.contains(|c: char| c.is_ascii_digit()) {
            number_widths.push(0);
        }
        for number in canonical.split(|c: char| !c.is_ascii_digit()) {
            let width = number.len();
            let padded = number.starts_with('0') && (2..=WIDEST_PADDED).contains(&width);
            if padded && !number_widths.contains(&width) {
                number_widths.push(width);
            }
        }
        Some(Self {
            literal,
            canonical,
            space_canonical,
            compact,
            ignores_separators: true,
            marks_a_number,
            number_widths,
        })
    }
}

/// `text` with each number that a `#` marks padded with zeros to `width`
/// digits, and without the `#` unless `marked`. `None` where it marks none.
fn with_numbers_as_typed(text: &str, marked: bool, width: usize) -> Option<String> {
    let mut written = String::with_capacity(text.len() + width);
    let mut rest = text;
    let mut any = false;
    while let Some((before, after)) = rest.split_once('#') {
        written.push_str(before);
        rest = after;
        // An issue's number can be negative: `#-1`.
        let number = after.strip_prefix('-').unwrap_or(after);
        let digits = digits_len(number);
        if digits == 0 || marked {
            written.push('#');
        }
        if digits > 0 {
            any = true;
            written.push_str(&after[..after.len() - number.len()]);
            written.extend(std::iter::repeat_n('0', width.saturating_sub(digits)));
            rest = number;
        }
    }
    written.push_str(rest);
    any.then_some(written)
}

/// Assigns the lowest matching tier from `docs/contracts/library-search-ranking.json`,
/// or `None` when the text does not match. The text is read as it stands and with
/// its marked numbers as the query writes them, so `Batman N` and `Batman 0N`
/// find `Batman #N`. The better reading counts: as it stands, a bare number is
/// only the middle of the word `#N`.
fn score_text(query: &PreparedQuery, raw: &str) -> Option<u8> {
    let text = normalize(raw);
    let as_typed = (query.number_widths.iter())
        .filter_map(|&width| with_numbers_as_typed(&text, query.marks_a_number, width))
        .filter_map(|text| score_normalized(query, &text));
    score_normalized(query, &text)
        .into_iter()
        .chain(as_typed)
        .min()
}

fn score_normalized(query: &PreparedQuery, text: &str) -> Option<u8> {
    if !query.ignores_separators {
        if text == query.literal {
            return Some(0);
        }
        if text.starts_with(&query.literal) {
            return Some(2);
        }
        if text.contains(&query.literal) {
            return Some(5);
        }
        return None;
    }

    let tokens: Vec<&str> = text.split(ignored).filter(|t| !t.is_empty()).collect();
    if tokens.is_empty() {
        return None;
    }
    let compact = tokens.concat();
    if !compact.contains(&query.compact) {
        return None;
    }
    let canonical = tokens.join(" ");
    if canonical == query.canonical {
        return Some(0);
    }
    if canonical
        .strip_prefix(&query.canonical)
        .is_some_and(|rest| rest.starts_with(' '))
    {
        return Some(1);
    }
    if canonical.starts_with(&query.canonical) {
        return Some(2);
    }
    // Check every occurrence so an earlier word-start hit does not hide a later whole-word hit.
    let mut saw_word_start = false;
    let mut search_from = 0;
    while let Some(rel) = canonical[search_from..].find(&query.space_canonical) {
        let start = search_from + rel;
        let end = start + query.space_canonical.len();
        if end == canonical.len() || canonical[end..].starts_with(' ') {
            return Some(3);
        }
        saw_word_start = true;
        // Advance past the leading ASCII space so overlapping patterns are still checked.
        search_from = start + 1;
    }
    if saw_word_start {
        return Some(4);
    }
    if canonical.contains(&query.canonical) {
        return Some(5);
    }
    if compact == query.compact {
        return Some(6);
    }
    if compact.starts_with(&query.compact) {
        return Some(7);
    }
    let mut offset = 0;
    for token in tokens.iter().take(tokens.len().saturating_sub(1)) {
        offset += token.len();
        if compact[offset..].starts_with(&query.compact) {
            return Some(8);
        }
    }
    Some(9)
}

/// Stream only the searchable text, ids, and field priority in one statement.
/// Keep the scope on each source of text: visibility of a series or work does
/// not make all its members visible.
fn collect_hits(conn: &Connection, access: &Access, query: &str) -> Result<Hits, String> {
    let mut hits = Hits::default();
    let Some(prepared) = PreparedQuery::new(query) else {
        return Ok(hits);
    };
    let work_scope = root_clause(access);
    let author_scope = member_clause(access);
    let sql = format!(
        "WITH visible_works AS MATERIALIZED (
             SELECT w.id, w.series_id, w.title FROM work w
              WHERE w.missing_since IS NULL
                AND EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id{work_scope})
         ),
         primary_series_title AS (
             SELECT s.id AS series_id, {SERIES_TITLE} AS title
               FROM series s
               LEFT JOIN series_title st ON st.series_id = s.id
              WHERE s.id IN (SELECT series_id FROM visible_works)
              GROUP BY s.id
         )
         SELECT 1, series_id, title, 0
           FROM primary_series_title
         UNION ALL
         SELECT 1, st.series_id, st.title, 1
           FROM series_title st
           JOIN primary_series_title pt ON pt.series_id = st.series_id
          WHERE st.title <> pt.title
         UNION ALL
         SELECT w.series_id IS NOT NULL, COALESCE(w.series_id, w.id), w.title,
                CASE WHEN w.series_id IS NOT NULL THEN 2 ELSE 0 END
           FROM visible_works w
         UNION ALL
         SELECT DISTINCT w.series_id IS NOT NULL, COALESCE(w.series_id, w.id), se.author, 3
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
        // Only (tier 0, field 0) is unbeatable; earlier weaker hits must not mask better rows.
        if bucket.get(&id) == Some(&BEST_POSSIBLE) {
            continue;
        }
        let raw: String = row.get(2).map_err(read)?;
        let field: u8 = row.get(3).map_err(read)?;
        if let Some(tier) = score_text(&prepared, &raw) {
            let rank = MatchRank { tier, field };
            bucket
                .entry(id)
                .and_modify(|best| *best = (*best).min(rank))
                .or_insert(rank);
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
