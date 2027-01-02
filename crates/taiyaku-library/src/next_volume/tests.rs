use std::collections::BTreeMap;

use super::*;
use crate::finished::tests::comic_position;
use crate::finished::{finished, newest_positions};
use crate::scan::tests::{write_archive, write_pages};
use crate::{Library, derive, scan};

/// Every work's arrival, and every file's, unless a test moves it: before
/// every read here, so a `since` is the series' newest read.
const ARRIVED: &str = "2026-08-01 00:00:00";
/// After every arrival and before every read.
const T0: &str = "2026-08-02 08:00:00";
const T1: &str = "2026-08-02 09:00:00";
const T2: &str = "2026-08-02 10:00:00";

/// Directories, each in a library, holding some volumes of `Series` and some
/// of its loose chapters, which derive files as its chapter entries: two
/// pages each, so a volume's end is slot 1. Every edition is `raw`.
struct Shelf {
    library: Library,
    roots: Vec<i64>,
    /// Each volume's work, by the number its directory's name carries.
    works: BTreeMap<u32, i64>,
    /// The chapter entries, one per library holding a chapter, oldest first.
    entries: Vec<i64>,
    _dirs: Vec<crate::tests::TempDir>,
}

impl Shelf {
    /// Volume `n`'s work, by the number it was written under.
    fn v(&self, n: u32) -> i64 {
        self.works[&n]
    }

    fn entry(&self) -> i64 {
        let [entry] = self.entries[..] else {
            panic!("the fixture: one chapter entry, not {:?}", self.entries);
        };
        entry
    }
}

/// A [`Shelf`] whose directories hold `directories`' volumes, in order.
fn shelf(directories: &[&[u32]]) -> Shelf {
    let volumes_only: Vec<(&[u32], &[u32])> = directories
        .iter()
        .map(|volumes| (*volumes, &[][..]))
        .collect();
    shelf_with_chapters(&volumes_only)
}

/// A [`Shelf`] whose directories, all in library `Manga`, hold, in order,
/// the volumes and then the chapters (`Series - c001` and so on) each pair
/// names.
fn shelf_with_chapters(directories: &[(&[u32], &[u32])]) -> Shelf {
    let in_manga: Vec<(&str, &[u32], &[u32])> = directories
        .iter()
        .map(|(volumes, chapters)| ("Manga", *volumes, *chapters))
        .collect();
    shelf_across_libraries(&in_manga)
}

/// A [`Shelf`] whose directories are added, in order, to the libraries named
/// and hold the volumes and then the chapters each triple names.
fn shelf_across_libraries(directories: &[(&str, &[u32], &[u32])]) -> Shelf {
    let dirs: Vec<_> = directories
        .iter()
        .enumerate()
        .map(|(i, (_, volumes, chapters))| {
            let dir = crate::tests::tempdir(&format!("next-volume-{i}"));
            let series = dir.path().join("Series");
            for volume in *volumes {
                write_pages(&series.join(format!("Series - v{volume:02}")), 2);
            }
            for chapter in *chapters {
                write_pages(&series.join(format!("Series - c{chapter:03}")), 2);
            }
            dir
        })
        .collect();

    let library = Library::open_in_memory().expect("in-memory");
    let (roots, works, entries) = {
        let conn = library.conn();
        let roots: Vec<i64> = dirs
            .iter()
            .zip(directories)
            .map(|(dir, (named, _, _))| {
                let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named(named))
                    .expect("adds a directory");
                scan::scan_root(&conn, &root).expect("scans");
                root.id
            })
            .collect();
        derive::derive(&conn).expect("derives");
        conn.execute("UPDATE work SET imported = ?1", [ARRIVED])
            .expect("dates every arrival");
        conn.execute("UPDATE scan_entry SET first_seen = ?1", [ARRIVED])
            .expect("dates every file's arrival");

        let works: BTreeMap<u32, i64> = directories
            .iter()
            .flat_map(|(_, volumes, _)| volumes.iter().copied())
            .map(|volume| {
                let id = conn
                    .query_row(
                        "SELECT id FROM work WHERE volume = ?1",
                        [f64::from(volume)],
                        |row| row.get(0),
                    )
                    .unwrap_or_else(|e| panic!("volume {volume}'s work: {e}"));
                (volume, id)
            })
            .collect();
        let entries: Vec<i64> = conn
            .prepare("SELECT id FROM work WHERE chapter_entry = 1 ORDER BY id")
            .and_then(|mut stmt| stmt.query_map([], |row| row.get(0))?.collect())
            .expect("reads the chapter entries");
        let holding_chapters: std::collections::BTreeSet<&str> = directories
            .iter()
            .filter(|(_, _, chapters)| !chapters.is_empty())
            .map(|(named, _, _)| *named)
            .collect();
        assert_eq!(
            entries.len(),
            holding_chapters.len(),
            "one chapter entry per library holding a chapter"
        );
        let (count, series): (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COUNT(DISTINCT series_id) FROM work",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("counts the works");
        assert_eq!(
            (usize::try_from(count).expect("a count"), series),
            (works.len() + entries.len(), 1),
            "one work per volume, and the entries, all in one series"
        );
        (roots, works, entries)
    };
    Shelf {
        library,
        roots,
        works,
        entries,
        _dirs: dirs,
    }
}

