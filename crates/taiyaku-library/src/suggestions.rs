//! The align suggestions: stored volume pairs under the bar that an admin may
//! accept, those an admin accepted or dismissed, and the decisions themselves
//! (align suggestions spec
//! `docs/superpowers/specs/2026-12-20-content-matching-align-suggestions-design.md`,
//! §1 to §3, §5 and §6). No list is written: each listing reads §1 over the
//! store as it is, so a suggestion leaves its list when a scan, a rule, a
//! switch or a decision changes what §1 reads (§6). A decision is an input to
//! derive, as V is, so it writes a pair's decision columns and nothing else of
//! the library.

use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet, HashMap};

use rusqlite::{Connection, OptionalExtension as _, Transaction};
use taiyaku_core::PageRange;

use crate::derive::{
    self, Blocker, DeriveReport, Documents, NamedVolume, Refusal, RefusedJoin, copy_sets::folded,
};
use crate::matches::{self, BAR, Decision, State};
use crate::preview;
use crate::proposal_processing::enqueue;
use crate::proposals::Offer;

mod ways;
pub use ways::{NoSeries, WaysOut};

/// The least V the Open listing holds (spec §1, call 7): the owner's 0.65, as
/// the screens and the command line show V, to two decimals. 0.645 is no
/// double and the nearest one is above it, so every V from this one up shows
/// as 0.65 or more and every V under it as 0.64 or less: a pair shown as 0.65
/// is never the one left out. Not [`matches::FLOOR`], under which no pair is
/// stored at all.
pub const OPEN_THRESHOLD: f64 = 0.645;

/// Which of a stored pair's states a listing holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Listing {
    /// Undecided pairs from [`OPEN_THRESHOLD`] to under the bar that an accept
    /// could apply (spec §1).
    Open,
    /// Pairs an admin accepted, in effect or not, whatever their V.
    Accepted,
    /// Pairs an admin dismissed that still matter: under the bar, apart,
    /// whatever their V otherwise, so a dismissal can still be reopened.
    Dismissed,
}

impl Listing {
    /// The name the API and the command line give it.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::Accepted => "accepted",
            Self::Dismissed => "dismissed",
        }
    }

    /// The listing [`Self::as_str`] names `value`, if any.
    #[must_use]
    pub fn parse(value: &str) -> Option<Self> {
        [Self::Open, Self::Accepted, Self::Dismissed]
            .into_iter()
            .find(|listing| listing.as_str() == value)
    }
}

/// One file of a pair, where the store holds it now.
#[derive(Debug, Clone, PartialEq)]
pub struct Side {
    pub sha256: String,
    pub work_id: i64,
    pub slug: String,
    /// Its work's series as [`matches::marks`] titles one, or the work's own
    /// title where it is in no series: the name the grid shows.
    pub series: String,
    pub volume: Option<f64>,
    pub volume_end: Option<f64>,
    /// Its edition's key.
    pub key: String,
    pub kind: Option<String>,
    /// Its first member's path, else its first spare's.
    pub path: String,
    /// The pair's page count for this file.
    pub pages: u32,
    /// The pair's slot count for this file.
    pub slots: u32,
}

/// A stored volume pair as a listing shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct VolumeSuggestion {
    pub id: i64,
    pub v: f64,
    pub long_paired: u32,
    /// `content_match.sha_a`'s file, the smaller digest.
    pub a: Side,
    pub b: Side,
    pub decided_at: Option<String>,
    /// Whether one work holds both files now: an accept can stop applying
    /// after it is made, so Accepted says which it is (§6).
    pub in_effect: bool,
}

/// The pairs `listing` holds, Open by V from the highest (call 10) and the
/// decided by their decision from the latest, then each by id. Each needs
/// both files held, as members or spares a directory holds, and none is
/// split. Open is §1: undecided, from [`OPEN_THRESHOLD`] to under the bar,
/// and an accept could apply.
/// Dismissed keeps a pair only while it is under the bar and its files apart:
/// at the bar it joins by itself (call 3), and together it is settled (§6).
///
/// # Errors
///
/// If the store refuses a read.
pub fn volumes(conn: &Connection, listing: Listing) -> Result<Vec<VolumeSuggestion>, String> {
    listed(conn, listing, None)
}

/// How many pairs [`volumes`] lists under `listing`: Open's is the inbox's
/// badge (call 7).
///
/// # Errors
///
/// As [`volumes`]'s.
pub fn count(conn: &Connection, listing: Listing) -> Result<usize, String> {
    volumes(conn, listing).map(|listed| listed.len())
}

/// Pair `id` as the Open listing holds it, or `None` where that listing does
/// not hold it: split, decided, at the bar, under [`OPEN_THRESHOLD`], inert as
/// §1 reads it, or no pair.
///
/// # Errors
///
/// As [`volumes`]'s.
pub fn open_volume(conn: &Connection, id: i64) -> Result<Option<VolumeSuggestion>, String> {
    Ok(listed(conn, Listing::Open, Some(id))?.into_iter().next())
}

/// A pair as the one listing that can hold it shows it, and its pages.
#[derive(Debug, Clone, PartialEq)]
pub struct Detail {
    pub listing: Listing,
    pub suggestion: VolumeSuggestion,
    /// [`page_pairs`] of its stored runs, each from `a`'s page to `b`'s.
    pub pages: Vec<(u32, u32)>,
}

