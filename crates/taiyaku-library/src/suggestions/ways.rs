//! What a rule that clears a taken key may match, and which series puts the
//! moving file beside the holder's (align suggestions spec §9). A way is
//! offered only where its rule does what the row says of it, so each answer
//! here is checked against the files the rule would match, read as derive
//! reads them.

use std::collections::{BTreeSet, HashMap};

use rusqlite::{Connection, OptionalExtension as _};

use super::Named;
use crate::browse::held_by;
use crate::derive::NamedVolume;
use crate::rules::{MatchOn, NewRule, RuleKind};

/// What the two rules of a taken key are filled in with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WaysOut {
    /// The `prefix` pattern both rules match on the path within the moving
    /// file's root: its directory, `/`-ended, where every file there is of the
    /// moving file's series and key, none is the holder's edition's and no
    /// edition there has files elsewhere, else the file's own path. `None`
    /// where neither matches the moving edition's files alone, so no rule is
    /// offered.
    pub pattern: Option<String>,
    /// A key for what `pattern` matches ([`suggested_key`]).
    pub suggested_key: String,
    /// The title whose runs the rule giving that key would make one series
    /// again ([`crate::derive::split_ended_by`]), so the row can say so. The
    /// second rule needs none: ending a split moves the other runs' files,
    /// which it does not match, and it is not offered then.
    pub ends_split: Option<String>,
    /// The series the second rule sets, as derive finds one
    /// (`series.sort_title`), which a corrected title does not change.
    pub set_series: Result<String, NoSeries>,
}

/// Why no series puts the moving file beside the holder's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoSeries {
    /// An admin's hand value holds the moving file's volume.
    Hand,
    /// The holder's own name does not put it in the volume it is in: a join
    /// or a hand value did, and a rule reaches that volume by neither.
    Holder,
    /// The two files' names give two volumes, and a rule sets no volume.
    Volume,
    /// The moving file is in its volume by a join, or shares it with a file
    /// the rule leaves there, so the rule would take the two apart.
    Moving,
    /// The rule would do as much to another file it matches.
    Others,
    /// The rule would take a file it does not match out of its volume: one a
    /// join, a copy link or its directory brought there, which the rule undoes.
    Unmatched,
    /// A file waits to be hashed, so what else the rule would move is not
    /// known until a derive reads it.
    Waiting,
}

impl NoSeries {
    /// The word the API gives it.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Hand => "hand",
            Self::Holder => "holder",
            Self::Volume => "volume",
            Self::Moving => "moving",
            Self::Others => "others",
            Self::Unmatched => "unmatched",
            Self::Waiting => "waiting",
        }
    }
}

/// A file a work holds now, shown or a spare.
struct Filed {
    path: String,
    sha256: String,
    work_id: i64,
    key: String,
    /// Its edition's `COALESCE(copy_of, key)`: copies shown apart go by one.
    set_key: String,
    /// The series and the volume its work is in.
    volume: NamedVolume,
    /// Whether an admin gave its work either.
    by_hand: bool,
    /// Whether it is a chapter, which its pages place and its name never does.
    chapter: bool,
}

/// What the rules as they stand read of each file's name, by digest.
type Names = HashMap<String, NamedVolume>;

impl Filed {
    /// Whether its own name gives the volume it is in, or its pages do. Where
    /// neither does, a join, a copy link or a hand value put it there. A
    /// chapter goes with the volume its pages place it in, so a rule moving
    /// both leaves them together.
    fn stands(&self, names: &Names) -> bool {
        self.chapter || names.get(&self.sha256) == Some(&self.volume)
    }

    fn shares_an_edition_with(&self, other: &Self) -> bool {
        (self.work_id, &self.key) == (other.work_id, &other.key)
    }
}