/// The chapter entry holding a member in directory `root`.
fn entry_in(conn: &Connection, root: i64) -> i64 {
    conn.query_row(
        "SELECT DISTINCT w.id
           FROM work w
           JOIN edition e ON e.work_id = w.id
           JOIN member m ON m.edition_id = e.id
          WHERE w.chapter_entry = 1 AND m.root_id = ?1",
        [root],
        |row| row.get(0),
    )
    .unwrap_or_else(|e| panic!("the entry in directory {root}: {e}"))
}

/// Dates chapter `chapter`'s file in directory `directory` as first seen
/// at `at`.
fn chapter_seen(conn: &Connection, s: &Shelf, directory: usize, chapter: u32, at: &str) {
    let dated = conn
        .execute(
            "UPDATE scan_entry SET first_seen = ?1 WHERE root_id = ?2 AND rel_path = ?3",
            rusqlite::params![
                at,
                s.roots[directory],
                format!("Series/Series - c{chapter:03}")
            ],
        )
        .expect("dates the chapter's file");
    assert_eq!(
        dated, 1,
        "the fixture: chapter {chapter}'s scan row in directory {directory}"
    );
}

/// Reader 1's position on `work`'s `raw` edition, saved at `at`: on its
/// end when `to_end`, on its first slot otherwise.
fn position(conn: &Connection, work: i64, to_end: bool, at: &str) {
    if to_end {
        comic_position(conn, work, "raw", 1, at);
        return;
    }
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, ?2)",
        rusqlite::params![work, at],
    )
    .expect("a position");
}

/// Sets `work`'s volume and range's end, where name parsing would.
fn set_volume(conn: &Connection, work: i64, volume: Option<f64>, end: Option<f64>) {
    conn.execute(
        "UPDATE work SET volume = ?1, volume_end = ?2 WHERE id = ?3",
        rusqlite::params![volume, end, work],
    )
    .expect("sets the volume");
}

/// What `next_volumes` answers reader 1 under `account`, given their
/// positions and finished works as `home` reads them.
fn nexts(conn: &Connection, account: &Access) -> Vec<Next> {
    let newest = newest_positions(conn, 1).expect("reads the positions");
    let done = finished(conn, account, &newest).expect("reads the finished works");
    next_volumes(conn, account, &newest, &done).expect("reads the next volumes")
}

fn next(work_id: i64, since: &str) -> Next {
    Next {
        work_id,
        since: since.to_owned(),
    }
}

/// Volume 1 finished and 2 present: 2 is next, since it arrived, which is
/// after the read and written as a document writes a time, so it is read as
/// one.
#[test]
fn a_finished_volume_names_the_next_and_its_time() {
    let s = shelf(&[&[1, 2]]);
    let conn = s.library.conn();
    position(&conn, s.v(1), true, T1);
    conn.execute(
        "UPDATE work SET imported = '2026-08-02T10:00:00Z' WHERE id = ?1",
        [s.v(2)],
    )
    .expect("2 arrives after the read");

    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.v(2), "2026-08-02 10:00:00")]
    );
}

/// 7, the furthest read, is half-read, so the series has no next: neither 6,
/// after 5, which was finished and read last, nor 8, after 7.
#[test]
fn a_furthest_read_unfinished_names_nothing() {
    let s = shelf(&[&[5, 6, 7, 8]]);
    let conn = s.library.conn();
    position(&conn, s.v(7), false, T1);
    position(&conn, s.v(5), true, T2);

    assert_eq!(nexts(&conn, &Access::Every), Vec::<Next>::new());
}

/// The range v01-03 and v03 both end at 3, and v03, the later in series
/// order, is the furthest read whichever was read last: half-read, it names
/// nothing; finished, it names v04 though the range is half-read.
#[test]
fn a_tie_on_last_volume_goes_to_the_later_in_series_order() {
    let s = shelf(&[&[1, 2, 3, 4]]);
    let conn = s.library.conn();
    let (range, third) = (s.v(1), s.v(3));
    set_volume(&conn, range, Some(1.0), Some(3.0));

    for (third_done, range_at, third_at) in [
        (false, T1, T2),
        (false, T2, T1),
        (true, T1, T2),
        (true, T2, T1),
    ] {
        conn.execute("DELETE FROM progress", [])
            .expect("clears the positions");
        position(&conn, range, !third_done, range_at);
        position(&conn, third, third_done, third_at);
        let want = if third_done {
            vec![next(s.v(4), T2)]
        } else {
            Vec::new()
        };
        assert_eq!(
            nexts(&conn, &Access::Every),
            want,
            "v03 finished: {third_done}, the range read at {range_at}, v03 at {third_at}"
        );
    }
}

/// v01, the range v01-03, then v02 to v04, the range holding the higher id.
fn with_a_range() -> (Shelf, i64) {
    let s = shelf(&[&[1, 2, 3, 4, 5]]);
    let range = s.v(5);
    set_volume(&s.library.conn(), range, Some(1.0), Some(3.0));
    (s, range)
}

