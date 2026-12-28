//! The narrow fold (O884): a chapter series no volume names takes the one
//! volume series it matches without punctuation, in a library they share,
//! and never two volume series. Most fixtures keep their volumes under `raw/`
//! and their chapters under `fan/` (key `fan`), each file of three pages.

use rusqlite::Connection;

use super::super::chapter_tests::{archives, file_name, matching_off, shelved_in};
use super::super::fill;
use super::super::placement::tests::{
    ANCHOR_RUNS, COPY_RUNS, alignments_of, digest_named, from_page_of_each, pair_with_runs,
    volume_pair, work_of,
};
use super::super::tests::commits_during;
use crate::chapter_matches::{self, Kind};
use crate::matches::State;
use crate::progress::{Outcome, Unwatched};
use crate::scan::tests::write_archive_labelled;
use crate::{Library, derive, scan};

/// The volumes' series, as their names and directory read it.
const VOLUMES: &str = "Bocchi the Rock!";
/// The chapters' directory, whose files name `Bocchi the Rock`.
const ALT: &str = "Bocchi the Rock! - Alt Translated";
const V01: &str = "raw/Bocchi the Rock!/Bocchi the Rock! v01.cbz";
const V02: &str = "raw/Bocchi the Rock!/Bocchi the Rock! v02.cbz";
const C001: &str = "Bocchi the Rock - v01 c001.cbz";
const C002: &str = "Bocchi the Rock - v01 c002.cbz";
const C015: &str = "Bocchi the Rock - v03 c015.cbz";
/// Named after no volume, so seeded rule 4 reads no series from it and the
/// directory's stands, which folds to no volume series'.
const C082: &str = "Bocchi the Rock - c082.cbz";

/// A member as [`members`] reads one: its work's series and volume, its
/// edition's key and its file name.
type OnWork = (String, Option<f64>, String, String);

/// Each member, by series, key and file name.
fn members(conn: &Connection) -> Vec<OnWork> {
    let mut read: Vec<OnWork> = conn
        .prepare(
            "SELECT s.sort_title, w.volume, e.key, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
               JOIN series s ON s.id = w.series_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    file_name(&r.get::<_, String>(3)?),
                ))
            })?
            .collect()
        })
        .expect("reads each member's work");
    read.sort_by(|a, b| (&a.0, &a.2, &a.3).cmp(&(&b.0, &b.2, &b.3)));
    read
}

/// A member of `series`' work at `volume` under `key`.
fn on(series: &str, volume: Option<f64>, key: &str, name: &str) -> OnWork {
    (series.to_owned(), volume, key.to_owned(), name.to_owned())
}

/// `fan/<ALT>/<name>` for each name.
fn fan(names: &[&str]) -> Vec<String> {
    names
        .iter()
        .map(|name| format!("fan/{ALT}/{name}"))
        .collect()
}

/// `files` written under one tree, `raw` filed in `raw_in` and `fan` (key
/// `fan`) in `fan_in`, every library's matching off where `off`, walked and
/// not yet derived.
fn shelf(
    label: &str,
    files: &[String],
    raw_in: &[&str],
    fan_in: &[&str],
    off: bool,
) -> (crate::tests::TempDir, Library, scan::Root, scan::Root) {
    let tree = crate::tests::tempdir(label);
    archives(
        tree.path(),
        &files.iter().map(String::as_str).collect::<Vec<_>>(),
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let (raw, fan) = {
        let conn = library.conn();
        let raw = shelved_in(&conn, tree.path(), "raw", raw_in, None);
        let fan = shelved_in(&conn, tree.path(), "fan", fan_in, Some("fan"));
        if off {
            for name in raw_in.iter().chain(fan_in) {
                matching_off(&conn, name);
            }
        }
        (raw, fan)
    };
    (tree, library, raw, fan)
}

/// Bocchi's two volumes and four chapter files, in one library.
fn bocchi(label: &str, off: bool) -> (crate::tests::TempDir, Library) {
    let mut files = vec![V01.to_owned(), V02.to_owned()];
    files.extend(fan(&[C001, C002, C015, C082]));
    let (tree, library, _, _) = shelf(label, &files, &["Manga"], &["Manga"], off);
    (tree, library)
}

/// The case O884 is about: chapter files named
/// `Bocchi the Rock - vN cM` beside volumes named `Bocchi the Rock!`. With
/// matching off the two `v01` chapters join volume 1 by name and the `v03`
/// one, whose volume holds no file, sits in `Bocchi the Rock!`'s chapter
/// entry; no work stands in `Bocchi the Rock`. `c082`'s series is its
/// directory's, which folds to no volume series', so it stays apart. A second
/// derive writes nothing and reports the fold again.
#[test]
fn a_chapter_series_missing_only_punctuation_takes_its_volumes_series() {
    let (_tree, library) = bocchi("fold-bocchi-off", true);
    let mut conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "fan", C002),
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on(VOLUMES, Some(2.0), "raw", "Bocchi the Rock! v02.cbz"),
            on(ALT, None, "fan", C082),
        ]
    );
    assert_eq!(
        (report.chapters_by_name, report.chapters_in_entries),
        (2, 2),
        "{report:?}"
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (3 chapters)"]
    );

    let before = members(&conn);
    let (commits, again) = commits_during(&mut conn, derive::derive);
    let again = again.expect("derives again");
    assert_eq!(commits, 0, "{again:?}");
    assert_eq!(members(&conn), before);
    assert_eq!(again.folded_series, report.folded_series);
}

/// With matching on and no pair, the directory none of whose chapters anchors
/// (O884's remainder): its chapters sit in `Bocchi the Rock!`'s chapter entry.
/// Once `c001`'s pages pair with volume 1 it is placed there, as any chapter
/// of the series is.
#[test]
fn with_matching_on_a_folded_chapter_sits_in_its_volumes_entry_until_its_pages_place_it() {
    let (_tree, library) = bocchi("fold-bocchi-on", false);
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, None, "fan", C001),
            on(VOLUMES, None, "fan", C002),
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on(VOLUMES, Some(2.0), "raw", "Bocchi the Rock! v02.cbz"),
            on(ALT, None, "fan", C082),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (3 chapters)"]
    );

    volume_pair(&conn, C001, "Bocchi the Rock! v01.cbz", 0.95, 10, 30);
    let placed = derive::derive(&conn).expect("derives with the pair");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, None, "fan", C002),
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on(VOLUMES, Some(2.0), "raw", "Bocchi the Rock! v02.cbz"),
            on(ALT, None, "fan", C082),
        ]
    );
    assert_eq!(placed.chapters_by_pages, 1, "{placed:?}");
}