/// Pair `id` in the listing its decision names, or `None` where that listing
/// does not hold it, or no pair is `id`. Its decision is read first, so one
/// listing is run and not each in turn.
///
/// # Errors
///
/// As [`volumes`]'s, and if the pair holds a decision or runs this build does
/// not read.
pub fn detail(conn: &Connection, id: i64) -> Result<Option<Detail>, String> {
    let failed = |e: rusqlite::Error| format!("reading align suggestion {id}: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let stored: Option<(Option<String>, String)> = conn
        .query_row(
            "SELECT decision, runs FROM content_match WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(failed)?;
    let Some((decision, runs)) = stored else {
        return Ok(None);
    };
    let listing = match decision.as_deref().map(Decision::parse) {
        None => Listing::Open,
        Some(Some(Decision::Accepted)) => Listing::Accepted,
        Some(Some(Decision::Dismissed)) => Listing::Dismissed,
        Some(None) => return Err(format!("pair {id} has an unknown decision")),
    };
    let Some(suggestion) = listed(conn, listing, Some(id))?.into_iter().next() else {
        return Ok(None);
    };
    let runs = matches::parse_runs(&runs).map_err(|why| format!("pair {id}'s runs: {why}"))?;
    Ok(Some(Detail {
        listing,
        suggestion,
        pages: page_pairs(&runs),
    }))
}

/// One file an accept would move, by its path.
#[derive(Debug, Clone, PartialEq)]
pub struct Moved {
    pub path: String,
    /// Where the next derive would put it without the accept: where it sits
    /// now, unless a change no derive has applied yet moves it first.
    pub before: preview::Placement,
    /// Where the accept would leave it, once derives have settled it.
    pub after: preview::Placement,
    /// The volumes that work holds, which name it with its series: its slug
    /// can be one no work has before the accept.
    pub volume: Option<f64>,
    pub volume_end: Option<f64>,
}

/// What accepting a pair would do (spec §4).
#[derive(Debug, Clone, PartialEq)]
pub struct Preview {
    /// Each file whose place would change, by path: the pair's own, shown or a
    /// spare, and any that follow it.
    pub moves: Vec<Moved>,
    /// Why nothing would move; `None` where a file would.
    pub reason: Option<String>,
    /// The volumes the accept would leave with no edition and a reader's place
    /// or note, which then opens nothing (O1044).
    pub stranded: Vec<Stranded>,
    /// Derives would go on moving files after the accept (O1040). `moves` is
    /// then empty, and `reason` says so.
    pub moves_again: bool,
}

/// A volume that keeps readers' rows and has no edition to open them in.
#[derive(Debug, Clone, PartialEq)]
pub struct Stranded {
    /// As [`Side::series`].
    pub series: String,
    pub volume: Option<f64>,
    pub volume_end: Option<f64>,
}

/// Each work [`Stranded`] describes, by id.
fn stranded(conn: &Connection) -> rusqlite::Result<BTreeMap<i64, Stranded>> {
    conn.prepare(&format!(
        "SELECT w.id, COALESCE({}, w.title), w.volume, w.volume_end
           FROM work w LEFT JOIN series s ON s.id = w.series_id
          WHERE NOT EXISTS (SELECT 1 FROM edition WHERE work_id = w.id)
            AND (EXISTS (SELECT 1 FROM progress WHERE work_id = w.id)
                 OR EXISTS (SELECT 1 FROM note WHERE work_id = w.id))",
        shown_title("w.series_id"),
    ))?
    .query_map([], |r| {
        let [volume, volume_end] = [r.get(2)?, r.get(3)?];
        let series = r.get(1)?;
        Ok((
            r.get(0)?,
            Stranded {
                series,
                volume,
                volume_end,
            },
        ))
    })?
    .collect()
}

/// [`explain`]'s preview alone.
///
/// # Errors
///
/// As [`explain`]'s.
pub fn preview(conn: &Connection, id: i64) -> Result<Preview, String> {
    explain(conn, id).map(|explained| explained.preview)
}

/// A preview, and where it moves nothing for a join derive refused, what the
/// join step found in the way.
#[derive(Debug, Clone, PartialEq)]
pub struct Explained {
    pub preview: Preview,
    pub blocked: Option<Blocked>,
}

/// What accepting pair `id` would change, found by doing it on a
/// [`crate::private_copy`], so no save waits for it and nothing is written. The
/// caller holds the derive lease, under which one copy stands at a time.
///
/// It derives as things stand first: a decision, a rule or a scan no derive has
/// applied moves files too, and the moves named are this accept's alone. The
/// derives with the accept go over that one, so a row it makes is one row to
/// both. The refusal its reason names is the blocker's.
///
/// # Errors
///
/// If no pair is `id`, `conn` cannot be copied, the copy refuses a read, a write
/// or the rollback, or a derive fails.
pub fn explain(conn: &Connection, id: i64) -> Result<Explained, String> {
    let failed = |e: rusqlite::Error| format!("previewing an accept of pair {id}: {e}");
    let copy = crate::private_copy(conn)?;
    let tx = copy.unchecked_transaction().map_err(failed)?;
    let stored = tx
        .prepare_cached("SELECT 1 FROM content_match WHERE id = ?1")
        .and_then(|mut stmt| stmt.exists([id]))
        .map_err(failed)?;
    if !stored {
        return Err(no_pair(id));
    }
    let was_open = open_volume(&tx, id)?.is_some();
    let before = Derived::by(&tx)?;
    let settled = was_open && open_volume(&tx, id)?.is_none();
    tx.execute(
        "UPDATE content_match SET decision = ?2 WHERE id = ?1",
        rusqlite::params![id, Decision::Accepted.as_str()],
    )
    .map_err(failed)?;
    let (after, again) = at_rest(&tx)?;
    let mut stranded = after.stranded;
    stranded.retain(|work, _| !before.stranded.contains_key(work));
    let moves = before
        .places
        .into_iter()
        .filter(|(path, _)| !again.contains(path))
        .filter_map(|(path, before)| {
            // Every derive places every file it reads, so a path with no place
            // after is the row of a file none read, and no join moves it.
            let after = after.places.get(&path).filter(|after| **after != before)?;
            Some((path, before, after.clone()))
        })
        .map(|(path, before, after)| {
            let (volume, volume_end) = volumes_of(&tx, &after.work)?;
            Ok(Moved {
                path,
                before,
                after,
                volume,
                volume_end,
            })
        })
        .collect::<rusqlite::Result<Vec<Moved>>>()
        .map_err(failed)?;
    // What is in the way is named where it sits now, not where a derive that
    // has not run would put it.
    tx.rollback().map_err(failed)?;
    let (reason, blocked) = if moves.is_empty() {
        let refused = after
            .report
            .refused_joins
            .iter()
            .find(|refused| refused.pair == id);
        (
            Some(why_nothing_moves(id, &after.report, settled).to_owned()),
            refused
                .map(|refused| blocked(&copy, &refused.blocked_by))
                .transpose()?,
        )
    } else {
        (None, None)
    };
    // Last, as it leaves the copy derived.
    if !again.is_empty() && !again.is_subset(&moved_unaided(&copy)?) {
        return Ok(Explained {
            preview: Preview {
                moves: Vec::new(),
                reason: Some(MOVES_AGAIN.to_owned()),
                stranded: Vec::new(),
                moves_again: true,
            },
            blocked: None,
        });
    }
    Ok(Explained {
        preview: Preview {
            moves,
            reason,
            stranded: stranded.into_values().collect(),
            moves_again: false,
        },
        blocked,
    })
}

/// The reason of a preview with [`Preview::moves_again`].
const MOVES_AGAIN: &str = "it would make library updates keep moving these files";

/// What a derive says and leaves behind, as [`explain`] compares it.
struct Derived {
    report: DeriveReport,
    places: preview::Grouping,
    stranded: BTreeMap<i64, Stranded>,
}

impl Derived {
    /// By one derive of `conn`.
    fn by(conn: &Connection) -> Result<Self, String> {
        Ok(Self {
            report: derive::derive_with(conn, Documents::Skip)?,
            places: preview::grouping_with_spares(conn)?,
            stranded: stranded(conn).map_err(|e| format!("reading the emptied volumes: {e}"))?,
        })
    }

    /// The files `next` has elsewhere, by path.
    fn moved_by(&self, next: &Self) -> BTreeSet<String> {
        self.places
            .iter()
            .filter(|(path, at)| next.places.get(*path) != Some(*at))
            .map(|(path, _)| path.clone())
            .collect()
    }
}

/// Where derives leave `conn`, and the files they go on moving: none, where it
/// comes to rest. A join can need a second derive to settle, where the first
/// moves away the file that had its key; the third says whether it has. Where it
/// has not, a file only one of the two moved goes on moving as well, as derives
/// can go round more than two states.
fn at_rest(conn: &Connection) -> Result<(Derived, BTreeSet<String>), String> {
    let first = Derived::by(conn)?;
    let second = Derived::by(conn)?;
    let mut moving = first.moved_by(&second);
    if moving.is_empty() {
        return Ok((first, moving));
    }
    let last = second.moved_by(&Derived::by(conn)?);
    if last.is_empty() {
        return Ok((second, last));
    }
    moving.extend(last);
    Ok((second, moving))
}

/// The files derives of `copy` go on moving with no accept: two matches at the bar
/// can do that to a library by themselves (O1040), which is no reason to withhold
/// another pair.
fn moved_unaided(copy: &Connection) -> Result<BTreeSet<String>, String> {
    Ok(at_rest(copy)?.1)
}

/// The volumes the work `slug` holds, the first and the last of a range.
fn volumes_of(conn: &Connection, slug: &str) -> rusqlite::Result<(Option<f64>, Option<f64>)> {
    conn.prepare_cached("SELECT volume, volume_end FROM work WHERE slug = ?1")?
        .query_row([slug], |r| Ok((r.get(0)?, r.get(1)?)))
}

/// A file a refusal names, where the store holds it now.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Named {
    pub sha256: String,
    /// The work holding it, `0` where no directory holds it now.
    pub work_id: i64,
    pub slug: String,
    pub series: String,
    pub volume: Option<f64>,
    pub volume_end: Option<f64>,
    /// Its edition's key.
    pub key: String,
    /// Its first member's path, else its first spare's, as a side's.
    pub path: String,
    /// The directory (root) holding it, and its own directory within that,
    /// `/`-ended and empty where the root holds it directly: what a rule
    /// matching its directory alone is scoped to and names.
    pub root_id: Option<i64>,
    pub dir: Option<String>,
}

/// A rule a refusal names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NamedRule {
    pub id: i64,
    pub kind: String,
    pub pattern: String,
    pub set_series: Option<String>,
}