/// A finished range brings the first volume above its last, 3: v04.
#[test]
fn a_range_book_brings_the_volume_above_its_last() {
    let (s, range) = with_a_range();
    let conn = s.library.conn();
    position(&conn, range, true, T1);

    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(4), T1)]);
}

/// After v01 comes v02: the range v01-03 starts at 1, which is not above
/// v01's last volume.
#[test]
fn after_a_single_volume_comes_the_next_single_not_a_range_starting_there() {
    let (s, _range) = with_a_range();
    let conn = s.library.conn();
    position(&conn, s.v(1), true, T1);

    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(2), T1)]);
}

/// 1 and 3 finished, 1 read last, 2 never opened: the furthest read is 3, so
/// the next is 4, and 2 is not offered.
#[test]
fn a_skipped_volume_stays_skipped() {
    let s = shelf(&[&[1, 2, 3, 4]]);
    let conn = s.library.conn();
    position(&conn, s.v(3), true, T1);
    position(&conn, s.v(1), true, T2);

    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(4), T2)]);
}

/// 4 sits in a directory the account is not granted, so it does not exist
/// here: after 3 comes 5, where the whole library sees 4, and 4 half-read
/// and read last is not the furthest read and does not date the series.
#[test]
fn a_volume_outside_the_grant_is_passed_over() {
    let s = shelf(&[&[3, 5], &[4]]);
    let conn = s.library.conn();
    position(&conn, s.v(3), true, T1);

    assert_eq!(
        nexts(&conn, &Access::roots(vec![s.roots[0]])),
        [next(s.v(5), T1)],
        "granted 3 and 5's directory only"
    );
    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.v(4), T1)],
        "the whole library"
    );
    position(&conn, s.v(4), false, T2);
    assert_eq!(
        nexts(&conn, &Access::roots(vec![s.roots[0]])),
        [next(s.v(5), T1)],
        "4 half-read and read last"
    );
}

/// Two works in no series, volumes 1 and 2: 1 finished brings nothing, and
/// Continue holds neither.
#[test]
fn a_finished_book_in_no_series_brings_nothing() {
    let s = shelf(&[&[1, 2]]);
    let conn = s.library.conn();
    conn.execute("UPDATE work SET series_id = NULL", [])
        .expect("files neither work");
    position(&conn, s.v(1), true, T1);

    assert_eq!(nexts(&conn, &Access::Every), Vec::<Next>::new());
    let home = crate::browse::home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        home.continuing.iter().map(|c| c.id).collect::<Vec<_>>(),
        Vec::<i64>::new(),
        "1 is finished, and 2 is no series' next"
    );
}

/// After 1 comes 1.5, though 2 holds the lower id.
#[test]
fn after_volume_one_comes_one_and_a_half() {
    let s = shelf(&[&[1, 2, 3]]);
    let conn = s.library.conn();
    let half = s.v(3);
    assert!(s.v(2) < half, "the fixture: 2 holds the lower id");
    set_volume(&conn, half, Some(1.5), None);
    position(&conn, s.v(1), true, T1);

    assert_eq!(nexts(&conn, &Access::Every), [next(half, T1)]);
}

/// 4's files are gone, so it does not exist here: it is not the next after 3,
/// and half-read and read last, it is not the furthest read and does not
/// date the series.
#[test]
fn a_missing_volume_is_passed_over() {
    let s = shelf(&[&[3, 4, 5]]);
    let conn = s.library.conn();
    conn.execute(
        "UPDATE work SET missing_since = datetime('now') WHERE id = ?1",
        [s.v(4)],
    )
    .expect("marks 4 missing");
    position(&conn, s.v(3), true, T1);

    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.v(5), T1)],
        "4 is not the next"
    );
    position(&conn, s.v(4), false, T2);
    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.v(5), T1)],
        "4 is not the furthest read"
    );
}

/// X has no volume, so it is first in series order, and it is never the next
/// after 1, unopened or finished and read last. Its read still dates the
/// series. Finished alone, it is not the furthest read, so it brings nothing.
#[test]
fn a_work_with_no_volume_is_never_furthest_or_next() {
    let s = shelf(&[&[1, 2, 3]]);
    let conn = s.library.conn();
    let x = s.v(3);
    set_volume(&conn, x, None, None);
    position(&conn, s.v(1), true, T1);

    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.v(2), T1)],
        "X unopened"
    );
    position(&conn, x, true, T2);
    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.v(2), T2)],
        "X finished and read last"
    );
    conn.execute("DELETE FROM progress WHERE work_id = ?1", [s.v(1)])
        .expect("leaves X the only position");
    assert_eq!(
        nexts(&conn, &Access::Every),
        Vec::<Next>::new(),
        "X finished, 1 and 2 unopened"
    );
}

fn hand_numbered_entry(conn: &Connection, work: i64, volume: f64) {
    conn.execute(
        "UPDATE work SET chapter_entry = 1, volume = NULL WHERE id = ?1",
        [work],
    )
    .expect("a chapter entry");
    let mut doc = crate::librarydoc::of(conn, work).expect("projects the entry's metadata");
    doc.volume = Some(volume);
    crate::librarydoc::apply(conn, work, &doc).expect("applies the hand number");
    assert_eq!(
        conn.query_row(
            "SELECT chapter_entry, volume_hand, volume FROM work WHERE id = ?1",
            [work],
            |row| Ok((
                row.get::<_, bool>(0)?,
                row.get::<_, f64>(1)?,
                row.get::<_, f64>(2)?
            )),
        ),
        Ok((true, volume, volume))
    );
}