/// A folded chapter follows its anchored copy and takes its runs as any copy
/// does (O910): the copy named with the volumes' series anchors in volume 1 by
/// its pages, and the folded one, the taller, is shown there with its pages
/// paired through the anchor's. The fold changes the series a chapter reads and
/// nothing a copy's place or route is read by.
#[test]
fn a_folded_follower_aligns_through_its_volume_named_anchor() {
    const ANCHOR: &str = "Bocchi the Rock! - v01 c005 [GroupA].cbz";
    const FOLLOWER: &str = "Bocchi the Rock - v01 c005 [GroupB].cbz";
    let tree = crate::tests::tempdir("fold-follower-route");
    archives(tree.path(), &[V01], 14);
    for (name, bytes) in [(ANCHOR, "copy A"), (FOLLOWER, "copy B")] {
        let file = tree.path().join("fan").join(ALT).join(name);
        write_archive_labelled(&file, 5, "jpg", bytes);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    derive::derive(&conn).expect("derives before pairing");
    for (name, height) in [(FOLLOWER, 1800), (ANCHOR, 1600)] {
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }
    let onto_v01 = (ANCHOR, "Bocchi the Rock! v01.cbz");
    pair_with_runs(&conn, Kind::Volume, onto_v01, ANCHOR_RUNS, (5, 14), None);
    let copies = (FOLLOWER, ANCHOR);
    pair_with_runs(&conn, Kind::SameNumber, copies, COPY_RUNS, (5, 5), None);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (1 chapter)"],
        "the fixture: the follower alone is folded"
    );
    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", FOLLOWER),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ],
        "the follower shown in volume 1, its anchor a spare"
    );
    assert_eq!(report.chapters_by_pages, 2, "{report:?}");
    assert_eq!(
        alignments_of(&conn, work_of(&conn, 1.0))
            .iter()
            .map(|alignment| from_page_of_each(alignment, 5))
            .collect::<Vec<_>>(),
        [[None, Some(5), Some(6), Some(8), None]],
        "the volume's page for each of the follower's, through its anchor"
    );
    assert_eq!(report.unwritten_alignments, 0, "nothing unwritten");
}

/// A folded chapter is a copy by its pages of one the volumes' series names
/// under another number (O768): both anchor on the same pages of volume 1, which
/// shows the taller and keeps the folded one as its spare. A Split of either
/// takes both pairs, and both go back to the volumes' series, the folded one
/// too, as no volume names its own.
#[test]
fn a_folded_chapter_is_a_copy_by_pages_of_one_named_with_the_volumes_series() {
    const NAMED: &str = "Bocchi the Rock! - v01 c001.4.cbz";
    const FOLDED: &str = "Bocchi the Rock - v01 c001.6.cbz";
    let volume = "Bocchi the Rock! v01.cbz";
    let mut files = vec![V01.to_owned(), format!("fan/{VOLUMES}/{NAMED}")];
    files.extend(fan(&[FOLDED]));
    let (_tree, library, _, _) = shelf("fold-copy-by-pages", &files, &["Manga"], &["Manga"], false);
    let conn = library.conn();
    derive::derive(&conn).expect("derives before pairing");
    for (name, height) in [(NAMED, 1800), (FOLDED, 1600)] {
        pair_with_runs(
            &conn,
            Kind::Volume,
            (name, volume),
            &[((0, 1), (1, 2))],
            (3, 3),
            None,
        );
        crate::copies::put_height(&conn, &digest_named(&conn, name), Some(height))
            .expect("stores the height");
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (1 chapter)"],
        "the fixture: one of the two is folded"
    );
    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", NAMED),
            on(VOLUMES, Some(1.0), "raw", volume),
        ]
    );
    assert_eq!(
        (report.spares, report.unwritten_alignments),
        (1, 0),
        "{report:?}"
    );

    let pair: i64 = conn
        .query_row(
            "SELECT id FROM chapter_match WHERE chapter = ?1",
            [digest_named(&conn, FOLDED)],
            |r| r.get(0),
        )
        .expect("the folded chapter's pair");
    let split = chapter_matches::splits_for(&conn, pair)
        .expect("reads what it splits")
        .expect("a volume pair");
    assert_eq!(split.len(), 2, "both chapters' pairs");
    chapter_matches::set_state(&conn, &split, State::Split, None).expect("splits them");

    derive::derive(&conn).expect("derives after the split");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, None, "fan", FOLDED),
            on(VOLUMES, None, "fan", NAMED),
            on(VOLUMES, Some(1.0), "raw", volume),
        ]
    );
}

/// Never two volume series: `Foo!` and `Foo?` both fold to `foo`, so neither
/// takes `Foo`'s chapter, whether both share its library or only one does.
#[test]
fn two_volume_series_folding_alike_take_no_chapter() {
    for other in ["Manga", "Elsewhere"] {
        let tree = crate::tests::tempdir("fold-two-volume-series");
        archives(
            tree.path(),
            &[
                "raw/Foo!/Foo! v01.cbz",
                "raw2/Foo?/Foo? v01.cbz",
                "fan/Foo/Foo - v01 c001.cbz",
            ],
            3,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree.path(), "raw2", &[other], None);
        shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
        matching_off(&conn, "Manga");

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            members(&conn),
            [
                on("Foo", None, "fan", "Foo - v01 c001.cbz"),
                on("Foo!", Some(1.0), "raw", "Foo! v01.cbz"),
                on("Foo?", Some(1.0), "raw", "Foo? v01.cbz"),
            ],
            "Foo? in {other}"
        );
        assert!(report.folded_series.is_empty(), "{report:?}");
    }
}