/// The files held now that `filter` picks by their edition `e`, their work `w`,
/// or by `{path}` and `{root}`, which each arm names its own, with parameters
/// `params`.
fn filed(
    conn: &Connection,
    filter: &str,
    params: &[&dyn rusqlite::ToSql],
) -> Result<Vec<Filed>, String> {
    const EDITION: &str = "e.work_id, e.key, COALESCE(e.copy_of, e.key), n.sort_title,
                w.volume, w.volume_end,
                w.series_id_hand IS NOT NULL OR w.volume_hand IS NOT NULL";
    let arm = |file: &str, row: &str| {
        filter
            .replace("{path}", &format!("{file}.path"))
            .replace("{root}", &format!("{row}.root_id"))
    };
    conn.prepare_cached(&format!(
        "SELECT m.path, m.sha256, {EDITION}, m.copy_chapter IS 1
           FROM edition e JOIN member m ON m.edition_id = e.id
           JOIN member_root mr ON mr.member_id = m.id
           JOIN work w ON w.id = e.work_id LEFT JOIN series n ON n.id = w.series_id
          WHERE {} AND {}
         UNION
         SELECT s.path, s.sha256, {EDITION}, s.copy_chapter IS 1
           FROM edition e JOIN spare s ON s.edition_id = e.id
           JOIN work w ON w.id = e.work_id LEFT JOIN series n ON n.id = w.series_id
          WHERE {} AND {}
          ORDER BY 1",
        arm("m", "mr"),
        held_by("m", "mr"),
        arm("s", "s"),
        held_by("s", "s"),
    ))
    .and_then(|mut stmt| {
        stmt.query_map(params, |r| {
            Ok(Filed {
                path: r.get(0)?,
                sha256: r.get(1)?,
                work_id: r.get(2)?,
                key: r.get(3)?,
                set_key: r.get(4)?,
                volume: (
                    r.get(5)?,
                    r.get::<_, Option<f64>>(6)?.map(f64::to_bits),
                    r.get::<_, Option<f64>>(7)?.map(f64::to_bits),
                ),
                by_hand: r.get(8)?,
                chapter: r.get(9)?,
            })
        })?
        .collect()
    })
    .map_err(|e| format!("reading the files a rule would match: {e}"))
}

/// The ways out of `holder` showing the key `moving` would bring.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn ways_out(
    conn: &Connection,
    holder: &Named,
    moving: &Named,
) -> Result<WaysOut, String> {
    let names = crate::derive::named_volumes(conn)?;
    let moving_name = names.get(&moving.sha256);
    let root = crate::scan::roots(conn)?
        .into_iter()
        .find(|root| Some(root.id) == moving.root_id);
    let own = filed(
        conn,
        "e.work_id = ?1 AND e.key = ?2",
        rusqlite::params![moving.work_id, moving.key],
    )?;
    let mut scope = None;
    if let (Some(root), Some(name), Some(set_key)) =
        (&root, moving_name, own.first().map(|file| &file.set_key))
    {
        let matched = |pattern: &str| {
            let start = root.path.join(pattern);
            filed(
                conn,
                "{root} = ?1 AND substr({path}, 1, length(?2)) = ?2",
                rusqlite::params![root.id, start.to_string_lossy()],
            )
        };
        if let Some(dir) = moving.dir.as_deref().filter(|dir| !dir.is_empty()) {
            let files = matched(dir)?;
            let alike = files.iter().all(|file| {
                file.set_key == *set_key
                    && (file.work_id, &file.key) != (holder.work_id, &holder.key)
                    && names.get(&file.sha256).is_some_and(|read| read.0 == name.0)
            });
            let whole = beside(conn, &files)?
                .iter()
                .filter(|file| files.iter().any(|one| file.shares_an_edition_with(one)))
                .all(|file| holds(&files, file));
            if alike && whole && own.iter().all(|file| holds(&files, file)) {
                scope = Some((dir.to_owned(), files));
            }
        }
        if scope.is_none()
            && let Some(file) = std::path::Path::new(&moving.path)
                .strip_prefix(&root.path)
                .ok()
                .and_then(std::path::Path::to_str)
                .filter(|file| !file.is_empty())
        {
            let files = matched(file)?;
            if files.len() == own.len() && own.iter().all(|file| holds(&files, file)) {
                scope = Some((file.to_owned(), files));
            }
        }
    }
    let (pattern, files) = scope.unzip();
    let files = files.unwrap_or_default();
    let names_directory = pattern.as_deref().is_none_or(|one| one.ends_with('/'));
    let source = if names_directory {
        let dir = moving.dir.as_deref().unwrap_or_default();
        dir.trim_end_matches('/').rsplit('/').next()
    } else {
        moving_name.and_then(|(series, ..)| series.as_deref())
    };
    let series = sort_title(conn, holder.work_id)?;
    let suggested_key = suggested_key(
        conn,
        holder.work_id,
        &moving.key,
        source.unwrap_or_default(),
        series.as_deref().unwrap_or(&holder.series),
        &files,
    )?;
    let mut set_series = set_series(
        by_hand(conn, moving.work_id)?,
        series,
        holder,
        names.get(&holder.sha256),
        moving_name,
    );
    if let (Ok(series), Some(pattern)) = (&set_series, &pattern)
        && let Some(why) = undoes(conn, &names, moving, &files, pattern, series)?
    {
        set_series = Err(why);
    }
    let ends_split = match &pattern {
        Some(pattern) => {
            let rule = NewRule {
                set_edition_key: Some(suggested_key.clone()),
                ..matching(moving, pattern)
            };
            crate::derive::split_ended_by(conn, &rule)?
        }
        None => None,
    };
    Ok(WaysOut {
        pattern,
        suggested_key,
        ends_split,
        set_series,
    })
}

