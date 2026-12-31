//! Between-volume works: unplaced extras and chapter ranges split out of
//! their series' chapter entry to sit before or after a volume
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`, §6).

use std::collections::BTreeSet;
use std::path::Path;

use rusqlite::Connection;

use super::super::chapter_tests::{archives, digest_of, file_name, matching_off, shelved_in};
use super::super::fill;
use super::super::placement::tests::{copy_pair, volume_pair};
use super::super::tests::{commits_during, scalar};
use crate::chapter_placements;
use crate::identity;
use crate::progress::{Outcome, Unwatched};
use crate::scan::tests::write_archive_labelled;
use crate::state::{put_notes, put_progress};
use crate::{Library, NOTES_VERSION, Note, Notes, Progress, derive};

#[derive(Debug, PartialEq)]
struct BetweenRow {
    id: i64,
    slug: String,
    title: String,
    volume: Option<f64>,
    chapter_entry: bool,
    between_volume: Option<f64>,
    between_side: Option<i8>,
    between_order: Option<f64>,
    between_extra: bool,
    between_end: Option<f64>,
    content_key: String,
}

fn between_rows(conn: &Connection) -> Vec<BetweenRow> {
    conn.prepare(
        "SELECT id, slug, title, volume, chapter_entry,
                between_volume, between_side, between_order, between_extra, between_end,
                content_key
           FROM work
          WHERE between_volume IS NOT NULL
          ORDER BY between_volume, between_side, between_order, between_extra, id",
    )
    .expect("prepares")
    .query_map([], |r| {
        Ok(BetweenRow {
            id: r.get(0)?,
            slug: r.get(1)?,
            title: r.get(2)?,
            volume: r.get(3)?,
            chapter_entry: r.get(4)?,
            between_volume: r.get(5)?,
            between_side: r.get(6)?,
            between_order: r.get(7)?,
            between_extra: r.get(8)?,
            between_end: r.get(9)?,
            content_key: r.get(10)?,
        })
    })
    .expect("queries")
    .collect::<Result<_, _>>()
    .expect("collects")
}

fn entry_files(conn: &Connection, series: &str) -> Vec<String> {
    conn.prepare(
        "SELECT m.path FROM member m
           JOIN edition e ON e.id = m.edition_id
           JOIN work w ON w.id = e.work_id
           JOIN series s ON s.id = w.series_id
          WHERE w.chapter_entry = 1 AND s.sort_title = ?1
          ORDER BY e.key, m.ordinal",
    )
    .expect("prepares")
    .query_map([series], |r| r.get::<_, String>(0))
    .expect("queries")
    .map(|path| file_name(&path.expect("path")))
    .collect()
}

fn labelled_archive(tree: &Path, rel_path: &str, pages: usize, label: &str) {
    write_archive_labelled(&tree.join(rel_path), pages, "jpg", label);
}

fn shelf_raw_fan(label: &str, files: &[(&str, usize, &str)]) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    for &(rel_path, pages, tag) in files {
        labelled_archive(tree.path(), rel_path, pages, tag);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
        derive::derive(&conn).expect("initial derive");
    }
    (tree, library)
}

fn work_of_member(conn: &Connection, name: &str) -> (i64, String, i64) {
    conn.query_row(
        "SELECT w.id, e.key, m.ordinal FROM member m
           JOIN edition e ON e.id = m.edition_id
           JOIN work w ON w.id = e.work_id
          WHERE m.path LIKE '%/' || ?1",
        [name],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )
    .expect(name)
}

fn member_slot(conn: &Connection, work_id: i64, edition: &str, name: &str) -> u32 {
    let before: u32 = conn
        .query_row(
            "SELECT COALESCE(SUM(m.pages), 0) FROM member m
               JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2
                AND m.ordinal < (SELECT m2.ordinal FROM member m2
                                  WHERE m2.edition_id = e.id AND m2.path LIKE '%/' || ?3)",
            rusqlite::params![work_id, edition, name],
            |r| r.get(0),
        )
        .expect("slot");
    before
}

fn place_reader(conn: &Connection, user_id: i64, work_id: i64, edition: &str, slot: u32) {
    put_progress(
        conn,
        work_id,
        user_id,
        &Progress {
            edition: edition.to_owned(),
            slot,
        },
    )
    .expect("put_progress");
}

fn add_note(conn: &Connection, work_id: i64, edition: &str, slot: u32, body: &str) {
    put_notes(
        conn,
        work_id,
        1,
        &Notes {
            taiyaku_notes: NOTES_VERSION,
            work: "ignored".to_owned(),
            notes: vec![Note {
                text: None,
                id: "01JBETWEEN0000000000000000".to_owned(),
                edition: edition.to_owned(),
                slot,
                region: None,
                color: None,
                body: body.to_owned(),
                created: "2026-12-19T00:00:00Z".to_owned(),
                updated: "2026-12-19T00:00:00Z".to_owned(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("put_notes");
}

fn progress_of(conn: &Connection, user_id: i64) -> Vec<(i64, String, u32)> {
    conn.prepare(
        "SELECT work_id, edition, slot FROM progress WHERE user_id = ?1 ORDER BY work_id, edition",
    )
    .expect("prepares")
    .query_map([user_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
    .expect("queries")
    .collect::<Result<_, _>>()
    .expect("collects")
}

fn notes_of(conn: &Connection, user_id: i64) -> Vec<(i64, String, u32, String)> {
    conn.prepare(
        "SELECT work_id, edition, slot, body FROM note WHERE user_id = ?1 ORDER BY work_id, edition, id",
    )
    .expect("prepares")
    .query_map([user_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
    .expect("queries")
    .collect::<Result<_, _>>()
    .expect("collects")
}

#[test]
fn extra_after_volume_becomes_standalone_between_volume_work() {
    let (_tree, library) = shelf_raw_fan(
        "between-after-vol",
        &[
            ("raw/Series/Series - v14.cbz", 4, "v14"),
            ("fan/Series/Series - c100.cbz", 2, "c100"),
            ("fan/Series/Series - c100.5.cbz", 2, "c100.5"),
        ],
    );
    {
        let conn = library.conn();
        volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);

        let report = derive::derive(&conn).expect("derive with anchor");
        let rows = between_rows(&conn);
        let extra_sha = digest_of(&conn, "Series - c100.5.cbz");
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0].title, "Extra 100.5");
        assert_eq!(rows[0].slug, "series-extra-100-5");
        assert_eq!(rows[0].volume, None);
        assert!(!rows[0].chapter_entry);
        assert_eq!(rows[0].between_volume, Some(14.0));
        assert_eq!(rows[0].between_side, Some(1));
        assert_eq!(rows[0].between_order, Some(100.5));
        assert!(rows[0].between_extra);
        assert_eq!(rows[0].between_end, None);
        assert_eq!(
            rows[0].content_key,
            identity::key_over([extra_sha.as_str()])
        );
        assert_eq!(report.between_volumes, 1);
        assert_eq!(report.chapters_in_entries, 0);
        assert_eq!(entry_files(&conn, "Series"), Vec::<String>::new());
    }

    let (commits, second) = {
        let mut conn = library.conn();
        commits_during(&mut conn, |c| derive::derive(c).expect("second derive"))
    };
    assert_eq!(commits, 0, "second derive should write nothing");
    assert_eq!(second.between_volumes, 1);
    assert_eq!(second.chapters_in_entries, 0);
}

#[test]
fn extra_before_first_volume_anchors_with_negative_side() {
    let (_tree, library) = shelf_raw_fan(
        "between-before-first",
        &[
            ("raw/Series/Series - v01.cbz", 4, "v01"),
            ("fan/Series/Series - c000.1.cbz", 2, "c000.1"),
            ("fan/Series/Series - c001.cbz", 2, "c001"),
        ],
    );
    let conn = library.conn();
    volume_pair(&conn, "Series - c001.cbz", "Series - v01.cbz", 0.9, 10, 30);

    let report = derive::derive(&conn).expect("derive");
    let rows = between_rows(&conn);
    assert_eq!(report.between_volumes, 1);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0].title, "Extra 0.1");
    assert_eq!(rows[0].slug, "series-extra-0-1");
    assert_eq!(rows[0].between_volume, Some(1.0));
    assert_eq!(rows[0].between_side, Some(-1));
    assert_eq!(rows[0].between_order, Some(0.1));
    assert!(rows[0].between_extra);
    assert_eq!(rows[0].between_end, None);
}

#[test]
fn same_number_extra_and_consecutive_unmatched_extras_anchor_after_sibling() {
    let (_tree, library) = shelf_raw_fan(
        "between-same-and-consecutive",
        &[
            ("raw/Series/Series - v07.cbz", 4, "v07"),
            ("raw/Series/Series - v14.cbz", 4, "v14"),
            ("fan/Series/Series - c065.cbz", 2, "c065"),
            ("fan/Series/Series - c065_extra.cbz", 2, "c065_extra"),
            ("fan/Series/Series - c100.cbz", 2, "c100"),
            ("fan/Series/Series - c100.2.cbz", 2, "c100.2"),
            ("fan/Series/Series - c100.5.cbz", 2, "c100.5"),
        ],
    );
    let conn = library.conn();
    volume_pair(&conn, "Series - c065.cbz", "Series - v07.cbz", 0.9, 10, 30);
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);

    let report = derive::derive(&conn).expect("derive");
    let rows = between_rows(&conn);
    assert_eq!(report.between_volumes, 3);
    assert_eq!(report.chapters_in_entries, 0);
    let got: Vec<_> = rows
        .iter()
        .map(|row| {
            (
                row.title.as_str(),
                row.between_volume,
                row.between_side,
                row.between_order,
                row.between_extra,
            )
        })
        .collect();
    assert_eq!(
        got,
        vec![
            ("Extra 65", Some(7.0), Some(1), Some(65.0), true),
            ("Extra 100.2", Some(14.0), Some(1), Some(100.2), true),
            ("Extra 100.5", Some(14.0), Some(1), Some(100.5), true),
        ]
    );
}

#[test]
fn chapter_range_anchors_by_first_number_and_stays_in_entry_when_no_volume_siblings() {
    let (_tree, library) = shelf_raw_fan(
        "between-range",
        &[
            ("raw/Anchored/Anchored - v20.cbz", 4, "v20"),
            ("fan/Anchored/Anchored - c181.cbz", 2, "c181"),
            ("fan/Anchored/Anchored - c182-228.cbz", 2, "c182-228"),
            ("fan/CoverOnly/CoverOnly - c182-228.cbz", 2, "cover-182-228"),
        ],
    );
    let conn = library.conn();
    volume_pair(
        &conn,
        "Anchored - c181.cbz",
        "Anchored - v20.cbz",
        0.9,
        10,
        30,
    );

    let report = derive::derive(&conn).expect("derive");
    let rows = between_rows(&conn);
    assert_eq!(report.between_volumes, 1);
    assert_eq!(report.chapters_in_entries, 1);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0].title, "Chapters 182–228");
    assert_eq!(rows[0].slug, "anchored-chapters-182-228");
    assert_eq!(rows[0].between_volume, Some(20.0));
    assert_eq!(rows[0].between_side, Some(1));
    assert_eq!(rows[0].between_order, Some(182.0));
    assert!(!rows[0].between_extra);
    assert_eq!(rows[0].between_end, Some(228.0));
    assert_eq!(
        entry_files(&conn, "CoverOnly"),
        ["CoverOnly - c182-228.cbz"]
    );
}

#[test]
fn numberless_chapter_and_entry_anchored_extra_stay_in_chapter_entry() {
    let (_tree, library) = shelf_raw_fan(
        "between-stays-in-entry",
        &[
            ("raw/Series/Series - v15.cbz", 4, "v15"),
            ("fan/Series/Series - c100.cbz", 2, "c100"),
            ("fan/Series/Series - c100.5.cbz", 2, "c100.5"),
            ("fan/Series/Series - c101.cbz", 2, "c101"),
            ("fan/Series/C9_(1v0k).cbz", 2, "numberless"),
        ],
    );
    let conn = library.conn();
    // Anchor c101 in Vol 15 (c100 stays in entry and blocks c100.5 from anchoring before Vol 15).
    volume_pair(&conn, "Series - c101.cbz", "Series - v15.cbz", 0.9, 10, 30);
    drop(conn);

    // Build a dedicated range-book case where c010 joins v01-03 with matching off.
    let tree2 = crate::tests::tempdir("between-range-book-sibling");
    labelled_archive(
        tree2.path(),
        "raw/RangeSeries/RangeSeries - v01-03.cbz",
        4,
        "rv",
    );
    labelled_archive(
        tree2.path(),
        "fan/RangeSeries/RangeSeries - v01-03 c010.cbz",
        2,
        "rc10",
    );
    labelled_archive(
        tree2.path(),
        "fan/RangeSeries/RangeSeries - c010.5.cbz",
        2,
        "rc10.5",
    );
    let lib2 = Library::open_in_memory().expect("open2");
    let conn2 = lib2.conn();
    shelved_in(&conn2, tree2.path(), "raw", &["Manga"], None);
    shelved_in(&conn2, tree2.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn2, "Manga");
    let report2 = derive::derive(&conn2).expect("derive range book");
    assert_eq!(report2.chapters_by_name, 1);
    assert_eq!(
        report2.between_volumes, 0,
        "range book sibling must not anchor extras"
    );
    assert_eq!(
        entry_files(&conn2, "RangeSeries"),
        ["RangeSeries - c010.5.cbz"]
    );

    let conn = library.conn();
    let report = derive::derive(&conn).expect("derive series");
    assert_eq!(report.between_volumes, 0);
    assert_eq!(
        entry_files(&conn, "Series"),
        ["Series - c100.cbz", "Series - c100.5.cbz", "C9_(1v0k).cbz",]
    );
}

#[test]
fn sibling_pool_respects_directory_isolation_titletree_title_pooling_and_mixed_copies() {
    // (a) Directory isolation: fan1 holds anchored c100, fan2 holds unmatched c100.5.
    let tree_iso = crate::tests::tempdir("between-iso");
    labelled_archive(tree_iso.path(), "raw/Series/Series - v14.cbz", 4, "v14");
    labelled_archive(tree_iso.path(), "fan1/Series/Series - c100.cbz", 2, "c100");
    labelled_archive(
        tree_iso.path(),
        "fan2/Series/Series - c100.5.cbz",
        2,
        "c100.5",
    );
    let lib_iso = Library::open_in_memory().expect("open iso");
    {
        let conn = lib_iso.conn();
        shelved_in(&conn, tree_iso.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree_iso.path(), "fan1", &["Manga"], Some("fan1"));
        shelved_in(&conn, tree_iso.path(), "fan2", &["Manga"], Some("fan2"));
        derive::derive(&conn).expect("initial");
        volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
        let report = derive::derive(&conn).expect("derive iso");
        assert_eq!(report.between_volumes, 0);
        assert_eq!(entry_files(&conn, "Series"), ["Series - c100.5.cbz"]);
    }

    // (b) Titletree title pooling: two translator prefixes inside one mangas/Source/Title/
    // directory.
    let tree_td = crate::tests::tempdir("between-titletree");
    labelled_archive(tree_td.path(), "raw/Series/Series - v14.cbz", 4, "td-v14");
    archives(
        tree_td.path(),
        &[
            "td/mangas/Source (EN)/Series/TeamA_Chapter 100.cbz",
            "td/mangas/Source (EN)/Series/TeamB_Chapter 100.5.cbz",
        ],
        2,
    );
    let lib_td = Library::open_in_memory().expect("open td");
    {
        let conn = lib_td.conn();
        shelved_in(&conn, tree_td.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree_td.path(), "td", &["Manga"], Some("td"));
        derive::derive(&conn).expect("initial td");
        volume_pair(
            &conn,
            "TeamA_Chapter 100.cbz",
            "Series - v14.cbz",
            0.9,
            10,
            30,
        );
        let report = derive::derive(&conn).expect("derive td");
        assert_eq!(report.between_volumes, 1);
        let rows = between_rows(&conn);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].title, "Extra 100.5");
        assert_eq!(rows[0].between_volume, Some(14.0));
        assert_eq!(rows[0].between_side, Some(1));
    }

    // (c1) Mixed-status sibling copies: one c100 anchored in Vol 14, one unlinked c100 in entry.
    let (_tree_mix, lib_mix) = shelf_raw_fan(
        "between-mixed-copies",
        &[
            ("raw/Series/Series - v14.cbz", 4, "mix-v14"),
            ("fan/Series/Series - c100 (a).cbz", 2, "mix-c100-a"),
            ("fan/Series/Series - c100 (b).cbz", 2, "mix-c100-b"),
            ("fan/Series/Series - c100.5.cbz", 2, "mix-c100.5"),
        ],
    );
    {
        let conn = lib_mix.conn();
        volume_pair(
            &conn,
            "Series - c100 (a).cbz",
            "Series - v14.cbz",
            0.9,
            10,
            30,
        );
        let report = derive::derive(&conn).expect("derive mixed");
        assert_eq!(report.between_volumes, 1);
        let rows = between_rows(&conn);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].between_volume, Some(14.0));
        assert_eq!(rows[0].between_side, Some(1));
    }

    // (c2) Sibling filed as a spare of Vol 14's archive under the same edition key.
    let tree_spare = crate::tests::tempdir("between-spare-sibling");
    labelled_archive(
        tree_spare.path(),
        "raw/Series/Series - v14.cbz",
        4,
        "sp-v14",
    );
    labelled_archive(
        tree_spare.path(),
        "raw/Series/Series - c100.cbz",
        2,
        "sp-c100",
    );
    labelled_archive(
        tree_spare.path(),
        "raw/Series/Series - c100.5.cbz",
        2,
        "sp-c100.5",
    );
    let lib_spare = Library::open_in_memory().expect("open spare");
    {
        let conn = lib_spare.conn();
        shelved_in(&conn, tree_spare.path(), "raw", &["Manga"], None);
        derive::derive(&conn).expect("initial spare");
        volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
        let report = derive::derive(&conn).expect("derive spare");
        let spares: i64 = scalar(&conn, "SELECT count(*) FROM spare WHERE copy_chapter = 1");
        assert!(spares >= 1, "expected c100 filed as a spare of v14");
        assert_eq!(report.between_volumes, 1);
        let rows = between_rows(&conn);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].between_volume, Some(14.0));
        assert_eq!(rows[0].between_side, Some(1));
    }
}

#[test]
fn folded_extra_copy_set_moves_together_and_cross_edition_picks_earliest_anchor() {
    // (a) Two linked copies of c100.5 under one edition key fold into shown + spare and move together.
    let tree_fold = crate::tests::tempdir("between-fold-copies");
    labelled_archive(tree_fold.path(), "raw/Series/Series - v14.cbz", 4, "f-v14");
    labelled_archive(
        tree_fold.path(),
        "fan1/Series/Series - c100.cbz",
        2,
        "f-c100",
    );
    labelled_archive(
        tree_fold.path(),
        "fan1/Series/Series - c100.5 (a).cbz",
        2,
        "f-c100.5-a",
    );
    labelled_archive(
        tree_fold.path(),
        "fan2/Series/Series - c100.5 (b).cbz",
        2,
        "f-c100.5-b",
    );
    let lib_fold = Library::open_in_memory().expect("open fold");
    {
        let conn = lib_fold.conn();
        shelved_in(&conn, tree_fold.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree_fold.path(), "fan1", &["Manga"], Some("fan"));
        shelved_in(&conn, tree_fold.path(), "fan2", &["Manga"], Some("fan"));
        derive::derive(&conn).expect("initial fold");
        volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
        copy_pair(
            &conn,
            "Series - c100.5 (a).cbz",
            "Series - c100.5 (b).cbz",
            0.95,
            10,
            10,
        );
        let report = derive::derive(&conn).expect("derive fold");
        assert_eq!(report.between_volumes, 1);
        let rows = between_rows(&conn);
        assert_eq!(rows.len(), 1);
        let work_id = rows[0].id;
        assert_eq!(
            scalar(
                &conn,
                &format!(
                    "SELECT count(*) FROM member m JOIN edition e ON e.id = m.edition_id WHERE e.work_id = {work_id}"
                )
            ),
            1
        );
        assert_eq!(
            scalar(
                &conn,
                &format!(
                    "SELECT count(*) FROM spare s JOIN edition e ON e.id = s.edition_id WHERE e.work_id = {work_id}"
                )
            ),
            1
        );
    }

    // (b) Two editions (`en` after v15, `jp` after v14) merge into one Alone::Between work at (14.0, +1).
    let tree_ed = crate::tests::tempdir("between-cross-edition");
    labelled_archive(tree_ed.path(), "raw/Series/Series - v14.cbz", 4, "ed-v14");
    labelled_archive(tree_ed.path(), "raw/Series/Series - v15.cbz", 4, "ed-v15");
    labelled_archive(tree_ed.path(), "en/Series/en - c100.cbz", 2, "en-c100");
    labelled_archive(tree_ed.path(), "en/Series/en - c100.5.cbz", 2, "en-c100.5");
    labelled_archive(tree_ed.path(), "jp/Series/jp - c100.cbz", 2, "jp-c100");
    labelled_archive(tree_ed.path(), "jp/Series/jp - c100.5.cbz", 2, "jp-c100.5");
    let lib_ed = Library::open_in_memory().expect("open ed");
    {
        let conn = lib_ed.conn();
        shelved_in(&conn, tree_ed.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree_ed.path(), "en", &["Manga"], Some("en"));
        shelved_in(&conn, tree_ed.path(), "jp", &["Manga"], Some("jp"));
        derive::derive(&conn).expect("initial ed");
        volume_pair(&conn, "en - c100.cbz", "Series - v15.cbz", 0.9, 10, 30);
        volume_pair(&conn, "jp - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
        let report = derive::derive(&conn).expect("derive ed");
        assert_eq!(report.between_volumes, 2);
        let rows = between_rows(&conn);
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0].between_volume, Some(14.0));
        assert_eq!(rows[0].between_side, Some(1));
        let keys: BTreeSet<String> = conn
            .prepare("SELECT key FROM edition WHERE work_id = ?1")
            .expect("prep")
            .query_map([rows[0].id], |r| r.get(0))
            .expect("query")
            .collect::<Result<_, _>>()
            .expect("collect");
        assert_eq!(keys, BTreeSet::from(["en".to_owned(), "jp".to_owned()]));
    }
}

#[test]
fn matching_off_join_by_name_siblings_anchor_between_volume_extras() {
    let tree = crate::tests::tempdir("between-matching-off");
    labelled_archive(tree.path(), "raw/Series/Series - v01.cbz", 4, "mo-v01");
    labelled_archive(
        tree.path(),
        "fan/Series/Series - v01 c001.cbz",
        2,
        "mo-c001",
    );
    labelled_archive(
        tree.path(),
        "fan/Series/Series - c001.5.cbz",
        2,
        "mo-c001.5",
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");

    let report = derive::derive(&conn).expect("derive");
    assert_eq!(report.chapters_by_name, 1);
    assert_eq!(report.between_volumes, 1);
    assert_eq!(report.chapters_in_entries, 0);
    let rows = between_rows(&conn);
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].title, "Extra 1.5");
    assert_eq!(rows[0].between_volume, Some(1.0));
    assert_eq!(rows[0].between_side, Some(1));
}

#[test]
fn between_volume_work_keeps_row_id_and_reading_state_across_shift_and_volume_arrival() {
    // (a) Position + note survive shifting from after-v14 to after-v15.
    let (_tree_a, lib_a) = shelf_raw_fan(
        "between-shift",
        &[
            ("raw/Series/Series - v14.cbz", 4, "sh-v14"),
            ("raw/Series/Series - v15.cbz", 4, "sh-v15"),
            ("fan/Series/Series - c100.cbz", 2, "sh-c100"),
            ("fan/Series/Series - c100.5.cbz", 2, "sh-c100.5"),
        ],
    );
    {
        let conn = lib_a.conn();
        volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
        derive::derive(&conn).expect("anchor after v14");
        let before = between_rows(&conn);
        assert_eq!(before.len(), 1);
        assert_eq!(before[0].between_volume, Some(14.0));
        let extra_sha = digest_of(&conn, "Series - c100.5.cbz");
        place_reader(&conn, 1, before[0].id, "fan", 1);
        add_note(&conn, before[0].id, "fan", 1, "keep on shift");

        // Re-anchor c100 in v15 with a stronger score so Extra 100.5 shifts to after-v15.
        conn.execute("DELETE FROM chapter_match", [])
            .expect("clear pairs");
        conn.execute("DELETE FROM chapter_lookup", [])
            .expect("clear lookups");
        volume_pair(&conn, "Series - c100.cbz", "Series - v15.cbz", 0.95, 10, 30);
        derive::derive(&conn).expect("shift to after v15");

        let after = between_rows(&conn);
        assert_eq!(after.len(), 1);
        assert_eq!(after[0].id, before[0].id);
        assert_eq!(after[0].slug, before[0].slug);
        assert_eq!(after[0].between_volume, Some(15.0));
        assert_eq!(after[0].between_side, Some(1));
        assert_eq!(
            after[0].content_key,
            identity::key_over([extra_sha.as_str()])
        );
        assert_eq!(
            progress_of(&conn, 1),
            vec![(before[0].id, "fan".to_owned(), 1)]
        );
        assert_eq!(
            notes_of(&conn, 1),
            vec![(
                before[0].id,
                "fan".to_owned(),
                1,
                "keep on shift".to_owned()
            )]
        );
    }

    // (b) Entry -> between-volume (plus read_through) -> volume (Put in a volume) -> entry.
    let (_tree_b, lib_b) = shelf_raw_fan(
        "between-lifecycle",
        &[
            ("raw/Series/Series - v14.cbz", 4, "lc-v14"),
            ("fan/Series/Series - c100.cbz", 2, "lc-c100"),
            ("fan/Series/Series - c100.5.cbz", 2, "lc-c100.5"),
            ("fan/Series/Series - c102.cbz", 2, "lc-c102"),
        ],
    );
    {
        let conn = lib_b.conn();
        conn.execute(
            "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
            [],
        )
        .expect("reader 2");
        let (entry_id, ed, _) = work_of_member(&conn, "Series - c100.5.cbz");
        let extra_slot = member_slot(&conn, entry_id, &ed, "Series - c100.5.cbz");
        let later_slot = member_slot(&conn, entry_id, &ed, "Series - c102.cbz");
        let extra_sha = digest_of(&conn, "Series - c100.5.cbz");
        place_reader(&conn, 1, entry_id, &ed, extra_slot);
        add_note(&conn, entry_id, &ed, extra_slot, "follow everywhere");
        place_reader(&conn, 2, entry_id, &ed, later_slot);

        // 1) entry -> between-volume
        volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
        let r1 = derive::derive(&conn).expect("entry to between");
        let (vol14_id, _, _) = work_of_member(&conn, "Series - v14.cbz");
        let between = between_rows(&conn);
        assert_eq!(between.len(), 1);
        assert_eq!(
            progress_of(&conn, 1),
            vec![
                (vol14_id, "fan".to_owned(), 1),
                (between[0].id, "fan".to_owned(), 0),
            ]
        );
        assert_eq!(
            notes_of(&conn, 1),
            vec![(
                between[0].id,
                "fan".to_owned(),
                0,
                "follow everywhere".to_owned()
            )]
        );
        assert!(
            r1.read_through >= 2,
            "reader 2 read past c100 and c100.5 in entry"
        );
        assert_eq!(
            progress_of(&conn, 2),
            vec![
                (entry_id, "fan".to_owned(), 4),
                (vol14_id, "fan".to_owned(), 1),
                (between[0].id, "fan".to_owned(), 1),
            ]
        );

        // 2) between-volume -> volume (Put in a volume)
        // Clear Reader 1's read-through mark on Vol 14's `fan` edition so the
        // moving position from `Extra 100.5` is not blocked by PositionHeld.
        conn.execute(
            "DELETE FROM progress WHERE user_id = 1 AND work_id = ?1 AND edition = 'fan'",
            [vol14_id],
        )
        .expect("clear read-through row");
        chapter_placements::put(&conn, &extra_sha, "Series", 14.0, Some(1)).expect("place");
        derive::derive(&conn).expect("between to volume");
        let retired_shell = between[0].id;
        assert_eq!(
            scalar(
                &conn,
                &format!("SELECT count(*) FROM edition WHERE work_id = {retired_shell}")
            ),
            0,
            "previous between-volume work's edition should be retired once moved into Vol 14"
        );
        let (vol_id, vol_ed, _) = work_of_member(&conn, "Series - c100.5.cbz");
        let vol_extra_slot = member_slot(&conn, vol_id, &vol_ed, "Series - c100.5.cbz");
        assert_eq!(
            progress_of(&conn, 1),
            vec![(vol_id, vol_ed.clone(), vol_extra_slot)]
        );
        assert_eq!(
            notes_of(&conn, 1),
            vec![(
                vol_id,
                vol_ed,
                vol_extra_slot,
                "follow everywhere".to_owned()
            )]
        );

        // 3) volume -> back to entry
        chapter_placements::delete(&conn, &extra_sha).expect("unplace");
        conn.execute("DELETE FROM chapter_match", [])
            .expect("clear pairs");
        conn.execute("DELETE FROM chapter_lookup", [])
            .expect("clear lookups");
        derive::derive(&conn).expect("volume back to entry");
        let live_betweens: Vec<_> = between_rows(&conn)
            .into_iter()
            .filter(|row| {
                scalar(
                    &conn,
                    &format!("SELECT count(*) FROM edition WHERE work_id = {}", row.id),
                ) > 0
            })
            .collect();
        assert!(live_betweens.is_empty(), "{live_betweens:?}");
        let (entry_id2, ed2, _) = work_of_member(&conn, "Series - c100.5.cbz");
        let entry_slot2 = member_slot(&conn, entry_id2, &ed2, "Series - c100.5.cbz");
        assert_eq!(
            progress_of(&conn, 1),
            vec![(entry_id2, ed2.clone(), entry_slot2)]
        );
        assert_eq!(
            notes_of(&conn, 1),
            vec![(entry_id2, ed2, entry_slot2, "follow everywhere".to_owned())]
        );
    }
}

#[test]
fn early_pass_skips_between_volume_work_while_series_entry_waits_for_hash() {
    let tree = crate::tests::tempdir("between-early-wait");
    labelled_archive(tree.path(), "raw/Series/Series - v01.cbz", 4, "ew-v01");
    labelled_archive(
        tree.path(),
        "fan/Series/Series - v01 c001.cbz",
        2,
        "ew-c001",
    );
    labelled_archive(
        tree.path(),
        "fan/Series/Series - c001.5.cbz",
        2,
        "ew-c001.5",
    );
    labelled_archive(tree.path(), "fan/Series/Series - c002.cbz", 2, "ew-c002");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    let fan = shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");
    for (root, rel) in [
        (&raw, "Series/Series - v01.cbz"),
        (&fan, "Series/Series - v01 c001.cbz"),
        (&fan, "Series/Series - c001.5.cbz"),
    ] {
        let sha = taiyaku_read::member_digest(&root.path.join(rel)).expect("digest");
        conn.execute(
            "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
            rusqlite::params![sha, root.id, rel],
        )
        .expect("set sha");
    }
    let setup = crate::derive::setup(&conn, &[]).expect("setup");
    let outcome =
        fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass");
    assert!(matches!(outcome, Outcome::Done(_)));
    assert!(
        between_rows(&conn).is_empty(),
        "between-volume work must wait while series entry has an unhashed chapter"
    );

    let sha2 = taiyaku_read::member_digest(&fan.path.join("Series/Series - c002.cbz")).expect("d2");
    conn.execute(
        "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
        rusqlite::params![sha2, fan.id, "Series/Series - c002.cbz"],
    )
    .expect("set sha2");
    fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass 2");
    assert_eq!(between_rows(&conn).len(), 1);
}

#[test]
fn entry_waits_for_between_volume_work_holding_its_content_key() {
    let tree = crate::tests::tempdir("between-waits-entry-to-between");
    labelled_archive(tree.path(), "raw/Series/Series - v14.cbz", 4, "w-v14");
    labelled_archive(tree.path(), "en/Series/en - c100.cbz", 2, "w-en-c100");
    labelled_archive(tree.path(), "en/Series/en - c100.5.cbz", 2, "w-en-c100.5");
    labelled_archive(tree.path(), "jp/Series/jp - c100.cbz", 2, "w-jp-c100");
    labelled_archive(tree.path(), "jp/Series/jp - c100.5.cbz", 2, "w-jp-c100.5");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    let en = shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    shelved_in(&conn, tree.path(), "jp", &["Manga"], Some("jp"));
    derive::derive(&conn).expect("initial");
    volume_pair(&conn, "en - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    volume_pair(&conn, "jp - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    derive::derive(&conn).expect("derive between");

    let before = between_rows(&conn);
    assert_eq!(before.len(), 1, "{before:?}");
    let jp_sha = digest_of(&conn, "jp - c100.5.cbz");
    place_reader(&conn, 1, before[0].id, "jp", 1);
    add_note(&conn, before[0].id, "jp", 1, "keep on jp");

    // Deleting en's anchor sibling returns en - c100.5.cbz alone to the entry,
    // whose content_key matches Extra 100.5's old hub key (key([en - c100.5])).
    std::fs::remove_file(tree.path().join("en/Series/en - c100.cbz")).expect("remove en anchor");
    crate::scan::scan_root(&conn, &en).expect("rescan en");
    derive::derive(&conn).expect("derive after en leaves");

    let after = between_rows(&conn);
    assert_eq!(after.len(), 1, "{after:?}");
    assert_eq!(after[0].id, before[0].id, "Extra 100.5 must keep its row");
    assert_eq!(after[0].slug, "series-extra-100-5");
    assert_eq!(after[0].between_volume, Some(14.0));
    assert_eq!(after[0].between_side, Some(1));
    assert_eq!(after[0].content_key, identity::key_over([jp_sha.as_str()]));
    assert_eq!(
        progress_of(&conn, 1),
        vec![(before[0].id, "jp".to_owned(), 1)]
    );
    assert_eq!(
        notes_of(&conn, 1),
        vec![(before[0].id, "jp".to_owned(), 1, "keep on jp".to_owned())]
    );

    let (entry_id, entry_ed, _) = work_of_member(&conn, "en - c100.5.cbz");
    assert_ne!(entry_id, before[0].id);
    assert_eq!(entry_ed, "en");
    let (is_entry, between_volume): (bool, Option<f64>) = conn
        .query_row(
            "SELECT chapter_entry, between_volume FROM work WHERE id = ?1",
            [entry_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("entry row");
    assert!(is_entry);
    assert_eq!(between_volume, None);
}

#[test]
fn between_volume_work_waits_for_entry_holding_its_content_key() {
    let tree = crate::tests::tempdir("between-waits-between-to-entry");
    labelled_archive(tree.path(), "raw_a/Series/Series - v14.cbz", 4, "m-v14");
    labelled_archive(
        tree.path(),
        "fan_a/Series/Series - c100.5.cbz",
        2,
        "m-c100.5",
    );
    labelled_archive(tree.path(), "fan_b/Series/Series - c200.cbz", 2, "m-c200");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let _raw_a = shelved_in(&conn, tree.path(), "raw_a", &["LibA"], None);
    let fan_a = shelved_in(&conn, tree.path(), "fan_a", &["LibA"], Some("fan"));
    let fan_b = shelved_in(&conn, tree.path(), "fan_b", &["LibB"], Some("fan"));
    derive::derive(&conn).expect("initial");

    let (entry_a_before, _, _) = work_of_member(&conn, "Series - c100.5.cbz");
    let entry_a_slug: String = conn
        .query_row(
            "SELECT slug FROM work WHERE id = ?1",
            [entry_a_before],
            |r| r.get(0),
        )
        .expect("slug");
    let c200_sha = digest_of(&conn, "Series - c200.cbz");
    let c100_5_sha = digest_of(&conn, "Series - c100.5.cbz");
    place_reader(&conn, 1, entry_a_before, "fan", 0);

    // Move c200 into LibA (so entry[A] waits on entry[B]) and add anchored c100
    // in LibA (so c100.5 becomes a between-volume work hashing to entry[A]'s old key).
    std::fs::rename(
        tree.path().join("fan_b/Series/Series - c200.cbz"),
        tree.path().join("fan_a/Series/Series - c200.cbz"),
    )
    .expect("move c200 to fan_a");
    labelled_archive(tree.path(), "fan_b/Series/Series - c201.cbz", 2, "m-c201");
    labelled_archive(tree.path(), "fan_a/Series/Series - c100.cbz", 2, "m-c100");
    crate::scan::scan_root(&conn, &fan_a).expect("rescan fan_a");
    crate::scan::scan_root(&conn, &fan_b).expect("rescan fan_b");
    let c100_sha =
        taiyaku_read::member_digest(&fan_a.path.join("Series/Series - c100.cbz")).expect("digest");
    conn.execute(
        "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
        rusqlite::params![c100_sha, fan_a.id, "Series/Series - c100.cbz"],
    )
    .expect("set c100 sha");
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);

    derive::derive(&conn).expect("swap derive");

    let (entry_a_after, _, _) = work_of_member(&conn, "Series - c200.cbz");
    let entry_a_after_slug: String = conn
        .query_row(
            "SELECT slug FROM work WHERE id = ?1",
            [entry_a_after],
            |r| r.get(0),
        )
        .expect("slug after");
    assert_eq!(entry_a_after, entry_a_before, "entry[A] must keep its row");
    assert_eq!(entry_a_after_slug, entry_a_slug);
    let entry_a_key: String = conn
        .query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [entry_a_after],
            |r| r.get(0),
        )
        .expect("key");
    assert_eq!(entry_a_key, identity::key_over([c200_sha.as_str()]));

    let betweens = between_rows(&conn);
    assert_eq!(betweens.len(), 1, "{betweens:?}");
    assert_ne!(betweens[0].id, entry_a_before);
    assert_eq!(
        betweens[0].content_key,
        identity::key_over([c100_5_sha.as_str()])
    );
    assert_eq!(betweens[0].between_volume, Some(14.0));
    assert_eq!(betweens[0].between_side, Some(1));
}

#[test]
fn between_volume_unchanged_detects_order_extra_and_end_drift() {
    let (tree, library) = shelf_raw_fan(
        "between-unchanged-drift",
        &[
            ("raw/Series/Series - v14.cbz", 4, "m-v14"),
            ("raw/Series/Series - v15.cbz", 4, "m-v15"),
            ("fan/Series/Series - c100.cbz", 2, "m-c100"),
            ("fan/Series/Series - c101-102.cbz", 2, "m-c101-102"),
        ],
    );
    let _keep = tree;
    let mut conn = library.conn();
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    derive::derive(&conn).expect("derives between range");

    let before = between_rows(&conn);
    assert_eq!(before.len(), 1, "{before:?}");
    let id = before[0].id;
    assert_eq!(before[0].between_order, Some(101.0));
    assert!(!before[0].between_extra);
    assert_eq!(before[0].between_end, Some(102.0));

    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(commits, 0, "clean second derive writes nothing");

    for (sql, label) in [
        (
            "UPDATE work SET between_order = 999.0 WHERE id = ?1",
            "order",
        ),
        ("UPDATE work SET between_extra = 1 WHERE id = ?1", "extra"),
        ("UPDATE work SET between_end = 999.0 WHERE id = ?1", "end"),
    ] {
        conn.execute(sql, [id]).expect(label);
        let (commits, _) = commits_during(&mut conn, derive::derive);
        assert!(commits > 0, "drift in between_{label} must trigger rewrite");
        let after = between_rows(&conn);
        assert_eq!(after.len(), 1, "{label}: {after:?}");
        assert_eq!(after[0].id, id, "{label} keeps row id");
        assert_eq!(
            after[0].between_order,
            Some(101.0),
            "{label} restores order"
        );
        assert!(!after[0].between_extra, "{label} restores extra");
        assert_eq!(after[0].between_end, Some(102.0), "{label} restores end");
    }
}

#[test]
fn between_volume_address_lookup_refuses_foreign_series_claim() {
    let tree = crate::tests::tempdir("between-foreign-claim");
    labelled_archive(tree.path(), "raw/Series/Series - v14.cbz", 4, "m-v14");
    labelled_archive(tree.path(), "fan/Series/Series - c100.cbz", 2, "m-c100");
    labelled_archive(tree.path(), "fan/Series/Series - c100.5.cbz", 2, "m-c100.5");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    let fan = shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("initial");
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    derive::derive(&conn).expect("derive between");

    let before = between_rows(&conn);
    assert_eq!(before.len(), 1, "{before:?}");
    let old_id = before[0].id;
    let old_key = before[0].content_key.clone();
    place_reader(&conn, 1, old_id, "fan", 1);

    // Name the destination ZedSeries so Series runs before it in BTreeMap order
    // and hits held_work's foreign-claim guard while old_id still belongs to Series.
    std::fs::create_dir_all(tree.path().join("raw/ZedSeries")).expect("mkdir");
    std::fs::rename(
        tree.path().join("fan/Series/Series - c100.5.cbz"),
        tree.path().join("raw/ZedSeries/ZedSeries v01.cbz"),
    )
    .expect("move file to ZedSeries");
    // Write the replacement under a new path so held_work's path fallback does
    // not catch old_id and line 5361's foreign-claim guard is tested alone.
    labelled_archive(
        tree.path(),
        "fan/Series/Series - c100.5 [v2].cbz",
        2,
        "m-c100.5-new",
    );
    crate::scan::scan_root(&conn, &raw).expect("rescan raw");
    crate::scan::scan_root(&conn, &fan).expect("rescan fan");
    derive::derive(&conn).expect("derive after swap");

    let (other_id, _, _) = work_of_member(&conn, "ZedSeries v01.cbz");
    let after = between_rows(&conn);
    assert_eq!(after.len(), 1, "{after:?}");
    assert_eq!(
        other_id, old_id,
        "foreign series claiming the old content_key keeps its row"
    );
    assert_ne!(
        after[0].id, old_id,
        "between-volume group must not steal ZedSeries's row"
    );
    assert_ne!(after[0].content_key, old_key);
    // The row's file is `raw` there now, so its place is too.
    assert_eq!(progress_of(&conn, 1), vec![(old_id, "raw".to_owned(), 1)]);
}

#[test]
fn between_volume_null_address_keeps_row_on_fallback() {
    let tree = crate::tests::tempdir("between-null-address");
    labelled_archive(tree.path(), "raw/Series/Series - v14.cbz", 4, "m-v14");
    labelled_archive(tree.path(), "fan/Series/Series - c100.cbz", 2, "m-c100");
    labelled_archive(tree.path(), "fan/Series/Series - c100.5.cbz", 2, "m-c100.5");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let _raw = shelved_in(&conn, tree.path(), "raw", &["LibA", "LibB"], None);
    let fan = shelved_in(&conn, tree.path(), "fan", &["LibA"], Some("fan"));
    derive::derive(&conn).expect("initial");
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    derive::derive(&conn).expect("derive between");

    let before = between_rows(&conn);
    assert_eq!(before.len(), 1, "{before:?}");
    let old_id = before[0].id;
    place_reader(&conn, 1, old_id, "fan", 1);
    conn.execute(
        "UPDATE work SET entry_libraries = NULL WHERE id = ?1",
        [old_id],
    )
    .expect("clears entry_libraries on stored row");
    // Reassign fan to LibB (keeping member.path) and change bytes so fallback
    // alone matches old_id and consults left_to_its_between_address(..., None).
    let lib_b: i64 = conn
        .query_row("SELECT id FROM library WHERE name = 'LibB'", [], |r| {
            r.get(0)
        })
        .expect("LibB id");
    conn.execute(
        "UPDATE library_root SET library_id = ?2 WHERE root_id = ?1",
        rusqlite::params![fan.id, lib_b],
    )
    .expect("reassigns fan to LibB");
    labelled_archive(
        tree.path(),
        "fan/Series/Series - c100.5.cbz",
        2,
        "m-c100.5-new",
    );
    crate::scan::scan_root(&conn, &fan).expect("rescan fan");
    derive::derive(&conn).expect("derive after library move");

    let after = between_rows(&conn);
    assert_eq!(after.len(), 1, "{after:?}");
    assert_eq!(
        after[0].id, old_id,
        "a stored row with no address must not be rejected as addressed elsewhere"
    );
    assert_eq!(progress_of(&conn, 1), vec![(old_id, "fan".to_owned(), 1)]);
}

#[test]
fn between_volume_library_move_keeps_row_when_old_address_is_vacated() {
    let tree = crate::tests::tempdir("between-vacated-address");
    labelled_archive(tree.path(), "raw_a/Series/Series - v14.cbz", 4, "m-v14");
    labelled_archive(tree.path(), "fan_a/Series/Series - c100.cbz", 2, "m-c100");
    labelled_archive(
        tree.path(),
        "fan_a/Series/Series - c100.5.cbz",
        2,
        "m-c100.5",
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let raw_a = shelved_in(&conn, tree.path(), "raw_a", &["LibA"], None);
    let fan_a = shelved_in(&conn, tree.path(), "fan_a", &["LibA"], Some("fan"));
    let fan_b = shelved_in(&conn, tree.path(), "fan_b", &["LibB"], Some("fan"));
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'reader 2', '!', 'user')",
        [],
    )
    .expect("another reader");
    crate::account::grant_library(&conn, 2, raw_a.libraries[0]).expect("grants LibA alone");
    derive::derive(&conn).expect("initial");
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    derive::derive(&conn).expect("derive in LibA");

    let before = between_rows(&conn);
    assert_eq!(before.len(), 1, "{before:?}");
    let old_id = before[0].id;
    place_reader(&conn, 1, old_id, "fan", 1);
    place_reader(&conn, 2, old_id, "fan", 1);

    // Move both files to LibB so no group stands at LibA's between-volume address.
    std::fs::create_dir_all(tree.path().join("fan_b/Series")).expect("mkdir");
    std::fs::rename(
        tree.path().join("fan_a/Series/Series - c100.cbz"),
        tree.path().join("fan_b/Series/Series - c100.cbz"),
    )
    .expect("move c100");
    std::fs::rename(
        tree.path().join("fan_a/Series/Series - c100.5.cbz"),
        tree.path().join("fan_b/Series/Series - c100.5.cbz"),
    )
    .expect("move c100.5");
    crate::scan::scan_root(&conn, &fan_a).expect("rescan fan_a");
    crate::scan::scan_root(&conn, &fan_b).expect("rescan fan_b");
    derive::derive(&conn).expect("derive in LibB");

    let after = between_rows(&conn);
    assert_eq!(after.len(), 1, "{after:?}");
    assert_eq!(
        after[0].id, old_id,
        "vacated between-volume address must not block moving the row to LibB"
    );
    // The work stands on a file no longer there, and LibB's entry shows the file.
    let entry: i64 = conn
        .query_row("SELECT id FROM work WHERE chapter_entry = 1", [], |r| {
            r.get(0)
        })
        .expect("LibB's entry");
    assert_eq!(progress_of(&conn, 1), vec![(entry, "fan".to_owned(), 3)]);
    assert_eq!(
        progress_of(&conn, 2),
        vec![(old_id, "fan".to_owned(), 1)],
        "a reader who is not sent LibB"
    );

    for file in ["Series - c100.cbz", "Series - c100.5.cbz"] {
        std::fs::rename(
            tree.path().join("fan_b/Series").join(file),
            tree.path().join("fan_a/Series").join(file),
        )
        .expect("moves it back");
    }
    crate::scan::scan_root(&conn, &fan_a).expect("rescan fan_a");
    crate::scan::scan_root(&conn, &fan_b).expect("rescan fan_b");
    derive::derive(&conn).expect("derive in LibA again");
    for reader in [1, 2] {
        assert_eq!(
            progress_of(&conn, reader),
            vec![(old_id, "fan".to_owned(), 1)],
            "reader {reader}"
        );
    }
}

#[test]
fn between_volume_fallback_leaves_row_standing_at_another_address() {
    let tree = crate::tests::tempdir("between-fallback-addressed-elsewhere");
    labelled_archive(tree.path(), "raw/Series/Series - v14.cbz", 4, "m-v14");
    labelled_archive(tree.path(), "en/Series/en - c100.cbz", 2, "m-c100-en");
    labelled_archive(tree.path(), "en/Series/en - c100.5.cbz", 2, "m-c100.5-en");
    labelled_archive(tree.path(), "jp_b/Series/jp - c100.cbz", 2, "m-c100-jp");
    labelled_archive(tree.path(), "jp_b/Series/jp - c100.5.cbz", 2, "m-c100.5-jp");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let _raw = shelved_in(&conn, tree.path(), "raw", &["LibA", "LibB"], None);
    let en = shelved_in(&conn, tree.path(), "en", &["LibB"], Some("en"));
    let jp_b = shelved_in(&conn, tree.path(), "jp_b", &["LibB"], Some("jp"));
    derive::derive(&conn).expect("initial");
    volume_pair(&conn, "en - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    volume_pair(&conn, "jp - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    derive::derive(&conn).expect("derive en+jp in LibB");

    let before = between_rows(&conn);
    assert_eq!(before.len(), 1, "{before:?}");
    let lib_b_id = before[0].id;
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [lib_b_id], |r| {
            r.get(0)
        })
        .expect("hub");
    assert_eq!(hub, "en", "en must be the hub edition for query 1 fallback");

    // Reassign hub edition en from LibB to LibA (keeping member.path so en runs
    // before jp_b in BTreeMap order and matches lib_b_id via the hub-path fallback),
    // and change jp's bytes so LibB's old content_key is no longer claimed.
    let lib_a: i64 = conn
        .query_row("SELECT id FROM library WHERE name = 'LibA'", [], |r| {
            r.get(0)
        })
        .expect("LibA id");
    conn.execute(
        "UPDATE library_root SET library_id = ?2 WHERE root_id = ?1",
        rusqlite::params![en.id, lib_a],
    )
    .expect("reassigns en to LibA");
    labelled_archive(
        tree.path(),
        "jp_b/Series/jp - c100.5.cbz",
        2,
        "m-c100.5-jp-v2",
    );
    crate::scan::scan_root(&conn, &jp_b).expect("rescan jp_b");
    derive::derive(&conn).expect("derive after split across libraries");

    let (en_id, _, _) = work_of_member(&conn, "en - c100.5.cbz");
    let (jp_id, _, _) = work_of_member(&conn, "jp - c100.5.cbz");
    assert_eq!(jp_id, lib_b_id, "LibB keeps its row");
    assert_ne!(
        en_id, lib_b_id,
        "LibA must not steal LibB's standing between-volume row via hub-path fallback"
    );
}

#[test]
fn admin_held_chapter_entry_keeps_extra_instead_of_splitting_between_volumes() {
    let (tree, library) = shelf_raw_fan(
        "between-kept-by-hand",
        &[
            ("raw/RightName/RightName - v01.cbz", 4, "v01"),
            ("fan/WrongName/WrongName - c001.5.cbz", 2, "c001.5"),
            ("fan/WrongName/WrongName - c002.cbz", 2, "c002"),
        ],
    );
    let conn = library.conn();
    let (entry_id, _, _) = work_of_member(&conn, "WrongName - c001.5.cbz");
    let right_series_id: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'RightName'",
            [],
            |r| r.get(0),
        )
        .expect("RightName series");
    conn.execute(
        "UPDATE work SET series_id_hand = ?1, series_id = ?1 WHERE id = ?2",
        rusqlite::params![right_series_id, entry_id],
    )
    .expect("holds WrongName entry in RightName by hand");
    // Add c001 after holding the entry so the entry's content_key (c001.5 + c002)
    // stays unchanged when c001 is hand-placed into RightName v01.
    labelled_archive(tree.path(), "fan/WrongName/WrongName - c001.cbz", 2, "c001");
    let fan_root: crate::scan::Root = crate::scan::roots(&conn)
        .expect("roots")
        .into_iter()
        .find(|root| root.path.ends_with("fan"))
        .expect("fan root");
    crate::scan::scan_root(&conn, &fan_root).expect("scans c001");
    let c1_sha =
        taiyaku_read::member_digest(&tree.path().join("fan/WrongName/WrongName - c001.cbz"))
            .expect("c001 digest");
    chapter_placements::put(&conn, &c1_sha, "RightName", 1.0, Some(1))
        .expect("hand-places c001 in RightName v01");

    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derive");
        assert_eq!(
            report.between_volumes, 0,
            "pass {pass}: admin-held entry must not split c001.5 into a between-volume work"
        );
        assert!(
            between_rows(&conn).is_empty(),
            "pass {pass}: no between-volume rows"
        );
        let (work_id, _, _) = work_of_member(&conn, "WrongName - c001.5.cbz");
        let (series_title, chapter_entry): (String, bool) = conn
            .query_row(
                "SELECT s.sort_title, w.chapter_entry
                   FROM work w JOIN series s ON s.id = w.series_id
                  WHERE w.id = ?1",
                [work_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("c001.5 work");
        assert_eq!(
            (work_id, series_title.as_str(), chapter_entry),
            (entry_id, "RightName", true),
            "pass {pass}: c001.5 stays in the admin-held RightName chapter entry"
        );
    }
}

#[test]
fn spare_origin_fallback_moves_entire_copy_set_into_between_volume() {
    let tree = crate::tests::tempdir("between-spare-origin-fallback");
    labelled_archive(tree.path(), "raw/Series/Series - v14.cbz", 4, "so-v14");
    labelled_archive(
        tree.path(),
        "fan_anchored/Series/Series - c100.cbz",
        2,
        "so-c100",
    );
    labelled_archive(
        tree.path(),
        "fan_anchored/Series/Series - c100.5 (spare).cbz",
        2,
        "so-c100.5-spare",
    );
    labelled_archive(
        tree.path(),
        "fan_unanchored/Series/Series - c100.5 (shown).cbz",
        4,
        "so-c100.5-shown",
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan_anchored", &["Manga"], Some("fan"));
    shelved_in(
        &conn,
        tree.path(),
        "fan_unanchored",
        &["Manga"],
        Some("fan"),
    );
    derive::derive(&conn).expect("initial derive");
    volume_pair(&conn, "Series - c100.cbz", "Series - v14.cbz", 0.9, 10, 30);
    copy_pair(
        &conn,
        "Series - c100.5 (shown).cbz",
        "Series - c100.5 (spare).cbz",
        0.95,
        10,
        10,
    );

    let report = derive::derive(&conn).expect("derive spare origin fallback");
    assert_eq!(report.between_volumes, 1);
    let rows = between_rows(&conn);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0].between_volume, Some(14.0));
    assert_eq!(rows[0].between_side, Some(1));

    let work_id = rows[0].id;
    let shown_path: String = conn
        .query_row(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id WHERE e.work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("shown member");
    let spare_path: String = conn
        .query_row(
            "SELECT s.path FROM spare s JOIN edition e ON e.id = s.edition_id WHERE e.work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("spare copy");
    assert_eq!(file_name(&shown_path), "Series - c100.5 (shown).cbz");
    assert_eq!(file_name(&spare_path), "Series - c100.5 (spare).cbz");
}

#[test]
fn conflicting_sibling_volumes_keep_later_volume_anchor() {
    let (_tree, library) = shelf_raw_fan(
        "between-conflicting-sibling-volumes",
        &[
            ("raw/Series/Series - v14.cbz", 4, "cs-v14"),
            ("raw/Series/Series - v16.cbz", 4, "cs-v16"),
            ("fan/Series/Series - c100 (a).cbz", 2, "cs-c100-a"),
            ("fan/Series/Series - c100 (b).cbz", 2, "cs-c100-b"),
            ("fan/Series/Series - c100.5.cbz", 2, "cs-c100.5"),
        ],
    );
    let conn = library.conn();
    volume_pair(
        &conn,
        "Series - c100 (a).cbz",
        "Series - v14.cbz",
        0.9,
        10,
        30,
    );
    volume_pair(
        &conn,
        "Series - c100 (b).cbz",
        "Series - v16.cbz",
        0.9,
        10,
        30,
    );

    let report = derive::derive(&conn).expect("derive conflicting siblings");
    assert_eq!(report.between_volumes, 1);
    let rows = between_rows(&conn);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0].between_volume, Some(16.0));
    assert_eq!(rows[0].between_side, Some(1));
}