/// A chapter series a volume names is no series no volume names, wherever
/// that volume is: `Foo`'s chapter joins `Foo`'s volume 1 by name, though
/// only `Foo!` shares its library. `Bar`'s chapter, in the one series that
/// folds like its own, is read as nothing new.
#[test]
fn a_series_a_volume_names_is_never_folded() {
    let tree = crate::tests::tempdir("fold-named-series");
    archives(
        tree.path(),
        &[
            "raw/Foo!/Foo! v01.cbz",
            "raw2/Foo/Foo v01.cbz",
            "fan/Foo/Foo - v01 c001.cbz",
            "raw/Bar/Bar v01.cbz",
            "fan/Bar/Bar - v01 c001.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "raw2", &["Elsewhere"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");
    matching_off(&conn, "Elsewhere");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("Bar", Some(1.0), "fan", "Bar - v01 c001.cbz"),
            on("Bar", Some(1.0), "raw", "Bar v01.cbz"),
            on("Foo", Some(1.0), "fan", "Foo - v01 c001.cbz"),
            on("Foo", Some(1.0), "raw", "Foo v01.cbz"),
            on("Foo!", Some(1.0), "raw", "Foo! v01.cbz"),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// A byte copy of a chapter in another directory goes where its primary goes
/// (`place`): the fold reads and counts the primary alone.
#[test]
fn a_byte_copy_of_a_chapter_folds_with_its_primary_and_counts_once() {
    let mut files = vec![V01.to_owned()];
    files.extend(fan(&[C001, C002]));
    let tree = crate::tests::tempdir("fold-byte-copy");
    archives(
        tree.path(),
        &files.iter().map(String::as_str).collect::<Vec<_>>(),
        3,
    );
    let copy = tree.path().join("fan2").join(ALT);
    std::fs::create_dir_all(&copy).expect("makes the copy's directory");
    std::fs::copy(
        tree.path().join("fan").join(ALT).join(C001),
        copy.join(C001),
    )
    .expect("copies c001's bytes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    shelved_in(&conn, tree.path(), "fan2", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "fan", C002),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (2 chapters)"]
    );
}

/// In a library they share: the volumes in `Elsewhere` alone take none of
/// `Manga`'s chapters.
#[test]
fn a_volume_series_in_no_shared_library_takes_no_chapter() {
    let mut files = vec![V01.to_owned(), V02.to_owned()];
    files.extend(fan(&[C001, C002, C015]));
    let (_tree, library, _, _) = shelf("fold-no-shared", &files, &["Elsewhere"], &["Manga"], true);
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("Bocchi the Rock", None, "fan", C001),
            on("Bocchi the Rock", None, "fan", C002),
            on("Bocchi the Rock", None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on(VOLUMES, Some(2.0), "raw", "Bocchi the Rock! v02.cbz"),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// A rule's literal `set_series` holds a file (the owner's ruling of
/// 2026-11-19): `c001`, held in `Bocchi the Rock`, stays in that series'
/// entry while `c002` joins volume 1.
#[test]
fn a_chapter_a_rule_holds_keeps_its_series() {
    let (_tree, library) = bocchi("fold-rule-held", true);
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', ?1, 'path', 'Bocchi the Rock' FROM root WHERE path LIKE '%/fan'",
        [format!("{ALT}/{C001}")],
    )
    .expect("a rule's literal series on c001 alone");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("Bocchi the Rock", None, "fan", C001),
            on(VOLUMES, Some(1.0), "fan", C002),
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on(VOLUMES, Some(2.0), "raw", "Bocchi the Rock! v02.cbz"),
            on(ALT, None, "fan", C082),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (2 chapters)"]
    );
}

/// An admin's series on a chapter entry holds its chapters (placement's
/// `kept_by_hand`): the entry `Bocchi the Rock` made before its volumes
/// arrived, given the series `Custom` by hand, keeps its two chapters once the
/// volumes come, and a third chapter new to it waits with them.
#[test]
fn an_entry_an_admin_gave_a_series_keeps_its_chapters() {
    let (tree, library, raw, fan_root) = shelf(
        "fold-hand-entry",
        &fan(&[C001, C002]),
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before the volumes");
    conn.execute_batch(
        "INSERT INTO series (sort_title) VALUES ('Custom');
         INSERT INTO series_title (series_id, title, is_primary)
         VALUES (last_insert_rowid(), 'Custom', 1);
         UPDATE work SET series_id_hand = s.id, series_id = s.id
           FROM (SELECT id FROM series WHERE sort_title = 'Custom') s
          WHERE chapter_entry = 1;",
    )
    .expect("gives the entry an admin's series");
    archives(tree.path(), &[V01], 3);
    archives(
        tree.path(),
        &[format!("fan/{ALT}/Bocchi the Rock - v01 c003.cbz").as_str()],
        3,
    );
    scan::scan_root(&conn, &raw).expect("walks the volumes");
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let report = derive::derive(&conn).expect("derives with the volumes");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C001),
            on("Custom", None, "fan", C002),
            on("Custom", None, "fan", "Bocchi the Rock - v01 c003.cbz"),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// A chapter a rule holds in an entry an admin gave a series does not change
/// what the entry keeps: `c001`, held in `Bocchi the Rock` by a rule's
/// literal series, and `c002` sit in that series' entry when an admin gives it
/// `Custom`, before the volumes came. Once they come, `c003`, new to the
/// entry, waits in `Custom` with them, as it does with no rule
/// (`an_entry_an_admin_gave_a_series_keeps_its_chapters`).
#[test]
fn a_rule_on_a_held_entrys_chapter_keeps_a_new_chapter_waiting_there() {
    let (tree, library, raw, fan_root) = shelf(
        "fold-hand-entry-rule",
        &fan(&[C001, C002]),
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
         SELECT 10, id, 'prefix', ?1, 'path', 'Bocchi the Rock' FROM root WHERE path LIKE '%/fan'",
        [format!("{ALT}/{C001}")],
    )
    .expect("a rule's literal series on c001 alone");
    derive::derive(&conn).expect("derives before the volumes");
    hand_series(&conn, "Bocchi the Rock", "Custom");
    let c003 = "Bocchi the Rock - v01 c003.cbz";
    archives(tree.path(), &[V01, fan(&[c003])[0].as_str()], 3);
    scan::scan_root(&conn, &raw).expect("walks the volumes");
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let report = derive::derive(&conn).expect("derives with the volumes");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C001),
            on("Custom", None, "fan", C002),
            on("Custom", None, "fan", c003),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// `×` is a symbol and `X` a letter, so `Spy X Family` folds to `spyxfamily`
/// and `Spy × Family` to `spyfamily`: no fold. Content joins them (5e-2).
#[test]
fn spy_x_family_is_not_folded_into_spy_times_family() {
    let files = [
        "raw/Spy × Family/Spy × Family v01.cbz".to_owned(),
        "fan/Spy X Family/Spy X Family - v01 c001.cbz".to_owned(),
    ];
    let (_tree, library, _, _) = shelf("fold-spy", &files, &["Manga"], &["Manga"], true);
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("Spy X Family", None, "fan", "Spy X Family - v01 c001.cbz"),
            on("Spy × Family", Some(1.0), "raw", "Spy × Family v01.cbz"),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// The fold is copies' (`copy_sets::folded`), which drops case and spacing
/// with the punctuation: `BOCCHI_THE_ROCK`'s chapter joins `Bocchi the Rock!`.
/// Two names that fold to nothing name nothing alike.
#[test]
fn case_and_spacing_fold_and_an_empty_fold_matches_nothing() {
    let files = [
        V01.to_owned(),
        "fan/BOCCHI_THE_ROCK/BOCCHI_THE_ROCK - v01 c001.cbz".to_owned(),
        "raw/???/??? v01.cbz".to_owned(),
        "fan/!!!/!!! - v01 c001.cbz".to_owned(),
    ];
    let (_tree, library, _, _) = shelf("fold-case-empty", &files, &["Manga"], &["Manga"], true);
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("!!!", None, "fan", "!!! - v01 c001.cbz"),
            on("???", Some(1.0), "raw", "??? v01.cbz"),
            on(VOLUMES, Some(1.0), "fan", "BOCCHI_THE_ROCK - v01 c001.cbz"),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["BOCCHI_THE_ROCK → Bocchi the Rock! (1 chapter)"]
    );
}

/// A chapter still to hash holds back the group it will join once read as its
/// volumes' series, as a chapter its own name puts there does: with matching
/// off volume 1, which `c002` will join by name, and with matching on
/// `Bocchi the Rock!`'s chapter entry, while volume 1 is written alone.
#[test]
fn a_chapter_still_to_hash_holds_back_the_group_it_folds_into() {
    for off in [true, false] {
        let (_tree, library, raw, fan_root) = shelf(
            "fold-early-waiting",
            &[
                V01.to_owned(),
                fan(&[C001])[0].clone(),
                fan(&[C002])[0].clone(),
            ],
            &["Manga"],
            &["Manga"],
            off,
        );
        let conn = library.conn();
        for (root, rel) in [
            (&raw, "Bocchi the Rock!/Bocchi the Rock! v01.cbz".to_owned()),
            (&fan_root, format!("{ALT}/{C001}")),
        ] {
            let sha = taiyaku_read::member_digest(&root.path.join(&rel)).expect("digest");
            conn.execute(
                "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
                rusqlite::params![sha, root.id, rel],
            )
            .expect("hashes the file");
        }
        let setup = derive::setup(&conn, &[]).expect("setup");

        fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass");

        let alone = on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz");
        let early = if off { vec![] } else { vec![alone.clone()] };
        assert_eq!(members(&conn), early, "matching off: {off}");

        derive::derive(&conn).expect("derives");

        let volume = off.then_some(1.0);
        assert_eq!(
            members(&conn),
            [
                on(VOLUMES, volume, "fan", C001),
                on(VOLUMES, volume, "fan", C002),
                alone
            ],
            "matching off: {off}"
        );
    }
}

/// With matching off, a chapter still to hash whose volume holds no file of its
/// own holds back the chapter entry it will sit in once folded: `c016` waits,
/// so `Bocchi the Rock!`'s entry, which `c015` is in, is not written early.
#[test]
fn a_chapter_still_to_hash_holds_back_the_entry_it_will_sit_in() {
    const C016: &str = "Bocchi the Rock - v04 c016.cbz";
    let (_tree, library, raw, fan_root) = shelf(
        "fold-early-entry",
        &[
            V01.to_owned(),
            fan(&[C015])[0].clone(),
            fan(&[C016])[0].clone(),
        ],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    for (root, rel) in [
        (&raw, "Bocchi the Rock!/Bocchi the Rock! v01.cbz".to_owned()),
        (&fan_root, format!("{ALT}/{C015}")),
    ] {
        let sha = taiyaku_read::member_digest(&root.path.join(&rel)).expect("digest");
        conn.execute(
            "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
            rusqlite::params![sha, root.id, rel],
        )
        .expect("hashes the file");
    }
    let setup = derive::setup(&conn, &[]).expect("setup");

    fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass");

    let alone = on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz");
    assert_eq!(members(&conn), std::slice::from_ref(&alone));

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, None, "fan", C016),
            alone
        ]
    );
}