/// The rule both ways fill in, on `pattern` within `moving`'s root, setting
/// nothing yet.
fn matching(moving: &Named, pattern: &str) -> NewRule {
    NewRule {
        ordinal: None,
        enabled: true,
        root_id: moving.root_id,
        kind: RuleKind::Prefix,
        pattern: pattern.to_owned(),
        match_on: MatchOn::Path,
        set_edition_key: None,
        set_kind: None,
        set_language: None,
        set_series: None,
        note: None,
    }
}

/// Whether `files` hold `file`.
fn holds(files: &[Filed], file: &Filed) -> bool {
    files.iter().any(|one| one.path == file.path)
}

/// Every file of the works `files` are on, themselves among them.
fn beside(conn: &Connection, files: &[Filed]) -> Result<Vec<Filed>, String> {
    let works: BTreeSet<i64> = files.iter().map(|file| file.work_id).collect();
    let mut found = Vec::new();
    for work in works {
        found.extend(filed(conn, "e.work_id = ?1", rusqlite::params![work])?);
    }
    Ok(found)
}

/// What a rule on `pattern` giving `files`, those it matches, the series
/// `series` would take apart, if anything: one of them that a join or a hand
/// value put where it is, one that shares its volume with a file the rule
/// leaves there, joined or not, as the rule parts the two either way, or a
/// file it does not match, which the rule would move all the same. A literal
/// series holds every file of the volumes it fills, so a join that took one of
/// them elsewhere, or a directory that led another there, no longer does:
/// derive's own steps say which ([`crate::derive::moved_by_rule`]).
fn undoes(
    conn: &Connection,
    names: &Names,
    moving: &Named,
    files: &[Filed],
    pattern: &str,
    series: &str,
) -> Result<Option<NoSeries>, String> {
    let mut left: Vec<i64> = beside(conn, files)?
        .iter()
        .filter(|file| file.by_hand || !file.stands(names) || !holds(files, file))
        .map(|file| file.work_id)
        .collect();
    left.sort_by_key(|work| *work != moving.work_id);
    if let Some(work) = left.first() {
        return Ok(Some(if *work == moving.work_id {
            NoSeries::Moving
        } else {
            NoSeries::Others
        }));
    }
    let rule = NewRule {
        set_series: Some(series.to_owned()),
        ..matching(moving, pattern)
    };
    let Some(moved) = crate::derive::moved_by_rule(conn, &rule)? else {
        return Ok(Some(NoSeries::Waiting));
    };
    Ok(moved
        .iter()
        .any(|path| !files.iter().any(|file| file.path == *path))
        .then_some(NoSeries::Unmatched))
}