/// The hand values on a work.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct HandValues {
    pub title: Option<String>,
    pub volume: Option<f64>,
    pub series: Option<String>,
}

/// What keeps an accept from joining a pair, as a person is shown it: the
/// [`Blocker`] the join step found, its files named where they sit now.
#[derive(Debug, Clone, PartialEq)]
pub enum Blocked {
    /// `holder` already shows `key` in the volume `moving` would join.
    KeyTaken {
        key: String,
        holder: Named,
        moving: Named,
        ways: WaysOut,
    },
    HeldByRule {
        file: Named,
        rule: Option<NamedRule>,
    },
    HeldByHand {
        file: Named,
        hand: HandValues,
    },
    /// `pair` is the stored split pair of the two, where it is one.
    Split {
        files: [Named; 2],
        pair: Option<i64>,
    },
    PartOfACopy {
        part: Named,
        copy: Vec<Named>,
    },
}

/// `blocker`, its files named where the store holds them now.
fn blocked(conn: &Connection, blocker: &Blocker) -> Result<Blocked, String> {
    let sql = places_sql();
    let name = |sha256: &str| named(conn, &sql, sha256);
    Ok(match blocker {
        Blocker::KeyTaken {
            key,
            holder,
            moving,
        } => {
            let (holder, moving) = (name(holder)?, name(moving)?);
            let ways = ways::ways_out(conn, &holder, &moving)?;
            Blocked::KeyTaken {
                key: key.clone(),
                holder,
                moving,
                ways,
            }
        }
        Blocker::HeldByRule { file, rule } => Blocked::HeldByRule {
            file: name(file)?,
            rule: rule
                .map(|rule| named_rule(conn, rule))
                .transpose()?
                .flatten(),
        },
        Blocker::HeldByHand { file } => {
            let file = name(file)?;
            let hand = hand_values(conn, file.work_id)?;
            Blocked::HeldByHand { file, hand }
        }
        Blocker::Split { files: [one, two] } => Blocked::Split {
            pair: split_pair(conn, one, two)?,
            files: [name(one)?, name(two)?],
        },
        Blocker::PartOfACopy { part, copy } => Blocked::PartOfACopy {
            part: name(part)?,
            copy: copy
                .iter()
                .map(|file| name(file))
                .collect::<Result<_, _>>()?,
        },
    })
}