/// An early pass reads the volumes still to hash as the full derive will
/// read them hashed: the chapters fold and wait for volume 1, so the pass
/// writes no `Bocchi the Rock` entry for the full derive to empty.
#[test]
fn an_early_pass_folds_as_the_full_derive_does() {
    let (_tree, library, _raw, fan_root) = shelf(
        "fold-early",
        &[
            V01.to_owned(),
            fan(&[C001])[0].clone(),
            fan(&[C002])[0].clone(),
        ],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    for name in [C001, C002] {
        let rel = format!("{ALT}/{name}");
        let sha = taiyaku_read::member_digest(&fan_root.path.join(&rel)).expect("digest");
        conn.execute(
            "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
            rusqlite::params![sha, fan_root.id, rel],
        )
        .expect("hashes the chapter");
    }
    let setup = derive::setup(&conn, &[]).expect("setup");

    let outcome =
        fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass");

    assert!(matches!(outcome, Outcome::Done(_)));
    assert_eq!(members(&conn), [], "the volumes are still to hash");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "fan", C002),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
}

/// A file of `root` at `rel` hashed, as a scan's hashing would leave it.
fn hash(conn: &Connection, root: &scan::Root, rel: &str) {
    let sha = taiyaku_read::member_digest(&root.path.join(rel)).expect("digest");
    conn.execute(
        "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
        rusqlite::params![sha, root.id, rel],
    )
    .expect("hashes the file");
}

/// The chapter entry standing in `series` given the series `to` by an
/// admin, as the series screen sets one; `to` is made where no series of that
/// name stands.
fn hand_series(conn: &Connection, series: &str, to: &str) {
    let made = conn
        .execute(
            "INSERT INTO series (sort_title)
             SELECT ?1 WHERE NOT EXISTS (SELECT 1 FROM series WHERE sort_title = ?1)",
            [to],
        )
        .expect("makes the admin's series");
    if made == 1 {
        conn.execute(
            "INSERT INTO series_title (series_id, title, is_primary)
             VALUES (last_insert_rowid(), ?1, 1)",
            [to],
        )
        .expect("titles it");
    }
    let held = conn
        .execute(
            "UPDATE work SET series_id_hand = s.id, series_id = s.id
               FROM (SELECT id FROM series WHERE sort_title = ?2) s
              WHERE chapter_entry = 1
                AND series_id = (SELECT id FROM series WHERE sort_title = ?1)",
            [series, to],
        )
        .expect("gives the entry an admin's series");
    assert_eq!(held, 1, "one chapter entry stands in {series}");
}

/// `name`'s matching by content switched on, as its settings switch it.
fn matching_on(conn: &Connection, name: &str) {
    let id: i64 = conn
        .query_row("SELECT id FROM library WHERE name = ?1", [name], |r| {
            r.get(0)
        })
        .expect(name);
    crate::libraries::set_match_by_content(conn, id, true).expect("switches matching on");
}