/// What follows volume `finished`, finished at T1, on a [`shelf`] of
/// `volumes` whose volume `entry` is made the chapter entry numbered
/// `number` by hand.
fn after_a_numbered_entry(
    volumes: &[u32],
    entry: u32,
    number: f64,
    finished: u32,
) -> (Shelf, Vec<Next>) {
    let s = shelf(&[volumes]);
    let offered = {
        let conn = s.library.conn();
        hand_numbered_entry(&conn, s.v(entry), number);
        position(&conn, s.v(finished), true, T1);
        nexts(&conn, &Access::Every)
    };
    (s, offered)
}

/// The entry's hand number places it nowhere: it lists last in series order.
/// Numbered 2 after 1 finished, it waits behind 3; with no volume above 1 it
/// is next; numbered 1, below the finished 2, it is next all the same.
#[test]
fn a_hand_numbered_entry_is_next_only_by_its_place() {
    let (s, offered) = after_a_numbered_entry(&[1, 3, 4], 4, 2.0, 1);
    assert_eq!(offered, [next(s.v(3), T1)], "3 lies above 1");

    let (s, offered) = after_a_numbered_entry(&[1, 3], 3, 2.0, 1);
    assert_eq!(
        offered,
        [next(s.v(3), T1)],
        "the entry: nothing lies above 1"
    );

    let (s, offered) = after_a_numbered_entry(&[1, 2, 3], 3, 1.0, 2);
    assert_eq!(
        offered,
        [next(s.v(3), T1)],
        "the entry: numbered below the finished 2"
    );
}

#[test]
fn a_hand_numbered_chapter_entry_dates_the_series_without_becoming_furthest_read() {
    let s = shelf(&[&[1, 2, 3]]);
    let conn = s.library.conn();
    hand_numbered_entry(&conn, s.v(3), 3.0);
    position(&conn, s.v(1), true, T1);
    position(&conn, s.v(3), false, T2);

    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(2), T2)]);
}

/// Volume 2, the last, finished at T1, and the entry's newer file, c002,
/// first seen at T2: the entry is next by c002's arrival. Seen at T0, before
/// the read, it is next by the read. c001 and the entry's work arrived first,
/// so either would date it by the read both times.
#[test]
fn after_the_last_volume_finished_the_chapter_entry_is_next() {
    let s = shelf_with_chapters(&[(&[1, 2], &[1, 2])]);
    let conn = s.library.conn();
    position(&conn, s.v(2), true, T1);

    for (seen, since) in [(T2, T2), (T0, T1)] {
        chapter_seen(&conn, &s, 0, 2, seen);
        assert_eq!(
            nexts(&conn, &Access::Every),
            [next(s.entry(), since)],
            "c002 first seen at {seen}"
        );
    }
}

/// 1 finished, and 2 and the entry unread: 2 is next.
#[test]
fn a_volume_above_comes_before_the_entry() {
    let s = shelf_with_chapters(&[(&[1, 2], &[1])]);
    let conn = s.library.conn();
    position(&conn, s.v(1), true, T1);

    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(2), T1)]);
}

/// 2, the last volume, finished: the entry is next until the reader holds a
/// position on it, finished or mid-way, and then the series has no next.
#[test]
fn an_entry_holding_a_position_is_never_next() {
    let s = shelf_with_chapters(&[(&[1, 2], &[1])]);
    let conn = s.library.conn();
    position(&conn, s.v(2), true, T1);
    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.entry(), T1)],
        "the fixture: the entry unread is next"
    );

    for to_end in [true, false] {
        conn.execute("DELETE FROM progress WHERE work_id = ?1", [s.entry()])
            .expect("clears the entry's position");
        position(&conn, s.entry(), to_end, T2);
        let newest = newest_positions(&conn, 1).expect("reads the positions");
        assert_eq!(
            finished(&conn, &Access::Every, &newest)
                .expect("reads the finished works")
                .contains(&s.entry()),
            to_end,
            "the fixture: the entry finished: {to_end}"
        );
        assert_eq!(
            nexts(&conn, &Access::Every),
            Vec::<Next>::new(),
            "the entry finished: {to_end}"
        );
    }
}

/// The entry's one file sits in a directory the account is not granted, so
/// the entry does not exist here: after 2, the last volume, nothing is next,
/// where the whole library is offered the entry.
#[test]
fn an_entry_the_grant_hides_is_not_next() {
    let s = shelf_with_chapters(&[(&[1, 2], &[]), (&[], &[1])]);
    let conn = s.library.conn();
    position(&conn, s.v(2), true, T1);

    assert_eq!(
        nexts(&conn, &Access::roots(vec![s.roots[0]])),
        Vec::<Next>::new(),
        "granted the volumes' directory only"
    );
    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.entry(), T1)],
        "the whole library"
    );
}

