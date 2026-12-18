//! The spread flags a derive leaves on a work's editions. A flag belongs to the
//! file it was measured on (archive spreads design, §5), so it moves with that
//! file through its edition, where `page_flag` holds only a page number. It
//! also makes its page two slots, so where a run would no longer pair the same
//! pages its alignment is cut, or the flag withheld (§7).

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ops::Range;

use rusqlite::Connection;
use taiyaku_core::{
    Alignment, Direction, Edition, Half, Member, PageRange, Sidecar, Slot, SlotSpan, Source,
};

use super::joins;

/// The spread pages of each edition of a work, by its key.
type Spreads = BTreeMap<String, BTreeSet<u32>>;

/// One edition a work holds.
#[derive(Default)]
struct Held {
    /// In page order.
    files: Vec<Member>,
    spreads: BTreeSet<u32>,
}

/// What a file of an edition's new list was to the list the work holds, each
/// held file by its index there.
enum Was {
    /// This held file: the same bytes, or the file [`repacked`] at its path.
    Held(usize),
    /// Another file at this held one's path.
    Replaced(usize),
    New,
}

/// The spread pages each edition of `doc` is to hold on `work_id`, by key: each
/// file's held ones, moved with it, or the scan's where it holds none, unless an
/// alignment withholds them ([`withhold`]). Reads only.
///
/// Judged file by file, so one whose page sizes are read only after its edition
/// holds flags still takes its own.
///
/// For a work none of whose editions shows another copy than it did, as any
/// that [`super::unchanged`] leaves alone holds the same members and spares.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn wanted(conn: &Connection, work_id: i64, doc: &Sidecar) -> Result<Spreads, String> {
    judged(conn, work_id, doc, &[]).map(|(wanted, _)| wanted)
}

/// [`wanted`] where the editions `changed` names show another copy than they
/// did, and the alignments of `work_id` those flags leave for [`recut`].
fn judged(
    conn: &Connection,
    work_id: i64,
    doc: &Sidecar,
    changed: &[String],
) -> Result<(Spreads, Vec<Alignment>), String> {
    let held = held(conn, work_id)?;
    let (mut kept, mut wanted) = (BTreeMap::new(), BTreeMap::new());
    for (key, edition) in &doc.editions {
        let (own, spreads) = match held.get(key) {
            Some(held) => moved(conn, work_id, held, edition)?,
            None => (BTreeSet::new(), edition.spreads.iter().copied().collect()),
        };
        kept.insert(key.clone(), own);
        wanted.insert(key.clone(), spreads);
    }
    // Asked only where the scan adds a flag, so a work that has all of its own
    // costs no read of its alignments.
    let cut = if wanted == kept {
        Vec::new()
    } else {
        withhold(conn, work_id, doc, changed, &kept, &mut wanted)?
    };
    Ok((wanted, cut))
}