/// File `sha256` where its first place puts it, or only its digest where no
/// directory holds it now.
fn named(conn: &Connection, sql: &str, sha256: &str) -> Result<Named, String> {
    let failed = |e: rusqlite::Error| format!("reading where file {sha256} sits: {e}");
    let found = places(conn, sql, sha256).map_err(failed)?;
    let Some(place) = found.first() else {
        return Ok(Named {
            sha256: sha256.to_owned(),
            ..Named::default()
        });
    };
    let root: Option<(i64, String)> = match (place.member, place.spare_root) {
        (Some(member), _) => conn
            .query_row(
                "SELECT r.id, r.path FROM member m JOIN root r ON r.id = m.root_id WHERE m.id = ?1",
                [member],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional(),
        (None, Some(root)) => conn
            .query_row("SELECT id, path FROM root WHERE id = ?1", [root], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional(),
        (None, None) => Ok(None),
    }
    .map_err(failed)?;
    let side = &place.side;
    Ok(Named {
        sha256: sha256.to_owned(),
        work_id: side.work_id,
        slug: side.slug.clone(),
        series: side.series.clone(),
        volume: side.volume,
        volume_end: side.volume_end,
        key: side.key.clone(),
        path: side.path.clone(),
        dir: root
            .as_ref()
            .and_then(|(_, at)| directory_within(&side.path, at)),
        root_id: root.map(|(id, _)| id),
    })
}

/// The directory holding `path` within the root at `root`, `/`-ended, or
/// empty where the root holds it directly.
fn directory_within(path: &str, root: &str) -> Option<String> {
    let within = std::path::Path::new(path).strip_prefix(root).ok()?;
    let dir = within.parent()?.to_str()?;
    Some(if dir.is_empty() {
        String::new()
    } else {
        format!("{dir}/")
    })
}

/// Rule `id`, where it still stands.
fn named_rule(conn: &Connection, id: i64) -> Result<Option<NamedRule>, String> {
    conn.query_row(
        "SELECT kind, pattern, set_series FROM rule WHERE id = ?1",
        [id],
        |r| {
            Ok(NamedRule {
                id,
                kind: r.get(0)?,
                pattern: r.get(1)?,
                set_series: r.get(2)?,
            })
        },
    )
    .optional()
    .map_err(|e| format!("reading rule {id}: {e}"))
}

/// The hand values on work `work_id`: its title, volume and series, the series
/// by the title the grid shows.
fn hand_values(conn: &Connection, work_id: i64) -> Result<HandValues, String> {
    conn.query_row(
        &format!(
            "SELECT w.title_hand, w.volume_hand, {} FROM work w
               LEFT JOIN series s ON s.id = w.series_id_hand
              WHERE w.id = ?1",
            shown_title("w.series_id_hand")
        ),
        [work_id],
        |r| {
            Ok(HandValues {
                title: r.get(0)?,
                volume: r.get(1)?,
                series: r.get(2)?,
            })
        },
    )
    .optional()
    .map(Option::unwrap_or_default)
    .map_err(|e| format!("reading work {work_id}'s hand values: {e}"))
}

/// The stored pair an admin split between `one` and `two`, where one is.
fn split_pair(conn: &Connection, one: &str, two: &str) -> Result<Option<i64>, String> {
    let (a, b) = if one < two { (one, two) } else { (two, one) };
    conn.query_row(
        "SELECT id FROM content_match WHERE sha_a = ?1 AND sha_b = ?2 AND state = ?3",
        rusqlite::params![a, b, State::Split.as_str()],
        |r| r.get(0),
    )
    .optional()
    .map_err(|e| format!("reading the pair split between two files: {e}"))
}

/// What the list says of a pair an accept cannot apply: why, and the
/// directory holding the file the refusal names, the one that would move
/// where a key is taken.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mark {
    pub why: Refusal,
    pub directory: Option<String>,
}

/// What an accept of each of `listed` cannot apply, by pair: what derive would
/// refuse of it, taken as accepted ([`derive::refused_if_accepted`]). Where
/// nothing waits for a derive it is the refusal the pair's [`preview()`] names.
/// Empty where a file waits to be hashed or a series for the name of its run,
/// and without a pair whose answer a set of copies not all measured could
/// change, as only the derive that reads them can say then. It reads names and
/// stored pairs and writes nothing, as a listing does.
///
/// # Errors
///
/// As [`derive::refused_if_accepted`]'s.
pub fn cannot_apply(
    conn: &Connection,
    listed: &[VolumeSuggestion],
) -> Result<HashMap<i64, Mark>, String> {
    let pairs: Vec<i64> = listed.iter().map(|suggestion| suggestion.id).collect();
    let refused = derive::refused_if_accepted(conn, &pairs)?.unwrap_or_default();
    let sql = places_sql();
    refused
        .into_iter()
        .map(
            |(
                pair,
                RefusedJoin {
                    why, blocked_by, ..
                },
            )| {
                let (Blocker::KeyTaken { moving: file, .. }
                | Blocker::HeldByRule { file, .. }
                | Blocker::HeldByHand { file }
                | Blocker::PartOfACopy { part: file, .. }
                | Blocker::Split { files: [file, _] }) = &blocked_by;
                let at = named(conn, &sql, file)?;
                let directory = std::path::Path::new(&at.path)
                    .parent()
                    .and_then(std::path::Path::to_str)
                    .map(str::to_owned);
                Ok((pair, Mark { why, directory }))
            },
        )
        .collect()
}

/// What a preview says of an accept derive refuses for `why` (spec §4).
#[must_use]
pub fn refused_because(why: Refusal) -> &'static str {
    match why {
        Refusal::HeldByRule => "a file is held where it is by a rule's literal set_series",
        Refusal::HeldByHand => "a file is held where it is by an admin's hand value",
        Refusal::KeyTaken => "the join would put two files under one edition key",
        Refusal::Split => "a Split keeps these files apart",
        Refusal::PartOfACopy => {
            "a file is one part of a copy in several files, which only joins whole"
        }
    }
}