/// c001 in the granted directory and c002, first seen at T2, after the read
/// at T1, in the other: the grant sees c001 alone, so the entry is next by the
/// read, where the whole library sees c002 arrive.
#[test]
fn a_file_the_grant_hides_does_not_date_the_entry() {
    let s = shelf_with_chapters(&[(&[1, 2], &[1]), (&[], &[2])]);
    let conn = s.library.conn();
    position(&conn, s.v(2), true, T1);
    chapter_seen(&conn, &s, 1, 2, T2);

    assert_eq!(
        nexts(&conn, &Access::roots(vec![s.roots[0]])),
        [next(s.entry(), T1)],
        "granted c001's directory only"
    );
    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(s.entry(), T2)],
        "the whole library"
    );
}

/// Libraries Manga and Other each reach one of the series' loose chapters,
/// so the series holds an entry for each (O837). 2 finished: with neither
/// entry read, the first in series order the account sees is the one next;
/// while the reader holds a position on either, neither is.
#[test]
fn no_entry_is_next_while_the_reader_is_in_any_of_the_series_entries() {
    let s = shelf_across_libraries(&[
        ("Manga", &[1, 2], &[]),
        ("Manga", &[], &[1]),
        ("Other", &[], &[2]),
    ]);
    let conn = s.library.conn();
    // Neither entry carries a number, so series order is id order.
    let mut in_order = [1, 2].map(|directory| {
        let root = s.roots[directory];
        (entry_in(&conn, root), root)
    });
    in_order.sort_unstable();
    let [(first, _), (second, second_root)] = in_order;
    position(&conn, s.v(2), true, T1);

    assert_eq!(
        nexts(&conn, &Access::Every),
        [next(first, T1)],
        "neither read: the first"
    );
    assert_eq!(
        nexts(&conn, &Access::roots(vec![s.roots[0], second_root])),
        [next(second, T1)],
        "neither read, the first outside the grant: the second"
    );
    for (read, which) in [(first, "first"), (second, "second")] {
        conn.execute(
            "DELETE FROM progress WHERE work_id IN (?1, ?2)",
            [first, second],
        )
        .expect("clears the entries' positions");
        position(&conn, read, false, T2);
        assert_eq!(
            nexts(&conn, &Access::Every),
            Vec::<Next>::new(),
            "the {which} entry mid-way"
        );
    }
}

/// One work with `en` and `raw` editions, a volume file each, `raw`'s first
/// seen at T1 and `en`'s at T2: named, `raw` dates the work by its own file;
/// unnamed, any edition does, so by `en`'s.
#[test]
fn a_newer_file_in_another_edition_dates_a_work_only_when_no_edition_is_named() {
    let (library, en_root, raw_root, _en, _raw) = crate::browse::tests::two_root_library();
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .expect("the one work");
    for (root, at) in [(raw_root, T1), (en_root, T2)] {
        let dated = conn
            .execute(
                "UPDATE scan_entry SET first_seen = ?1
                  WHERE root_id = ?2 AND rel_path = 'Series/Series - v01'",
                rusqlite::params![at, root],
            )
            .expect("dates the volume's file");
        assert_eq!(dated, 1, "the fixture: the volume's scan row in {root}");
    }

    let arrival = |key: Option<&str>| {
        arrived(&conn, &Access::Every, &[(work, key.map(str::to_owned))])
            .expect("reads the arrival")
    };
    assert_eq!(
        arrival(Some("raw")),
        HashMap::from([(work, T1.to_owned())]),
        "raw named: en's newer file is ignored"
    );
    assert_eq!(
        arrival(None),
        HashMap::from([(work, T2.to_owned())]),
        "none named: en's newer file counts"
    );
}

fn set_between(
    conn: &Connection,
    work: i64,
    between_volume: f64,
    between_side: i8,
    between_order: f64,
    between_extra: bool,
    between_end: Option<f64>,
) {
    conn.execute(
        "UPDATE work
            SET volume = NULL,
                volume_end = NULL,
                between_volume = ?1,
                between_side = ?2,
                between_order = ?3,
                between_extra = ?4,
                between_end = ?5
          WHERE id = ?6",
        rusqlite::params![
            between_volume,
            between_side,
            between_order,
            between_extra,
            between_end,
            work,
        ],
    )
    .expect("sets the between-volume address");
}

#[test]
fn continue_advances_volume_to_between_volume_extra_to_next_volume_to_entry() {
    let s = shelf_with_chapters(&[(&[14, 15, 16], &[1])]);
    let conn = s.library.conn();
    let extra = s.v(16);
    set_between(&conn, extra, 14.0, 1, 100.5, true, None);

    position(&conn, s.v(14), true, T0);
    assert_eq!(nexts(&conn, &Access::Every), [next(extra, T0)]);

    position(&conn, extra, true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(15), T1)]);

    position(&conn, s.v(15), true, T2);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.entry(), T2)]);
}

#[test]
fn continue_advances_from_before_v1_extra_to_second_before_v1_extra_and_v1() {
    let s = shelf(&[&[1, 2, 3]]);
    let conn = s.library.conn();
    let extra_01 = s.v(3);
    let extra_02 = s.v(2);
    set_between(&conn, extra_01, 1.0, -1, 0.1, true, None);
    set_between(&conn, extra_02, 1.0, -1, 0.2, true, None);

    position(&conn, extra_01, true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(extra_02, T1)]);

    position(&conn, extra_02, true, T2);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(1), T2)]);
}