/// The name derive finds the series of work `work_id` by.
fn sort_title(conn: &Connection, work_id: i64) -> Result<Option<String>, String> {
    conn.query_row(
        "SELECT s.sort_title FROM work w JOIN series s ON s.id = w.series_id WHERE w.id = ?1",
        [work_id],
        |r| r.get(0),
    )
    .optional()
    .map_err(|e| format!("reading the series of work {work_id}: {e}"))
}

/// Whether an admin gave work `work_id` its series or its volume.
fn by_hand(conn: &Connection, work_id: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT series_id_hand IS NOT NULL OR volume_hand IS NOT NULL FROM work WHERE id = ?1",
        [work_id],
        |r| r.get(0),
    )
    .optional()
    .map(Option::unwrap_or_default)
    .map_err(|e| format!("reading the hand values of work {work_id}: {e}"))
}

/// The series that files the moving file as another copy of `holder`'s
/// edition: `stands_in`, the holder's own, where the two files' names then
/// give one group and nothing but its name puts the holder where it is.
pub(super) fn set_series(
    moving_by_hand: bool,
    stands_in: Option<String>,
    holder: &Named,
    holder_name: Option<&NamedVolume>,
    moving_name: Option<&NamedVolume>,
) -> Result<String, NoSeries> {
    if moving_by_hand {
        return Err(NoSeries::Hand);
    }
    let volume = holder.volume.map(f64::to_bits);
    let through = holder.volume_end.map(f64::to_bits);
    let stands_in = stands_in.ok_or(NoSeries::Holder)?;
    if holder_name != Some(&(Some(stands_in.clone()), volume, through)) {
        return Err(NoSeries::Holder);
    }
    if moving_name.is_none_or(|(_, own, end)| (*own, *end) != (volume, through)) {
        return Err(NoSeries::Volume);
    }
    Ok(stands_in)
}

/// A key for `matched`, the files a rule would match: `own`, the moving
/// edition's key, and the words `named` adds to `series`, the holder's
/// ("Monster - Kanzenban" over "Monster" gives `ja-kanzenban`), else all of
/// `named`, and a number after it while that is taken. `named` is the
/// directory's name, or the series the file's name gives where the rule
/// matches that file alone. Taken is a key of work `holding`, the
/// holder's, or of any work holding a file the rule matches, the moving file's
/// among them; a work its other files would only join later is not asked.
fn suggested_key(
    conn: &Connection,
    holding: i64,
    own: &str,
    named: &str,
    series: &str,
    matched: &[Filed],
) -> Result<String, String> {
    let mut works = BTreeSet::from([holding]);
    works.extend(matched.iter().map(|file| file.work_id));
    let mut taken = BTreeSet::new();
    for work in works {
        let keys: Vec<String> = conn
            .prepare_cached("SELECT key FROM edition WHERE work_id = ?1")
            .and_then(|mut stmt| stmt.query_map([work], |r| r.get(0))?.collect())
            .map_err(|e| format!("reading the keys of work {work}: {e}"))?;
        taken.extend(keys);
    }
    let added = named
        .get(..series.len())
        .filter(|start| start.eq_ignore_ascii_case(series))
        .map(|_| &named[series.len()..])
        .filter(|rest| !rest.starts_with(char::is_alphanumeric))
        .unwrap_or(named);
    let word = |text: &str| -> String {
        text.split(|c: char| !c.is_alphanumeric())
            .filter(|part| !part.is_empty())
            .map(str::to_lowercase)
            .collect::<Vec<_>>()
            .join("-")
    };
    let suffix = Some(word(added))
        .filter(|suffix| !suffix.is_empty())
        .unwrap_or_else(|| word(named));
    let base = if suffix.is_empty() {
        own.to_owned()
    } else {
        format!("{own}-{suffix}")
    };
    let (mut key, mut n) = (base.clone(), 1);
    while taken.contains(&key) {
        n += 1;
        key = format!("{base}-{n}");
    }
    Ok(key)
}