/// Why an accept of pair `id` moves nothing (spec §4): `report`, its derive's,
/// refused the join; or the pair was open and is `settled` by a change no derive
/// had applied; or the matches, itself among them, put its files where they are.
/// The stored works say neither which side would move nor what it would meet
/// there, so the derive does.
fn why_nothing_moves(id: i64, report: &DeriveReport, settled: bool) -> &'static str {
    let otherwise = if settled {
        "a change not yet applied already decides where these files go"
    } else {
        "the library's matches already decide where these files go"
    };
    report
        .refused_joins
        .iter()
        .find(|refused| refused.pair == id)
        .map_or(otherwise, |refused| refused_because(refused.why))
}

/// What a decision or a preview of pair `id` answers where no pair is `id`.
fn no_pair(id: i64) -> String {
    format!("there is no pair {id}")
}

/// The page pairs that show what a pair matched: the first, middle and last
/// of its longest run, then the middle of the next two by length, at most
/// five, distinct and ordered by a's page. Longer runs rank first, the
/// earlier start winning a tie, so the order the runs are stored in decides
/// nothing. Offset i of a run pairs `a.start + i` with `b.start + i`.
#[must_use]
pub fn page_pairs(runs: &[(PageRange, PageRange)]) -> Vec<(u32, u32)> {
    // A run's two ranges are one length as the solver writes them; the
    // shorter bounds the offsets, so no pair names a page outside its run.
    let length = |(a, b): &(PageRange, PageRange)| a.len().min(b.len());
    let at = |(a, b): &(PageRange, PageRange), offset: u32| (a.start + offset, b.start + offset);
    let mut ranked: Vec<&(PageRange, PageRange)> = runs.iter().collect();
    ranked.sort_by_key(|run| (Reverse(length(run)), run.0.start));
    let mut pairs = Vec::new();
    if let Some(&longest) = ranked.first() {
        let last = length(longest) - 1;
        pairs.extend([at(longest, 0), at(longest, last / 2), at(longest, last)]);
    }
    for &run in ranked.iter().skip(1).take(2) {
        pairs.push(at(run, (length(run) - 1) / 2));
    }
    pairs.sort_unstable();
    pairs.dedup();
    pairs
}

/// A `content_match` row a listing reads.
struct Row {
    id: i64,
    sha_a: String,
    sha_b: String,
    v: f64,
    long_paired: u32,
    a_slots: u32,
    b_slots: u32,
    a_pages: u32,
    b_pages: u32,
    decided_at: Option<String>,
}

/// One row holding a digest now, a member or a spare.
struct Place {
    /// The member's id; `None` for a spare.
    member: Option<i64>,
    /// A spare's own directory, which derive seats a spare by.
    spare_root: Option<i64>,
    /// `copy_chapter`: a chapter by its own reading.
    chapter: bool,
    edition_id: i64,
    /// The key its edition's set of copies goes by, `COALESCE(copy_of, key)`.
    set_key: String,
    /// The members its edition holds.
    members: i64,
    series_id: Option<i64>,
    /// Whether an admin gave its work its series or its volume.
    by_hand: bool,
    chapter_entry: bool,
    /// What a listing shows of it, the pair's figures not yet in.
    side: Side,
}

/// The title the series screens show of the series `id` names beside `s`, its
/// row, or `NULL` for none.
fn shown_title(id: &str) -> String {
    format!(
        "COALESCE((SELECT MAX(title) FROM series_title WHERE series_id = {id} AND is_primary = 1),
                  (SELECT title FROM series_title WHERE series_id = {id} ORDER BY rowid LIMIT 1),
                  s.sort_title)"
    )
}