#[test]
fn continue_range_volume_skips_interior_extras_and_offers_extra_after_range_end() {
    let s = shelf(&[&[1, 4, 5, 6, 7]]);
    let conn = s.library.conn();
    let range = s.v(1);
    let after_v1 = s.v(5);
    let after_v2 = s.v(6);
    let after_v3 = s.v(7);
    set_volume(&conn, range, Some(1.0), Some(3.0));
    set_between(&conn, after_v1, 1.0, 1, 7.5, true, None);
    set_between(&conn, after_v2, 2.0, 1, 15.5, true, None);
    set_between(&conn, after_v3, 3.0, 1, 23.5, true, None);

    position(&conn, range, true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(after_v3, T1)]);

    position(&conn, after_v3, true, T2);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(4), T2)]);
}

#[test]
fn continue_ignores_between_volume_extra_before_furthest_read() {
    let s = shelf(&[&[1, 2, 3, 4, 5]]);
    let conn = s.library.conn();
    let before_v1 = s.v(4);
    let after_v1 = s.v(5);
    set_between(&conn, before_v1, 1.0, -1, 0.1, true, None);
    set_between(&conn, after_v1, 1.0, 1, 7.5, true, None);

    position(&conn, s.v(2), true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(3), T1)]);
}

#[test]
fn continue_distinguishes_between_volume_ranges_by_between_end() {
    let s = shelf(&[&[14, 15, 16, 17]]);
    let conn = s.library.conn();
    let range_102 = s.v(16);
    let range_105 = s.v(17);
    set_between(&conn, range_102, 14.0, 1, 100.0, false, Some(102.0));
    set_between(&conn, range_105, 14.0, 1, 100.0, false, Some(105.0));

    position(&conn, range_102, true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(range_105, T1)]);

    position(&conn, range_105, true, T2);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(15), T2)]);
}

#[test]
fn continue_keeps_between_volume_order_when_volume_hand_is_set() {
    let s = shelf(&[&[14, 15, 16, 17]]);
    let conn = s.library.conn();
    let extra = s.v(16);
    let earlier_extra = s.v(17);
    set_between(&conn, extra, 14.0, 1, 100.5, true, None);
    set_between(&conn, earlier_extra, 14.0, 1, 100.4, true, None);
    conn.execute(
        "UPDATE work SET volume_hand = 14.0, volume = 14.0 WHERE id = ?1",
        [extra],
    )
    .expect("sets volume_hand on the between-volume extra");

    // Finishing v14 still offers the after-v14 extra (proves first_above keeps between_*).
    position(&conn, s.v(14), true, T0);
    assert_eq!(nexts(&conn, &Access::Every), [next(earlier_extra, T0)]);

    position(&conn, earlier_extra, true, T0);
    assert_eq!(nexts(&conn, &Access::Every), [next(extra, T0)]);

    // Finishing extra advances past earlier_extra to v15 (proves waiting_series keeps between_*).
    position(&conn, extra, true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(15), T1)]);
}

#[test]
fn continue_distinguishes_equal_between_order_by_between_extra() {
    let s = shelf(&[&[14, 15, 16, 17]]);
    let conn = s.library.conn();
    let extra = s.v(16);
    let plain = s.v(17);
    set_between(&conn, extra, 14.0, 1, 100.0, true, None);
    set_between(&conn, plain, 14.0, 1, 100.0, false, None);

    position(&conn, s.v(14), true, T0);
    assert_eq!(nexts(&conn, &Access::Every), [next(plain, T0)]);

    position(&conn, plain, true, T1);
    assert_eq!(nexts(&conn, &Access::Every), [next(extra, T1)]);

    position(&conn, extra, true, T2);
    assert_eq!(nexts(&conn, &Access::Every), [next(s.v(15), T2)]);
}

/// Directories of a library `Comics`, each holding the files named, two pages each.
struct Issues {
    library: Library,
    roots: Vec<i64>,
    _dirs: Vec<crate::tests::TempDir>,
}

/// An [`Issues`] whose directories hold `directories`' files, all in one series.
fn issues_in(directories: &[&[&str]]) -> Issues {
    let library = Library::open_in_memory().expect("in-memory");
    let mut roots = Vec::new();
    let mut dirs = Vec::new();
    {
        let conn = library.conn();
        for (at, files) in directories.iter().enumerate() {
            let dir = crate::tests::tempdir(&format!("next-issue-{at}"));
            for file in *files {
                write_archive(&dir.path().join("Batgirl").join(format!("{file}.cbz")), 2);
            }
            let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Comics"))
                .expect("adds a directory");
            scan::scan_root(&conn, &root).expect("scans");
            roots.push(root.id);
            dirs.push(dir);
        }
        // The collected volumes' own series is the run's too.
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
             VALUES (100, 'regex', '^Batgirl', 'name', 'Batgirl')",
            [],
        )
        .expect("files the volumes with the issues");
        derive::derive(&conn).expect("derives");
        conn.execute("UPDATE work SET imported = ?1", [ARRIVED])
            .expect("dates every arrival");
        conn.execute("UPDATE scan_entry SET first_seen = ?1", [ARRIVED])
            .expect("dates every file's arrival");
        let series: i64 = conn
            .query_row(
                "SELECT count(DISTINCT coalesce(series_id, 0)) FROM work",
                [],
                |row| row.get(0),
            )
            .expect("counts the series");
        assert_eq!(series, 1, "the fixture: every book in one series");
    }
    Issues {
        library,
        roots,
        _dirs: dirs,
    }
}