/// The row of the one chapter entry standing in `series`.
fn entry_row(conn: &Connection, series: &str) -> i64 {
    let rows: Vec<i64> = conn
        .prepare(
            "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
              WHERE w.chapter_entry = 1 AND s.sort_title = ?1",
        )
        .and_then(|mut stmt| stmt.query_map([series], |r| r.get(0))?.collect())
        .expect("reads the entries");
    let [row] = rows[..] else {
        panic!("one chapter entry stands in {series}: {rows:?}");
    };
    row
}

/// The file of each member of each chapter entry standing in `series`, by
/// the entry's row.
fn entries_in(conn: &Connection, series: &str) -> Vec<(i64, String)> {
    let mut read: Vec<(i64, String)> = conn
        .prepare(
            "SELECT w.id, m.path FROM work w JOIN series s ON s.id = w.series_id
               JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
              WHERE w.chapter_entry = 1 AND s.sort_title = ?1",
        )
        .and_then(|mut stmt| {
            stmt.query_map([series], |r| {
                Ok((r.get(0)?, file_name(&r.get::<_, String>(1)?)))
            })?
            .collect()
        })
        .expect("reads the entries' files");
    read.sort();
    read
}

/// Named as the volumes are, of a volume that holds no file, so with matching
/// off it sits in `Bocchi the Rock!`'s chapter entry.
const V050: &str = "Bocchi the Rock! - v09 c050.cbz";

/// A held entry takes in a folded chapter as it takes a chapter new to it
/// (`placement::kept_by_hand`), as it would a file named with the volume
/// series: `c050` sits in `Bocchi the Rock!`'s entry when an admin gives it
/// `Custom`, and `c015`, arriving after, joins `Custom` and stays there,
/// derive after derive.
#[test]
fn a_held_entry_takes_in_a_folded_chapter_as_one_new_to_it() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-target",
        &[V01.to_owned(), format!("raw/{VOLUMES}/{V050}")],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before c015");
    hand_series(&conn, VOLUMES, "Custom");
    archives(tree.path(), &[fan(&[C015])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, "Custom"),
            )
        })
        .collect();

    let taken = (
        vec![
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C015),
            on("Custom", None, "raw", V050),
        ],
        vec!["Bocchi the Rock → Bocchi the Rock! (1 chapter)".to_owned()],
        derives[0].2,
    );
    assert_eq!(derives, vec![taken; 3]);
}

/// A chapter folded beside an entry an admin gave the volumes' series goes
/// where a file named with that series would: `Other`'s entry, given
/// `Bocchi the Rock!` by hand, keeps `Other - c001` alone on its row, and
/// `c015` sits in a second `Bocchi the Rock!` entry beside it, derive after
/// derive.
#[test]
fn a_chapter_folds_beside_an_entry_an_admin_gave_its_volumes_series() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-address",
        &[V01.to_owned(), "fan/Other/Other - c001.cbz".to_owned()],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before c015");
    hand_series(&conn, "Other", VOLUMES);
    let held = entry_row(&conn, VOLUMES);
    archives(tree.path(), &[fan(&[C015])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entries_in(&conn, VOLUMES),
            )
        })
        .collect();

    let beside = derives[0].2[1].0;
    assert_ne!(beside, held);
    let apart = (
        vec![
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, None, "fan", "Other - c001.cbz"),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ],
        vec!["Bocchi the Rock → Bocchi the Rock! (1 chapter)".to_owned()],
        vec![
            (held, "Other - c001.cbz".to_owned()),
            (beside, C015.to_owned()),
        ],
    );
    assert_eq!(derives, vec![apart; 3]);
}

/// With matching off, a hold on the volumes' entry keeps no chapter out of its
/// volume while that entry holds a file named with their series (O948 is one
/// that holds none): `Bocchi the Rock!`'s entry, holding `c050`, is `Custom`
/// by an admin's hand when `c001` and `c015` arrive. `c001` folds and joins
/// volume 1 by name, as a file named `Bocchi the Rock! - v01 c001` would, and
/// `c015` joins `Custom`, derive after derive.
#[test]
fn a_hold_on_the_volumes_entry_keeps_no_chapter_from_its_volume() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-volume-arrives",
        &[V01.to_owned(), format!("raw/{VOLUMES}/{V050}")],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before the chapters");
    hand_series(&conn, VOLUMES, "Custom");
    let arriving = fan(&[C001, C015]);
    archives(
        tree.path(),
        &arriving.iter().map(String::as_str).collect::<Vec<_>>(),
        3,
    );
    scan::scan_root(&conn, &fan_root).expect("walks the new chapters");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, "Custom"),
            )
        })
        .collect();

    let joined = (
        vec![
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C015),
            on("Custom", None, "raw", V050),
        ],
        vec!["Bocchi the Rock → Bocchi the Rock! (2 chapters)".to_owned()],
        derives[0].2,
    );
    assert_eq!(derives, vec![joined; 3]);
}

/// Nor, with matching off, takes one out of it: `c001` sits in volume 1 and
/// `c015` in `Bocchi the Rock!`'s entry beside `c050` when an admin gives that
/// entry `Custom`. `c001` stays in volume 1, a work the admin never touched,
/// and `Custom` keeps the other two on its row, derive after derive.
#[test]
fn a_hold_on_the_volumes_entry_takes_no_chapter_out_of_its_volume() {
    let mut files = vec![V01.to_owned(), format!("raw/{VOLUMES}/{V050}")];
    files.extend(fan(&[C001, C015]));
    let (_tree, library, _, _) = shelf(
        "fold-held-volume-kept",
        &files,
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives");
    let in_volume = on(VOLUMES, Some(1.0), "fan", C001);
    assert!(members(&conn).contains(&in_volume), "{:?}", members(&conn));
    let row = entry_row(&conn, VOLUMES);
    hand_series(&conn, VOLUMES, "Custom");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, "Custom"),
            )
        })
        .collect();

    let kept = (
        vec![
            in_volume,
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C015),
            on("Custom", None, "raw", V050),
        ],
        vec!["Bocchi the Rock → Bocchi the Rock! (2 chapters)".to_owned()],
        row,
    );
    assert_eq!(derives, vec![kept; 3]);
}