/// The statement [`places`] runs: each row holding digest `?1` now, a
/// member a directory of its `member_root` rows holds or a spare its own
/// directory holds, as [`crate::browse::held_by`] reads "held" for the grant
/// and the missing mark. Members come first, each kind by id, so the first
/// row is the first member, else the first spare.
fn places_sql() -> String {
    format!(
        "WITH placed (member_id, spare_root, path, chapter, edition_id, row_id) AS (
             SELECT m.id, NULL, m.path, m.copy_chapter IS 1, m.edition_id, m.id FROM member m
              WHERE m.sha256 = ?1
                AND EXISTS (SELECT 1 FROM member_root mr WHERE mr.member_id = m.id AND {})
             UNION ALL
             SELECT NULL, s.root_id, s.path, s.copy_chapter IS 1, s.edition_id, s.id FROM spare s
              WHERE s.sha256 = ?1 AND {})
         SELECT p.member_id, p.spare_root, p.path, p.chapter, e.id, e.key,
                COALESCE(e.copy_of, e.key), e.kind,
                (SELECT count(*) FROM member o WHERE o.edition_id = e.id),
                w.id, w.slug, w.series_id, w.volume, w.volume_end, w.chapter_entry,
                COALESCE({}, w.title),
                w.series_id_hand IS NOT NULL OR w.volume_hand IS NOT NULL
           FROM placed p
           JOIN edition e ON e.id = p.edition_id
           JOIN work w ON w.id = e.work_id
           LEFT JOIN series s ON s.id = w.series_id
          ORDER BY p.member_id IS NULL, p.row_id",
        crate::browse::held_by("m", "mr"),
        crate::browse::held_by("s", "s"),
        shown_title("w.series_id"),
    )
}

/// Each row [`places_sql`] reads for `sha256`.
fn places(conn: &Connection, sql: &str, sha256: &str) -> rusqlite::Result<Vec<Place>> {
    conn.prepare_cached(sql)?
        .query_map([sha256], |r| {
            Ok(Place {
                member: r.get(0)?,
                spare_root: r.get(1)?,
                chapter: r.get(3)?,
                edition_id: r.get(4)?,
                set_key: r.get(6)?,
                members: r.get(8)?,
                series_id: r.get(11)?,
                by_hand: r.get(16)?,
                chapter_entry: r.get(14)?,
                side: Side {
                    sha256: sha256.to_owned(),
                    work_id: r.get(9)?,
                    slug: r.get(10)?,
                    series: r.get(15)?,
                    volume: r.get(12)?,
                    volume_end: r.get(13)?,
                    key: r.get(5)?,
                    kind: r.get(7)?,
                    path: r.get(2)?,
                    pages: 0,
                    slots: 0,
                },
            })
        })?
        .collect()
}

/// A file seated as derive seats one (`derive/joins.rs`, `seats`), with
/// the libraries with matching on that reach it.
struct Seat<'p> {
    place: &'p Place,
    libraries: BTreeSet<i64>,
}

/// The file `places` hold, seated if it takes part (spec §1): read whole,
/// held in one edition, chapter-free, in a work with a series and a volume
/// that is no chapter entry, and its edition's only member or a spare.
fn seat<'p>(
    conn: &Connection,
    places: &'p [Place],
    reach: &HashMap<i64, BTreeSet<i64>>,
) -> rusqlite::Result<Option<Seat<'p>>> {
    let Some(first) = places.first() else {
        return Ok(None);
    };
    // Bytes held in two places take no part: a pair names a file by its
    // digest, so it cannot say which of the two would move. A spare holding
    // its edition's bytes again is that one file.
    if places
        .iter()
        .any(|place| place.edition_id != first.edition_id)
    {
        return Ok(None);
    }
    // Its member where it has one: derive seats the member and passes over
    // a spare of the same bytes.
    let file: Vec<&Place> = places
        .iter()
        .filter(|place| place.member.is_some() == first.member.is_some())
        .collect();
    let takes_part = first.series_id.is_some()
        && first.side.volume.is_some()
        && !first.chapter_entry
        && file.iter().all(|place| !place.chapter)
        && (first.member.is_none() || first.members == 1)
        && conn
            .prepare_cached(
                "SELECT EXISTS (SELECT 1 FROM fingerprint WHERE sha256 = ?1 AND outcome = 'whole')",
            )?
            .query_row([&first.side.sha256], |r| r.get::<_, bool>(0))?;
    if !takes_part {
        return Ok(None);
    }
    let mut roots = Vec::new();
    for place in &file {
        match place.member {
            Some(member) => {
                let mut stmt =
                    conn.prepare_cached("SELECT root_id FROM member_root WHERE member_id = ?1")?;
                for root in stmt.query_map([member], |r| r.get::<_, i64>(0))? {
                    roots.push(root?);
                }
            }
            // A spare's own directory, as derive seats it: a library reaching
            // only its member's would join a file it does not reach.
            None => roots.extend(place.spare_root),
        }
    }
    let libraries = roots
        .iter()
        .filter_map(|root| reach.get(root))
        .flatten()
        .copied()
        .collect();
    Ok(Some(Seat {
        place: first,
        libraries,
    }))
}

/// Whether §1 lets two seated files join, their keys aside: two works, one
/// library with matching on reaching both, and one shape where either is a
/// range book.
fn may_join(a: &Seat<'_>, b: &Seat<'_>) -> bool {
    let shape = |seat: &Seat<'_>| {
        (
            seat.place.side.volume.map(f64::to_bits),
            seat.place.side.volume_end.map(f64::to_bits),
        )
    };
    let ranged = a.place.side.volume_end.is_some() || b.place.side.volume_end.is_some();
    a.place.side.work_id != b.place.side.work_id
        && !a.libraries.is_disjoint(&b.libraries)
        && (!ranged || shape(a) == shape(b))
}

/// Whether derive seats `place`'s file, its work's hand values aside (§1):
/// derive groups files by the series and the volume their names and the rules
/// give ([`derive::named_volumes`]), so a hand value that gives its work either
/// seats no file, and none takes a seat away.
fn seated_by_name(names: &HashMap<String, NamedVolume>, place: &Place) -> bool {
    matches!(names.get(&place.side.sha256), Some((Some(_), Some(_), _)))
}