/// Puts each edition of `wanted` back to `kept`, the flags it holds without the
/// scan's, where the scan's change the pages an alignment naming it pairs and no
/// cut can give them back. Repeated until none is put back, since a flag kept
/// off one edition can change its alignment with another that takes its own.
/// Answers the alignments the flags left in `wanted` change, each [`cuttable`].
///
/// The alignments are read against the work as the store holds it, its
/// direction and the editions `doc` does not name with it: the import leaves
/// both standing.
fn withhold(
    conn: &Connection,
    work_id: i64,
    doc: &Sidecar,
    changed: &[String],
    kept: &Spreads,
    wanted: &mut Spreads,
) -> Result<Vec<Alignment>, String> {
    let mut before = crate::project::sidecar(conn, work_id)?;
    let mut alignments = std::mem::take(&mut before.alignments);
    // A solver's numbers the copy its edition no longer shows; this derive drops
    // it (and re-solves any pair that applies to the new copy).
    alignments.retain(|alignment| {
        by_hand(alignment)
            || !(changed.contains(&alignment.from) || changed.contains(&alignment.to))
    });
    let mut after = before.clone();
    for (key, edition) in &doc.editions {
        for (side, spreads) in [(&mut before, kept), (&mut after, &*wanted)] {
            let spreads = spreads.get(key).into_iter().flatten().copied().collect();
            let edition = Edition {
                spreads,
                ..edition.clone()
            };
            side.editions.insert(key.clone(), edition);
        }
    }
    loop {
        let altered: Vec<&Alignment> = alignments
            .iter()
            .filter(|alignment| {
                let pairs = page_pairs(&before, alignment);
                pairs.is_some() && pairs != page_pairs(&after, alignment)
            })
            .collect();
        let named: BTreeSet<&String> = altered
            .iter()
            .filter(|alignment| !cuttable(&before, alignment))
            .flat_map(|alignment| [&alignment.from, &alignment.to])
            .collect();
        if named.is_empty() {
            return Ok(altered.into_iter().cloned().collect());
        }
        for key in named {
            if let (Some(own), Some(edition)) = (kept.get(key), before.editions.get(key)) {
                wanted.insert(key.clone(), own.clone());
                after.editions.insert(key.clone(), edition.clone());
            }
        }
    }
}

/// Each slot pair `alignment` matches in `doc`, `None` where it does not read.
pub(crate) fn slot_pairs(doc: &Sidecar, alignment: &Alignment) -> Option<Vec<(Slot, Slot)>> {
    let runs = doc.runs_of(alignment).ok()?;
    let slots = |key: &str| Some(doc.editions.get(key)?.slots(doc.work.reading));
    let (from, to) = (slots(&alignment.from)?, slots(&alignment.to)?);
    runs.iter()
        .filter_map(|run| Some((run.a, run.b?)))
        .flat_map(|(a, b)| (a.start..=a.end).zip(b.start..=b.end))
        .map(|(a, b)| Some((*from.get(a as usize)?, *to.get(b as usize)?)))
        .collect()
}

/// Each page of one side `alignment` pairs in `doc` with a page of the other,
/// halves aside, so a page that is a spread on both sides pairs as it did whole.
/// `None` where it does not read.
pub(crate) fn page_pairs(doc: &Sidecar, alignment: &Alignment) -> Option<BTreeSet<(u32, u32)>> {
    Some(
        slot_pairs(doc, alignment)?
            .into_iter()
            .map(|(a, b)| (a.page, b.page))
            .collect(),
    )
}

/// Whether cutting `alignment`, which reads in `doc`, loses only pairs of which
/// one page alone is a spread. The cut goes page by page through a run, where
/// the run goes by slot: one of more pages on one side, or whose spreads stand
/// at other pages on each, pairs pages the cut would not.
fn cuttable(doc: &Sidecar, alignment: &Alignment) -> bool {
    whole_pages(alignment, doc.work.reading).is_some_and(|runs| {
        let paged = runs
            .iter()
            .flat_map(|(a, b)| (a.start..=a.end).zip(b.start..=b.end))
            .collect();
        page_pairs(doc, alignment) == Some(paged)
    })
}

/// Whether a person made `alignment` or corrected a run of it, so no derive
/// rewrites or drops it.
fn by_hand(alignment: &Alignment) -> bool {
    alignment.by == Source::Hand || crate::fold::holds_hand(alignment)
}

/// The page ranges `alignment`, which reads, pairs, where it is not [`by_hand`]
/// and each run spans whole pages in `reading` (no half, or the first half at a
/// start and the last at an end). `None` for any other.
fn whole_pages(alignment: &Alignment, reading: Direction) -> Option<Vec<(PageRange, PageRange)>> {
    if by_hand(alignment) {
        return None;
    }
    let (first, last) = match reading {
        Direction::RightToLeft => (Half::Right, Half::Left),
        Direction::LeftToRight => (Half::Left, Half::Right),
    };
    let whole = |span: SlotSpan| {
        (span.start.page <= span.end.page
            && span.start.half.is_none_or(|half| half == first)
            && span.end.half.is_none_or(|half| half == last))
        .then(|| PageRange::new(span.start.page, span.end.page))
    };
    let mut runs = Vec::new();
    for run in &alignment.runs {
        let a = whole(run.a)?;
        if let Some(b) = run.b {
            let b = whole(b)?;
            if a.len() != b.len() {
                return None;
            }
            runs.push((a, b));
        }
    }
    Some(runs)
}