/// The work whose file is `file`.
fn of(conn: &Connection, file: &str) -> i64 {
    conn.query_row(
        "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
          WHERE m.path LIKE '%/' || ?1 || '.cbz'",
        [file],
        |row| row.get(0),
    )
    .unwrap_or_else(|e| panic!("the work showing {file}: {e}"))
}

/// Reader 1 has read `files` in this order, each finished where it says so, and no
/// other. Answers what comes next.
fn after(conn: &Connection, account: &Access, files: &[(&str, bool)]) -> Vec<i64> {
    conn.execute("DELETE FROM progress", [])
        .expect("clears the positions");
    for ((file, to_end), hour) in files.iter().zip(10..) {
        let at = format!("2026-08-02 {hour}:00:00");
        position(conn, of(conn, file), *to_end, &at);
    }
    (nexts(conn, account).into_iter())
        .map(|next| next.work_id)
        .collect()
}

/// An annual read last still leads to the run's next issue, and never on to the next
/// annual or past the issue a reader is in.
#[test]
fn an_annual_never_moves_a_reader_past_the_run() {
    let s = issues_in(&[&[
        "Batgirl #11",
        "Batgirl #12",
        "Batgirl #13",
        "Batgirl Annual #1",
        "Batgirl Annual #2",
    ]]);
    let conn = s.library.conn();
    let all = &Access::Every;

    let both = [("Batgirl #12", true), ("Batgirl Annual #1", true)];
    assert_eq!(after(&conn, all, &both), [of(&conn, "Batgirl #13")]);
    assert_eq!(
        nexts(&conn, all),
        [next(of(&conn, "Batgirl #13"), "2026-08-02 11:00:00")],
        "dated by the annual, the series' newest read"
    );
    // A run they are part-way through is what they go on with, the annual done or not.
    let halfway = [("Batgirl #12", false), ("Batgirl Annual #1", true)];
    assert_eq!(after(&conn, all, &halfway), Vec::<i64>::new());
    let in_the_annual = [("Batgirl #12", true), ("Batgirl Annual #1", false)];
    assert_eq!(
        after(&conn, all, &in_the_annual),
        [of(&conn, "Batgirl #13")]
    );
}

#[test]
fn only_annuals_read_offers_the_next_annual() {
    let s = issues_in(&[&[
        "Batgirl #1",
        "Batgirl #2",
        "Batgirl #3",
        "Batgirl Annual #1",
        "Batgirl Annual #2",
        "Batgirl Special #1",
        "Batgirl Special #2",
    ]]);
    let conn = s.library.conn();
    let all = &Access::Every;

    let one = [("Batgirl Annual #1", true)];
    assert_eq!(after(&conn, all, &one), [of(&conn, "Batgirl Annual #2")]);
    let two = [("Batgirl Special #1", true), ("Batgirl Annual #1", true)];
    assert_eq!(after(&conn, all, &two), [of(&conn, "Batgirl Annual #2")]);
    let two = [("Batgirl Annual #1", true), ("Batgirl Special #1", true)];
    assert_eq!(after(&conn, all, &two), [of(&conn, "Batgirl Special #2")]);
}

/// The next in the order, a book with no number among them, then none: the issue
/// without a place is no part of it.
#[test]
fn a_reading_order_offers_the_next_whatever_its_title() {
    let s = issues_in(&[&["1 Batgirl #57", "2 Robin #57", "3 Epilogue", "Batgirl #58"]]);
    let conn = s.library.conn();
    let all = &Access::Every;

    let first = [("1 Batgirl #57", true)];
    assert_eq!(after(&conn, all, &first), [of(&conn, "2 Robin #57")]);
    let second = [("2 Robin #57", true)];
    assert_eq!(after(&conn, all, &second), [of(&conn, "3 Epilogue")]);
    let last = [("3 Epilogue", true)];
    assert_eq!(after(&conn, all, &last), Vec::<i64>::new());
}

/// In a reading order the other cover of the issue just read is passed over too.
#[test]
fn a_variant_is_not_next() {
    let covers = ["Batgirl #12 (Cover A)", "BATGIRL #12 (Cover B)"];
    let s = issues_in(&[&[covers[0], covers[1], "Batgirl #13"]]);
    let conn = s.library.conn();
    for cover in covers {
        let read = [(cover, true)];
        assert_eq!(
            after(&conn, &Access::Every, &read),
            [of(&conn, "Batgirl #13")],
            "{cover}"
        );
    }

    let s = issues_in(&[&[
        "1 Batgirl #57 (Cover A)",
        "1 Batgirl #57 (Cover B)",
        "2 Prologue",
        "2 Sketchbook",
    ]]);
    let conn = s.library.conn();
    let read = [("1 Batgirl #57 (Cover A)", true)];
    assert_eq!(
        after(&conn, &Access::Every, &read),
        [of(&conn, "2 Prologue")]
    );
    // Neither has a number, so neither is a cover of the other.
    let read = [("2 Prologue", true)];
    assert_eq!(
        after(&conn, &Access::Every, &read),
        [of(&conn, "2 Sketchbook")]
    );
}