/// Whether two files under one key are copies `copy_sets::by_content` would
/// link (§1): one volume number or range, of one series by its fold. Both are
/// read from the files' own names ([`derive::named_volumes`]), as it reads
/// them: the work of a file that joined or followed another carries the
/// host's series and number, and neither is the file's.
fn copies_by_name(names: &HashMap<String, NamedVolume>, a: &Place, b: &Place) -> bool {
    match (names.get(&a.side.sha256), names.get(&b.side.sha256)) {
        (
            Some((Some(a_series), Some(a_volume), a_end)),
            Some((Some(b_series), Some(b_volume), b_end)),
        ) => (a_volume, a_end) == (b_volume, b_end) && folded(a_series) == folded(b_series),
        _ => false,
    }
}

/// [`volumes`], or with `only` the one pair it names, all from one snapshot.
fn listed(
    conn: &Connection,
    listing: Listing,
    only: Option<i64>,
) -> Result<Vec<VolumeSuggestion>, String> {
    let failed =
        |e: rusqlite::Error| format!("listing the {} align suggestions: {e}", listing.as_str());
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    // The threshold is Open's alone: a decision stays listed whatever its V,
    // so an accept under it can be undone and a dismissal reopened.
    let (decision, under_bar, threshold, order) = match listing {
        Listing::Open => (None, true, Some(OPEN_THRESHOLD), "v DESC, id"),
        Listing::Accepted => (Some(Decision::Accepted), false, None, "decided_at DESC, id"),
        Listing::Dismissed => (Some(Decision::Dismissed), true, None, "decided_at DESC, id"),
    };
    let rows: Vec<Row> = conn
        .prepare(&format!(
            "SELECT id, sha_a, sha_b, v, long_paired, a_slots, b_slots, a_pages, b_pages,
                    decided_at
               FROM content_match
              WHERE state <> ?1 AND decision IS ?2 AND (NOT ?3 OR v < ?4)
                AND (?5 IS NULL OR id = ?5) AND (?6 IS NULL OR v >= ?6)
              ORDER BY {order}"
        ))
        .and_then(|mut stmt| {
            stmt.query_map(
                rusqlite::params![
                    State::Split.as_str(),
                    decision.map(Decision::as_str),
                    under_bar,
                    BAR,
                    only,
                    threshold
                ],
                |r| {
                    Ok(Row {
                        id: r.get(0)?,
                        sha_a: r.get(1)?,
                        sha_b: r.get(2)?,
                        v: r.get(3)?,
                        long_paired: r.get(4)?,
                        a_slots: r.get(5)?,
                        b_slots: r.get(6)?,
                        a_pages: r.get(7)?,
                        b_pages: r.get(8)?,
                        decided_at: r.get(9)?,
                    })
                },
            )?
            .collect()
        })
        .map_err(failed)?;
    let reach = match listing {
        Listing::Open => matches::reach(conn)?,
        Listing::Accepted | Listing::Dismissed => HashMap::new(),
    };
    let sql = places_sql();
    // Read for the first pair that needs it, as it resolves every file: one
    // under one key, or of a work with a series or a volume given by hand.
    let mut names: Option<HashMap<String, NamedVolume>> = None;
    let mut listed = Vec::new();
    for row in rows {
        let a = places(conn, &sql, &row.sha_a).map_err(failed)?;
        let b = places(conn, &sql, &row.sha_b).map_err(failed)?;
        // A pair whose file no directory holds has nothing to show or move;
        // it lists again once the file is back (§6, 4).
        let (Some(a_place), Some(b_place)) = (a.first(), b.first()) else {
            continue;
        };
        let in_effect = a
            .iter()
            .any(|one| b.iter().any(|other| one.side.work_id == other.side.work_id));
        let shown = match listing {
            Listing::Open => match (
                seat(conn, &a, &reach).map_err(failed)?,
                seat(conn, &b, &reach).map_err(failed)?,
            ) {
                (Some(a_seat), Some(b_seat)) if may_join(&a_seat, &b_seat) => {
                    let one_key = a_place.set_key == b_place.set_key;
                    let by_hand = a_place.by_hand || b_place.by_hand;
                    if (one_key || by_hand) && names.is_none() {
                        names = Some(derive::named_volumes(conn)?);
                    }
                    names.as_ref().is_none_or(|names| {
                        [a_place, b_place]
                            .iter()
                            .all(|place| !place.by_hand || seated_by_name(names, place))
                            && (!one_key || copies_by_name(names, a_place, b_place))
                    })
                }
                _ => false,
            },
            Listing::Accepted => true,
            Listing::Dismissed => !in_effect,
        };
        if !shown {
            continue;
        }
        listed.push(VolumeSuggestion {
            id: row.id,
            v: row.v,
            long_paired: row.long_paired,
            a: Side {
                pages: row.a_pages,
                slots: row.a_slots,
                ..a_place.side.clone()
            },
            b: Side {
                pages: row.b_pages,
                slots: row.b_slots,
                ..b_place.side.clone()
            },
            decided_at: row.decided_at,
            in_effect,
        });
    }
    Ok(listed)
}

/// Accept pair `id`, as `by`: it counts as a pair at the bar from the next
/// derive (spec §2). It asks for no library update, which is the command
/// line's form (§14); the web's is [`accept_queued`].
///
/// Answers [`Offer::Refused`], with nothing written, for a pair a Split keeps
/// apart, one already decided, and any other [`open_volume`] does not answer.
///
/// # Errors
///
/// If no pair is `id`, or the store refuses a read or a write.
pub fn accept(conn: &Connection, id: i64, by: Option<i64>) -> Result<Offer<()>, String> {
    decide(conn, id, Decision::Accepted, by, |_| Ok(()))
}