/// Cuts each of `alignments`, those [`settle`] answered for `work_id`, at the
/// pages only one side holds as spreads, as [`joins::write_alignments`] cuts a
/// pair's, so the two agree on one both write. Nothing in the store says which
/// these are: one can still read and pair other pages than it did.
///
/// A run the cut leaves whole keeps its margin and its note. A margin is the
/// weakest figure of the run it was measured over, so no piece takes one.
///
/// # Errors
///
/// If the work does not project or the store refuses a write.
pub(super) fn recut(
    conn: &Connection,
    work_id: i64,
    alignments: &[Alignment],
) -> Result<(), String> {
    if alignments.is_empty() {
        return Ok(());
    }
    let doc = crate::project::sidecar(conn, work_id)?;
    for alignment in alignments {
        let (Some(from), Some(to), Some(runs)) = (
            doc.editions.get(&alignment.from),
            doc.editions.get(&alignment.to),
            whole_pages(alignment, doc.work.reading),
        ) else {
            continue;
        };
        let mut cut = joins::solved(
            &runs,
            (&alignment.from, from),
            (&alignment.to, to),
            doc.work.reading,
            alignment.solver.clone(),
        );
        debug_assert!(doc.runs_of(&cut).is_ok(), "a cut alignment reads");
        for run in &mut cut.runs {
            if let Some(whole) = alignment.runs.iter().find(|w| w.a == run.a && w.b == run.b) {
                run.clone_from(whole);
            }
        }
        crate::import::put_solver_alignment(conn, work_id, &cut)?;
    }
    Ok(())
}

/// The spread pages `edition` has once its files take the place of `held`'s:
/// each held file's own, less any past its pages, alone, and with `edition`'s,
/// the scan's, on a file left with none. An empty set cannot say who emptied it,
/// so a file whose spreads a `taiyaku.json` cleared takes the scan's back.
fn moved(
    conn: &Connection,
    work_id: i64,
    held: &Held,
    edition: &Edition,
) -> Result<(BTreeSet<u32>, BTreeSet<u32>), String> {
    let from = spans(&held.files);
    let (mut kept, mut spreads) = (BTreeSet::new(), BTreeSet::new());
    for (was, pages) in matched(conn, work_id, &held.files, &edition.members)?
        .into_iter()
        .zip(spans(&edition.members))
    {
        let own: Vec<u32> = match was {
            Was::Held(at) => held
                .spreads
                .range(from[at].clone())
                .map(|page| pages.start.saturating_add(page - from[at].start))
                .filter(|page| pages.contains(page))
                .collect(),
            Was::Replaced(_) | Was::New => Vec::new(),
        };
        if own.is_empty() {
            spreads.extend(edition.spreads.iter().filter(|page| pages.contains(page)));
        } else {
            kept.extend(&own);
            spreads.extend(own);
        }
    }
    Ok((kept, spreads))
}

/// How many spreads `held` has on files another one replaces in `edition`, where
/// it has none on the new file to stand in for them.
fn lost(conn: &Connection, work_id: i64, held: &Held, edition: &Edition) -> Result<usize, String> {
    let from = spans(&held.files);
    Ok(matched(conn, work_id, &held.files, &edition.members)?
        .into_iter()
        .zip(spans(&edition.members))
        .map(|(was, pages)| match was {
            Was::Replaced(at) if !edition.spreads.iter().any(|page| pages.contains(page)) => {
                held.spreads.range(from[at].clone()).count()
            }
            _ => 0,
        })
        .sum())
}