/// An entry an admin gave the volumes' series keeps no chapter out of their
/// volumes either: `Other`'s entry is `Bocchi the Rock!` by hand when
/// `c001` arrives, and `c001` joins volume 1 while the entry keeps
/// `Other - c001` on its row, derive after derive.
#[test]
fn an_entry_an_admin_gave_the_volumes_series_keeps_no_chapter_from_its_volume() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-address-volume",
        &[V01.to_owned(), "fan/Other/Other - c001.cbz".to_owned()],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before c001");
    hand_series(&conn, "Other", VOLUMES);
    let held = entry_row(&conn, VOLUMES);
    archives(tree.path(), &[fan(&[C001])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, VOLUMES),
            )
        })
        .collect();

    let joined = (
        vec![
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, None, "fan", "Other - c001.cbz"),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ],
        vec!["Bocchi the Rock → Bocchi the Rock! (1 chapter)".to_owned()],
        held,
    );
    assert_eq!(derives, vec![joined; 3]);
}

/// With matching on, a hold on the volumes' entry takes no folded chapter out
/// of its volume: the fold takes no chapter into an entry an admin holds where
/// a library with matching on reaches it, as that entry would keep it from its
/// pages (placement's `kept_by_hand`). `c001`, placed in volume 1 by its pages,
/// stays there, read as its own series, once an admin gives
/// `Bocchi the Rock!`'s entry, holding `c050`, the series `Custom`, derive
/// after derive.
#[test]
fn with_matching_on_a_hold_on_the_volumes_entry_takes_no_placed_chapter_out_of_its_volume() {
    let mut files = vec![V01.to_owned(), format!("raw/{VOLUMES}/{V050}")];
    files.extend(fan(&[C001]));
    let (_tree, library, _, _) =
        shelf("fold-held-volume-on", &files, &["Manga"], &["Manga"], false);
    let conn = library.conn();
    derive::derive(&conn).expect("derives before the pair");
    volume_pair(&conn, C001, "Bocchi the Rock! v01.cbz", 0.95, 10, 30);
    let placed = derive::derive(&conn).expect("derives with the pair");
    let in_volume = on(VOLUMES, Some(1.0), "fan", C001);
    assert!(members(&conn).contains(&in_volume), "{:?}", members(&conn));
    assert_eq!(placed.chapters_by_pages, 1, "{placed:?}");
    hand_series(&conn, VOLUMES, "Custom");

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                report.chapters_by_pages,
            )
        })
        .collect();

    let kept = (
        vec![
            in_volume,
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "raw", V050),
        ],
        Vec::<String>::new(),
        1,
    );
    assert_eq!(derives, vec![kept; 2]);
}

/// Nor, with matching on, at a held entry's address, as placement's
/// `follow_directories` adds no chapter there: `Other`'s entry is
/// `Bocchi the Rock!` by an admin's hand when `c001` arrives, and `c001`
/// keeps `Bocchi the Rock`'s entry, derive after derive, until its pages
/// place it in volume 1.
#[test]
fn with_matching_on_a_chapter_is_not_folded_to_an_entry_an_admin_gave_its_volumes_series() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-address-on",
        &[V01.to_owned(), "fan/Other/Other - c001.cbz".to_owned()],
        &["Manga"],
        &["Manga"],
        false,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before c001");
    hand_series(&conn, "Other", VOLUMES);
    let held = entry_row(&conn, VOLUMES);
    archives(tree.path(), &[fan(&[C001])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, VOLUMES),
            )
        })
        .collect();

    let apart = (
        vec![
            on("Bocchi the Rock", None, "fan", C001),
            on(VOLUMES, None, "fan", "Other - c001.cbz"),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ],
        Vec::<String>::new(),
        held,
    );
    assert_eq!(derives, vec![apart; 2]);

    volume_pair(&conn, C001, "Bocchi the Rock! v01.cbz", 0.95, 10, 30);
    let placed = derive::derive(&conn).expect("derives with the pair");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, None, "fan", "Other - c001.cbz"),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
    assert_eq!(placed.chapters_by_pages, 1, "{placed:?}");
    assert_eq!(entry_row(&conn, VOLUMES), held);
}

/// With matching on for the chapter, a held entry takes no folded chapter,
/// though no library with matching on reaches the volumes yet: `fan` is in
/// `Manga` and `Elsewhere`, the volumes in `Manga` alone, and only
/// `Elsewhere` matches by content. `c001` keeps `Bocchi the Rock`'s entry
/// beside `Bocchi the Rock!`'s, held as `Custom` with `c050` in it, derive
/// after derive.
#[test]
fn with_matching_on_for_the_chapter_alone_a_held_entry_takes_no_folded_chapter() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-matching-apart",
        &[V01.to_owned(), format!("fan/{VOLUMES}/{V050}")],
        &["Manga"],
        &["Manga", "Elsewhere"],
        false,
    );
    let conn = library.conn();
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives before c001");
    hand_series(&conn, VOLUMES, "Custom");
    archives(tree.path(), &[fan(&[C001])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, "Custom"),
            )
        })
        .collect();

    let apart = (
        vec![
            on("Bocchi the Rock", None, "fan", C001),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", V050),
        ],
        Vec::<String>::new(),
        derives[0].2,
    );
    assert_eq!(derives, vec![apart; 2]);
}

/// So its pages place it once a library with matching on reaches its volumes
/// too: in the case above, `Manga` switches matching on and `c001`'s pages
/// pair with volume 1, and `c001` is placed there, derive after derive.
#[test]
fn a_chapter_kept_from_a_held_entry_is_placed_once_matching_reaches_its_volumes() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-matching-switched",
        &[V01.to_owned(), format!("fan/{VOLUMES}/{V050}")],
        &["Manga"],
        &["Manga", "Elsewhere"],
        false,
    );
    let conn = library.conn();
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives before c001");
    hand_series(&conn, VOLUMES, "Custom");
    archives(tree.path(), &[fan(&[C001])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");
    derive::derive(&conn).expect("derives with c001");
    matching_on(&conn, "Manga");
    volume_pair(&conn, C001, "Bocchi the Rock! v01.cbz", 0.95, 10, 30);

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                report.chapters_by_pages,
            )
        })
        .collect();

    let placed = (
        vec![
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", V050),
        ],
        Vec::<String>::new(),
        1,
    );
    assert_eq!(derives, vec![placed; 2]);
}