/// [`accept`], and one pending library update in the same transaction (spec
/// §11). Answers the update's sequence.
///
/// # Errors
///
/// As [`accept`]'s, and if the update cannot be recorded; then the pair is
/// not accepted either.
pub fn accept_queued(conn: &Connection, id: i64, by: Option<i64>) -> Result<Offer<i64>, String> {
    decide(conn, id, Decision::Accepted, by, enqueue)
}

/// Undo accept: pair `id` carries no decision, and the next derive puts its
/// files back where their names put them (spec §3). It asks for no library
/// update, as [`accept`] asks for none.
///
/// Answers [`Offer::Refused`], with nothing written, for a pair a Split keeps
/// apart and one that is not accepted.
///
/// # Errors
///
/// As [`accept`]'s.
pub fn unaccept(conn: &Connection, id: i64) -> Result<Offer<()>, String> {
    take_back(conn, id, Decision::Accepted, |_| Ok(()))
}

/// [`unaccept`], and one pending library update in the same transaction.
/// Answers the update's sequence.
///
/// # Errors
///
/// As [`accept_queued`]'s; then the pair is still accepted.
pub fn unaccept_queued(conn: &Connection, id: i64) -> Result<Offer<i64>, String> {
    take_back(conn, id, Decision::Accepted, enqueue)
}

/// Dismiss pair `id`, as `by`: it leaves the open list and nothing else
/// changes (spec §5). Derive never reads a dismissal, so there is no update
/// to ask for.
///
/// Answers [`Offer::Refused`] as [`accept`] does.
///
/// # Errors
///
/// As [`accept`]'s.
pub fn dismiss(conn: &Connection, id: i64, by: Option<i64>) -> Result<Offer<()>, String> {
    decide(conn, id, Decision::Dismissed, by, |_| Ok(()))
}

/// Undo [`dismiss`]: pair `id` carries no decision, and is open again where
/// §1 still holds (spec §5).
///
/// Answers [`Offer::Refused`], with nothing written, for a pair a Split keeps
/// apart and one that is not dismissed.
///
/// # Errors
///
/// As [`accept`]'s.
pub fn reopen(conn: &Connection, id: i64) -> Result<Offer<()>, String> {
    take_back(conn, id, Decision::Dismissed, |_| Ok(()))
}

/// Record `decision` on pair `id` where the Open listing holds it, with what
/// `record` writes beside it, or neither. The check and the write are one
/// transaction, so no Split, scan or other admin's decision lands between.
fn decide<T>(
    conn: &Connection,
    id: i64,
    decision: Decision,
    by: Option<i64>,
    record: impl FnOnce(&Transaction<'_>) -> Result<T, String>,
) -> Result<Offer<T>, String> {
    let failed = |e: rusqlite::Error| format!("recording pair {id} as {}: {e}", decision.as_str());
    let tx = conn.unchecked_transaction().map_err(failed)?;
    let decided = open_volume(&tx, id)?.is_some()
        && tx
            .execute(
                "UPDATE content_match
                    SET decision = ?2, decided_by = ?3, decided_at = datetime('now')
                  WHERE id = ?1 AND state <> ?4 AND decision IS NULL",
                rusqlite::params![id, decision.as_str(), by, State::Split.as_str()],
            )
            .map_err(failed)?
            == 1;
    if !decided {
        return refused(&tx, id, |carried| match carried {
            Some(carried) => format!("is already {carried}"),
            None => "is not an open align suggestion now".to_owned(),
        });
    }
    let recorded = record(&tx)?;
    tx.commit().map_err(failed)?;
    Ok(Offer::Made(recorded))
}

/// Clear `decision` from pair `id` where it carries it, with what `record`
/// writes beside it, or neither.
fn take_back<T>(
    conn: &Connection,
    id: i64,
    decision: Decision,
    record: impl FnOnce(&Transaction<'_>) -> Result<T, String>,
) -> Result<Offer<T>, String> {
    let failed = |e: rusqlite::Error| {
        format!(
            "taking back pair {id}'s decision, {}: {e}",
            decision.as_str()
        )
    };
    let tx = conn.unchecked_transaction().map_err(failed)?;
    let cleared = tx
        .execute(
            "UPDATE content_match SET decision = NULL, decided_by = NULL, decided_at = NULL
              WHERE id = ?1 AND state <> ?2 AND decision = ?3",
            rusqlite::params![id, State::Split.as_str(), decision.as_str()],
        )
        .map_err(failed)?;
    if cleared != 1 {
        return refused(&tx, id, |_| format!("is not {}", decision.as_str()));
    }
    let recorded = record(&tx)?;
    tx.commit().map_err(failed)?;
    Ok(Offer::Made(recorded))
}

/// Why pair `id` keeps the decision it carries: its Split, whatever was asked,
/// as a split pair is on no listing and its Undo is on the Series panel (spec
/// §3); else `why`, given that decision. An error where no pair is `id`.
fn refused<T>(
    conn: &Connection,
    id: i64,
    why: impl FnOnce(Option<String>) -> String,
) -> Result<Offer<T>, String> {
    let (split, carried) = conn
        .query_row(
            "SELECT state = ?2, decision FROM content_match WHERE id = ?1",
            rusqlite::params![id, State::Split.as_str()],
            |r| Ok((r.get::<_, bool>(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(|e| format!("reading why pair {id} is refused: {e}"))?
        .ok_or_else(|| no_pair(id))?;
    let why = if split {
        "is kept apart by a Split; undo the Split first".to_owned()
    } else {
        why(carried)
    };
    Ok(Offer::Refused(format!("pair {id} {why}")))
}

#[cfg(test)]
mod tests;