/// The digests of the files edition `key` of `work_id` holds that are still
/// among `files`, its new list.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn staying(
    conn: &Connection,
    work_id: i64,
    key: &str,
    files: &[Member],
) -> Result<HashSet<String>, String> {
    let held = held(conn, work_id)?.remove(key).unwrap_or_default();
    Ok(matched(conn, work_id, &held.files, files)?
        .into_iter()
        .filter_map(|was| match was {
            Was::Held(at) => Some(held.files[at].sha256.clone()),
            Was::Replaced(_) | Was::New => None,
        })
        .collect())
}

/// What each of `files` was to `held`. Bytes decide first, so a file renamed to
/// another's path is still itself, and the store is asked only about a file
/// whose bytes no held one has.
fn matched(
    conn: &Connection,
    work_id: i64,
    held: &[Member],
    files: &[Member],
) -> Result<Vec<Was>, String> {
    let by_bytes: HashMap<(&str, usize), usize> = named(held).into_iter().zip(0..).collect();
    let same: Vec<Option<usize>> = named(files)
        .iter()
        .map(|name| by_bytes.get(name).copied())
        .collect();
    let taken: HashSet<usize> = same.iter().flatten().copied().collect();
    files
        .iter()
        .zip(same)
        .map(|(file, same)| {
            if let Some(at) = same {
                return Ok(Was::Held(at));
            }
            let there =
                (0..held.len()).find(|at| held[*at].path == file.path && !taken.contains(at));
            Ok(match there {
                Some(at) if repacked(conn, work_id, &held[at], file)? => Was::Held(at),
                Some(at) => Was::Replaced(at),
                None => Was::New,
            })
        })
        .collect()
}

/// Whether `file`, at the path of `was`, is that file with its bytes changed
/// where it stands. It is not where the work held the new bytes as another
/// file, nor where the old bytes are still a file of the library, as a swap or
/// a rename leaves them.
///
/// The new bytes are asked of this work alone. Works are written one at a time,
/// so the second of two that swap files would no longer find them on the first.
fn repacked(conn: &Connection, work_id: i64, was: &Member, file: &Member) -> Result<bool, String> {
    if was.pages != file.pages {
        return Ok(false);
    }
    conn.prepare_cached(
        "SELECT NOT EXISTS (SELECT 1 FROM member m JOIN edition e ON e.id = m.edition_id
                             WHERE e.work_id = ?1 AND m.sha256 = ?2)
            AND NOT EXISTS (SELECT 1 FROM spare s JOIN edition e ON e.id = s.edition_id
                             WHERE e.work_id = ?1 AND s.sha256 = ?2)
            AND NOT EXISTS (SELECT 1 FROM root r CROSS JOIN scan_entry n
                             WHERE n.root_id = r.id AND n.sha256 = ?3)",
    )
    .and_then(|mut ask| {
        ask.query_row(rusqlite::params![work_id, file.sha256, was.sha256], |r| {
            r.get(0)
        })
    })
    .map_err(|e| format!("asking whether `{}` was repacked: {e}", file.path))
}

/// Each of `files` by its digest and its occurrence among the files of that
/// digest, as a [`taiyaku_core::MemberPage`] names one.
fn named(files: &[Member]) -> Vec<(&str, usize)> {
    let mut seen: HashMap<&str, usize> = HashMap::new();
    files
        .iter()
        .map(|file| {
            let next = seen.entry(&file.sha256).or_default();
            let occurrence = *next;
            *next += 1;
            (file.sha256.as_str(), occurrence)
        })
        .collect()
}

/// The pages of their edition each of `files` spans, in page order.
fn spans(files: &[Member]) -> Vec<Range<u32>> {
    let mut first = 0_u32;
    files
        .iter()
        .map(|file| {
            let start = first;
            first = first.saturating_add(file.pages);
            start..first
        })
        .collect()
}