/// A byte copy's directory counts as the chapter's own does, as placement
/// reads it: `c003`'s own directory is in `Manga` alone, which matches by
/// name, and its byte copy's in `Elsewhere`, which matches by content and
/// reaches the volumes. `c003` keeps `Bocchi the Rock`'s entry, not
/// `Custom`, and its pages place it in volume 1, derive after derive.
#[test]
fn a_byte_copy_where_matching_is_on_keeps_its_chapter_from_a_held_entry() {
    const C003: &str = "Bocchi the Rock - c003.cbz";
    let tree = crate::tests::tempdir("fold-held-copy-matching");
    archives(
        tree.path(),
        &[V01, format!("fan/{VOLUMES}/{V050}").as_str()],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga", "Elsewhere"], None);
    let fan_root = shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    std::fs::create_dir_all(tree.path().join("fan2")).expect("makes fan2");
    let fan2_root = shelved_in(&conn, tree.path(), "fan2", &["Elsewhere"], Some("fan"));
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives before c003");
    hand_series(&conn, VOLUMES, "Custom");
    archives(
        tree.path(),
        &[format!("fan/Bocchi the Rock/{C003}").as_str()],
        3,
    );
    let copy = tree.path().join("fan2").join("Bocchi the Rock");
    std::fs::create_dir_all(&copy).expect("makes the copy's directory");
    let own = tree.path().join("fan").join("Bocchi the Rock").join(C003);
    std::fs::copy(own, copy.join(C003)).expect("copies c003's bytes");
    scan::scan_root(&conn, &fan_root).expect("walks fan");
    scan::scan_root(&conn, &fan2_root).expect("walks fan2");

    let arrived = derive::derive(&conn).expect("derives with c003");
    let apart = on("Bocchi the Rock", None, "fan", C003);
    assert!(members(&conn).contains(&apart), "{:?}", members(&conn));
    assert!(arrived.folded_series.is_empty(), "{arrived:?}");

    volume_pair(&conn, C003, "Bocchi the Rock! v01.cbz", 0.95, 10, 30);
    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                report.chapters_by_pages,
            )
        })
        .collect();

    let placed = (
        vec![
            on(VOLUMES, Some(1.0), "fan", C003),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", V050),
        ],
        Vec::<String>::new(),
        1,
    );
    assert_eq!(derives, vec![placed; 2]);
}

/// Nor where only the volumes' library matches by content: `raw` is in
/// `Manga` and `Elsewhere`, the chapters in `Manga` alone, and only
/// `Elsewhere` matches by content, so no pair places `c001`, and it folds
/// and joins volume 1 by name, as with matching off, though an admin gave
/// `Bocchi the Rock!`'s entry, holding `c050`, the series `Custom`.
#[test]
fn with_matching_on_for_the_volumes_alone_a_hold_keeps_no_chapter_from_its_volume() {
    let (tree, library, _raw, fan_root) = shelf(
        "fold-held-matching-volumes",
        &[V01.to_owned(), format!("fan/{VOLUMES}/{V050}")],
        &["Manga", "Elsewhere"],
        &["Manga"],
        false,
    );
    let conn = library.conn();
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives before c001");
    hand_series(&conn, VOLUMES, "Custom");
    archives(tree.path(), &[fan(&[C001])[0].as_str()], 3);
    scan::scan_root(&conn, &fan_root).expect("walks the new chapter");

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (members(&conn), report.folded_series)
        })
        .collect();

    let joined = (
        vec![
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", V050),
        ],
        vec!["Bocchi the Rock → Bocchi the Rock! (1 chapter)".to_owned()],
    );
    assert_eq!(derives, vec![joined; 2]);
}

/// An entry an admin gives a series after the fold filled it keeps every
/// chapter it holds (placement's `kept_by_hand`): `c015`, folded into
/// `Bocchi the Rock!`'s entry beside `c050`, stays there with it on that
/// row derive after derive once the entry is `Custom`, and the report still
/// names the fold.
#[test]
fn an_entry_an_admin_gives_a_series_after_a_fold_keeps_the_chapters_it_holds() {
    let (_tree, library, _, _) = shelf(
        "fold-held-after",
        &[
            V01.to_owned(),
            format!("raw/{VOLUMES}/{V050}"),
            fan(&[C015])[0].clone(),
        ],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    let first = derive::derive(&conn).expect("derives");
    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, None, "raw", V050),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
    let folded = ["Bocchi the Rock → Bocchi the Rock! (1 chapter)".to_owned()];
    assert_eq!(first.folded_series, folded);
    let row = entry_row(&conn, VOLUMES);
    hand_series(&conn, VOLUMES, "Custom");

    let derives: Vec<_> = (0..3)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                members(&conn),
                report.folded_series,
                entry_row(&conn, "Custom"),
            )
        })
        .collect();

    let kept = (
        vec![
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C015),
            on("Custom", None, "raw", V050),
        ],
        folded.to_vec(),
        row,
    );
    assert_eq!(derives, vec![kept; 3]);
}

/// Two entries an admin gave series in one library keep apart: `c015`'s,
/// `Mine`, and `Bocchi the Rock!`'s, `Theirs`, both held before the volumes
/// came. Once they come, `c015` could fold into `Theirs`'s series, yet stays
/// in `Mine`.
#[test]
fn two_entries_an_admin_gave_series_in_one_library_keep_apart() {
    let (tree, library, raw, _) = shelf(
        "fold-two-held",
        &[format!("raw/{VOLUMES}/{V050}"), fan(&[C015])[0].clone()],
        &["Manga"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    derive::derive(&conn).expect("derives before the volumes");
    hand_series(&conn, "Bocchi the Rock", "Mine");
    hand_series(&conn, VOLUMES, "Theirs");
    archives(tree.path(), &[V01], 3);
    scan::scan_root(&conn, &raw).expect("walks the volume");

    let report = derive::derive(&conn).expect("derives with the volume");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Mine", None, "fan", C015),
            on("Theirs", None, "raw", V050),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// One library reaching both is enough: `fan` is in `Manga` and
/// `Elsewhere`, the volumes in `Manga` alone, and both chapters fold.
#[test]
fn a_chapter_folds_where_one_of_its_libraries_reaches_the_volumes() {
    let mut files = vec![V01.to_owned()];
    files.extend(fan(&[C001, C015]));
    let (_tree, library, _, _) = shelf(
        "fold-one-library-of-two",
        &files,
        &["Manga"],
        &["Manga", "Elsewhere"],
        true,
    );
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (2 chapters)"]
    );
}

/// A byte copy names its own series to the fold: `Foo!`'s volume 1, copied
/// to `raw2/Foo?`, makes two volume series folding alike, so `Foo`'s chapter
/// takes neither, though the copy is no member of its own.
#[test]
fn a_volumes_byte_copy_under_another_spelling_is_a_second_volume_series() {
    let tree = crate::tests::tempdir("fold-volume-copy");
    archives(
        tree.path(),
        &["raw/Foo!/Foo! v01.cbz", "fan/Foo/Foo - v01 c001.cbz"],
        3,
    );
    let copy = tree.path().join("raw2").join("Foo?");
    std::fs::create_dir_all(&copy).expect("makes the copy's directory");
    std::fs::copy(
        tree.path().join("raw/Foo!/Foo! v01.cbz"),
        copy.join("Foo? v01.cbz"),
    )
    .expect("copies the volume's bytes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "raw2", &["Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("Foo", None, "fan", "Foo - v01 c001.cbz"),
            on("Foo!", Some(1.0), "raw", "Foo! v01.cbz"),
        ]
    );
    assert!(report.folded_series.is_empty(), "{report:?}");
}

/// Only chapters fold: `Anthology.cbz`, in `Bocchi the Rock`'s directory with
/// neither a volume nor a chapter, stays in that series while `c001` joins
/// volume 1.
#[test]
fn a_book_that_is_no_chapter_keeps_its_series() {
    let files = [
        V01.to_owned(),
        "fan/Bocchi the Rock/Bocchi the Rock - v01 c001.cbz".to_owned(),
        "fan/Bocchi the Rock/Anthology.cbz".to_owned(),
    ];
    let (_tree, library, _, _) = shelf("fold-not-a-chapter", &files, &["Manga"], &["Manga"], true);
    let conn = library.conn();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on("Bocchi the Rock", None, "fan", "Anthology.cbz"),
            on(VOLUMES, Some(1.0), "fan", C001),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (1 chapter)"]
    );
}