#[test]
fn a_skipped_issue_stays_skipped() {
    let s = issues_in(&[&["Batgirl #1", "Batgirl #2", "Batgirl #3", "Batgirl #10"]]);
    let conn = s.library.conn();
    let read = [("Batgirl #3", true), ("Batgirl #1", true)];
    assert_eq!(
        after(&conn, &Access::Every, &read),
        [of(&conn, "Batgirl #10")]
    );
}

/// Not the annuals that follow it on the page, nor the volume a reader of both was at.
#[test]
fn nothing_after_the_last() {
    let s = issues_in(&[&[
        "Batgirl #1",
        "Batgirl #2",
        "Batgirl Annual #1",
        "Batgirl v01",
        "Batgirl v02",
    ]]);
    let conn = s.library.conn();
    let all = &Access::Every;

    let last = [("Batgirl #2", true)];
    assert_eq!(after(&conn, all, &last), Vec::<i64>::new());
    let last = [("Batgirl v01", true), ("Batgirl #2", true)];
    assert_eq!(after(&conn, all, &last), Vec::<i64>::new());
    let last = [("Batgirl v01", true), ("Batgirl #1", true)];
    assert_eq!(after(&conn, all, &last), [of(&conn, "Batgirl #2")]);
}

#[test]
fn the_last_volume_offers_no_issue() {
    let s = issues_in(&[&["Batgirl #1", "Batgirl #2", "Batgirl v01", "Batgirl v02"]]);
    let conn = s.library.conn();
    let all = &Access::Every;

    let last = [("Batgirl v02", true)];
    assert_eq!(after(&conn, all, &last), Vec::<i64>::new());
    let both = [("Batgirl #1", true), ("Batgirl v01", true)];
    assert_eq!(after(&conn, all, &both), [of(&conn, "Batgirl v02")]);
}

#[test]
fn the_grant_hides_the_next_issue() {
    let s = issues_in(&[
        &["Batgirl #1", "Batgirl #3", "Batgirl Annual #1"],
        &["Batgirl #2", "Batgirl #4", "Batgirl Annual #2"],
    ]);
    let conn = s.library.conn();
    let first = &Access::roots(vec![s.roots[0]]);

    let read = [("Batgirl #1", true)];
    assert_eq!(
        after(&conn, &Access::Every, &read),
        [of(&conn, "Batgirl #2")]
    );
    assert_eq!(after(&conn, first, &read), [of(&conn, "Batgirl #3")]);
    let read = [("Batgirl #3", true)];
    assert_eq!(after(&conn, first, &read), Vec::<i64>::new());
    // An issue they were at before the grant was cut is none they are at now.
    let read = [("Batgirl #4", true), ("Batgirl #1", true)];
    assert_eq!(after(&conn, first, &read), [of(&conn, "Batgirl #3")]);
}

/// A book with no number is neither a volume nor an issue, so it only dates the series.
#[test]
fn a_book_with_no_number_read_last_leaves_the_run_next() {
    let s = issues_in(&[&["Batgirl #1", "Batgirl #2", "Batgirl Sketchbook"]]);
    let conn = s.library.conn();
    let all = &Access::Every;

    let read = [("Batgirl #1", true), ("Batgirl Sketchbook", true)];
    assert_eq!(after(&conn, all, &read), [of(&conn, "Batgirl #2")]);
    assert_eq!(
        nexts(&conn, all),
        [next(of(&conn, "Batgirl #2"), "2026-08-02 11:00:00")]
    );
    let alone = [("Batgirl Sketchbook", true)];
    assert_eq!(after(&conn, all, &alone), Vec::<i64>::new());
}

/// On Home as in the rule, beside the issue they are part-way through.
#[test]
fn home_offers_the_next_issue() {
    let s = issues_in(&[&[
        "Batgirl #1",
        "Batgirl #2",
        "Batgirl #3",
        "Batgirl Annual #1",
    ]]);
    let conn = s.library.conn();
    let read = [("Batgirl #1", true), ("Batgirl Annual #1", false)];
    after(&conn, &Access::Every, &read);

    let home = crate::browse::home(&conn, &Access::Every, 1, None).expect("reads home");
    let titles: Vec<(&str, Option<&str>)> = (home.continuing.iter())
        .map(|card| {
            let issue = card.issue.as_ref().expect("an issue");
            (card.title.as_str(), issue.tag.as_deref())
        })
        .collect();
    assert_eq!(titles, [("Batgirl Annual #1", None), ("Batgirl #2", None)]);
    let annual = of(&conn, "Batgirl Annual #1");
    assert_eq!(
        home.continuing_times,
        [(annual, "2026-08-02T11:00:00Z".into())].into(),
        "only the started annual has a time"
    );
}