/// Whether an edition `work_id` holds has other spread pages than `wanted`.
/// Reads only.
///
/// # Errors
///
/// If the store refuses a read.
pub(super) fn differ(conn: &Connection, work_id: i64, wanted: &Spreads) -> Result<bool, String> {
    Ok(held(conn, work_id)?
        .iter()
        .any(|(key, held)| wanted.get(key).is_some_and(|pages| *pages != held.spreads)))
}

/// Writes `wanted` over the spread flags `work_id` holds and empties `doc`'s on
/// those editions, so the import restores what stands; on an edition new to the
/// work `doc`'s become the wanted ones. The rows number the pages of `doc`'s
/// files from here on, while the work still holds the old ones. Answers how many
/// held flags went with a file replaced by one that takes no spread ([`lost`]),
/// and the alignments to [`recut`] once the import has written the rest.
/// `changed` names the editions that show another copy than they did
/// ([`super::drop_flags_off_old_copies`]).
///
/// # Errors
///
/// If the store refuses a read or a write.
pub(super) fn settle(
    conn: &Connection,
    work_id: i64,
    doc: &mut Sidecar,
    changed: &[String],
) -> Result<(usize, Vec<Alignment>), String> {
    let failed = |e: rusqlite::Error| format!("writing the spread flags of work {work_id}: {e}");
    let (wanted, cut) = judged(conn, work_id, doc, changed)?;
    for (key, edition) in &mut doc.editions {
        edition.spreads = wanted.get(key).into_iter().flatten().copied().collect();
    }
    let mut dropped = 0;
    for (key, held) in held(conn, work_id)? {
        let (Some(pages), Some(edition)) = (wanted.get(&key), doc.editions.get_mut(&key)) else {
            continue;
        };
        dropped += lost(conn, work_id, &held, edition)?;
        edition.spreads.clear();
        if *pages == held.spreads {
            continue;
        }
        conn.prepare_cached(
            "DELETE FROM page_flag WHERE kind = 'spread' AND edition_id =
                (SELECT id FROM edition WHERE work_id = ?1 AND key = ?2)",
        )
        .and_then(|mut clear| clear.execute(rusqlite::params![work_id, key]))
        .map_err(failed)?;
        let mut flag = conn
            .prepare_cached(
                "INSERT INTO page_flag (edition_id, kind, page)
                 SELECT id, 'spread', ?3 FROM edition WHERE work_id = ?1 AND key = ?2",
            )
            .map_err(failed)?;
        for page in pages {
            flag.execute(rusqlite::params![work_id, key, page])
                .map_err(failed)?;
        }
    }
    Ok((dropped, cut))
}

/// Every edition `work_id` holds, by key.
fn held(conn: &Connection, work_id: i64) -> Result<BTreeMap<String, Held>, String> {
    let failed = |e: rusqlite::Error| format!("reading the spread flags of work {work_id}: {e}");
    let mut editions: BTreeMap<String, Held> = BTreeMap::new();
    let mut files = conn
        .prepare_cached(
            "SELECT e.key, m.path, m.sha256, m.pages
               FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
        )
        .map_err(failed)?;
    for row in files
        .query_map([work_id], |r| {
            let file = Member {
                path: r.get(1)?,
                sha256: r.get(2)?,
                pages: r.get(3)?,
            };
            Ok((r.get(0)?, file))
        })
        .map_err(failed)?
    {
        let (key, file): (String, Member) = row.map_err(failed)?;
        editions.entry(key).or_default().files.push(file);
    }
    let mut flags = conn
        .prepare_cached(
            "SELECT e.key, f.page FROM page_flag f JOIN edition e ON e.id = f.edition_id
              WHERE e.work_id = ?1 AND f.kind = 'spread'",
        )
        .map_err(failed)?;
    for row in flags
        .query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(failed)?
    {
        let (key, page): (String, u32) = row.map_err(failed)?;
        editions.entry(key).or_default().spreads.insert(page);
    }
    Ok(editions)
}
