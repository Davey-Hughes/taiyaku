use std::collections::BTreeMap;

use super::*;
use crate::finished::tests::comic_position;
use crate::finished::{finished, newest_positions};
use crate::scan::tests::write_pages;
use crate::{Library, derive, scan};

/// Every work's arrival unless a test moves it: before every read here, so a
/// `since` is the series' newest read.
const ARRIVED: &str = "2026-08-01 00:00:00";
const T1: &str = "2026-08-02 09:00:00";
const T2: &str = "2026-08-02 10:00:00";

/// One library whose directories each hold some volumes of `Series`, two
/// pages each, so a volume's end is slot 1. Every edition is `raw`.
struct Shelf {
    library: Library,
    roots: Vec<i64>,
    /// Each volume's work, by the number its directory's name carries.
    works: BTreeMap<u32, i64>,
    _dirs: Vec<crate::tests::TempDir>,
}

impl Shelf {
    /// Volume `n`'s work, by the number it was written under.
    fn v(&self, n: u32) -> i64 {
        self.works[&n]
    }
}

/// A [`Shelf`] whose directories hold `directories`' volumes, in order.
fn shelf(directories: &[&[u32]]) -> Shelf {
    let dirs: Vec<_> = directories
        .iter()
        .enumerate()
        .map(|(i, volumes)| {
            let dir = crate::tests::tempdir(&format!("next-volume-{i}"));
            for volume in *volumes {
                write_pages(
                    &dir.path()
                        .join("Series")
                        .join(format!("Series - v{volume:02}")),
                    2,
                );
            }
            dir
        })
        .collect();

    let library = Library::open_in_memory().expect("in-memory");
    let (roots, works) = {
        let conn = library.conn();
        let roots: Vec<i64> = dirs
            .iter()
            .map(|dir| {
                let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Manga"))
                    .expect("adds a directory");
                scan::scan_root(&conn, &root).expect("scans");
                root.id
            })
            .collect();
        derive::derive(&conn).expect("derives");
        conn.execute("UPDATE work SET imported = ?1", [ARRIVED])
            .expect("dates every arrival");

        let works: BTreeMap<u32, i64> = directories
            .iter()
            .flat_map(|volumes| volumes.iter().copied())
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
        let (count, series): (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COUNT(DISTINCT series_id) FROM work",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("counts the works");
        assert_eq!(
            (usize::try_from(count).expect("a count"), series),
            (works.len(), 1),
            "one work per volume, all in one series"
        );
        (roots, works)
    };
    Shelf {
        library,
        roots,
        works,
        _dirs: dirs,
    }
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

#[test]
fn an_unread_hand_numbered_chapter_entry_is_not_a_next_volume() {
    let s = shelf(&[&[1, 3]]);
    let conn = s.library.conn();
    hand_numbered_entry(&conn, s.v(3), 2.0);
    position(&conn, s.v(1), true, T1);

    assert!(nexts(&conn, &Access::Every).is_empty());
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