/// An admin's series holds the entry in its own libraries alone: `Bocchi the
/// Rock`'s entry in `Manga` is `Custom`, and `c002`, in another directory
/// that `Elsewhere` reaches with the volumes, still joins volume 1.
#[test]
fn an_entry_an_admin_gave_a_series_holds_only_its_own_libraries() {
    let tree = crate::tests::tempdir("fold-hand-scope");
    archives(
        tree.path(),
        &["fan/Bocchi the Rock/Bocchi the Rock - v01 c001.cbz"],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let raw = shelved_in(&conn, tree.path(), "raw", &["Elsewhere", "Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    let fan2 = shelved_in(&conn, tree.path(), "fan2", &["Elsewhere"], Some("fan"));
    matching_off(&conn, "Manga");
    matching_off(&conn, "Elsewhere");
    derive::derive(&conn).expect("derives before the volumes");
    hand_series(&conn, "Bocchi the Rock", "Custom");
    archives(
        tree.path(),
        &[V01, "fan2/Bocchi the Rock/Bocchi the Rock - v01 c002.cbz"],
        3,
    );
    scan::scan_root(&conn, &raw).expect("walks the volumes");
    scan::scan_root(&conn, &fan2).expect("walks the other chapters");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, Some(1.0), "fan", C002),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", C001),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (1 chapter)"]
    );
}

/// An entry an admin gave a series takes in chapters of its own libraries
/// alone: `Bocchi the Rock!`'s entry in `Manga` is `Custom`, and `c015`, in a
/// directory `Elsewhere` reaches with the volumes, still folds into that
/// series' entry there.
#[test]
fn a_chapter_folds_beside_an_entry_an_admin_gave_a_series_in_another_library() {
    let tree = crate::tests::tempdir("fold-hand-target-scope");
    archives(
        tree.path(),
        &[V01, "fan/Bocchi the Rock!/Bocchi the Rock! - v09 c050.cbz"],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Elsewhere", "Manga"], None);
    shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    let fan2 = shelved_in(&conn, tree.path(), "fan2", &["Elsewhere"], Some("fan"));
    matching_off(&conn, "Manga");
    matching_off(&conn, "Elsewhere");
    derive::derive(&conn).expect("derives before c015");
    hand_series(&conn, VOLUMES, "Custom");
    archives(
        tree.path(),
        &[format!("fan2/Bocchi the Rock/{C015}").as_str()],
        3,
    );
    scan::scan_root(&conn, &fan2).expect("walks the other chapters");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            on(VOLUMES, None, "fan", C015),
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz"),
            on("Custom", None, "fan", V050),
        ]
    );
    assert_eq!(
        report.folded_series,
        ["Bocchi the Rock → Bocchi the Rock! (1 chapter)"]
    );
}

/// An early pass folds a chapter only into a volume still to hash that one of
/// its libraries reaches, as the full derive does: volume 1 waits in
/// `Elsewhere` and `c001` is in `Manga`, so the pass writes `c001` in its
/// own series' entry, which the full derive keeps.
#[test]
fn an_early_pass_folds_only_into_a_waiting_volume_a_library_shares() {
    let (_tree, library, _raw, fan_root) = shelf(
        "fold-early-libraries",
        &[V01.to_owned(), fan(&[C001])[0].clone()],
        &["Elsewhere"],
        &["Manga"],
        true,
    );
    let conn = library.conn();
    hash(&conn, &fan_root, &format!("{ALT}/{C001}"));
    let setup = derive::setup(&conn, &[]).expect("setup");

    fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass");

    let own = on("Bocchi the Rock", None, "fan", C001);
    assert_eq!(members(&conn), std::slice::from_ref(&own));

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            own,
            on(VOLUMES, Some(1.0), "raw", "Bocchi the Rock! v01.cbz")
        ]
    );
}

/// An early pass counts a volume series still to hash toward never two, as the
/// full derive counts it hashed: `Foo?` waits, so `Foo`'s chapter does not
/// join `Foo!`'s volume 1 early, nor in the full derive.
#[test]
fn an_early_pass_counts_a_waiting_second_volume_series() {
    let tree = crate::tests::tempdir("fold-early-two");
    archives(
        tree.path(),
        &[
            "raw/Foo!/Foo! v01.cbz",
            "raw2/Foo?/Foo? v01.cbz",
            "fan/Foo/Foo - v01 c001.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let raw = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "raw2", &["Manga"], None);
    let fan_root = shelved_in(&conn, tree.path(), "fan", &["Manga"], Some("fan"));
    matching_off(&conn, "Manga");
    hash(&conn, &raw, "Foo!/Foo! v01.cbz");
    hash(&conn, &fan_root, "Foo/Foo - v01 c001.cbz");
    let setup = derive::setup(&conn, &[]).expect("setup");

    fill::early_pass(&conn, derive::Documents::Skip, &setup, &Unwatched).expect("early pass");

    let (chapter, volume) = (
        on("Foo", None, "fan", "Foo - v01 c001.cbz"),
        on("Foo!", Some(1.0), "raw", "Foo! v01.cbz"),
    );
    assert_eq!(members(&conn), [chapter.clone(), volume.clone()]);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        members(&conn),
        [
            chapter,
            volume,
            on("Foo?", Some(1.0), "raw", "Foo? v01.cbz")
        ]
    );
}
