//! Comic issues over scanned libraries: which works show them, under which titles,
//! and where every reader's place opens as a scan starts or stops reading a file as one.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::time::Duration;

use rusqlite::Connection;
use rusqlite::hooks::{AuthAction, AuthContext, Authorization};

use super::{settle, settling};
use crate::account::Access;
use crate::derive::chapter_tests::{archives, digest_of, file_name, shelved_in};
use crate::derive::rekey_tests::keyed;
use crate::derive::runs::tests::{
    a_rule_files, added, an_admin_files, derived, filled, named, placements, rows, settled, sql,
    store, taken, titled,
};
use crate::derive::tests::{commits_during, pause, scalar};
use crate::progress::{Outcome, Step};
use crate::state::resolve_position;
use crate::test_support::Recording;
use crate::{Library, browse, derive, librarydoc, preview, proposals, rules, scan};

/// Four issues of one run. Its `v1` reads as a volume where the rule is off, so
/// one of them shows then and hides the others.
const RUN: [&str; 4] = [
    "X-Men Unlimited/X-Men Unlimited v1 032 (1993).cbz",
    "X-Men Unlimited/X-Men Unlimited v1 033 (1993).cbz",
    "X-Men Unlimited/X-Men Unlimited v1 034 (1993).cbz",
    "X-Men Unlimited/X-Men Unlimited v1 035 (1993).cbz",
];

/// How many pages a file here has, and how many once it is rewritten.
const PAGES: usize = 5;
const REWRITTEN: usize = 6;

/// The page of its file every reader's place here is on, and the one their note is on.
const PLACE: u32 = 3;
const NOTE: u32 = 1;

/// `files` in `tree`'s directory `name`, in the library `Comics`, walked.
fn comics_in(conn: &Connection, tree: &Path, name: &str, files: &[&str]) -> scan::Root {
    archives(&tree.join(name), files, PAGES);
    shelved_in(conn, tree, name, &["Comics"], None)
}

fn comics(conn: &Connection, tree: &Path, files: &[&str]) -> scan::Root {
    comics_in(conn, tree, "comics", files)
}

/// The rule for issues turned on or off, as an admin does in the rules list.
fn reads_issues(conn: &Connection, on: bool) {
    let turned = conn
        .execute(
            "UPDATE rule SET enabled = ?1 WHERE kind = 'builtin-issue'",
            [on],
        )
        .expect("turns the rule");
    assert_eq!(turned, 1, "the fixture: the rule is seeded");
}

/// `file` with other bytes at its path, and the root walked.
fn rewritten(conn: &Connection, root: &scan::Root, file: &str) {
    archives(&root.path, &[file], REWRITTEN);
    scan::scan_root(conn, root).expect("walks it");
}

/// `from` moved to `to` in `root`'s directory, and the root walked.
fn renamed(conn: &Connection, root: &scan::Root, from: &str, to: &str) {
    let to = root.path.join(to);
    std::fs::create_dir_all(to.parent().expect("in a directory")).expect("makes it");
    std::fs::rename(root.path.join(from), to).expect("moves the file");
    scan::scan_root(conn, root).expect("walks it");
}

/// A work as it shows a file: the file's name, the work's title and its number.
type Shown = (String, String, Option<String>);

/// Every file shown, by path.
fn shown(conn: &Connection) -> Vec<Shown> {
    conn.prepare(
        "SELECT m.path, w.title, w.issue_label FROM member m
           JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
          ORDER BY m.path, w.id",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| {
            let path: String = r.get(0)?;
            Ok((file_name(&path), r.get(1)?, r.get(2)?))
        })?
        .collect()
    })
    .expect("reads the works")
}

/// [`shown`]'s answer, spelled out.
fn issues(expected: &[(&str, &str, &str)]) -> Vec<Shown> {
    (expected.iter())
        .map(|(file, title, number)| {
            (
                file_name(file),
                (*title).to_owned(),
                Some((*number).to_owned()),
            )
        })
        .collect()
}

fn stem(file: &str) -> String {
    file_name(file).trim_end_matches(".cbz").to_owned()
}

/// The series of the work showing each file, by the file's name.
fn series(conn: &Connection) -> BTreeMap<String, String> {
    conn.prepare(
        "SELECT m.path, s.sort_title FROM member m
           JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
           JOIN series s ON s.id = w.series_id",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| {
            let path: String = r.get(0)?;
            Ok((file_name(&path), r.get(1)?))
        })?
        .collect()
    })
    .expect("reads the series")
}

fn works(conn: &Connection) -> i64 {
    scalar(conn, "SELECT count(*) FROM work")
}

fn spares(conn: &Connection) -> i64 {
    scalar(conn, "SELECT count(*) FROM spare")
}

/// The work showing `file` of `root`, under which key.
fn showing(conn: &Connection, root: &scan::Root, file: &str) -> (i64, String) {
    let path = root.path.join(file);
    conn.query_row(
        "SELECT e.work_id, e.key FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.path = ?1",
        [path.to_string_lossy()],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect(file)
}

/// The reader `user` opens `file`: their place is on its page [`PLACE`] and a note of
/// theirs on its page [`NOTE`]. Answers the work showing it.
fn read_by(conn: &Connection, user: i64, root: &scan::Root, file: &str) -> i64 {
    sql(
        conn,
        &format!(
            "INSERT OR IGNORE INTO user (id, name, password_hash) VALUES ({user}, 'reader {user}', '')"
        ),
    );
    let (work, edition) = showing(conn, root, file);
    // A chapter's file is one of its entry's, after the others' pages.
    let before: u32 = conn
        .query_row(
            "SELECT coalesce(sum(b.pages), 0) FROM member m
               LEFT JOIN member b ON b.edition_id = m.edition_id AND b.ordinal < m.ordinal
              WHERE m.path = ?1",
            [root.path.join(file).to_string_lossy()],
            |r| r.get(0),
        )
        .expect("reads the pages before it");
    let place = crate::Progress {
        edition: edition.clone(),
        slot: before + PLACE,
    };
    crate::state::put_progress(conn, work, user, &place).expect("saves the place");
    let note = crate::Note {
        text: None,
        id: format!("{user} on {file}"),
        edition,
        slot: before + NOTE,
        region: None,
        color: None,
        body: String::new(),
        created: "2026-12-22T09:00:00Z".to_owned(),
        updated: "2026-12-22T09:00:00Z".to_owned(),
        stale: false,
        at: None,
    };
    let mut notes = crate::state::notes(conn, work, user).expect("reads their notes");
    notes.notes.push(note);
    crate::state::put_notes(conn, work, user, &notes).expect("saves the note");
    work
}

/// What a reader's place or note opens: its work, the file under its root, and the page
/// of that. No file where the work holds no edition for it, so that it opens none.
type Opens = (i64, Option<(String, u32)>);

/// Each place, then each note, of the reader `user`, as the reader's screen finds the
/// page: by the page the row names where its edition holds that, else by its slot.
fn opens(conn: &Connection, user: i64) -> Vec<Opens> {
    let rows: Vec<(i64, String, u32, crate::state::AtColumns)> = conn
        .prepare(
            "SELECT work_id, edition, slot, at_sha256, at_nth, at_page, at_half
               FROM (SELECT 1 AS kind, * FROM (SELECT work_id, edition, slot, at_sha256,
                            at_nth, at_page, at_half, user_id FROM progress)
                     UNION ALL
                     SELECT 2, * FROM (SELECT work_id, edition, slot, at_sha256,
                            at_nth, at_page, at_half, user_id FROM note))
              WHERE user_id = ?1 ORDER BY kind, work_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([user], |r| {
                let at = crate::state::AtColumns {
                    sha256: r.get(3)?,
                    nth: r.get(4)?,
                    page: r.get(5)?,
                    half: r.get(6)?,
                };
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, at))
            })?
            .collect()
        })
        .expect("reads the reader's rows");
    let roots = scan::roots(conn).expect("lists the directories");
    rows.into_iter()
        .map(|(work, key, slot, at)| {
            let at = crate::state::at_from_columns(at).expect("a whole anchor");
            let layout = crate::project::layout(conn, work, &key).expect("reads the edition");
            let page = layout.and_then(|(edition, reading)| {
                let slot = resolve_position(Some((&edition, reading)), slot, at.as_ref());
                let page = edition.member_page(slot, reading)?;
                let shown = (edition.members.iter()).find(|m| m.sha256 == page.sha256)?;
                let path = (roots.iter())
                    .find_map(|root| Path::new(&shown.path).strip_prefix(&root.path).ok())
                    .expect("under a directory");
                Some((path.to_string_lossy().into_owned(), page.page))
            });
            (work, page)
        })
        .collect()
}

/// [`opens`] for a reader of `file` alone, on `work`, their place and note where
/// [`read_by`] put them.
fn on_its_file(work: i64, file: &str) -> Vec<Opens> {
    vec![
        (work, Some((file.to_owned(), PLACE))),
        (work, Some((file.to_owned(), NOTE))),
    ]
}

/// The run's one file that shows while the rule is off.
fn shown_of_the_run(conn: &Connection) -> &'static str {
    let shown = shown(conn);
    assert_eq!(shown.len(), 1, "the fixture: one hides the others");
    (RUN.into_iter())
        .find(|file| file_name(file) == shown[0].0)
        .expect("a file of the run")
}

fn the_run_as_issues() -> Vec<Shown> {
    issues(&[
        (RUN[0], "X-Men Unlimited #32", "32"),
        (RUN[1], "X-Men Unlimited #33", "33"),
        (RUN[2], "X-Men Unlimited #34", "34"),
        (RUN[3], "X-Men Unlimited #35", "35"),
    ])
}

#[test]
fn every_issue_of_a_run_shows() {
    let tree = crate::tests::tempdir("issues-run");
    let library = store();
    let conn = library.conn();
    comics(&conn, tree.path(), &RUN);

    let report = derived(&conn);

    assert_eq!(shown(&conn), the_run_as_issues());
    assert_eq!((works(&conn), spares(&conn)), (4, 0));
    assert_eq!((report.works, report.issues, report.series), (4, 4, 1));
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM work
              WHERE issue_title = 'X-Men Unlimited' AND volume IS NULL AND issue_reading IS NULL"
        ),
        4
    );
}

/// The place of a book in a directory in reading order is kept for one with no issue's
/// number too.
#[test]
fn a_reading_order_is_kept_with_the_book() {
    let tree = crate::tests::tempdir("issues-reading-order");
    let library = store();
    let conn = library.conn();
    let files = [
        "Onslaught/01 Uncanny X-Men 346.cbz",
        "Onslaught/02 Generation X 029.cbz",
        "Onslaught/03 Onslaught Epilogue.cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);

    let read: Vec<(String, Option<String>, Option<f64>)> = conn
        .prepare("SELECT title, issue_label, issue_reading FROM work ORDER BY issue_reading, title")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the works");
    assert_eq!(
        read,
        [
            (
                "Uncanny X-Men #346".to_owned(),
                Some("346".to_owned()),
                Some(1.0)
            ),
            (
                "Generation X #29".to_owned(),
                Some("29".to_owned()),
                Some(2.0)
            ),
            (stem(files[2]), None, Some(3.0)),
        ]
    );
}

/// The directory's order ends with files outside it, which change nothing else of a
/// book with no number.
#[test]
fn a_reading_order_that_ends_leaves_no_place() {
    let tree = crate::tests::tempdir("issues-reading-order-ends");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Onslaught/01 Prologue.cbz",
        "Onslaught/02 Uncanny X-Men 346.cbz",
        "Onslaught/03 Epilogue.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let placed = "SELECT count(*) FROM work WHERE issue_reading IS NOT NULL";
    assert_eq!(scalar(&conn, placed), 3, "the fixture");

    taken(&conn, &root, &files[1..2]);
    added(
        &conn,
        &root,
        &[
            "Onslaught/Sketchbook.cbz",
            "Onslaught/Checklist.cbz",
            "Onslaught/Interview.cbz",
        ],
    );
    settled(&mut conn);

    let still = format!("{placed} AND title IN ('01 Prologue', '03 Epilogue')");
    assert_eq!(scalar(&conn, &still), 0);
}

#[test]
fn the_shown_issue_keeps_its_reader_at_the_upgrade() {
    let tree = crate::tests::tempdir("issues-upgrade");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    let file = shown_of_the_run(&conn);
    assert_eq!((works(&conn), spares(&conn)), (1, 3), "the fixture");
    let work = read_by(&conn, 11, &root, file);

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(opens(&conn, 11), on_its_file(work, file));
    assert_eq!(shown(&conn), the_run_as_issues());
    assert_eq!((works(&conn), spares(&conn)), (4, 0));
    let first = scalar(&conn, "SELECT min(id) FROM work");
    assert_eq!(first, work, "the others are new works");
}

/// A library that shows each copy apart has an edition for each, which a reader can be
/// on. Each goes with the file.
#[test]
fn a_reader_of_a_copy_shown_apart_goes_with_their_issue() {
    // The second run's issues are of another series, and so are the first's where an
    // admin filed the volume they were.
    for (run, filed) in [(&RUN[..], false), (&DAREDEVIL, false), (&RUN, true)] {
        let tree = crate::tests::tempdir("issues-upgrade-apart");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let root = comics(&conn, tree.path(), run);
        shows_each_copy(&conn);
        derived(&conn);
        assert_eq!((works(&conn), spares(&conn)), (1, 0), "the fixture");
        for (user, file) in (11..).zip(run) {
            read_by(&conn, user, &root, file);
        }
        if filed {
            an_admin_files(&conn, &file_name(run[0]), "Crossovers");
        }

        reads_issues(&conn, true);
        settled(&mut conn);

        for (user, file) in (11..).zip(run) {
            let work = showing(&conn, &root, file).0;
            assert_eq!(
                opens(&conn, user),
                on_its_file(work, file),
                "filed: {filed}"
            );
        }
        assert_eq!(works(&conn), i64::try_from(run.len()).expect("few"));
    }
}

/// One reader of all four, whose rows on one work go to four.
#[test]
fn a_reader_of_every_copy_keeps_a_place_in_each() {
    let tree = crate::tests::tempdir("issues-upgrade-each");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    shows_each_copy(&conn);
    derived(&conn);
    for file in RUN {
        read_by(&conn, 11, &root, file);
    }

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(opens_by_file(&conn, 11), read_each(&RUN));
}

/// Each copy of a volume shown as an edition of its own.
fn shows_each_copy(conn: &Connection) {
    let comics = scalar(conn, "SELECT id FROM library WHERE name = 'Comics'");
    crate::libraries::set_each_copy_an_edition(conn, comics, true).expect("shows each copy");
}

/// What the rows of the reader `user` open, sorted, whichever works they are on.
fn opens_by_file(conn: &Connection, user: i64) -> Vec<Option<(String, u32)>> {
    let mut read: Vec<_> = opens(conn, user)
        .into_iter()
        .map(|(_, page)| page)
        .collect();
    read.sort();
    read
}

/// [`opens_by_file`] for a reader who [`read_by`] put in each of `files`.
fn read_each(files: &[&str]) -> Vec<Option<(String, u32)>> {
    let mut read: Vec<_> = (files.iter())
        .flat_map(|file| [PLACE, NOTE].map(|page| Some(((*file).to_owned(), page))))
        .collect();
    read.sort();
    read
}

/// A run whose directory is a series only while its files are issues, so that its books
/// change series with the rule as well as volume.
const DAREDEVIL: [&str; 2] = [
    "Daredevil v1 (1964-1998)/Daredevil v1 001 (1964).cbz",
    "Daredevil v1 (1964-1998)/Daredevil v1 002 (1964).cbz",
];

/// Of [`RUN`] the volume changes and of [`DAREDEVIL`] the series too.
#[test]
fn a_file_rewritten_as_it_becomes_an_issue_keeps_its_reader() {
    for run in [&RUN[..], &DAREDEVIL] {
        let tree = crate::tests::tempdir("issues-rewritten-becoming");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let root = comics(&conn, tree.path(), run);
        derived(&conn);
        let name = shown(&conn)[0].0.clone();
        let file = run
            .iter()
            .find(|file| file_name(file) == name)
            .expect("of the run");
        let work = read_by(&conn, 11, &root, file);

        reads_issues(&conn, true);
        rewritten(&conn, &root, file);
        settled(&mut conn);

        assert_eq!(opens(&conn, 11), on_its_file(work, file));
        assert_eq!(works(&conn), i64::try_from(run.len()).expect("few"));
    }
}

/// The one that shows with the rule off, and one that goes behind it.
#[test]
fn a_file_rewritten_as_it_stops_being_an_issue_keeps_its_reader() {
    for run in [&RUN[..], &DAREDEVIL] {
        let shows = {
            let tree = crate::tests::tempdir("issues-which-shows");
            let library = store();
            let conn = library.conn();
            reads_issues(&conn, false);
            let root = comics(&conn, tree.path(), run);
            let first = run[0];
            rewritten(&conn, &root, first);
            derived(&conn);
            assert_eq!(
                shown(&conn)[0].0,
                file_name(first),
                "the fixture: the longest shows"
            );
            first
        };
        let tree = crate::tests::tempdir("issues-rewritten-stopping");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), run);
        derived(&conn);
        let work = read_by(&conn, 11, &root, shows);

        reads_issues(&conn, false);
        rewritten(&conn, &root, shows);
        settled(&mut conn);

        assert_eq!(opens(&conn, 11), on_its_file(work, shows));
        assert_eq!(shown(&conn), [(file_name(shows), stem(shows), None)]);
    }
}

/// A row with a volume an admin set is where they put it, not where an issue was.
#[test]
fn a_row_numbered_by_hand_is_not_an_issues() {
    let tree = crate::tests::tempdir("issues-hand-volume");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN[..1]);
    derived(&conn);
    let work = showing(&conn, &root, RUN[0]).0;
    sql(
        &conn,
        &format!("UPDATE work SET volume_hand = 7, volume = 7 WHERE id = {work}"),
    );

    reads_issues(&conn, true);
    rewritten(&conn, &root, RUN[0]);
    settled(&mut conn);

    let label = format!("SELECT count(*) FROM work WHERE id = {work} AND issue_label IS NULL");
    assert_eq!(scalar(&conn, &label), 1);
}

/// Every file is rewritten as the rule is turned on, so only paths say whose work it was:
/// the file's it showed, not one of the copies'.
#[test]
fn the_work_goes_to_the_file_it_showed() {
    for apart in [false, true] {
        let tree = crate::tests::tempdir("issues-all-rewritten");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let root = comics(&conn, tree.path(), &RUN);
        rewritten(&conn, &root, RUN[3]);
        if apart {
            shows_each_copy(&conn);
        }
        derived(&conn);
        let work = read_by(&conn, 11, &root, RUN[3]);
        assert_eq!(
            showing(&conn, &root, RUN[3]).1,
            "raw",
            "the fixture: it shows"
        );

        reads_issues(&conn, true);
        archives(&root.path, &RUN, REWRITTEN + 1);
        scan::scan_root(&conn, &root).expect("walks it");
        settled(&mut conn);

        assert_eq!(
            opens(&conn, 11),
            on_its_file(work, RUN[3]),
            "apart: {apart}"
        );
    }
}

/// And as it is turned off, the volume's work is that of the file it shows.
#[test]
fn the_volume_has_the_work_of_the_file_it_shows() {
    let tree = crate::tests::tempdir("issues-all-rewritten-off");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    read_by(&conn, 11, &root, RUN[0]);
    let work = read_by(&conn, 12, &root, RUN[3]);

    reads_issues(&conn, false);
    archives(&root.path, &RUN[..3], REWRITTEN);
    archives(&root.path, &RUN[3..], REWRITTEN + 1);
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);

    assert_eq!(opens(&conn, 12), on_its_file(work, RUN[3]));
}

/// A work whose file is gone stands for its reader, and is no copy's.
#[test]
fn a_copy_takes_no_work_of_a_file_that_is_gone() {
    let tree = crate::tests::tempdir("issues-copy-of-a-gone-file");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN[..2]);
    rewritten(&conn, &root, RUN[1]);
    shows_each_copy(&conn);
    derived(&conn);
    let work = read_by(&conn, 11, &root, RUN[1]);
    assert_eq!(
        showing(&conn, &root, RUN[1]).1,
        "raw",
        "the fixture: it shows"
    );

    reads_issues(&conn, true);
    taken(&conn, &root, &RUN[1..2]);
    rewritten(&conn, &root, RUN[0]);
    settled(&mut conn);

    assert_ne!(showing(&conn, &root, RUN[0]).0, work);
    assert_eq!(opens(&conn, 11), on_its_file(work, RUN[1]));
}

/// Nor, as the rule is turned off, does a volume take the work of a file it has aside.
#[test]
fn a_new_volume_takes_no_work_of_an_issue_behind_it() {
    let tree = crate::tests::tempdir("issues-behind-a-new-file");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN[..1]);
    derived(&conn);
    let work = read_by(&conn, 11, &root, RUN[0]);

    reads_issues(&conn, false);
    archives(&root.path, &RUN[1..2], REWRITTEN + 1);
    rewritten(&conn, &root, RUN[0]);
    settled(&mut conn);

    assert_ne!(showing(&conn, &root, RUN[1]).0, work);
    // Behind another it opens nothing, and never that one.
    assert_eq!(opens(&conn, 11), [(work, None), (work, None)]);
}

/// A translation is an edition of its volume, and an issue of its own. It has the volume's
/// work where nothing else does.
#[test]
fn an_issue_has_the_work_it_was_a_translation_on() {
    let tree = crate::tests::tempdir("issues-translation");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    sql(
        &conn,
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key, set_language)
         VALUES (100, 'regex', 'Turkish', 'name', 'tr', 'tr')",
    );
    let turkish = "X-Men Unlimited/X-Men Unlimited v1 033 (Turkish).cbz";
    let root = comics(&conn, tree.path(), &[RUN[0], turkish]);
    derived(&conn);
    assert_eq!(works(&conn), 1, "the fixture");
    let hub = "SELECT count(*) FROM work WHERE hub = 'raw'";
    assert_eq!(
        scalar(&conn, hub),
        1,
        "the fixture: the original is its hub"
    );
    let work = read_by(&conn, 11, &root, turkish);

    reads_issues(&conn, true);
    taken(&conn, &root, &RUN[..1]);
    rewritten(&conn, &root, turkish);
    settled(&mut conn);

    assert_eq!(
        opens(&conn, 11),
        on_its_file(work, turkish),
        "{:?}",
        shown(&conn)
    );
}

/// A new file at the path another left has none of its readers.
#[test]
fn a_new_file_at_an_issues_old_path_takes_no_reader() {
    for on in [true, false] {
        let tree = crate::tests::tempdir("issues-path-taken");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, !on);
        let root = comics(&conn, tree.path(), &RUN[..1]);
        derived(&conn);
        let work = read_by(&conn, 11, &root, RUN[0]);

        reads_issues(&conn, on);
        // At a volume of its own where the rule is off, so neither hides the other.
        let moved = "X-Men Unlimited/X-Men Unlimited v4 036 (1993).cbz";
        std::fs::rename(root.path.join(RUN[0]), root.path.join(moved)).expect("moves it");
        rewritten(&conn, &root, RUN[0]);
        settled(&mut conn);

        assert_eq!(
            opens(&conn, 11),
            on_its_file(work, moved),
            "turned on: {on}"
        );
    }
}

/// A longer copy can show in place of the file a reader is in, whose place then stays on
/// the work. It goes with the file once that is an issue.
#[test]
fn a_reader_whose_file_was_set_aside_goes_with_it() {
    let tree = crate::tests::tempdir("issues-set-aside");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    a_rule_files(&conn, "^Origin", "Origin");
    let issue = "Origin/Origin v1 001 (2001).cbz";
    let volume = "Origin (Collected)/Origin v01.cbz";
    let root = comics(&conn, tree.path(), &[issue]);
    derived(&conn);
    read_by(&conn, 11, &root, issue);
    rewritten(&conn, &root, volume);
    settled(&mut conn);
    assert_eq!(shown(&conn).len(), 1, "the fixture");

    reads_issues(&conn, true);
    settled(&mut conn);

    let work = showing(&conn, &root, issue).0;
    assert_eq!(
        opens(&conn, 11),
        on_its_file(work, issue),
        "{:?}",
        shown(&conn)
    );
}

/// `Wolverine Origins 41` gives a number only beside a certain one.
#[test]
fn a_renumbered_issue_keeps_its_reader() {
    let doubtful = [
        "Wolverine Origins/Wolverine Origins 41.cbz",
        "Wolverine Origins/Wolverine Origins 42.cbz",
    ];
    let certain = "Wolverine Origins/Wolverine Origins 005.cbz";
    for rewrites in [false, true] {
        let tree = crate::tests::tempdir("issues-renumbered");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &doubtful);
        derived(&conn);
        let before = shown(&conn);
        assert_eq!(before[0], (file_name(doubtful[0]), stem(doubtful[0]), None));
        let work = read_by(&conn, 11, &root, doubtful[0]);

        if rewrites {
            rewritten(&conn, &root, doubtful[0]);
        }
        added(&conn, &root, &[certain]);
        settled(&mut conn);

        assert_eq!(opens(&conn, 11), on_its_file(work, doubtful[0]));
        assert_eq!(
            shown(&conn),
            issues(&[
                (certain, "Wolverine Origins #5", "5"),
                (doubtful[0], "Wolverine Origins #41", "41"),
                (doubtful[1], "Wolverine Origins #42", "42"),
            ])
        );
        taken(&conn, &root, &[certain]);
        settled(&mut conn);
        assert_eq!(opens(&conn, 11), on_its_file(work, doubtful[0]));
        assert_eq!(
            shown(&conn)[1..],
            before,
            "its number is a doubtful one again"
        );
    }
}

#[test]
fn variant_covers_keep_their_file_names() {
    let tree = crate::tests::tempdir("issues-variants");
    let library = store();
    let mut conn = library.conn();
    let covers = [
        "Aquaman/Aquaman 012 (2012).cbz",
        "Aquaman/Aquaman 012 (2012) (Variant Cover).cbz",
    ];
    let next = "Aquaman/Aquaman 013 (2012).cbz";
    let root = comics(&conn, tree.path(), &[covers[0], covers[1], next]);
    derived(&conn);
    let kept = covers.map(|file| (file_name(file), stem(file), Some("12".to_owned())));
    let other = issues(&[(next, "Aquaman #13", "13")]);
    let mut both = kept.to_vec();
    both.extend(other.clone());
    both.sort();
    assert_eq!(shown(&conn), both);
    let work = read_by(&conn, 11, &root, covers[0]);

    taken(&conn, &root, &covers[1..]);
    settled(&mut conn);

    let mut alone = issues(&[(covers[0], "Aquaman #12", "12")]);
    alone.extend(other);
    let present: Vec<Shown> = (shown(&conn).into_iter())
        .filter(|(file, ..)| *file != file_name(covers[1]))
        .collect();
    assert_eq!(present, alone);
    assert_eq!(opens(&conn, 11), on_its_file(work, covers[0]));

    added(&conn, &root, &covers[1..]);
    settled(&mut conn);
    assert_eq!(shown(&conn), both, "once both are back");
}

/// The same path in two directories is one book, so its title is no other's.
#[test]
fn one_issue_in_two_directories_has_its_title() {
    let tree = crate::tests::tempdir("issues-two-directories");
    let library = store();
    let conn = library.conn();
    let file = "Aquaman/Aquaman 012 (2012).cbz";
    let files = [file, "Aquaman/Aquaman 013 (2012).cbz"];
    comics_in(&conn, tree.path(), "a", &files);
    comics_in(&conn, tree.path(), "b", &files[..1]);

    derived(&conn);

    let titles: BTreeSet<String> = shown(&conn)
        .into_iter()
        .map(|(_, title, _)| title)
        .collect();
    let expected = ["Aquaman #12", "Aquaman #13"].map(str::to_owned);
    assert_eq!(titles, BTreeSet::from(expected));
}

/// A file under a directory and under another within it is one file.
#[test]
fn an_issue_under_a_directory_within_another_has_its_title() {
    let tree = crate::tests::tempdir("issues-nested-directories");
    let library = store();
    let conn = library.conn();
    let files = [
        "DC/Aquaman/Aquaman 012 (2012).cbz",
        "DC/Aquaman/Aquaman 013 (2012).cbz",
    ];
    comics_in(&conn, tree.path(), "a", &files);
    let within = files.map(|file| file.trim_start_matches("DC/"));
    let of_dc = tree.path().join("a");
    archives(&of_dc.join("DC"), &within, PAGES);
    shelved_in(&conn, &of_dc, "DC", &["DC"], None);

    derived(&conn);

    let expected = [
        (files[0], "Aquaman #12", "12"),
        (files[1], "Aquaman #13", "13"),
    ];
    assert_eq!(shown(&conn), issues(&expected));
}

/// The first of each run, which no year or title tells from the other.
#[test]
fn a_run_joined_by_a_rule_hides_nothing() {
    let tree = crate::tests::tempdir("issues-joined-by-rule");
    let library = store();
    let mut conn = library.conn();
    let files = [
        DAREDEVIL[0],
        DAREDEVIL[1],
        "Daredevil v2 (1998-2009)/Daredevil v2 001 (1998).cbz",
        "Daredevil v2 (1998-2009)/Daredevil v2 002 (1998).cbz",
    ];
    a_rule_files(&conn, "^Daredevil", "Daredevil");
    comics(&conn, tree.path(), &files);

    settled(&mut conn);

    let numbers = ["1", "2", "1", "2"];
    let expected: Vec<Shown> = (files.iter().zip(numbers))
        .map(|(file, number)| (file_name(file), stem(file), Some(number.to_owned())))
        .collect();
    assert_eq!(shown(&conn), expected);
    assert_eq!((works(&conn), spares(&conn)), (4, 0));
    let series: Vec<String> = series(&conn).into_values().collect();
    assert_eq!(series, ["Daredevil"; 4]);
}

/// The volumes of X-Force start again, so each run of them is a series of its own.
#[test]
fn an_issue_beside_a_split_title_keeps_its_directorys_series() {
    let tree = crate::tests::tempdir("issues-beside-split");
    let library = store();
    let mut conn = library.conn();
    let volumes = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v01 (2014).cbz",
    ];
    let issue = "X-Force/X-Force 001 (2002).cbz";
    let root = comics_in(&conn, tree.path(), "a", &[volumes[0], issue]);
    derived(&conn);
    assert_eq!(series(&conn)[&file_name(issue)], "X-Force", "the fixture");
    let work = read_by(&conn, 11, &root, issue);
    comics_in(&conn, tree.path(), "b", &volumes[1..]);

    settled(&mut conn);

    let filed = BTreeMap::from([
        (file_name(volumes[0]), "X-Force (2002)".to_owned()),
        (file_name(volumes[1]), "X-Force (2014)".to_owned()),
        (file_name(issue), "X-Force".to_owned()),
    ]);
    assert_eq!(series(&conn), filed);
    assert_eq!(opens(&conn, 11), on_its_file(work, issue));
}

/// The title and the title a derive gives of the work `id`.
fn titles_of(conn: &Connection, id: i64) -> (String, Option<String>) {
    conn.query_row(
        "SELECT title, title_derived FROM work WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect("reads the titles")
}

#[test]
fn a_hand_title_stands_over_an_issues() {
    let tree = crate::tests::tempdir("issues-hand-title");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    let file = shown_of_the_run(&conn);
    let (work, _) = showing(&conn, &root, file);
    titled(&conn, work, "Follow the Leader");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(
        titles_of(&conn, work),
        (
            "Follow the Leader".to_owned(),
            Some("X-Men Unlimited #32".to_owned())
        ),
        "and the issue's is what clearing it brings back"
    );
}

/// A work with a `taiyaku.json` is titled by that.
#[test]
fn a_document_stands_over_an_issues_title() {
    let tree = crate::tests::tempdir("issues-document-title");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    let file = shown_of_the_run(&conn);
    let (work, _) = showing(&conn, &root, file);
    sql(
        &conn,
        &format!(
            "UPDATE work SET sidecar_path = '/taiyaku.json', title = 'Named', title_derived = 'Named'
              WHERE id = {work}"
        ),
    );

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(
        titles_of(&conn, work),
        ("Named".to_owned(), Some("Named".to_owned()))
    );
}

#[test]
fn a_rules_title_stands_over_an_issues() {
    let tree = crate::tests::tempdir("issues-rule-title");
    let library = store();
    let conn = library.conn();
    sql(
        &conn,
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (100, 'regex', '(?<title>v1 033)', 'name')",
    );
    let mut files = RUN.to_vec();
    // The other cover has the title to itself, the rule having named one of the two.
    files.push("X-Men Unlimited/X-Men Unlimited 033 (Variant).cbz");
    comics(&conn, tree.path(), &files);

    derived(&conn);

    let mut expected = the_run_as_issues();
    expected[1].1 = "v1 033".to_owned();
    expected.insert(
        0,
        issues(&[(files[4], "X-Men Unlimited #33", "33")]).remove(0),
    );
    assert_eq!(shown(&conn), expected);
}

#[test]
fn turning_the_rule_off_gives_the_file_name_back() {
    let tree = crate::tests::tempdir("issues-off-title");
    let library = store();
    let mut conn = library.conn();
    // None has a volume to hide another by, so each stays a book with the rule off.
    let files = ["Batman/Batman 236.cbz", "Batman/Batman 237.cbz"];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    assert_eq!(
        shown(&conn),
        issues(&[
            (files[0], "Batman #236", "236"),
            (files[1], "Batman #237", "237")
        ])
    );
    let work = read_by(&conn, 11, &root, files[0]);

    reads_issues(&conn, false);
    settled(&mut conn);

    assert_eq!(
        shown(&conn),
        files.map(|file| (file_name(file), stem(file), None))
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM work WHERE coalesce(issue_label, issue_title) IS NOT NULL"
        ),
        0
    );
    assert_eq!(opens(&conn, 11), on_its_file(work, files[0]));
}

/// A reader of every issue has a place on each, and the rule off leaves one book.
/// Nothing the store holds of the others goes with them.
#[test]
fn the_rule_off_and_on_again_keeps_every_reader() {
    for apart in [false, true] {
        let tree = crate::tests::tempdir("issues-off-on");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN);
        if apart {
            shows_each_copy(&conn);
        }
        derived(&conn);
        for file in RUN {
            read_by(&conn, 11, &root, file);
        }
        read_by(&conn, 12, &root, RUN[1]);
        read_by(&conn, 13, &root, RUN[3]);
        let hand = showing(&conn, &root, RUN[2]).0;
        titled(&conn, hand, "The Third");

        reads_issues(&conn, false);
        settled(&mut conn);
        if !apart {
            assert_eq!(shown(&conn).len(), 1, "one hides the others");
        }
        reads_issues(&conn, true);
        settled(&mut conn);

        assert_eq!(opens_by_file(&conn, 11), read_each(&RUN), "apart: {apart}");
        assert_eq!(
            opens_by_file(&conn, 12),
            read_each(&RUN[1..2]),
            "apart: {apart}"
        );
        assert_eq!(
            opens_by_file(&conn, 13),
            read_each(&RUN[3..]),
            "apart: {apart}"
        );
        let mut expected = the_run_as_issues();
        expected[2].1 = "The Third".to_owned();
        assert_eq!(shown(&conn), expected, "apart: {apart}");
    }
}

/// A hidden issue has no edition that names its file, so once that is rewritten too
/// only what was put away does.
#[test]
fn a_hidden_issue_rewritten_as_it_shows_again_keeps_its_reader() {
    let tree = crate::tests::tempdir("issues-hidden-rewritten");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    read_by(&conn, 11, &root, RUN[1]);
    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(
        shown(&conn)[0].0,
        file_name(RUN[0]),
        "the fixture: another shows"
    );

    reads_issues(&conn, true);
    rewritten(&conn, &root, RUN[1]);
    settled(&mut conn);

    let work = showing(&conn, &root, RUN[1]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, RUN[1]));
}

/// With the rule off, `(c2)` reads as a chapter's number, so the file is in the
/// series' entry for those.
#[test]
fn a_reader_of_an_issue_read_as_a_chapter_goes_with_it() {
    let files = [
        "Batman/Batman 237.cbz",
        "Batman/Batman 239 (c2).cbz",
        "Batman/Batman c010.cbz",
    ];
    for rewrites in [false, true] {
        let tree = crate::tests::tempdir("issues-from-an-entry");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let root = comics(&conn, tree.path(), &files);
        derived(&conn);
        let entry = read_by(&conn, 11, &root, files[1]);
        assert_eq!(
            scalar(&conn, "SELECT id FROM work WHERE chapter_entry = 1"),
            entry,
            "the fixture"
        );

        reads_issues(&conn, true);
        if rewrites {
            rewritten(&conn, &root, files[1]);
        }
        settled(&mut conn);

        let work = showing(&conn, &root, files[1]).0;
        assert_eq!(
            opens(&conn, 11),
            on_its_file(work, files[1]),
            "rewritten: {rewrites}"
        );
        assert_ne!(work, entry, "which has its chapter still");
    }
}

/// The annuals of a run have no volume and no number, and go behind it as its issues do.
#[test]
fn a_book_of_a_run_with_no_number_keeps_its_reader_too() {
    let files = [
        "Fantastic Four/Fantastic Four v3 001 (1998).cbz",
        "Fantastic Four/Fantastic Four v3 Annual 1999.cbz",
        "Fantastic Four/Fantastic Four v3 Annual 2000.cbz",
    ];
    for (apart, rewrites) in [(false, false), (false, true), (true, false), (true, true)] {
        let tree = crate::tests::tempdir("issues-off-on-annuals");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &files);
        if apart {
            shows_each_copy(&conn);
        }
        derived(&conn);
        assert_eq!(
            shown(&conn)[1..],
            [1, 2].map(|at| (file_name(files[at]), stem(files[at]), None))
        );
        for (user, file) in (11..).zip(files) {
            read_by(&conn, user, &root, file);
        }

        reads_issues(&conn, false);
        settled(&mut conn);
        for (user, file) in (11..).zip(files) {
            let opened = opens(&conn, user).into_iter().map(|(_, page)| page);
            // Behind another it opens nothing, and never that one.
            assert!(
                opened.clone().flatten().all(|(path, _)| path == file),
                "apart: {apart}, {file}: {opened:?}"
            );
            assert!(
                !apart || opened.clone().all(|page| page.is_some()),
                "{file}"
            );
        }
        reads_issues(&conn, true);
        if rewrites {
            rewritten(&conn, &root, files[2]);
        }
        settled(&mut conn);

        for (user, file) in (11..).zip(files) {
            let work = showing(&conn, &root, file).0;
            assert_eq!(
                opens(&conn, user),
                on_its_file(work, file),
                "apart: {apart}, rewritten: {rewrites}"
            );
        }
    }
}

/// Two files make the entry's edition, which is no issue's own.
#[test]
fn an_issue_read_as_a_chapter_shows_once() {
    let tree = crate::tests::tempdir("issues-into-an-entry");
    let library = store();
    let mut conn = library.conn();
    let files = ["Batman/Batman 238 (c2).cbz", "Batman/Batman 239 (c2).cbz"];
    comics(&conn, tree.path(), &files);
    derived(&conn);

    reads_issues(&conn, false);
    settled(&mut conn);

    let names: Vec<String> = shown(&conn).into_iter().map(|book| book.0).collect();
    assert_eq!(names, files.map(file_name));
}

/// Their place names the bytes the file had then, which nothing holds now.
#[test]
fn a_reader_from_before_a_rewrite_goes_with_their_file() {
    let tree = crate::tests::tempdir("issues-rewritten-before");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    shows_each_copy(&conn);
    derived(&conn);
    read_by(&conn, 11, &root, RUN[1]);
    archives(&root.path, &RUN[..1], REWRITTEN + 1);
    rewritten(&conn, &root, RUN[1]);
    settled(&mut conn);

    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(
        showing(&conn, &root, RUN[0]).1,
        "raw",
        "the fixture: another's work"
    );

    let work = showing(&conn, &root, RUN[1]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, RUN[1]));
}

/// Each thing a person can put on a work keeps it, whichever of them it is.
#[test]
fn a_work_holding_anything_of_a_persons_is_known() {
    let put = [
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, 1, 'raw', 3)",
        "INSERT INTO reading_direction_work (user_id, target_id, direction, revision)
         VALUES (1, 1, 'rtl', 1)",
        "INSERT INTO truth_page (work_id, edition, page) VALUES (1, 'raw', 0)",
        "INSERT INTO tag (id, name) VALUES (1, 'read twice');
         INSERT INTO work_tag (work_id, tag_id) VALUES (1, 1)",
        "INSERT INTO collection (id, name) VALUES (1, 'Best of');
         INSERT INTO collection_item (collection_id, ordinal, work_id) VALUES (1, 1, 1)",
        "UPDATE work SET title_hand = 'x'",
        "UPDATE work SET volume_hand = 2",
        "UPDATE work SET series_id_hand = series_id",
        "UPDATE work SET custom_cover_sha256 = 'x'",
        "UPDATE edition SET label_hand = 'x'",
        "UPDATE edition SET kind_hand = 'official'",
        "UPDATE edition SET language_hand = 'fr'",
        "UPDATE edition SET custom_cover_sha256 = 'x'",
        "INSERT INTO person (id, name) VALUES (1, 'A Writer');
         INSERT INTO credit (person_id, role, edition_id) SELECT 1, 'author', id FROM edition",
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'credit', 4 FROM edition",
        "UPDATE member SET chapter_declared = 7, chapter_source = 'hand'",
        "INSERT INTO alignment (work_id, from_key, to_key, by) VALUES (1, 'raw', 'en', 'hand')",
        "INSERT INTO alignment (id, work_id, from_key, to_key, by)
         VALUES (1, 1, 'raw', 'en', 'solver');
         INSERT INTO run (alignment_id, ordinal, a_start_page, a_end_page, by)
         VALUES (1, 0, 0, 1, 'hand')",
    ];
    let tree = crate::tests::tempdir("issues-of-a-persons");
    let library = store();
    let conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN[..1]);
    derived(&conn);
    sql(
        &conn,
        "INSERT OR IGNORE INTO user (id, name, password_hash) VALUES (1, 'a reader', '')",
    );
    let holds = || super::holds_a_persons(&conn, 1).expect("reads the work");
    assert!(!holds(), "the fixture");
    sql(
        &conn,
        "SAVEPOINT put;
         INSERT INTO alignment (work_id, from_key, to_key, by) VALUES (1, 'raw', 'en', 'solver')",
    );
    assert!(!holds(), "an alignment no person made");
    sql(&conn, "ROLLBACK TO put; RELEASE put");
    for statement in put {
        conn.execute_batch("SAVEPOINT put").expect("opens it");
        conn.execute_batch(statement).expect(statement);
        assert!(holds(), "{statement}");
        conn.execute_batch("ROLLBACK TO put; RELEASE put")
            .expect("undoes it");
    }
    read_by(&conn, 11, &root, RUN[0]);
    sql(&conn, "DELETE FROM progress");
    assert!(holds(), "a note");
}

/// Everything a person can set on an issue's edition is on its file's again once the
/// rule is back on, as is their place, whatever became of the file meanwhile. A page
/// marked as credits is of the bytes it was marked on.
#[test]
fn what_a_person_set_on_a_hidden_issue_comes_back() {
    let old = RUN[1];
    let new = "X-Men Unlimited/X-Men Unlimited v1 033.cbz";
    let set = [
        (
            "UPDATE edition SET label_hand = 'x', label = 'x'",
            "e.label_hand = 'x' AND e.label = 'x'",
        ),
        (
            "UPDATE edition SET kind_hand = 'fan', kind = 'fan'",
            "e.kind_hand = 'fan' AND e.kind = 'fan'",
        ),
        (
            "UPDATE edition SET language_hand = 'fr', language = 'fr'",
            "e.language_hand = 'fr' AND e.language = 'fr'",
        ),
        (
            "UPDATE edition SET custom_cover_sha256 = 'x'",
            "e.custom_cover_sha256 = 'x'",
        ),
        (
            "INSERT OR IGNORE INTO person (id, name) VALUES (1, 'A Writer');
             INSERT INTO credit (person_id, role, edition_id) SELECT 1, 'author', id FROM edition",
            "(SELECT group_concat(role) FROM credit WHERE edition_id = e.id) = 'author'",
        ),
        (
            "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'credit', 4 FROM edition",
            "(SELECT group_concat(page) FROM page_flag
               WHERE edition_id = e.id AND kind = 'credit') = '4'",
        ),
        (
            "UPDATE member SET chapter_declared = 7, chapter_source = 'hand'",
            "m.chapter_declared = 7 AND m.chapter_source = 'hand'",
        ),
    ];
    for (at, (statement, stands)) in set.into_iter().enumerate() {
        // A file with fewer pages stays behind another, and one with more is shown.
        for (file, pages) in [
            (old, None),
            (old, Some(4)),
            (old, Some(REWRITTEN)),
            (new, None),
        ] {
            if pages.is_some() && at > 4 {
                continue;
            }
            let tree = crate::tests::tempdir("issues-hand-set");
            let library = store();
            let mut conn = library.conn();
            let root = comics(&conn, tree.path(), &RUN);
            derived(&conn);
            let (work, _) = showing(&conn, &root, old);
            let on_it = statement
                .replace(
                    "FROM edition",
                    &format!("FROM edition WHERE work_id = {work}"),
                )
                .replace(
                    "= 'x', label = 'x'",
                    &format!("= 'x', label = 'x' WHERE work_id = {work}"),
                );
            let only = match statement {
                _ if on_it != statement => on_it,
                _ if statement.contains("member") => format!(
                    "{statement} WHERE edition_id = (SELECT id FROM edition WHERE work_id = {work})"
                ),
                _ => format!("{statement} WHERE work_id = {work}"),
            };
            sql(&conn, &only);
            read_by(&conn, 11, &root, old);

            reads_issues(&conn, false);
            settled(&mut conn);
            assert_eq!(
                scalar(
                    &conn,
                    &format!("SELECT count(*) FROM edition WHERE work_id = {work}")
                ),
                0,
                "the fixture: another shows"
            );
            if file != old {
                renamed(&conn, &root, old, file);
            }
            if let Some(pages) = pages {
                archives(&root.path, &[old], pages);
                scan::scan_root(&conn, &root).expect("walks it");
            }
            settled(&mut conn);
            reads_issues(&conn, true);
            settled(&mut conn);

            let case = format!("{statement}, {file}, {pages:?}");
            assert_eq!(opens(&conn, 11), on_its_file(work, file), "{case}");
            let kept = format!(
                "SELECT count(*) FROM edition e JOIN member m ON m.edition_id = e.id
                  WHERE e.work_id = {work} AND {stands}"
            );
            assert_eq!(scalar(&conn, &kept), 1, "{case}");
            assert_eq!(works(&conn), 4, "{case}");
        }
    }
}

/// A value alone keeps the issue, with nobody reading it.
#[test]
fn a_hand_set_value_alone_keeps_a_hidden_issue() {
    let tree = crate::tests::tempdir("issues-hand-set-alone");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    let (work, _) = showing(&conn, &root, RUN[1]);
    sql(
        &conn,
        &format!("UPDATE edition SET label_hand = 'x', label = 'x' WHERE work_id = {work}"),
    );

    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(works(&conn), 2, "the shown one and this");
    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(showing(&conn, &root, RUN[1]).0, work);
    assert_eq!(
        scalar(&conn, "SELECT work_id FROM edition WHERE label = 'x'"),
        work
    );
}

/// A hidden issue stands for its reader alone, and goes once they have cleared it.
#[test]
fn a_hidden_issue_goes_once_nobody_reads_it() {
    let tree = crate::tests::tempdir("issues-hidden-forgotten");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    let work = read_by(&conn, 11, &root, RUN[1]);
    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(works(&conn), 2, "the fixture");

    sql(&conn, "DELETE FROM progress; DELETE FROM note");
    settled(&mut conn);

    let left = format!("SELECT count(*) FROM work WHERE id = {work}");
    assert_eq!((scalar(&conn, &left), works(&conn)), (0, 1));
}

/// A run's last numbered issue gone, its annuals are volumes 3 of one series. The one
/// behind opens nothing for its reader until an issue is back, and never the other.
#[test]
fn an_annual_left_with_no_issue_beside_it_keeps_its_reader() {
    let issue = "Fantastic Four/Fantastic Four v3 001 (1998).cbz";
    let annuals = [
        "Fantastic Four/Fantastic Four v3 Annual 1999.cbz",
        "Fantastic Four/Fantastic Four v3 Annual 2000.cbz",
    ];
    // Gone, or a file whose name gives no number now.
    for renames in [false, true] {
        let tree = crate::tests::tempdir("issues-annuals-alone");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &[&[issue], &annuals[..]].concat());
        derived(&conn);
        for (user, file) in (11..).zip(annuals) {
            read_by(&conn, user, &root, file);
        }

        if renames {
            renamed(
                &conn,
                &root,
                issue,
                "Elsewhere/Fantastic Four Sketchbook.cbz",
            );
        } else {
            taken(&conn, &root, &[issue]);
        }
        settled(&mut conn);
        let shows: Vec<bool> = (11..)
            .zip(annuals)
            .map(|(user, file)| {
                let opened = opens(&conn, user);
                let own = opened == on_its_file(opened[0].0, file);
                assert!(
                    own || opened.iter().all(|(_, page)| page.is_none()),
                    "{opened:?}"
                );
                own
            })
            .collect();
        assert_eq!(shows, [true, false], "the fixture: one hides the other");

        added(&conn, &root, &[issue]);
        settled(&mut conn);
        for (user, file) in (11..).zip(annuals) {
            let work = showing(&conn, &root, file).0;
            assert_eq!(opens(&conn, user), on_its_file(work, file));
        }
    }
}

/// A book of a series with no issue is no other book of a run: once a rule numbers it,
/// it is a copy of the volume, and its reader goes there with it.
#[test]
fn a_book_beside_no_issue_goes_into_the_volume_with_its_reader() {
    let tree = crate::tests::tempdir("issues-none-beside");
    let library = store();
    let mut conn = library.conn();
    let files = ["Foo/Foo v01.cbz", "Foo/Foo Special x1.cbz"];
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[0]);
    derived(&conn);
    read_by(&conn, 11, &root, files[1]);
    assert_eq!(works(&conn), 2, "the fixture");

    sql(
        &conn,
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (100, 'regex', 'Special x(?<volume>[0-9]+)', 'name')",
    );
    settled(&mut conn);

    let (volume, _) = showing(&conn, &root, files[0]);
    assert_eq!((works(&conn), spares(&conn)), (1, 1), "the fixture");
    assert_eq!(opens(&conn, 11), on_its_file(volume, files[0]));
}

/// Each file on two works that list it, by its path or its bytes, which no derive from
/// scratch leaves.
fn listed_twice(conn: &Connection) -> Vec<String> {
    conn.prepare(
        "SELECT DISTINCT a.path FROM member a JOIN edition ae ON ae.id = a.edition_id
           JOIN member b ON b.path = a.path OR b.sha256 = a.sha256
           JOIN edition be ON be.id = b.edition_id
          WHERE ae.work_id <> be.work_id ORDER BY 1",
    )
    .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
    .expect("reads the works")
}

/// The chapter's bytes are new, so the entry has not the issue's file but its path.
#[test]
fn an_issue_rewritten_as_it_is_read_as_a_chapter_shows_once() {
    for reads in [false, true] {
        let tree = crate::tests::tempdir("issues-into-an-entry-rewritten");
        let library = store();
        let mut conn = library.conn();
        let files = ["Batman/Batman 238 (c2).cbz", "Batman/Batman 239 (c2).cbz"];
        let root = comics(&conn, tree.path(), &files);
        derived(&conn);
        if reads {
            read_by(&conn, 11, &root, files[1]);
        }

        reads_issues(&conn, false);
        rewritten(&conn, &root, files[1]);
        settled(&mut conn);

        let names: Vec<String> = shown(&conn).into_iter().map(|book| book.0).collect();
        assert_eq!(names, files.map(file_name), "read: {reads}");
        assert_eq!(listed_twice(&conn), Vec::<String>::new());
        let (entry, _) = showing(&conn, &root, files[1]);
        assert_eq!(works(&conn), 1, "the entry");
        if reads {
            assert_eq!(opens(&conn, 11), on_its_file(entry, files[1]));
        }

        reads_issues(&conn, true);
        settled(&mut conn);
        assert_eq!(shown(&conn).len(), 2);
        if reads {
            // The entry's earlier chapter counts as read, as when any chapter leaves it.
            let work = showing(&conn, &root, files[1]).0;
            let mut opened = opens(&conn, 11);
            opened.retain(|(at, _)| *at == work);
            assert_eq!(opened, on_its_file(work, files[1]));
        }
    }
}

/// The volume has the issue's bytes behind another, under a path the issue never had.
#[test]
fn an_issue_renamed_as_it_goes_behind_a_volume_shows_no_more() {
    for reads in [false, true] {
        let tree = crate::tests::tempdir("issues-renamed-hidden");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN);
        derived(&conn);
        let moved = |file: &str| file.replace(" (1993)", "");
        if reads {
            read_by(&conn, 11, &root, RUN[1]);
        }

        reads_issues(&conn, false);
        for file in &RUN[1..] {
            renamed(&conn, &root, file, &moved(file));
        }
        settled(&mut conn);

        assert_eq!(shown(&conn), [(file_name(RUN[0]), stem(RUN[0]), None)]);
        assert_eq!(
            works(&conn),
            1 + i64::from(reads),
            "nobody reads the others"
        );
        if reads {
            assert!(opens(&conn, 11).iter().all(|(_, page)| page.is_none()));
        }

        reads_issues(&conn, true);
        settled(&mut conn);
        assert_eq!(works(&conn), 4);
        if reads {
            let file = moved(RUN[1]);
            let work = showing(&conn, &root, &file).0;
            assert_eq!(opens(&conn, 11), on_its_file(work, &file));
        }
    }
}

/// The copies of a volume, shown apart, are issues of a run as the rule goes on. One of
/// them has left its path in that scan, so only its bytes say which issue it is.
#[test]
fn a_copy_that_is_an_issue_under_another_name_leaves_its_volume() {
    let files = [
        "X-Force/X-Force v1 001 (1991).cbz",
        "X-Force/X-Force v1 002 (1991).cbz",
    ];
    let new = "X-Force/X-Force 001 (2002).cbz";
    // The volume's work goes to the other copy, or to none, as that is gone.
    for takes in [false, true] {
        let tree = crate::tests::tempdir("issues-out-of-a-volume");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let root = comics(&conn, tree.path(), &files);
        rewritten(&conn, &root, files[1]);
        shows_each_copy(&conn);
        derived(&conn);
        let volume = read_by(&conn, 11, &root, files[0]);
        assert_eq!(read_by(&conn, 12, &root, files[1]), volume, "the fixture");

        reads_issues(&conn, true);
        renamed(&conn, &root, files[0], new);
        if takes {
            taken(&conn, &root, &files[1..]);
        }
        settled(&mut conn);

        assert_eq!(listed_twice(&conn), Vec::<String>::new(), "gone: {takes}");
        let work = showing(&conn, &root, new).0;
        assert_eq!(opens(&conn, 11), on_its_file(work, new), "gone: {takes}");
        assert_eq!(opens(&conn, 12), on_its_file(volume, files[1]));
    }
}

/// A volume's work goes to a book of the run, and the copy it had is another volume now.
#[test]
fn a_copy_that_is_another_volume_leaves_the_book_that_was_its_volume() {
    let files = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v01 (2014).cbz",
        "X-Force/X-Force v1 002 (1991).cbz",
    ];
    let new = "X-Force/X-Force v02 (2003).cbz";
    let tree = crate::tests::tempdir("issues-copy-of-another-volume");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[0]);
    shows_each_copy(&conn);
    derived(&conn);
    read_by(&conn, 11, &root, files[1]);

    reads_issues(&conn, true);
    renamed(&conn, &root, files[1], new);
    settled(&mut conn);

    assert_eq!(listed_twice(&conn), Vec::<String>::new());
    let work = showing(&conn, &root, new).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, new));
}

/// A book of a run has a copy beside it from when it was a volume, whose file is gone.
/// With the rule off again its own file, rewritten, is on another work.
#[test]
fn a_book_that_was_a_volume_leaves_the_copy_a_reader_waits_on() {
    let files = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v1 001 (1991).cbz",
        "X-Force/X-Force v1 002 (1991).cbz",
    ];
    let tree = crate::tests::tempdir("issues-left-a-copy");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[0]);
    shows_each_copy(&conn);
    derived(&conn);
    let volume = read_by(&conn, 11, &root, files[1]);
    reads_issues(&conn, true);
    taken(&conn, &root, &files[1..2]);
    settled(&mut conn);
    let (book, key) = showing(&conn, &root, files[0]);
    assert_eq!(book, volume, "the fixture");
    sql(
        &conn,
        &format!(
            "UPDATE edition SET label_hand = 'x', label = 'x'
              WHERE work_id = {book} AND key = '{key}'"
        ),
    );
    read_by(&conn, 12, &root, files[0]);
    read_by(&conn, 13, &root, files[2]);

    reads_issues(&conn, false);
    archives(&root.path, &files[..1], REWRITTEN + 1);
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);

    assert_eq!(listed_twice(&conn), Vec::<String>::new());
    assert_eq!(opens(&conn, 11), on_its_file(volume, files[1]));
    for (user, file) in [(12, files[0]), (13, files[2])] {
        let work = showing(&conn, &root, file).0;
        assert_eq!(opens(&conn, user), on_its_file(work, file));
    }

    reads_issues(&conn, true);
    settled(&mut conn);
    let label =
        "SELECT m.path FROM edition e JOIN member m ON m.edition_id = e.id WHERE e.label = 'x'";
    let labelled: String = conn.query_row(label, [], |r| r.get(0)).expect("it is back");
    assert_eq!(file_name(&labelled), file_name(files[0]));
}

/// A reader's row can name bytes their book no longer has. The book's edition says which
/// file it is on all the same, as that is rewritten once more and shows for its volume.
#[test]
fn a_reader_of_a_book_rewritten_twice_goes_into_the_volume_with_it() {
    let files = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v1 001 (1991).cbz",
    ];
    let tree = crate::tests::tempdir("issues-rewritten-twice");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    read_by(&conn, 11, &root, files[0]);
    rewritten(&conn, &root, files[0]);
    settled(&mut conn);

    reads_issues(&conn, false);
    archives(&root.path, &files[..1], REWRITTEN + 1);
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);

    let work = showing(&conn, &root, files[0]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, files[0]));
}

/// Nothing but its series says that a book with no number was of a run, once its last
/// issue goes in the scan that rewrites the book.
#[test]
fn an_annual_rewritten_as_its_last_issue_goes_keeps_its_reader() {
    let files = [
        "Fantastic Four/Fantastic Four v3 001 (1998).cbz",
        "Fantastic Four/Fantastic Four v3 Annual 1999.cbz",
    ];
    let tree = crate::tests::tempdir("issues-annual-rewritten");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    read_by(&conn, 11, &root, files[1]);
    rewritten(&conn, &root, files[1]);
    settled(&mut conn);

    reads_issues(&conn, false);
    archives(&root.path, &files[1..], REWRITTEN + 1);
    taken(&conn, &root, &files[..1]);
    settled(&mut conn);

    let work = showing(&conn, &root, files[1]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, files[1]));
}

/// The reader's row names bytes no book has, and their work has no edition to say which
/// file it was on but the one put away.
#[test]
fn a_hidden_book_rewritten_as_the_rule_goes_off_again_keeps_its_reader() {
    let files = [
        "X-Force/X-Force v01 (2002).cbz",
        "X-Force/X-Force v01 (2014).cbz",
        "X-Force/X-Force v1 002 (1991).cbz",
    ];
    let tree = crate::tests::tempdir("issues-hidden-off-again");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[0]);
    derived(&conn);
    read_by(&conn, 11, &root, files[1]);
    reads_issues(&conn, false);
    taken(&conn, &root, &files[2..]);
    settled(&mut conn);
    reads_issues(&conn, true);
    settled(&mut conn);
    assert!(
        opens(&conn, 11).iter().all(|(_, page)| page.is_none()),
        "the fixture: no issue is left, so both are the volume"
    );

    reads_issues(&conn, false);
    archives(&root.path, &files[1..2], REWRITTEN + 1);
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);

    let work = showing(&conn, &root, files[1]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, files[1]));
}

/// The one book put away has no number, and no file is an issue as it shows again.
#[test]
fn a_hidden_annual_rewritten_with_no_issue_left_keeps_its_reader() {
    let files = [
        "Fantastic Four/Fantastic Four v3 001 (1998).cbz",
        "Fantastic Four/Fantastic Four v3 Annual 1999.cbz",
        "Fantastic Four/Fantastic Four v3 Annual 2000.cbz",
    ];
    let tree = crate::tests::tempdir("issues-annual-put-away");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    read_by(&conn, 11, &root, files[2]);
    reads_issues(&conn, false);
    taken(&conn, &root, &files[..1]);
    settled(&mut conn);
    assert!(
        opens(&conn, 11).iter().all(|(_, page)| page.is_none()),
        "the fixture: the other shows"
    );

    rewritten(&conn, &root, files[2]);
    settled(&mut conn);

    let work = showing(&conn, &root, files[2]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, files[2]));
}

/// One hidden issue's file is at the path of another's, gone, once they are issues again.
/// Its bytes say which it is, and the gone one's reader opens no other book.
#[test]
fn a_hidden_issue_moved_to_anothers_path_has_its_own_work() {
    let tree = crate::tests::tempdir("issues-hidden-moved");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    read_by(&conn, 11, &root, RUN[1]);
    let moves = read_by(&conn, 12, &root, RUN[2]);
    reads_issues(&conn, false);
    settled(&mut conn);

    reads_issues(&conn, true);
    taken(&conn, &root, &RUN[1..2]);
    renamed(&conn, &root, RUN[2], RUN[1]);
    settled(&mut conn);

    assert_eq!(showing(&conn, &root, RUN[1]).0, moves);
    assert_eq!(opens(&conn, 12), on_its_file(moves, RUN[1]));
    assert!(opens(&conn, 11).iter().all(|(_, page)| page.is_none()));
}

/// A place of a hidden issue waits while the key of its file's chapter has another place
/// of its reader's. It lands in the update that takes that one along with its own file,
/// where the issue's note already is.
#[test]
fn a_hidden_issues_place_lands_as_another_place_leaves_its_seat() {
    let [issue, chapter] = ["Batman/Batman 237 (c1).cbz", "Batman/Batman c010.cbz"];
    let tree = crate::tests::tempdir("issues-seat-freed");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &[issue]);
    let other = comics_in(&conn, tree.path(), "more", &[chapter]);
    derived(&conn);
    let hidden = read_by(&conn, 11, &root, issue);
    let entry = read_by(&conn, 11, &other, chapter);
    reads_issues(&conn, false);
    settled(&mut conn);
    assert!(
        opens(&conn, 11).contains(&(hidden, None)),
        "the fixture: the place waits"
    );
    let shown = [(&root, issue), (&other, chapter)];
    let raw = (entry, "raw".to_owned());
    assert_eq!(
        shown.map(|(root, file)| showing(&conn, root, file)),
        [raw.clone(), raw.clone()],
        "the fixture"
    );

    keyed(&conn, &other, Some("en"));
    let report = derived(&conn);

    assert_eq!(
        shown.map(|(root, file)| showing(&conn, root, file)),
        [raw, (entry, "en".to_owned())],
        "the fixture"
    );
    assert_eq!(opens_by_file(&conn, 11), read_each(&[issue, chapter]));
    assert_eq!((report.moved_positions, report.moved_notes), (2, 1));
    let (commits, _) = commits_during(&mut conn, derived);
    assert_eq!(commits, 0, "a second update changes nothing");
    assert_eq!(opens_by_file(&conn, 11), read_each(&[issue, chapter]));
}

/// A comic renamed to one whose `(c3)` reads as a chapter's number, in a directory of
/// another key, and back. With the rule off it goes to the series' chapter entry and
/// with it on to an issue, and the rule can be turned as the file is renamed back.
#[test]
fn a_reader_goes_with_a_comic_renamed_to_a_chapter_and_back() {
    let [comic, chapter] = ["Batman/Batman 237.cbz", "Batman/Batman 240 (c3).cbz"];
    let another = "Batman/Batman c010.cbz";
    for (on, on_the_way_back) in [(false, false), (false, true), (true, true), (true, false)] {
        let tree = crate::tests::tempdir("issues-to-an-entry-and-back");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, on);
        let root = comics(&conn, tree.path(), &[comic, "Batman/Batman 236.cbz"]);
        let other = comics_in(&conn, tree.path(), "more", &[another]);
        let other = keyed(&conn, &other, Some("en"));
        derived(&conn);
        read_by(&conn, 11, &root, comic);
        read_by(&conn, 12, &other, another);

        for ((from, was), (onto, is), rule) in [
            ((&root, comic), (&other, chapter), on),
            ((&other, chapter), (&root, comic), on_the_way_back),
        ] {
            reads_issues(&conn, rule);
            std::fs::rename(from.path.join(was), onto.path.join(is)).expect("moves the file");
            for root in [&root, &other] {
                scan::scan_root(&conn, root).expect("walks it");
            }
            for update in 1..=2 {
                let (commits, _) = commits_during(&mut conn, derived);

                let when = format!("{is}, on: {on}, then {on_the_way_back}, update {update}");
                assert!(update == 1 || commits == 0, "{when}");
                assert_eq!(opens_by_file(&conn, 11), read_each(&[is]), "{when}");
                assert_eq!(opens_by_file(&conn, 12), read_each(&[another]), "{when}");
            }
            let on_an_entry = scalar(
                &conn,
                "SELECT w.chapter_entry FROM progress p JOIN work w ON w.id = p.work_id
                  WHERE p.user_id = 11",
            );
            let is_a_chapter = is == chapter && !rule;
            assert_eq!(on_an_entry, i64::from(is_a_chapter), "the fixture: {is}");
        }
    }
}

/// With each copy an edition of its own no file is hidden as the rule goes off, so every
/// place and note opens its own file after each update, not only once the rule is on again.
#[test]
fn the_rule_off_and_on_again_beside_copies_apart_hides_no_place() {
    for before in [true, false] {
        let tree = crate::tests::tempdir("issues-off-on-apart");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN);
        if before {
            shows_each_copy(&conn);
        }
        derived(&conn);
        for (user, file) in (11..).zip(RUN) {
            read_by(&conn, user, &root, file);
            read_by(&conn, 20, &root, file);
        }

        for on in [false, true, false, true] {
            reads_issues(&conn, on);
            shows_each_copy(&conn);
            for update in 1..=2 {
                let (commits, _) = commits_during(&mut conn, derived);

                let when = format!("apart before: {before}, on: {on}, update {update}");
                assert!(update == 1 || commits == 0, "{when}");
                for (user, file) in (11..).zip(RUN) {
                    assert_eq!(opens_by_file(&conn, user), read_each(&[file]), "{when}");
                }
                assert_eq!(opens_by_file(&conn, 20), read_each(&RUN), "{when}");
            }
        }
        assert_eq!(shown(&conn), the_run_as_issues());
    }
}

/// The issue keeps its work, so a directory of the same key moves no row, and one of
/// another key each row once, in this library or another.
#[test]
fn a_reader_goes_once_with_an_issue_moved_to_another_directory() {
    let on = |conn: &Connection, user: i64| -> Vec<(i64, String)> {
        conn.prepare(
            "SELECT work_id, edition FROM progress WHERE user_id = ?1
             UNION ALL SELECT work_id, edition FROM note WHERE user_id = ?1",
        )
        .and_then(|mut stmt| {
            stmt.query_map([user], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads where the rows are")
    };
    for (name, key) in [
        ("Comics", None),
        ("Comics", Some("en")),
        ("Crossovers", None),
        ("Crossovers", Some("en")),
    ] {
        let tree = crate::tests::tempdir("issues-moved-away");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN);
        archives(&tree.path().join("more"), &["Batman/Batman 237.cbz"], PAGES);
        let other = shelved_in(&conn, tree.path(), "more", &[name], key);
        derived(&conn);
        let work = read_by(&conn, 11, &root, RUN[1]);
        let stays = read_by(&conn, 12, &root, RUN[2]);
        let rekeys = key.is_some();

        for (from, onto, key) in [(&root, &other, key), (&other, &root, None)] {
            let to = onto.path.join(RUN[1]);
            std::fs::create_dir_all(to.parent().expect("in a directory")).expect("makes it");
            std::fs::rename(from.path.join(RUN[1]), to).expect("moves the file");
            for root in [&root, &other] {
                scan::scan_root(&conn, root).expect("walks it");
            }

            let report = derived(&conn);

            let when = format!("{name}, {key:?}");
            let shown = (work, key.unwrap_or("raw").to_owned());
            assert_eq!(showing(&conn, onto, RUN[1]), shown, "{when}: the fixture");
            let moved = usize::from(rekeys);
            assert_eq!(
                (report.moved_positions, report.moved_notes),
                (moved, moved),
                "{when}"
            );
            let (commits, _) = commits_during(&mut conn, derived);
            assert_eq!(commits, 0, "{when}: a second update changes nothing");
            assert_eq!(on(&conn, 11), [shown.clone(), shown], "{when}");
            assert_eq!(opens(&conn, 11), on_its_file(work, RUN[1]), "{when}");
            assert_eq!(opens(&conn, 12), on_its_file(stays, RUN[2]), "{when}");
        }
    }
}

/// All that a person can set on edition `key` of `work`, set to `name` where it is text.
fn set_on_the_edition(conn: &Connection, (work, key): &(i64, String), name: &str) {
    let edition = format!("(SELECT id FROM edition WHERE work_id = {work} AND key = '{key}')");
    sql(
        conn,
        &format!(
            "UPDATE edition SET label_hand = '{name}', label = '{name}', kind_hand = 'fan',
                    kind = 'fan', language_hand = 'fr', language = 'fr',
                    custom_cover_sha256 = '{name}'
              WHERE id = {edition};
             INSERT OR IGNORE INTO person (name) VALUES ('{name}');
             INSERT INTO credit (person_id, role, edition_id)
             SELECT id, 'author', {edition} FROM person WHERE name = '{name}';
             INSERT INTO page_flag (edition_id, kind, page) VALUES ({edition}, 'credit', 2)"
        ),
    );
}

/// The volume a hidden issue's file is a copy in, shown by that file once its own is gone,
/// stays the book its readers have: the issue, whose bytes those are, waits behind it.
#[test]
fn a_volume_shown_by_a_hidden_issues_file_keeps_its_readers() {
    for keeps in [false, true] {
        let tree = crate::tests::tempdir("issues-volume-by-a-hidden-file");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN[..2]);
        shows_each_copy(&conn);
        if keeps {
            keeps_documents(&conn);
        }
        derived(&conn);
        let issue = showing(&conn, &root, RUN[1]);
        set_on_the_edition(&conn, &issue, "Mine");
        if keeps {
            crate::hand::save(&conn, issue.0).expect("saves the document");
        }
        reads_issues(&conn, false);
        settled(&mut conn);
        let volume = read_by(&conn, 11, &root, RUN[1]);
        assert_ne!(volume, issue.0, "the fixture");

        taken(&conn, &root, &[RUN[0]]);
        settled(&mut conn);

        assert_eq!(opens(&conn, 11), on_its_file(volume, RUN[1]), "{keeps}");
        assert_eq!(set_on(&conn, &root, RUN[1]), Vec::<String>::new());
        let report = derived(&conn);
        assert_eq!(report.stale_documents, Vec::<std::path::PathBuf>::new());

        reads_issues(&conn, true);
        settled(&mut conn);
        assert_eq!(opens(&conn, 11), on_its_file(issue.0, RUN[1]), "{keeps}");
        assert_eq!(set_on(&conn, &root, RUN[1]), all_of_the_edition("Mine"));
        assert_eq!(
            derived(&conn).stale_documents,
            Vec::<std::path::PathBuf>::new()
        );
    }
}

/// A volume shown by an annual finds the issue that is its copy at its address. The
/// issue's document names that book alone.
#[test]
fn a_volume_shown_by_an_annual_reads_no_document_of_an_issue() {
    let files = [
        "Fantastic Four/Fantastic Four v3 001 (1998).cbz",
        "Fantastic Four/Fantastic Four v3 Annual 1999.cbz",
    ];
    let tree = crate::tests::tempdir("issues-document-by-an-annual");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[1]);
    shows_each_copy(&conn);
    keeps_documents(&conn);
    derived(&conn);
    let issue = showing(&conn, &root, files[0]);
    set_on_the_edition(&conn, &issue, "Mine");
    crate::hand::save(&conn, issue.0).expect("saves the document");

    reads_issues(&conn, false);
    settled(&mut conn);

    assert_ne!(showing(&conn, &root, files[0]).1, "raw", "the fixture");
    assert_eq!(set_on(&conn, &root, files[1]), Vec::<String>::new());
    reads_issues(&conn, true);
    settled(&mut conn);
    assert_eq!(set_on(&conn, &root, files[0]), all_of_the_edition("Mine"));
    assert_eq!(set_on(&conn, &root, files[1]), Vec::<String>::new());
}

/// An annual that goes behind another as the run's last issue goes keeps what a person set
/// on it, and the report says so.
#[test]
fn what_a_person_set_on_an_annual_left_alone_comes_back() {
    let issue = "Fantastic Four/Fantastic Four v3 001 (1998).cbz";
    let annuals = [
        "Fantastic Four/Fantastic Four v3 Annual 1999.cbz",
        "Fantastic Four/Fantastic Four v3 Annual 2000.cbz",
    ];
    let tree = crate::tests::tempdir("issues-set-on-an-annual");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &[issue, annuals[0], annuals[1]]);
    shows_each_copy(&conn);
    derived(&conn);
    for file in annuals {
        set_on_the_edition(&conn, &showing(&conn, &root, file), &stem(file));
    }

    taken(&conn, &root, &[issue]);
    let report = derived(&conn);
    assert!(
        report
            .unfoldable
            .iter()
            .any(|why| why.contains("a hand-set value is on it")),
        "{:?}",
        report.unfoldable
    );
    added(&conn, &root, &[issue]);
    settled(&mut conn);

    for file in annuals {
        assert_eq!(set_on(&conn, &root, file), all_of_the_edition(&stem(file)));
    }
}

/// An issue rewritten as the rule goes off is hidden with no fold to refuse, and the report
/// names it all the same.
#[test]
fn an_issue_hidden_as_it_is_rewritten_is_named_in_the_report() {
    for on_the_work in [false, true] {
        let tree = crate::tests::tempdir("issues-hidden-named");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN);
        rewritten(&conn, &root, RUN[0]);
        shows_each_copy(&conn);
        derived(&conn);
        let issue = showing(&conn, &root, RUN[1]);
        if on_the_work {
            set_on_the_work(&conn, issue.0, "Mine");
        } else {
            set_on_the_edition(&conn, &issue, "Mine");
        }

        reads_issues(&conn, false);
        rewritten(&conn, &root, RUN[1]);
        let report = derived(&conn);

        assert_ne!(showing(&conn, &root, RUN[1]).0, issue.0, "the fixture");
        let named = format!("work {} is no book any more", issue.0);
        assert!(
            report.unfoldable.iter().any(|why| why.starts_with(&named)),
            "{:?}",
            report.unfoldable
        );
        reads_issues(&conn, true);
        settled(&mut conn);
        assert_eq!(showing(&conn, &root, RUN[1]).0, issue.0);
    }
}

/// A volume whose files are several issues has no one of them to give its title to. The
/// report names it, and no document is left at an address no book has.
#[test]
fn a_title_of_a_volume_that_is_several_issues_is_named_in_the_report() {
    let tree = crate::tests::tempdir("issues-title-of-several");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    shows_each_copy(&conn);
    keeps_documents(&conn);
    derived(&conn);
    let volume = showing(&conn, &root, RUN[0]).0;
    set_on_the_work(&conn, volume, "Theirs");
    crate::hand::save(&conn, volume).expect("saves the document");
    assert_eq!(documents(&root), 1, "the fixture");

    reads_issues(&conn, true);
    taken(&conn, &root, &[RUN[0]]);
    let report = derived(&conn);
    settled(&mut conn);

    assert!(
        report
            .unfoldable
            .iter()
            .any(|why| why.contains("title `Theirs`")),
        "{:?}",
        report.unfoldable
    );
    for file in &RUN[1..] {
        assert_eq!(set_on(&conn, &root, file), Vec::<String>::new());
    }
    assert_eq!(documents(&root), 0);
}

/// All that goes from one work to another, set to `name` on `work`.
fn set_on_the_work(conn: &Connection, work: i64, name: &str) {
    sql(
        conn,
        &format!(
            "UPDATE work SET title_hand = '{name}', title = '{name}', custom_cover_sha256 = '{name}'
              WHERE id = {work};
             INSERT OR IGNORE INTO tag (name) VALUES ('{name}');
             INSERT INTO work_tag (work_id, tag_id)
             SELECT {work}, id FROM tag WHERE name = '{name}'"
        ),
    );
}

/// What a person set on the one listed book `file` is, as a reader of the list sees it.
fn set_on(conn: &Connection, root: &scan::Root, file: &str) -> Vec<String> {
    let (work, key) = showing(conn, root, file);
    conn.prepare(
        "WITH e AS (SELECT * FROM edition WHERE work_id = ?1 AND key = ?2),
              w AS (SELECT * FROM work WHERE id = ?1)
         SELECT 'title ' || title FROM w WHERE title_hand = title
         UNION ALL SELECT 'volume ' || volume_hand FROM w WHERE volume_hand IS NOT NULL
         UNION ALL SELECT 'art ' || custom_cover_sha256 FROM w
                    WHERE custom_cover_sha256 IS NOT NULL
         UNION ALL SELECT 'tag ' || tag.name FROM work_tag JOIN tag ON tag.id = tag_id
                    WHERE work_id = ?1
         UNION ALL SELECT 'label ' || label FROM e WHERE label_hand = label
         UNION ALL SELECT 'kind ' || kind FROM e WHERE kind_hand = kind
         UNION ALL SELECT 'language ' || language FROM e WHERE language_hand = language
         UNION ALL SELECT 'cover ' || custom_cover_sha256 FROM e
                    WHERE custom_cover_sha256 IS NOT NULL
         UNION ALL SELECT role || ' ' || person.name FROM credit JOIN person ON person.id = person_id
                    WHERE edition_id = (SELECT id FROM e)
         UNION ALL SELECT 'credits on ' || page FROM page_flag
                    WHERE edition_id = (SELECT id FROM e) AND kind = 'credit'
         UNION ALL SELECT 'chapter ' || chapter_declared FROM member
                    WHERE edition_id = (SELECT id FROM e) AND chapter_source = 'hand'",
    )
    .and_then(|mut stmt| {
        stmt.query_map(rusqlite::params![work, key], |r| r.get(0))?
            .collect()
    })
    .expect("reads what is set")
}

/// [`set_on`] once [`set_on_the_edition`] set `name`, and [`set_on_the_work`] too.
fn all_of_the_edition(name: &str) -> Vec<String> {
    vec![
        format!("label {name}"),
        "kind fan".to_owned(),
        "language fr".to_owned(),
        format!("cover {name}"),
        format!("author {name}"),
        "credits on 2".to_owned(),
    ]
}

fn all_of_the_book(name: &str) -> Vec<String> {
    let mut all = vec![
        format!("title {name}"),
        format!("art {name}"),
        format!("tag {name}"),
    ];
    all.extend(all_of_the_edition(name));
    all
}

/// The documents in `root`, which keeps them from here on.
fn keeps_documents(conn: &Connection) {
    sql(conn, "UPDATE root SET keeps_documents = 1");
}

fn documents(root: &scan::Root) -> usize {
    std::fs::read_dir(root.path.join(crate::hand::DIR)).map_or(0, Iterator::count)
}

/// `root`'s directory in a new store, whose rows come from its files alone.
fn rebuilt(root: &scan::Root) -> (Library, scan::Root) {
    let library = store();
    let conn = library.conn();
    let tree = root.path.parent().expect("in a directory");
    let again = shelved_in(&conn, tree, "comics", &["Comics"], None);
    keeps_documents(&conn);
    derived(&conn);
    drop(conn);
    (library, again)
}

/// A hidden issue somebody reads and gave a kind, its file rewritten so that it shows for
/// the volume, by a directory that keeps documents. The issue, and the volume with its
/// edition.
fn a_volume_showing_a_hidden_issue(
    conn: &mut Connection,
    root: &scan::Root,
) -> (i64, (i64, String)) {
    keeps_documents(conn);
    derived(conn);
    let issue = read_by(conn, 11, root, RUN[1]);
    let kind = "UPDATE edition SET kind_hand = 'fan', kind = 'fan' WHERE work_id =";
    sql(conn, &format!("{kind} {issue}"));
    reads_issues(conn, false);
    settled(conn);
    rewritten(conn, root, RUN[1]);
    settled(conn);
    let volume = showing(conn, root, RUN[1]);
    assert_ne!(volume.0, issue, "the fixture");
    (issue, volume)
}

/// The file of a hidden issue, rewritten, shows for the volume. What a person set on it
/// there is on the issue once it is one again, and so is its document.
#[test]
fn what_a_person_set_on_the_volume_goes_with_its_issue() {
    let tree = crate::tests::tempdir("issues-set-on-the-volume");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    let (issue, volume) = a_volume_showing_a_hidden_issue(&mut conn, &root);
    set_on_the_edition(&conn, &volume, "Theirs");
    set_on_the_work(&conn, volume.0, "Theirs");
    crate::hand::save(&conn, volume.0).expect("saves the document");
    assert_eq!(set_on(&conn, &root, RUN[1]), all_of_the_book("Theirs"));
    read_by(&conn, 12, &root, RUN[1]);

    reads_issues(&conn, true);
    let report = derived(&conn);
    settled(&mut conn);

    assert_eq!(showing(&conn, &root, RUN[1]).0, issue);
    assert_eq!(set_on(&conn, &root, RUN[1]), all_of_the_book("Theirs"));
    for user in [11, 12] {
        assert_eq!(opens(&conn, user), on_its_file(issue, RUN[1]), "{user}");
    }
    assert_eq!((report.unfoldable, report.discarded_rows), (vec![], 0));
    assert_eq!(works(&conn), 4, "and the volume is gone");
    let again = derived(&conn);
    assert!(again.stale_documents.is_empty() && again.orphan_documents.is_empty());
    assert_eq!(documents(&root), 1);
    let (rebuilt, root) = rebuilt(&root);
    let kept = [
        "title Theirs",
        "tag Theirs",
        "label Theirs",
        "kind fan",
        "language fr",
        "author Theirs",
    ];
    assert_eq!(set_on(&rebuilt.conn(), &root, RUN[1]), kept);
}

/// What the issue has of its own stands, and the report names what did not go to it. The
/// volume's number names no issue.
#[test]
fn what_an_issue_has_already_is_not_written_over() {
    let tree = crate::tests::tempdir("issues-set-on-both");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    keeps_documents(&conn);
    derived(&conn);
    let own = showing(&conn, &root, RUN[1]);
    set_on_the_edition(&conn, &own, "Mine");
    set_on_the_work(&conn, own.0, "Mine");
    crate::hand::save(&conn, own.0).expect("saves the document");
    let (issue, volume) = a_volume_showing_a_hidden_issue(&mut conn, &root);
    assert_eq!(issue, own.0, "the fixture");
    set_on_the_edition(&conn, &volume, "Theirs");
    set_on_the_work(&conn, volume.0, "Theirs");
    sql(
        &conn,
        &format!(
            "UPDATE work SET volume_hand = 7, volume = 7 WHERE id = {}",
            volume.0
        ),
    );
    crate::hand::save(&conn, volume.0).expect("saves the document");

    reads_issues(&conn, true);
    let report = derived(&conn);
    settled(&mut conn);

    let mut both = all_of_the_book("Mine");
    both.insert(3, "tag Theirs".to_owned());
    // The file was rewritten since the issue's credits were marked, so only the
    // volume's are on its pages.
    both.insert(8, "author Theirs".to_owned());
    assert_eq!(set_on(&conn, &root, RUN[1]), both);
    let said = report.unfoldable.join("; ");
    for value in [
        "title `Theirs`",
        "volume 7",
        "label `Theirs`",
        "cover `Theirs`",
    ] {
        assert!(said.contains(value), "{value}: {said}");
    }
    assert_eq!(opens(&conn, 11), on_its_file(issue, RUN[1]));
    let again = derived(&conn);
    assert!(again.stale_documents.is_empty() && again.orphan_documents.is_empty());
}

/// A volume's document says its number, which names no issue, and the issue has no
/// document yet, so the address the volume leaves it is read as its own.
#[test]
fn an_issue_reads_no_document_of_the_volume_that_had_its_file() {
    for keeps in [true, false] {
        let tree = crate::tests::tempdir("issues-volumes-document");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &RUN);
        let (issue, volume) = a_volume_showing_a_hidden_issue(&mut conn, &root);
        sql(
            &conn,
            &format!(
                "UPDATE work SET volume_hand = 7, volume = 7 WHERE id = {}",
                volume.0
            ),
        );
        crate::hand::save(&conn, volume.0).expect("saves the document");
        assert_eq!(documents(&root), 1, "the fixture");
        if !keeps {
            sql(&conn, "UPDATE root SET keeps_documents = 0");
        }

        reads_issues(&conn, true);
        let report = derived(&conn);
        settled(&mut conn);

        assert_eq!(showing(&conn, &root, RUN[1]).0, issue);
        assert_eq!(set_on(&conn, &root, RUN[1]), ["kind fan"]);
        assert!(
            report.unfoldable.iter().any(|why| why.contains("volume 7")),
            "{:?}",
            report.unfoldable
        );
        // A directory that keeps none has its documents left as they are.
        assert_eq!(documents(&root), 1);
        let document = std::fs::read_dir(root.path.join(crate::hand::DIR))
            .expect("lists it")
            .map(|entry| std::fs::read_to_string(entry.expect("reads it").path()))
            .collect::<Result<String, _>>()
            .expect("reads it");
        assert_eq!(document.contains("\"volume\""), !keeps, "{document}");
        assert!(derived(&conn).stale_documents.is_empty());
    }
}

/// A copy shown apart is an issue of its own once the rule is on, at the upgrade too,
/// and the next derive that finds it one is the one that carries.
#[test]
fn what_a_person_set_on_a_copy_goes_with_its_issue() {
    let tree = crate::tests::tempdir("issues-set-on-a-copy");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    shows_each_copy(&conn);
    keeps_documents(&conn);
    derived(&conn);
    for (user, file) in (11..).zip(RUN) {
        set_on_the_edition(&conn, &showing(&conn, &root, file), &stem(file));
        read_by(&conn, user, &root, file);
    }
    let volume = showing(&conn, &root, RUN[0]).0;
    crate::hand::save(&conn, volume).expect("saves the document");

    reads_issues(&conn, true);
    let report = derived(&conn);
    settled(&mut conn);

    for (user, file) in (11..).zip(RUN) {
        assert_eq!(set_on(&conn, &root, file), all_of_the_edition(&stem(file)));
        let work = showing(&conn, &root, file).0;
        assert_eq!(opens(&conn, user), on_its_file(work, file));
    }
    assert_eq!((report.unfoldable, report.discarded_rows), (vec![], 0));
    assert!(derived(&conn).stale_documents.is_empty());
    assert_eq!(documents(&root), 4);
    let (rebuilt, root) = rebuilt(&root);
    for file in RUN {
        let set = set_on(&rebuilt.conn(), &root, file);
        assert_eq!(set[0], format!("label {}", stem(file)));
    }
}

/// Two books beside the issues of their volume that are none: a volume in a directory of
/// collected ones, and an annual with no issue in its own.
const BESIDE_ISSUES: [[&str; 3]; 2] = [
    [
        "Collected/Saga/Saga v01 (2012).cbz",
        "Issues/Saga/Saga v1 001 (2012).cbz",
        "Issues/Saga/Saga v1 002 (2012).cbz",
    ],
    [
        "Annuals/Saga/Saga v1 Annual 2013.cbz",
        "Issues/Saga/Saga v1 001 (2012).cbz",
        "Issues/Saga/Saga v1 002 (2012).cbz",
    ],
];

/// `files` as copies of one volume, shown apart by the file `first`, with a label, a
/// cover, credits and a reader each, and a title on the volume, before any is an issue.
fn copies_of_a_volume(
    conn: &Connection,
    tree: &Path,
    files: &[&str],
    first: &str,
    keeps: bool,
) -> scan::Root {
    reads_issues(conn, false);
    let root = comics(conn, tree, files);
    rewritten(conn, &root, first);
    shows_each_copy(conn);
    if keeps {
        keeps_documents(conn);
    }
    derived(conn);
    let volume = showing(conn, &root, first);
    assert_eq!((works(conn), volume.1.as_str()), (1, "raw"), "the fixture");
    for (user, file) in (11..).zip(files) {
        set_on_the_edition(conn, &showing(conn, &root, file), &stem(file));
        read_by(conn, user, &root, file);
    }
    set_on_the_work(conn, volume.0, "Theirs");
    if keeps {
        crate::hand::save(conn, volume.0).expect("saves the document");
    }
    root
}

/// The volume's work goes with the issue that showed it, and the book that is no issue to
/// one of its own, with its reader and what a person set on it. The title stays with the
/// file it was set beside.
#[test]
fn what_a_person_set_on_a_book_beside_issues_goes_with_it() {
    let cases = (BESIDE_ISSUES.iter())
        .flat_map(|files| [&files[..], &files[..2]])
        .flat_map(|files| [(files, false), (files, true)]);
    for (files, keeps) in cases {
        let tree = crate::tests::tempdir("issues-set-beside");
        let library = store();
        let mut conn = library.conn();
        let root = copies_of_a_volume(&conn, tree.path(), files, files[1], keeps);
        let volume = showing(&conn, &root, files[1]).0;

        reads_issues(&conn, true);
        let report = derived(&conn);
        settled(&mut conn);

        assert_eq!(showing(&conn, &root, files[1]).0, volume, "the fixture");
        for (user, &file) in (11..).zip(files) {
            let set = match file == files[1] {
                true => [
                    ["title", "art", "tag"]
                        .map(|what| format!("{what} Theirs"))
                        .to_vec(),
                    all_of_the_edition(&stem(file)),
                ]
                .concat(),
                false => all_of_the_edition(&stem(file)),
            };
            assert_eq!(set_on(&conn, &root, file), set, "{file}, {keeps}");
            let work = showing(&conn, &root, file).0;
            assert_eq!(opens(&conn, user), on_its_file(work, file), "{keeps}");
        }
        assert_eq!(works(&conn), i64::try_from(files.len()).expect("few"));
        assert_eq!((report.unfoldable, report.discarded_rows), (vec![], 0));
        let again = derived(&conn);
        assert!(again.stale_documents.is_empty() && again.orphan_documents.is_empty());
        if !keeps {
            continue;
        }
        assert_eq!(documents(&root), files.len());
        let (rebuilt, root) = rebuilt(&root);
        for file in files {
            let set = set_on(&rebuilt.conn(), &root, file);
            assert!(set.contains(&format!("label {}", stem(file))), "{set:?}");
            assert!(set.contains(&format!("author {}", stem(file))), "{set:?}");
        }
    }
}

/// The same where the book's file was renamed since the last scan: its bytes find it.
#[test]
fn a_book_beside_issues_renamed_as_they_leave_keeps_what_is_set_on_it() {
    for (files, new) in [
        (BESIDE_ISSUES[0], "Collected/Saga/Saga v01 (Digital).cbz"),
        (BESIDE_ISSUES[1], "Annuals/Saga/Saga v1 Annual 2014.cbz"),
    ] {
        let tree = crate::tests::tempdir("issues-set-beside-renamed");
        let library = store();
        let mut conn = library.conn();
        let root = copies_of_a_volume(&conn, tree.path(), &files, files[1], true);

        reads_issues(&conn, true);
        renamed(&conn, &root, files[0], new);
        let report = derived(&conn);
        settled(&mut conn);

        assert_eq!(
            set_on(&conn, &root, new),
            all_of_the_edition(&stem(files[0]))
        );
        let work = showing(&conn, &root, new).0;
        assert_eq!(opens(&conn, 11), on_its_file(work, new));
        assert_eq!(report.unfoldable, Vec::<String>::new());
        assert_eq!(listed_twice(&conn), Vec::<String>::new());
    }
}

/// A volume's own edition stands where its file became a chapter as an issue left the
/// volume, so it keeps what is set on it.
#[test]
fn what_is_set_on_a_volumes_own_edition_stands_with_it() {
    let files = [
        "Saga/Saga v1 002 (2012).cbz",
        "Saga/Saga v1 003 (2012).cbz",
        "Foo/Foo c010.cbz",
    ];
    let tree = crate::tests::tempdir("issues-own-edition-stands");
    let library = store();
    let conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[0]);
    shows_each_copy(&conn);
    derived(&conn);
    let own = showing(&conn, &root, files[0]);
    assert_eq!(own.1, "raw", "the fixture");
    assert_eq!(showing(&conn, &root, files[1]).0, own.0, "the fixture");
    set_on_the_edition(&conn, &own, "Theirs");

    reads_issues(&conn, true);
    renamed(&conn, &root, files[0], "Foo/Foo c011.cbz");
    let report = derived(&conn);

    let label = format!(
        "SELECT count(*) FROM edition WHERE work_id = {} AND label_hand = 'Theirs'",
        own.0
    );
    assert_eq!(scalar(&conn, &label), 1);
    assert_eq!(report.unfoldable, Vec::<String>::new());
}

/// A chapter entry of two files, one an issue now and the other renamed to a volume: what
/// was set on it goes to the issue, and no entry is left beside the two.
#[test]
fn what_is_set_on_an_entry_goes_to_its_issue_beside_a_renamed_file() {
    let files = ["Batman/Batman 238 (c2).cbz", "Batman/Batman 239 (c2).cbz"];
    let tree = crate::tests::tempdir("issues-entry-beside-a-volume");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let entry = showing(&conn, &root, files[0]);
    assert_eq!(showing(&conn, &root, files[1]), entry, "the fixture");
    set_on_the_edition(&conn, &entry, "Theirs");

    reads_issues(&conn, true);
    renamed(&conn, &root, files[1], "Saga/Saga v01 (2012).cbz");
    derived(&conn);
    settled(&mut conn);

    let set = set_on(&conn, &root, files[0]);
    assert_eq!(set[..5], all_of_the_edition("Theirs")[..5]);
    assert_eq!(listed_twice(&conn), Vec::<String>::new());
}

/// Only an issue that leaves a volume moves what is set on the copies beside it: a series
/// of issues in the library changes nothing for a volume of another.
#[test]
fn issues_elsewhere_move_nothing_of_a_volumes() {
    let files = ["Foo/Foo v01 (2003).cbz", "Foo/Foo v01 (Digital).cbz"];
    let after = [&[][..], &RUN[..]].map(|beside| {
        let tree = crate::tests::tempdir("issues-elsewhere");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), &[&files[..], beside].concat());
        rewritten(&conn, &root, files[0]);
        shows_each_copy(&conn);
        derived(&conn);
        for file in files {
            set_on_the_edition(&conn, &showing(&conn, &root, file), &stem(file));
        }
        taken(&conn, &root, &files[..1]);
        let report = derived(&conn);
        settled(&mut conn);
        let set = set_on(&conn, &root, files[1]);
        (set, report.unfoldable, report.discarded_rows)
    });
    assert_eq!(after[0], after[1]);
}

/// A reader's direction on a volume that is several issues goes to none of them, and the
/// report names it as it does a title.
#[test]
fn a_direction_on_a_volume_that_is_several_issues_is_named_in_the_report() {
    let tree = crate::tests::tempdir("issues-direction-of-several");
    let library = store();
    let conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    rewritten(&conn, &root, RUN[0]);
    shows_each_copy(&conn);
    derived(&conn);
    let volume = read_by(&conn, 11, &root, RUN[0]);
    sql(
        &conn,
        &format!("INSERT INTO reading_direction_work VALUES (11, {volume}, 'rtl', 1)"),
    );

    reads_issues(&conn, true);
    taken(&conn, &root, &RUN[..1]);
    let report = derived(&conn);

    let named = |why: &String| why.contains("reading direction of 1 reader(s)");
    assert!(
        report.unfoldable.iter().any(named),
        "{:?}",
        report.unfoldable
    );
}

/// Another file is at the copy's path, by its bytes, so a page of it is not one the
/// person marked. The report says so.
#[test]
fn credit_pages_do_not_go_onto_other_bytes() {
    let tree = crate::tests::tempdir("issues-set-on-a-copy-rewritten");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN[..2]);
    shows_each_copy(&conn);
    derived(&conn);
    let hub = scalar(&conn, "SELECT count(*) FROM work WHERE hub = 'raw'");
    assert_eq!(hub, 1, "the fixture");
    let copy = (RUN[..2].iter())
        .find(|file| showing(&conn, &root, file).1 != "raw")
        .expect("one is a copy");
    set_on_the_edition(&conn, &showing(&conn, &root, copy), "Theirs");

    reads_issues(&conn, true);
    rewritten(&conn, &root, copy);
    let report = derived(&conn);
    settled(&mut conn);

    let mut all = all_of_the_edition("Theirs");
    let pages = all.pop();
    assert_eq!(pages.as_deref(), Some("credits on 2"));
    assert_eq!(set_on(&conn, &root, copy), all);
    let said = report.unfoldable.join("; ");
    assert!(said.contains("1 credit page"), "{said}");
}

/// A chapter's number set by hand is its file's, so it goes with the file.
#[test]
fn a_chapter_number_set_by_hand_goes_with_its_issue() {
    let tree = crate::tests::tempdir("issues-chapter-set-by-hand");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN[..2]);
    shows_each_copy(&conn);
    derived(&conn);
    let copy = (RUN[..2].iter())
        .find(|file| showing(&conn, &root, file).1 != "raw")
        .expect("one is a copy");
    sql(
        &conn,
        &format!(
            "UPDATE member SET chapter_declared = 7, chapter_source = 'hand' WHERE path LIKE '%{copy}'"
        ),
    );

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(set_on(&conn, &root, copy), ["chapter 7.0"]);
}

/// What names a page or a block of the edition a person read it in cannot go to another,
/// so the copy stands with all that is on it, and the report says why.
#[test]
fn a_copy_with_work_tied_to_its_edition_stands() {
    for tied in [
        "INSERT INTO truth_page (work_id, edition, page) VALUES ({work}, '{key}', 0)",
        "INSERT INTO book_pin (work_id, edition, hub_block, block) VALUES ({work}, '{key}', 0, 0)",
        "INSERT INTO alignment (work_id, from_key, to_key, by) VALUES ({work}, 'raw', '{key}', 'hand')",
    ] {
        let tree = crate::tests::tempdir("issues-tied-to-a-copy");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let root = comics(&conn, tree.path(), &RUN[..2]);
        shows_each_copy(&conn);
        derived(&conn);
        let copy = (RUN[..2].iter())
            .map(|file| showing(&conn, &root, file))
            .find(|(_, key)| key != "raw")
            .expect("one is a copy");
        let tied = tied
            .replace("{work}", &copy.0.to_string())
            .replace("{key}", &copy.1);
        sql(&conn, &tied);
        set_on_the_edition(&conn, &copy, "Theirs");

        reads_issues(&conn, true);
        settled(&mut conn);
        let report = derived(&conn);

        let stands = format!(
            "SELECT count(*) FROM edition e JOIN credit c ON c.edition_id = e.id
              WHERE e.work_id = {} AND e.key = '{}' AND e.label_hand = 'Theirs'",
            copy.0, copy.1
        );
        assert_eq!(scalar(&conn, &stands), 1, "{tied}");
        let on_the_issue = "SELECT count(*) FROM edition WHERE label_hand = 'Theirs'";
        assert_eq!(scalar(&conn, on_the_issue), 1, "{tied}");
        assert_eq!(report.unmoved_editions, 1, "{tied}");
        let named = format!("`{}`", copy.1);
        assert!(report.unfoldable[0].contains(&named), "{report:?}");
    }
}

/// An entry's chapters are two issues, and what a person set on the entry is of both.
#[test]
fn an_edition_whose_files_are_several_issues_stands() {
    let files = ["Batman/Batman 238 (c2).cbz", "Batman/Batman 239 (c2).cbz"];
    let tree = crate::tests::tempdir("issues-set-on-an-entry");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let entry = showing(&conn, &root, files[0]);
    assert_eq!(showing(&conn, &root, files[1]), entry, "the fixture");
    set_on_the_edition(&conn, &entry, "Theirs");
    let user = read_by(&conn, 11, &root, files[1]);
    assert_eq!(user, entry.0);

    reads_issues(&conn, true);
    settled(&mut conn);
    let report = derived(&conn);

    let stands = format!(
        "SELECT count(*) FROM edition e JOIN credit c ON c.edition_id = e.id
          WHERE e.work_id = {} AND e.key = '{}' AND e.label_hand = 'Theirs'",
        entry.0, entry.1
    );
    assert_eq!(scalar(&conn, &stands), 1);
    let said = report.unfoldable.join("; ");
    assert!(said.contains(&format!("work {}", entry.0)), "{said}");
}

/// The issue's own document did not read, so nothing is written onto it, or over the file.
#[test]
fn nothing_goes_onto_an_issue_whose_document_did_not_read() {
    let tree = crate::tests::tempdir("issues-set-unread");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN[..2]);
    shows_each_copy(&conn);
    keeps_documents(&conn);
    derived(&conn);
    let copy = (RUN[..2].iter())
        .find(|file| showing(&conn, &root, file).1 != "raw")
        .expect("one is a copy");
    let apart = showing(&conn, &root, copy);
    set_on_the_edition(&conn, &apart, "Theirs");
    let digest: String = conn
        .query_row(
            "SELECT sha256 FROM member WHERE path LIKE '%' || ?1",
            [copy],
            |r| r.get(0),
        )
        .expect("reads its bytes");
    let own = store();
    let its_key = {
        let own = own.conn();
        shelved_in(&own, tree.path(), "comics", &["Comics"], None);
        derived(&own);
        own.query_row(
            "SELECT content_key FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id WHERE m.sha256 = ?1",
            [&digest],
            |r| r.get::<_, String>(0),
        )
        .expect("reads its key")
    };
    let document = root.path.join(crate::hand::DIR);
    std::fs::create_dir_all(&document).expect("makes it");
    let document = document.join(crate::hand::file_name(&its_key));
    std::fs::write(&document, "{ not a document").expect("writes it");

    reads_issues(&conn, true);
    let report = derived(&conn);

    assert_eq!(report.unreadable_hand.len(), 1, "the fixture");
    let text = std::fs::read_to_string(&document).expect("reads it");
    assert_eq!(text, "{ not a document");
    let stands = format!(
        "SELECT count(*) FROM edition WHERE work_id = {} AND key = '{}' AND label_hand = 'Theirs'",
        apart.0, apart.1
    );
    assert_eq!(scalar(&conn, &stands), 1);

    std::fs::write(&document, "{\"taiyaku_library\": 1, \"updated\": \"\"}").expect("mends it");
    settled(&mut conn);
    assert_eq!(set_on(&conn, &root, copy), all_of_the_edition("Theirs"));
    assert_eq!(listed_twice(&conn), Vec::<String>::new());
}

/// One reader has a place in each file of a volume the rule makes issues of again, one
/// of them hidden before the other was read. A fold into either would lose the other.
#[test]
fn a_reader_of_two_files_a_volume_showed_keeps_a_place_in_each() {
    let files = &RUN[..2];
    let tree = crate::tests::tempdir("issues-shown-in-turn");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), files);
    derived(&conn);
    read_by(&conn, 11, &root, files[1]);
    reads_issues(&conn, false);
    rewritten(&conn, &root, files[0]);
    settled(&mut conn);
    read_by(&conn, 11, &root, files[0]);
    archives(&root.path, &files[1..], REWRITTEN + 1);
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);
    let volume = read_by(&conn, 12, &root, files[1]);

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(opens_by_file(&conn, 11), read_each(files));
    let work = showing(&conn, &root, files[1]).0;
    assert_ne!(work, volume, "the fixture");
    assert_eq!(opens(&conn, 12), on_its_file(work, files[1]));
}

/// A copy that left its path goes too, once what a person set on it is on its issue.
#[test]
fn what_a_person_set_on_a_volumes_renamed_copy_goes_with_it() {
    let files = [
        "X-Force/X-Force v1 001 (1991).cbz",
        "X-Force/X-Force v1 002 (1991).cbz",
    ];
    let new = "X-Force/X-Force 001 (2002).cbz";
    let tree = crate::tests::tempdir("issues-volume-hand-set");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    rewritten(&conn, &root, files[1]);
    shows_each_copy(&conn);
    derived(&conn);
    set_on_the_edition(&conn, &showing(&conn, &root, files[0]), "Theirs");
    read_by(&conn, 11, &root, files[0]);

    reads_issues(&conn, true);
    renamed(&conn, &root, files[0], new);
    settled(&mut conn);

    assert_eq!(set_on(&conn, &root, new), all_of_the_edition("Theirs"));
    assert_eq!(listed_twice(&conn), Vec::<String>::new());
    let work = showing(&conn, &root, new).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, new));
}

/// The same where the issue, hidden under the name its file has again, has a label of its
/// own: the copy goes, and the report names the label that went with it.
#[test]
fn a_renamed_copy_goes_though_its_issue_has_a_label() {
    let volume = "X-Force/X-Force v1 002 (1991).cbz";
    let (as_issue, as_copy) = (
        "X-Force/X-Force 001 (2002).cbz",
        "X-Force/X-Force v1 001 (1991).cbz",
    );
    let tree = crate::tests::tempdir("issues-renamed-copy-clash");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &[volume, as_issue]);
    rewritten(&conn, &root, volume);
    shows_each_copy(&conn);
    derived(&conn);
    let issue = showing(&conn, &root, as_issue);
    set_on_the_edition(&conn, &issue, "Mine");
    reads_issues(&conn, false);
    renamed(&conn, &root, as_issue, as_copy);
    settled(&mut conn);
    let copy = showing(&conn, &root, as_copy);
    assert_ne!(copy.0, issue.0, "the fixture");
    set_on_the_edition(&conn, &copy, "Theirs");

    reads_issues(&conn, true);
    renamed(&conn, &root, as_copy, as_issue);
    let report = derived(&conn);
    settled(&mut conn);

    let mut both = all_of_the_edition("Mine");
    both.push("author Theirs".to_owned());
    let mut set = set_on(&conn, &root, as_issue);
    both.sort();
    set.sort();
    assert_eq!(set, both);
    assert_eq!(listed_twice(&conn), Vec::<String>::new());
    let said = report.unfoldable.join("; ");
    assert!(said.contains("label `Theirs`"), "{said}");
}

/// A chapter's file was rewritten under its reader before the rule makes an issue of it,
/// and the entry's other chapter is gone, so no work but the issue opens for them.
#[test]
fn a_reader_of_a_chapter_rewritten_before_it_is_an_issue_goes_with_it() {
    let files = ["Batman/Batman 238 (c2).cbz", "Batman/Batman 239 (c2).cbz"];
    let tree = crate::tests::tempdir("issues-out-of-an-entry-stale");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    read_by(&conn, 11, &root, files[0]);
    rewritten(&conn, &root, files[0]);
    settled(&mut conn);
    reads_issues(&conn, false);
    archives(&root.path, &files[..1], REWRITTEN + 1);
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);

    reads_issues(&conn, true);
    taken(&conn, &root, &files[1..]);
    settled(&mut conn);

    let work = showing(&conn, &root, files[0]).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, files[0]));
}

/// One chapter of an entry is an issue at another path, and the entry's work the other's.
#[test]
fn a_chapter_renamed_as_it_is_read_as_an_issue_keeps_its_reader() {
    let files = ["Batman/Batman 238 (c2).cbz", "Batman/Batman 239 (c2).cbz"];
    let new = "Batman/Batman 239 (1972).cbz";
    let tree = crate::tests::tempdir("issues-out-of-an-entry-renamed");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    read_by(&conn, 11, &root, files[1]);

    reads_issues(&conn, true);
    renamed(&conn, &root, files[1], new);
    settled(&mut conn);

    let work = showing(&conn, &root, new).0;
    let mut opened = opens(&conn, 11);
    opened.retain(|(at, _)| *at == work);
    assert_eq!(opened, on_its_file(work, new));
    assert_eq!(listed_twice(&conn), Vec::<String>::new());
}

/// The entry's one chapter is an issue with other bytes, so the issue has not its work.
#[test]
fn a_chapter_rewritten_as_it_is_read_as_an_issue_shows_once() {
    let file = "Batman/Batman 239 (c2).cbz";
    let tree = crate::tests::tempdir("issues-out-of-an-entry-rewritten");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &[file]);
    derived(&conn);
    read_by(&conn, 11, &root, file);

    reads_issues(&conn, true);
    rewritten(&conn, &root, file);
    settled(&mut conn);

    assert_eq!(shown(&conn), issues(&[(file, "Batman #239", "239")]));
    let work = showing(&conn, &root, file).0;
    assert_eq!(opens(&conn, 11), on_its_file(work, file));
}

/// While the rule is off, a hand title of a hidden issue names no other book.
#[test]
fn a_hidden_issues_hand_title_is_not_the_shown_ones() {
    let tree = crate::tests::tempdir("issues-off-hand-title");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    titled(&conn, showing(&conn, &root, RUN[1]).0, "The Second");

    reads_issues(&conn, false);
    settled(&mut conn);

    assert_eq!(shown(&conn), [(file_name(RUN[0]), stem(RUN[0]), None)]);
}

/// The new issue waits for its Scan, so it takes no title from the one it would share.
#[test]
fn pausing_a_directory_of_issues_changes_nothing() {
    let tree = crate::tests::tempdir("issues-paused");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    let work = read_by(&conn, 11, &root, RUN[1]);
    let before = (shown(&conn), series(&conn), works(&conn));

    pause(&conn, &root);
    added(
        &conn,
        &root,
        &["X-Men Unlimited/X-Men Unlimited v1 033 (Variant).cbz"],
    );
    settled(&mut conn);

    assert_eq!((shown(&conn), series(&conn), works(&conn)), before);
    assert_eq!(opens(&conn, 11), on_its_file(work, RUN[1]));
}

/// The files, titles and numbers after each early pass, checked against the full derive's.
#[test]
fn an_early_pass_titles_issues_as_the_full_derive_does() {
    let tree = crate::tests::tempdir("issues-early");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let mut files = RUN.to_vec();
    // Two that share a title, which the pass that has hashed one of them knows.
    files.push("X-Men Unlimited/X-Men Unlimited v1 034 (Variant).cbz");
    comics(&conn, tree.path(), &files);
    let watch = ShownAtEachPass {
        conn: &conn,
        passes: std::cell::RefCell::default(),
    };

    derive::derive_filling_at(
        &conn,
        derive::Documents::Reconcile,
        &[],
        &watch,
        &derive::Cadence {
            floor: std::time::Duration::ZERO,
            factor: 0,
            now: &std::time::Instant::now,
        },
    )
    .expect("derives");

    let full = shown(&conn);
    assert_eq!(full.len(), 5);
    let passes = watch.passes.into_inner();
    assert_eq!(passes.len(), 4, "a pass after each issue but the last");
    for (written, pass) in (1..).zip(&passes) {
        assert_eq!(pass.len(), written);
        assert!(pass.iter().all(|book| full.contains(book)), "{pass:?}");
    }
}

/// [`shown`] after each early pass that wrote a book.
struct ShownAtEachPass<'c> {
    conn: &'c Connection,
    passes: std::cell::RefCell<Vec<Vec<Shown>>>,
}

impl crate::progress::Watch for ShownAtEachPass<'_> {
    fn at(&self, _step: crate::progress::Step, _done: u64, _of: Option<u64>) {}

    fn cancelled(&self) -> bool {
        false
    }

    fn written(&self, _works: u64) {
        self.passes.borrow_mut().push(shown(self.conn));
    }
}

/// An upgrade whose first scan finds a new issue too, which an early pass writes.
#[test]
fn an_early_pass_at_the_upgrade_keeps_every_reader() {
    let tree = crate::tests::tempdir("issues-early-upgrade");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &RUN);
    shows_each_copy(&conn);
    derived(&conn);
    for (user, file) in (11..).zip(RUN) {
        read_by(&conn, user, &root, file);
    }

    reads_issues(&conn, true);
    let new = [
        "X-Men Unlimited/X-Men Unlimited v1 036 (1993).cbz",
        "X-Men Unlimited/X-Men Unlimited v1 037 (1993).cbz",
    ];
    added(&conn, &root, &new);
    rewritten(&conn, &root, RUN[1]);
    filled(&conn);
    settled(&mut conn);

    assert_eq!((works(&conn), spares(&conn)), (6, 0));
    for (user, file) in (11..).zip(RUN) {
        let work = showing(&conn, &root, file).0;
        assert_eq!(opens(&conn, user), on_its_file(work, file));
    }
}

/// Counted against a library as large with no issue in it, since a derive with nothing
/// to change may still commit.
#[test]
fn a_second_derive_writes_nothing() {
    let second = |files: &[&str]| {
        let tree = crate::tests::tempdir("issues-second-derive");
        let library = store();
        let mut conn = library.conn();
        let root = comics(&conn, tree.path(), files);
        assert_eq!(derived(&conn).works, files.len(), "the fixture");
        for (user, file) in (11..).zip(files) {
            read_by(&conn, user, &root, file);
        }
        commits_during(&mut conn, derived).0
    };
    let mut issues = RUN.to_vec();
    issues.push("X-Men Unlimited/X-Men Unlimited v1 034 (Variant).cbz");
    issues.push("X-Men Unlimited/X-Men Unlimited Sketchbook.cbz");

    let volumes = ["Foo/Foo v01.cbz", "Foo/Foo v02.cbz", "Foo/Foo v03.cbz"];
    let more = ["Foo/Foo v04.cbz", "Foo/Foo v05.cbz", "Foo/Foo v06.cbz"];
    assert_eq!(second(&issues), second(&[volumes, more].concat()));
}

#[test]
fn a_preview_agrees_with_the_scan() {
    for on in [true, false] {
        let tree = crate::tests::tempdir("issues-preview");
        let library = store();
        let conn = library.conn();
        reads_issues(&conn, !on);
        let mut files = RUN.to_vec();
        files.extend(DAREDEVIL);
        comics(&conn, tree.path(), &files);
        derived(&conn);
        let before = preview::grouping(&conn).expect("reads the works");

        let mut rules = rules::read(&conn).expect("reads the rules").0;
        let at = |rules: &[rules::Rule], kind| rules.iter().position(|rule| rule.kind == kind);
        let issue = at(&rules, rules::RuleKind::BuiltinIssue).expect("is seeded");
        rules[issue].enabled = on;
        let mut previewed = BTreeMap::new();
        // A table is of the books its rule reads, so every book is in one of them.
        for selected in 0..rules.len() {
            let (_, table) =
                preview::preview_with_rows(&conn, &rules, Some(selected), 50).expect("previews");
            previewed.extend(table.rows.into_iter().map(|row| (row.rel_path, row.after)));
        }
        assert_eq!(preview::grouping(&conn).expect("reads the works"), before);
        reads_issues(&conn, on);
        derived(&conn);

        let scanned = preview::grouping(&conn).expect("reads the works");
        let placed =
            |at: &preview::Placement| (at.series.clone(), at.work.clone(), at.edition.clone());
        for file in files {
            let path = tree.path().join("comics").join(file);
            assert_eq!(
                previewed[file].as_ref().map(placed),
                scanned.get(path.to_string_lossy().as_ref()).map(placed),
                "{file}, turned on: {on}"
            );
        }
    }
}

/// Filed by hand, the book keeps the series, and the rule its number and title.
#[test]
fn an_issue_filed_by_hand_stays_there() {
    let tree = crate::tests::tempdir("issues-filed");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    an_admin_files(&conn, &file_name(RUN[1]), "Crossovers");

    // Another cover, so that its title changes and its row is written.
    let cover = "X-Men Unlimited/X-Men Unlimited v1 033 (Variant).cbz";
    added(&conn, &root, &[cover]);
    settled(&mut conn);

    assert_eq!(series(&conn)[&file_name(RUN[1])], "Crossovers");
    let mut expected = the_run_as_issues();
    expected[1].1 = stem(RUN[1]);
    expected.insert(2, (file_name(cover), stem(cover), Some("33".to_owned())));
    assert_eq!(shown(&conn), expected);
}

/// Two runs, each in a directory named like a volume of the series above it, which is
/// what the books of both are of while the rule is off.
const FIRST_RUN: [&str; 4] = [
    "Daredevil/Daredevil v1 (1964-1998)/Daredevil 001 (1964).cbz",
    "Daredevil/Daredevil v1 (1964-1998)/Daredevil 002 (1964).cbz",
    "Daredevil/Daredevil v1 (1964-1998)/Daredevil 003 (1964).cbz",
    "Daredevil/Daredevil v1 (1964-1998)/Daredevil 004 (1964).cbz",
];
const SECOND_RUN: [&str; 4] = [
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil 001 (1998).cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil 002 (1998).cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil 003 (1999).cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil 004 (1999).cbz",
];
const FIRST: &str = "Daredevil v1 (1964-1998)";
const SECOND: &str = "Daredevil v2 (1998-2009)";

/// Collected volumes of the title the runs' directories are in.
const COLLECTED: [&str; 3] = [
    "Daredevil/Daredevil v11 (2001).cbz",
    "Daredevil/Daredevil v12 (2002).cbz",
    "Daredevil/Daredevil v13 (2003).cbz",
];

/// Gives the series `name` a cover, a tag and a title typed by a person, each saying
/// `said`.
fn a_person_edits(conn: &Connection, name: &str, said: &str) {
    sql(
        conn,
        &format!(
            "UPDATE series SET custom_cover_sha256 = '{said}' WHERE sort_title = '{name}';
             INSERT INTO tag (name) VALUES ('{said}');
             INSERT INTO series_tag (series_id, tag_id)
             SELECT s.id, t.id FROM series s, tag t
              WHERE s.sort_title = '{name}' AND t.name = '{said}';
             INSERT INTO series_title (series_id, title, hand)
             SELECT id, '{said}', 1 FROM series WHERE sort_title = '{name}'"
        ),
    );
    assert_eq!(edits(conn)[name], edited(said), "the fixture");
}

/// All that [`a_person_edits`] sets, as [`edits`] reads it.
fn edited(said: &str) -> String {
    format!("{said}, {said}, {said}")
}

/// The cover, the tags and the typed titles of each series that has any, by its name.
fn edits(conn: &Connection) -> BTreeMap<String, String> {
    conn.prepare(
        "SELECT sort_title, edits FROM (
             SELECT sort_title, concat_ws(', ', custom_cover_sha256,
                    (SELECT group_concat(t.name, ', ') FROM series_tag st
                       JOIN tag t ON t.id = st.tag_id WHERE st.series_id = s.id),
                    (SELECT group_concat(title, ', ') FROM series_title
                      WHERE series_id = s.id AND hand = 1)) AS edits
               FROM series s)
          WHERE edits <> ''",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    })
    .expect("reads the edits")
}

/// [`edits`]' answer where only these series have any.
fn edits_of(expected: &[(&str, &str)]) -> BTreeMap<String, String> {
    (expected.iter())
        .map(|(name, said)| ((*name).to_owned(), edited(said)))
        .collect()
}

#[test]
fn the_largest_run_takes_the_titles_row() {
    // The first by name on a tie, and the larger whatever its name.
    for (first, second, takes) in [(3, 2, FIRST), (2, 2, FIRST), (2, 3, SECOND)] {
        let tree = crate::tests::tempdir("issues-row-largest");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let files = [&FIRST_RUN[..first], &SECOND_RUN[..second]].concat();
        comics(&conn, tree.path(), &files);
        derived(&conn);
        assert_eq!(rows(&conn), named(&[(1, "Daredevil")]), "the fixture");
        a_person_edits(&conn, "Daredevil", "Theirs");

        reads_issues(&conn, true);
        settled(&mut conn);

        let other = if takes == FIRST { SECOND } else { FIRST };
        assert_eq!(rows(&conn), named(&[(1, takes), (2, other)]));
        assert_eq!(edits(&conn), edits_of(&[(takes, "Theirs")]));
        assert_eq!(series(&conn)[&file_name(FIRST_RUN[0])], FIRST);
        assert_eq!(series(&conn)[&file_name(SECOND_RUN[0])], SECOND);
    }
}

/// Both runs lose their number, so each shows one book and hides the rest, and what is
/// not shown counts for nothing where a book that is says whose the row is.
#[test]
fn a_row_goes_by_the_books_it_shows() {
    let tree = crate::tests::tempdir("issues-row-shown");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let files = [
        "Thor/Thor v1 (1966)/Thor v1 001 (1966).cbz",
        "Thor/Thor v2 (1998)/Thor v2 001 (1998).cbz",
        "Thor/Thor v2 (1998)/Thor v2 002 (1998).cbz",
        "Thor/Thor v2 (1998)/Thor v2 003 (1998).cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);
    assert_eq!((works(&conn), spares(&conn)), (2, 2), "the fixture");

    reads_issues(&conn, true);
    settled(&mut conn);

    let expected = named(&[(1, "Thor v1 (1966)"), (2, "Thor v2 (1998)")]);
    assert_eq!(rows(&conn), expected);
}

#[test]
fn a_series_that_keeps_its_volumes_keeps_its_row() {
    // On a tie the issues take it, as a title's runs do.
    for (volumes, issues, takes) in [(3, 2, "Daredevil"), (2, 2, FIRST), (2, 3, FIRST)] {
        let tree = crate::tests::tempdir("issues-row-volumes");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let files = [&COLLECTED[..volumes], &FIRST_RUN[..issues]].concat();
        comics(&conn, tree.path(), &files);
        derived(&conn);
        assert_eq!(rows(&conn), named(&[(1, "Daredevil")]), "the fixture");
        a_person_edits(&conn, "Daredevil", "Theirs");

        reads_issues(&conn, true);
        settled(&mut conn);

        let case = format!("{volumes} volumes, {issues} issues");
        assert_eq!(edits(&conn), edits_of(&[(takes, "Theirs")]), "{case}");
        assert_eq!(rows(&conn)[0], (1, takes.to_owned()), "{case}");
        assert_eq!(rows(&conn).len(), 2, "{case}");
        assert_eq!(series(&conn)[&file_name(COLLECTED[0])], "Daredevil");
        assert_eq!(series(&conn)[&file_name(FIRST_RUN[0])], FIRST);
    }
}

/// Each run's row has edits. With the rule off the two are one series, which can have
/// those of one, and the other's wait on its row.
#[test]
fn off_and_on_again_brings_the_edits_back() {
    let tree = crate::tests::tempdir("issues-row-off-and-on");
    let library = store();
    let mut conn = library.conn();
    let root = comics(
        &conn,
        tree.path(),
        &[&FIRST_RUN[..2], &SECOND_RUN[..3]].concat(),
    );
    derived(&conn);
    a_person_edits(&conn, FIRST, "First");
    a_person_edits(&conn, SECOND, "Second");
    let before = (rows(&conn), edits(&conn), series(&conn), shown(&conn));
    read_by(&conn, 11, &root, FIRST_RUN[1]);

    for _ in 0..2 {
        reads_issues(&conn, false);
        settled(&mut conn);
        let off = edits_of(&[(FIRST, "First"), ("Daredevil", "Second")]);
        assert_eq!(edits(&conn), off, "most of the books are the second's");
        assert!(series(&conn).values().all(|series| series == "Daredevil"));

        reads_issues(&conn, true);
        settled(&mut conn);
        let again = (rows(&conn), edits(&conn), series(&conn), shown(&conn));
        assert_eq!(again, before);
    }
}

/// The marks of the Align list wait for the derive that renames a row with its issues,
/// as they do for one of the runs' renames.
#[test]
fn a_series_waiting_for_its_issues_name_marks_nothing() {
    let tree = crate::tests::tempdir("issues-row-waiting");
    let library = store();
    let mut conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &[&FIRST_RUN[..2], &SECOND_RUN[..3]].concat(),
    );
    derived(&conn);
    let marks_wait = |conn: &Connection| {
        derive::refused_if_accepted(conn, &[])
            .expect("reads what a derive would refuse")
            .is_none()
    };
    assert!(!marks_wait(&conn), "the fixture");

    for on in [false, true] {
        let before = rows(&conn);
        reads_issues(&conn, on);
        assert!(marks_wait(&conn), "the rule on: {on}");

        settled(&mut conn);
        assert_ne!(rows(&conn), before, "the derive renames one: {on}");
        assert!(!marks_wait(&conn), "the rule on: {on}");
    }
}

/// The four are one volume with the rule off, whose book shows one of them. A run added
/// meanwhile has more books than that in the row, whose edits are not of it.
#[test]
fn a_run_added_with_the_rule_off_takes_no_row() {
    let tree = crate::tests::tempdir("issues-row-put-away");
    let library = store();
    let mut conn = library.conn();
    let run = [
        "Thor/Thor v1 (1966)/Thor v1 001 (1966).cbz",
        "Thor/Thor v1 (1966)/Thor v1 002 (1966).cbz",
        "Thor/Thor v1 (1966)/Thor v1 003 (1966).cbz",
        "Thor/Thor v1 (1966)/Thor v1 004 (1966).cbz",
    ];
    let root = comics(&conn, tree.path(), &run);
    derived(&conn);
    a_person_edits(&conn, "Thor v1 (1966)", "Theirs");
    for (user, file) in (11..).zip(run) {
        read_by(&conn, user, &root, file);
    }
    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(edits(&conn), edits_of(&[("Thor", "Theirs")]));
    let later = [
        "Thor/Thor v2 (1998)/Thor 001 (1998).cbz",
        "Thor/Thor v2 (1998)/Thor 002 (1998).cbz",
        "Thor/Thor v2 (1998)/Thor 003 (1998).cbz",
    ];
    added(&conn, &root, &later);
    settled(&mut conn);
    assert_eq!(shown(&conn).len(), 4, "the fixture");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(edits(&conn), edits_of(&[("Thor v1 (1966)", "Theirs")]));
}

/// Two directories number a run `v1`, so the one volume shows a book of the first. That
/// one's series has a row, and the second's issues are only behind the volume. They say
/// nothing where a volume of the row's own is shown.
#[test]
fn a_row_goes_with_the_issues_its_book_hides() {
    for (volumes, takes) in [(0, "Thor v1 (1966)"), (1, "Thor")] {
        let tree = crate::tests::tempdir("issues-row-hidden");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let files = [
            "Fall/01 Prologue.cbz",
            "Fall/02 Thor v1 126 (1966).cbz",
            "Fall/03 Thor v1 127 (1966).cbz",
            "Thor/Thor v1 (1966)/Thor v1 128 (1966).cbz",
            "Thor/Thor v1 (1966)/Thor v1 129 (1966).cbz",
            "Thor/Thor v11 (2001).cbz",
        ];
        comics(&conn, tree.path(), &files[..5 + volumes]);
        derived(&conn);
        a_person_edits(&conn, "Thor", "Theirs");
        a_person_edits(&conn, "Fall", "Its own");
        let shown = shown(&conn);
        assert_eq!(shown.len(), 2 + volumes, "the fixture: {shown:?}");
        assert_eq!(shown[1].0, file_name(files[1]), "the fixture");
        assert_eq!(rows(&conn), named(&[(1, "Fall"), (2, "Thor")]));

        reads_issues(&conn, true);
        settled(&mut conn);

        let expected = edits_of(&[("Fall", "Its own"), (takes, "Theirs")]);
        assert_eq!(edits(&conn), expected);
        assert_eq!(rows(&conn)[..2], named(&[(1, "Fall"), (2, takes)]));
    }
}

/// Two rows each show one volume of the directory and hide its other issues, and it is to
/// have the row with more of those behind.
#[test]
fn of_two_rows_with_one_book_the_one_that_hides_more_goes_with_them() {
    let tree = crate::tests::tempdir("issues-row-hides-more");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let files = [
        "Fall/Batman v1 001 (1966).cbz",
        "Fall/Batman v1 002 (1966).cbz",
        "Fall/Thor v1 003 (1966).cbz",
        "Fall/Thor v1 004 (1966).cbz",
        "Fall/Thor v1 005 (1966).cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);
    let before = named(&[(1, "Batman"), (2, "Thor")]);
    assert_eq!(rows(&conn), before, "the fixture");
    a_person_edits(&conn, "Batman", "First");
    a_person_edits(&conn, "Thor", "Second");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "Batman"), (2, "Fall")]));
}

/// With the rule off the rows of both runs are to be `Daredevil`'s.
#[test]
fn an_edited_row_takes_a_name_first_then_the_one_with_most_books() {
    // The books of each run, which is edited, and the one that takes the name.
    for (first, second, of, takes) in [
        (2, 3, Some(FIRST), 1),
        (3, 2, Some(SECOND), 2),
        (2, 3, None, 2),
        (3, 2, None, 1),
        (2, 2, None, 1),
    ] {
        let tree = crate::tests::tempdir("issues-row-two-to-one");
        let library = store();
        let mut conn = library.conn();
        let files = [&FIRST_RUN[..first], &SECOND_RUN[..second]].concat();
        comics(&conn, tree.path(), &files);
        derived(&conn);
        assert_eq!(
            rows(&conn),
            named(&[(1, FIRST), (2, SECOND)]),
            "the fixture"
        );
        if let Some(name) = of {
            a_person_edits(&conn, name, "Theirs");
        }

        reads_issues(&conn, false);
        settled(&mut conn);

        let expected = match takes {
            1 => [(1, "Daredevil"), (2, SECOND)],
            _ => [(1, FIRST), (2, "Daredevil")],
        };
        let case = format!("{first} and {second}, edited: {of:?}");
        assert_eq!(rows(&conn), named(&expected), "{case}");
    }
}

/// Three of `Fall`'s books and the one of `Annuals` are the third run's. `Fall`'s row, with
/// no edits, gives that name up to the other and takes the one its last book reads.
#[test]
fn a_row_that_gives_way_takes_its_next_name() {
    let tree = crate::tests::tempdir("issues-row-gives-way");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Annuals/Thor Annual 001.cbz",
        "Fall/Thor 501.cbz",
        "Fall/Thor 502.cbz",
        "Fall/X-Men 101.cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);
    assert_eq!(
        rows(&conn),
        named(&[(1, "Annuals"), (2, "Fall")]),
        "the fixture"
    );
    a_person_edits(&conn, "Annuals", "Theirs");

    a_rule_files(&conn, "^Thor", "Thor");
    a_rule_files(&conn, "^X-Men", "X-Men");
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "Thor"), (2, "X-Men")]));
    assert_eq!(edits(&conn), edits_of(&[("Thor", "Theirs")]));
}

#[test]
fn a_series_an_admin_filed_a_book_in_is_not_renamed() {
    for on in [true, false] {
        let tree = crate::tests::tempdir("issues-row-filed");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, !on);
        comics(&conn, tree.path(), &FIRST_RUN);
        derived(&conn);
        let (was, now) = if on {
            ("Daredevil", FIRST)
        } else {
            (FIRST, "Daredevil")
        };
        a_person_edits(&conn, was, "Theirs");
        an_admin_files(&conn, &file_name(FIRST_RUN[2]), was);

        reads_issues(&conn, on);
        settled(&mut conn);

        assert_eq!(rows(&conn), named(&[(1, was), (2, now)]), "turned on: {on}");
        assert_eq!(edits(&conn), edits_of(&[(was, "Theirs")]));
        assert_eq!(series(&conn)[&file_name(FIRST_RUN[2])], was);
    }
}

/// The run's own name is that of another row, for a directory of that name elsewhere. An
/// edited row takes it from one without edits, which gets the old name and with it the
/// volume that stays. Not where a book that stays there is in a root with no issue.
#[test]
fn an_edited_row_swaps_names_with_one_without() {
    #[derive(Debug, PartialEq)]
    enum Holder {
        Unedited,
        Edited,
        Filed,
        Apart,
    }
    for (holder, asker_is_edited) in [
        (Holder::Unedited, true),
        (Holder::Unedited, false),
        (Holder::Edited, true),
        (Holder::Filed, true),
        (Holder::Apart, true),
    ] {
        let case = format!("{holder:?}, asked by an edited one: {asker_is_edited}");
        let tree = crate::tests::tempdir("issues-row-swap");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let books = [
            "Daredevil v1 (1964-1998)/Sketchbook.cbz",
            "Daredevil v1 (1964-1998)/Interviews.cbz",
        ];
        let mut files = [&FIRST_RUN[..], &COLLECTED[..1]].concat();
        if holder == Holder::Apart {
            comics_in(&conn, tree.path(), "apart", &books);
        } else {
            files.extend(books);
        }
        comics(&conn, tree.path(), &files);
        derived(&conn);
        let id = |name: &str| {
            let named = rows(&conn).into_iter().find(|row| row.1 == name);
            named.expect(name).0
        };
        let (asker, held) = (id("Daredevil"), id(FIRST));
        let mut expected = Vec::new();
        if asker_is_edited {
            a_person_edits(&conn, "Daredevil", "Theirs");
        }
        if holder == Holder::Edited {
            a_person_edits(&conn, FIRST, "Its own");
            expected.push((FIRST, "Its own"));
        }
        if holder == Holder::Filed {
            an_admin_files(&conn, &file_name(books[0]), FIRST);
        }

        reads_issues(&conn, true);
        settled(&mut conn);

        let swaps = holder == Holder::Unedited && asker_is_edited;
        let (first, title) = if swaps { (asker, held) } else { (held, asker) };
        let mut names = named(&[(first, FIRST), (title, "Daredevil")]);
        names.sort();
        assert_eq!(rows(&conn), names, "{case}");
        if asker_is_edited {
            expected.push((if swaps { FIRST } else { "Daredevil" }, "Theirs"));
        }
        assert_eq!(edits(&conn), edits_of(&expected), "{case}");
        assert_eq!(series(&conn)[&file_name(FIRST_RUN[0])], FIRST, "{case}");
        assert_eq!(series(&conn)[&file_name(COLLECTED[0])], "Daredevil");
    }
}

/// The run's row takes the name of a row without edits, and a third takes the title it
/// leaves. The one that gave way has the third's old name, not one that is taken.
#[test]
fn a_row_that_gives_way_takes_the_name_left_over() {
    let tree = crate::tests::tempdir("issues-row-left-over");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let others = [
        "Daredevil v1 (1964-1998)/Sketchbook.cbz",
        "Daredevil v1 (1964-1998)/Interviews.cbz",
        "Daredevil/Thor v1 001 (1966).cbz",
        "Daredevil/Thor v1 002 (1966).cbz",
    ];
    comics(&conn, tree.path(), &[&FIRST_RUN[..], &others].concat());
    derived(&conn);
    let before = named(&[(1, "Daredevil"), (2, FIRST), (3, "Thor")]);
    assert_eq!(rows(&conn), before, "the fixture");
    a_person_edits(&conn, "Daredevil", "First");
    a_person_edits(&conn, "Thor", "Second");

    reads_issues(&conn, true);
    settled(&mut conn);

    let after = named(&[(1, FIRST), (2, "Thor"), (3, "Daredevil")]);
    assert_eq!(rows(&conn), after);
}

/// The upgrade gives the run the title's row, and a new one to the books that still read
/// the title: collected volumes, or annuals numbered by their year, which are no issues
/// though they stand among them. With the rule off all the books are the title's.
#[test]
fn edits_stay_in_view_beside_a_row_the_upgrade_made() {
    let annuals = [
        "Daredevil/Daredevil v3 (1998-2004) - Annuals/Daredevil Annual 1999 (1999).cbz",
        "Daredevil/Daredevil v3 (1998-2004) - Annuals/Daredevil Annual 2000 (2000).cbz",
    ];
    for others in [&annuals, &COLLECTED[..2]] {
        let tree = crate::tests::tempdir("issues-row-in-view");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        comics(&conn, tree.path(), &[&FIRST_RUN[..], others].concat());
        derived(&conn);
        assert_eq!(rows(&conn), named(&[(1, "Daredevil")]), "the fixture");
        a_person_edits(&conn, "Daredevil", "Theirs");

        for (on, expected) in [
            (true, [(1, FIRST), (2, "Daredevil")]),
            (false, [(1, "Daredevil"), (2, FIRST)]),
            (true, [(1, FIRST), (2, "Daredevil")]),
        ] {
            reads_issues(&conn, on);
            settled(&mut conn);
            assert_eq!(rows(&conn), named(&expected), "turned on: {on}");
            assert_eq!(edits(&conn), edits_of(&[(expected[0].1, "Theirs")]));
            assert_eq!(series(&conn)[&file_name(FIRST_RUN[0])], expected[0].1);
            assert_eq!(series(&conn)[&file_name(others[0])], "Daredevil");
        }
    }
}

/// With the rule off, the books of `Batman` are of `Thor` and those of `Fall` are of
/// `Batman`: one row leaves the name the other wants.
const LEAVES: [&str; 2] = [
    "Batman/Thor v1 001 (1966).cbz",
    "Batman/Thor v1 002 (1966).cbz",
];
const FOLLOWS: [&str; 2] = [
    "Fall/Batman v1 001 (1990).cbz",
    "Fall/Batman v1 002 (1990).cbz",
];

#[test]
fn a_name_another_row_leaves_is_free() {
    let tree = crate::tests::tempdir("issues-row-chain");
    let library = store();
    let mut conn = library.conn();
    comics(&conn, tree.path(), &[LEAVES, FOLLOWS].concat());
    derived(&conn);
    a_person_edits(&conn, "Batman", "First");
    a_person_edits(&conn, "Fall", "Second");
    let before = (rows(&conn), edits(&conn), series(&conn), shown(&conn));

    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(rows(&conn), named(&[(1, "Thor"), (2, "Batman")]));
    let off = edits_of(&[("Thor", "First"), ("Batman", "Second")]);
    assert_eq!(edits(&conn), off);

    reads_issues(&conn, true);
    settled(&mut conn);
    let again = (rows(&conn), edits(&conn), series(&conn), shown(&conn));
    assert_eq!(again, before);
}

/// The files that want the name are rewritten in the scan, so an early pass leaves their
/// books in the row, for a later one to decide by.
#[test]
fn a_derive_with_early_passes_ends_as_one_without() {
    for on in [true, false] {
        let ends = [false, true].map(|early| {
            let tree = crate::tests::tempdir("issues-row-passes-agree");
            let library = store();
            let conn = library.conn();
            reads_issues(&conn, !on);
            let root = comics(&conn, tree.path(), &[LEAVES, FOLLOWS].concat());
            derived(&conn);
            for (id, name) in rows(&conn) {
                a_person_edits(&conn, &name, &format!("Of {id}"));
            }
            reads_issues(&conn, on);
            for file in if on { LEAVES } else { FOLLOWS } {
                rewritten(&conn, &root, file);
            }
            added(&conn, &root, &["Aaa/Aaa 001.cbz", "Zed/Zed 001.cbz"]);
            if early {
                assert!(!filled(&conn).is_empty(), "the fixture");
            } else {
                derived(&conn);
            }
            (series(&conn), edits(&conn), shown(&conn))
        });
        assert_eq!(ends[0], ends[1], "turned on: {on}");
        assert_eq!(ends[0].1.len(), 2, "no row lost its edits");
        let shows = |name: &String| ends[0].0.values().any(|series| series == name);
        assert!(ends[0].1.keys().all(shows), "{:?}", ends[0]);
    }
}

/// The title's row has only volumes, and goes to the first of its two runs as the scan
/// that starts reading issues finds the second. The directory of issues that has the
/// title's name gets it.
#[test]
fn a_name_the_runs_leave_is_free_too() {
    let tree = crate::tests::tempdir("issues-row-runs");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let files = [
        "Collected/A/Daredevil v01 (2001).cbz",
        "Collected/A/Daredevil v02 (2002).cbz",
        "Daredevil/Thor v1 001 (1966).cbz",
        "Daredevil/Thor v1 002 (1966).cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let before = named(&[(1, "Daredevil"), (2, "Thor")]);
    assert_eq!(rows(&conn), before, "the fixture");
    a_person_edits(&conn, "Daredevil", "First");
    a_person_edits(&conn, "Thor", "Second");

    reads_issues(&conn, true);
    let second = [
        "Collected/B/Daredevil v01 (2010).cbz",
        "Collected/B/Daredevil v02 (2011).cbz",
    ];
    added(&conn, &root, &second);
    settled(&mut conn);

    assert_eq!(
        rows(&conn)[..2],
        named(&[(1, "Daredevil (2001)"), (2, "Daredevil")])
    );
    let expected = edits_of(&[("Daredevil (2001)", "First"), ("Daredevil", "Second")]);
    assert_eq!(edits(&conn), expected);
}

/// The last file of a manga volume goes from a directory that holds issues: as a rule
/// files the manga's others elsewhere, whether issues were read until then or not, and
/// where it was the only one.
#[test]
fn a_manga_row_keeps_its_name_as_a_volume_beside_issues_goes() {
    for (others, reads_them) in [(2, true), (2, false), (0, true)] {
        let case = format!("{others} others, issues read: {reads_them}");
        let tree = crate::tests::tempdir("issues-row-manga");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, reads_them);
        let files = [
            "Mix/Berserk v03.cbz",
            "Mix/Thor 001.cbz",
            "Mix/Thor 002.cbz",
            "Berserk/Berserk v01.cbz",
            "Berserk/Berserk v02.cbz",
        ];
        let root = comics(&conn, tree.path(), &files[..3 + others]);
        derived(&conn);
        a_person_edits(&conn, "Berserk", "Theirs");
        let berserk = rows(&conn).into_iter().find(|row| row.1 == "Berserk");

        reads_issues(&conn, true);
        taken(&conn, &root, &files[..1]);
        a_rule_files(&conn, "Berserk", "Of Mine");
        settled(&mut conn);

        assert!(
            rows(&conn).contains(&berserk.expect("the fixture")),
            "{case}"
        );
        assert_eq!(edits(&conn), edits_of(&[("Berserk", "Theirs")]), "{case}");
    }
}

/// A rule files every book of a series elsewhere, which leaves its row behind, beside a
/// series of issues that goes with its row.
#[test]
fn a_library_with_no_issue_renames_nothing() {
    for beside_issues in [false, true] {
        let tree = crate::tests::tempdir("issues-row-none");
        let library = store();
        let mut conn = library.conn();
        let mut files = vec!["Berserk/Berserk v01.cbz", "Berserk/Berserk v02.cbz"];
        if beside_issues {
            files.extend(FIRST_RUN);
        }
        comics(&conn, tree.path(), &files);
        derived(&conn);
        a_person_edits(&conn, "Berserk", "Theirs");

        a_rule_files(&conn, "Berserk|Daredevil", "Of Mine");
        settled(&mut conn);

        let berserk = [(1, "Berserk"), (2, "Of Mine")];
        assert_eq!(
            rows(&conn),
            named(&berserk),
            "beside issues: {beside_issues}"
        );
        assert_eq!(edits(&conn), edits_of(&[("Berserk", "Theirs")]));
    }
}

/// The row that gives way, and the passes of a scan that finds a new issue too, each of
/// which reads the rows as the last left them.
#[test]
fn an_early_pass_carries_the_row_too() {
    // As many books of each name, which no pass is to move the row between.
    for (volumes, second) in [(0, 2), (2, 0)] {
        let tree = crate::tests::tempdir("issues-row-early");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let files = [
            &COLLECTED[..volumes],
            &FIRST_RUN[..2],
            &SECOND_RUN[..second],
        ]
        .concat();
        let root = comics(&conn, tree.path(), &files);
        derived(&conn);
        a_person_edits(&conn, "Daredevil", "Theirs");

        reads_issues(&conn, true);
        added(&conn, &root, &["Hulk/Hulk 181.cbz", "Hulk/Hulk 182.cbz"]);
        let passes = filled(&conn);
        assert!(!passes.is_empty(), "the fixture");
        for pass in passes {
            assert_eq!(pass[0], (1, FIRST.to_owned()), "{pass:?}");
        }
        assert_eq!(edits(&conn), edits_of(&[(FIRST, "Theirs")]));
        settled(&mut conn);
        assert_eq!(edits(&conn), edits_of(&[(FIRST, "Theirs")]));
    }
}

/// A person's rule filed the volumes and the issues in one series, and is gone. As many
/// read the title as the run, which comes later by name and is the issues'.
#[test]
fn every_pass_gives_a_row_the_same_of_two_names() {
    let tree = crate::tests::tempdir("issues-row-passes");
    let library = store();
    let mut conn = library.conn();
    let files = [&COLLECTED[..2], &FIRST_RUN[..2]].concat();
    let root = comics(&conn, tree.path(), &files);
    a_rule_files(&conn, "Daredevil", "Of Mine");
    derived(&conn);
    assert_eq!(rows(&conn), named(&[(1, "Of Mine")]), "the fixture");
    a_person_edits(&conn, "Of Mine", "Theirs");

    sql(&conn, "DELETE FROM rule WHERE set_series = 'Of Mine'");
    added(&conn, &root, &["Hulk/Hulk 181.cbz", "Hulk/Hulk 182.cbz"]);
    let passes = filled(&conn);
    assert!(!passes.is_empty(), "the fixture");
    for pass in passes {
        assert_eq!(pass[0], (1, FIRST.to_owned()), "{pass:?}");
    }
    settled(&mut conn);
    assert_eq!(edits(&conn), edits_of(&[(FIRST, "Theirs")]));
}

/// The one book of the run that shows is an annual numbered by its year, which is no
/// issue. On a tie its series takes the row as one of issues all the same.
#[test]
fn a_row_goes_with_an_annual_to_the_series_of_its_issues() {
    let tree = crate::tests::tempdir("issues-row-annual");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let files = [
        "Thor/Thor v1 (1966)/Thor v1 Annual 1966.cbz",
        "Thor/Thor v1 (1966)/Thor v1 Special 001 (1966).cbz",
        "Thor/Thor v11 (2001).cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);
    let shown: Vec<String> = shown(&conn).into_iter().map(|book| book.0).collect();
    assert_eq!(shown, [files[0], files[2]].map(file_name), "the fixture");
    a_person_edits(&conn, "Thor", "Theirs");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(edits(&conn), edits_of(&[("Thor v1 (1966)", "Theirs")]));
    assert_eq!(series(&conn)[&file_name(files[2])], "Thor");
}

/// With the rule off the books of both directories are of one series but for the last
/// file of `Batman`'s. An edited row has the name of that series, and the other takes the
/// one of its last file. As the rule returns most of the edited row's books are
/// `Batman`'s, and it goes back to `Superman`'s all the same.
#[test]
fn a_row_goes_back_to_the_series_it_had() {
    // Whose books come to be most of the row's: beside an edited row, and alone.
    for both_are_edited in [false, true] {
        let tree = crate::tests::tempdir("issues-row-back");
        let library = store();
        let mut conn = library.conn();
        let files = [
            "Batman/One Shots/Batman - Ego 001.cbz",
            "Batman/One Shots/Batman - Hush 002.cbz",
            "Batman/One Shots/Batman - Noel 003.cbz",
            "Batman/One Shots/Batman Special v1 004.cbz",
            "Superman/One Shots/Superman - Kal 005.cbz",
            "Superman/One Shots/Superman - Peace 006.cbz",
        ];
        comics(&conn, tree.path(), &files);
        derived(&conn);
        let before = [(1, "Batman - One Shots"), (2, "Superman - One Shots")];
        assert_eq!(rows(&conn), named(&before), "the fixture");
        a_person_edits(&conn, "Superman - One Shots", "Theirs");
        if both_are_edited {
            a_person_edits(&conn, "Batman - One Shots", "Its own");
        }
        let edited = edits(&conn);

        for _ in 0..2 {
            reads_issues(&conn, false);
            settled(&mut conn);
            let off = if both_are_edited {
                [(1, "One Shots"), (2, "Superman - One Shots")]
            } else {
                [(1, "Batman Special"), (2, "One Shots")]
            };
            assert_eq!(rows(&conn)[..2], named(&off));

            reads_issues(&conn, true);
            settled(&mut conn);
            assert_eq!(rows(&conn)[..2], named(&before));
            assert_eq!(edits(&conn), edited);
        }
    }
}

/// The title is a series of its own too, of issues or of volumes, so its row keeps its name
/// throughout. With the rule off it has the run's books, which are more than its own.
#[test]
fn a_row_that_kept_its_name_keeps_it_as_the_rule_returns() {
    let issues = ["Daredevil/Daredevil 001.cbz", "Daredevil/Daredevil 002.cbz"];
    for own in [&issues, &COLLECTED[..2]] {
        let tree = crate::tests::tempdir("issues-row-kept");
        let library = store();
        let mut conn = library.conn();
        comics(&conn, tree.path(), &[own, &SECOND_RUN[..]].concat());
        derived(&conn);
        let before = named(&[(1, "Daredevil"), (2, SECOND)]);
        assert_eq!(rows(&conn), before, "the fixture");
        a_person_edits(&conn, "Daredevil", "Theirs");

        for on in [false, true] {
            reads_issues(&conn, on);
            settled(&mut conn);
            assert_eq!(rows(&conn), before, "turned on: {on}");
            assert_eq!(edits(&conn), edits_of(&[("Daredevil", "Theirs")]));
        }
        let kept = "SELECT count(*) FROM series WHERE issue_name IS NOT NULL";
        assert_eq!(scalar(&conn, kept), 0, "no name is kept once each is back");
    }
}

/// A second edited row has more of the directory's books, all added while the rule was off.
#[test]
fn a_row_goes_back_before_one_with_more_of_its_books() {
    let tree = crate::tests::tempdir("issues-row-back-first");
    let library = store();
    let mut conn = library.conn();
    let run = ["Fall/Thor v1 001 (1966).cbz", "Fall/Thor v1 002 (1966).cbz"];
    let root = comics(&conn, tree.path(), &run);
    derived(&conn);
    a_person_edits(&conn, "Fall", "Theirs");
    reads_issues(&conn, false);
    settled(&mut conn);
    let later = [
        "Fall/Batman v1 011 (1990).cbz",
        "Fall/Batman v2 012 (1991).cbz",
        "Fall/Batman v3 013 (1992).cbz",
    ];
    added(&conn, &root, &later);
    settled(&mut conn);
    assert_eq!(rows(&conn), named(&[(1, "Thor"), (2, "Batman")]));
    a_person_edits(&conn, "Batman", "Later");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "Fall"), (2, "Batman")]));
}

/// With the rule off the one volume shows a file of `Fall`, whose row has no edits, and
/// hides every issue of the edited row's own series.
#[test]
fn a_row_goes_back_to_a_series_it_only_hides() {
    let tree = crate::tests::tempdir("issues-row-back-hidden");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Fall/01 Prologue.cbz",
        "Fall/02 Thor v1 126 (1966).cbz",
        "Thor/Thor v1 (1966)/Thor v1 128 (1966).cbz",
        "Thor/Thor v1 (1966)/Thor v1 129 (1966).cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);
    let before = named(&[(1, "Fall"), (2, "Thor v1 (1966)")]);
    assert_eq!(rows(&conn), before, "the fixture");
    a_person_edits(&conn, "Thor v1 (1966)", "Theirs");

    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(rows(&conn), named(&[(1, "Fall"), (2, "Thor")]));
    let shown: Vec<_> = shown(&conn).into_iter().map(|shown| shown.0).collect();
    assert_eq!(shown, [file_name(files[0]), file_name(files[1])]);

    reads_issues(&conn, true);
    settled(&mut conn);
    assert_eq!(rows(&conn), before);
}

/// The row's one file went before issues were read, and others are in its directory now.
#[test]
fn a_row_with_a_missing_book_alone_goes_nowhere() {
    let tree = crate::tests::tempdir("issues-row-missing");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &["Fall/Thor v1 001 (1966).cbz"]);
    derived(&conn);
    a_person_edits(&conn, "Thor", "Theirs");
    read_by(&conn, 11, &root, "Fall/Thor v1 001 (1966).cbz");
    taken(&conn, &root, &["Fall/Thor v1 001 (1966).cbz"]);
    settled(&mut conn);
    added(&conn, &root, &["Fall/Batman v1 002 (1990).cbz"]);
    settled(&mut conn);
    let missing = "SELECT count(*) FROM work WHERE missing_since IS NOT NULL";
    assert_eq!(scalar(&conn, missing), 1, "the fixture");
    assert_eq!(rows(&conn), named(&[(1, "Thor"), (2, "Batman")]));

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, "Thor"), (2, "Fall")]));
}

/// With the rule off a title splits into its runs by year, and its edited row goes with
/// the volumes. As the rule returns that row holds no issue, and gets its name back all
/// the same. Not where its volumes read the name it has, for another run of volumes that
/// came meanwhile.
#[test]
fn a_row_with_no_issue_gets_its_name_back() {
    for another_run_came in [false, true] {
        let tree = crate::tests::tempdir("issues-row-no-issue");
        let library = store();
        let mut conn = library.conn();
        let files = [
            "X-Force/X-Force v1 Annual 1998.cbz",
            "X-Force/X-Force 001.cbz",
            "Collected/X-Force/X-Force v01 (2010).cbz",
            "Collected/X-Force/X-Force v02 (2011).cbz",
            "Collected/X-Force/X-Force v03 (2012).cbz",
            "Old/X-Force v1 001 (1991).cbz",
            "Old/X-Force v1 002 (1991).cbz",
        ];
        let root = comics(&conn, tree.path(), &files);
        derived(&conn);
        a_person_edits(&conn, "X-Force", "Theirs");
        let row = |conn: &Connection| {
            let edited = "SELECT id FROM series WHERE custom_cover_sha256 = 'Theirs'";
            (
                scalar(conn, edited),
                edits(conn).into_keys().collect::<Vec<_>>(),
            )
        };
        let (id, _) = row(&conn);

        reads_issues(&conn, false);
        settled(&mut conn);
        assert_eq!(row(&conn), (id, vec!["X-Force (2010)".to_owned()]));
        if another_run_came {
            let volumes = [
                "Older/X-Force v01 (1995).cbz",
                "Older/X-Force v02 (1996).cbz",
            ];
            added(&conn, &root, &volumes);
            settled(&mut conn);
        }

        reads_issues(&conn, true);
        settled(&mut conn);

        let name = ["X-Force", "X-Force (2010)"][usize::from(another_run_came)];
        assert_eq!(
            row(&conn),
            (id, vec![name.to_owned()]),
            "{another_run_came}"
        );
        assert_eq!(series(&conn)[&file_name(files[2])], name);
        assert_eq!(series(&conn)[&file_name(files[1])], "X-Force");
    }
}

/// The row's books leave it with the rule off, and another file is in their directory. As
/// the rule returns it has no book, or one that reads the name it has, which it goes with.
#[test]
fn a_row_with_no_book_left_gets_its_name_back() {
    for has_another in [false, true] {
        let tree = crate::tests::tempdir("issues-row-emptied");
        let library = store();
        let mut conn = library.conn();
        let issues = [
            "Civil War/Thor v1 001 (1966).cbz",
            "Civil War/Thor v1 002 (1966).cbz",
        ];
        let root = comics(&conn, tree.path(), &issues);
        derived(&conn);
        a_person_edits(&conn, "Civil War", "Theirs");
        reads_issues(&conn, false);
        settled(&mut conn);
        assert_eq!(rows(&conn), named(&[(1, "Thor")]), "the fixture");

        let others = [
            "Civil War/Hulk v1 003 (1968).cbz",
            "Thor/Thor v1 007 (1967).cbz",
        ];
        if has_another {
            taken(&conn, &root, &issues);
        } else {
            a_rule_files(&conn, "Thor", "Of Mine");
        }
        added(&conn, &root, &others[..1 + usize::from(has_another)]);
        settled(&mut conn);
        let held = scalar(&conn, "SELECT count(*) FROM work WHERE series_id = 1");
        assert_eq!(held, i64::from(has_another), "the fixture");
        reads_issues(&conn, true);
        settled(&mut conn);

        let name = ["Civil War", "Thor"][usize::from(has_another)];
        assert!(rows(&conn).contains(&(1, name.to_owned())), "{has_another}");
        assert_eq!(edits(&conn), edits_of(&[(name, "Theirs")]), "{has_another}");
        assert_eq!(series(&conn)[&file_name(others[0])], "Civil War");
    }
}

/// With the rule off the issues' row goes to their title and a new row has the volume of
/// its old name, in a library directory with no issue or beside them. That row gives the
/// name back, unless it has edits of its own.
#[test]
fn a_row_gets_its_name_back_from_volumes_apart() {
    for (is_apart, is_edited, other_is_edited) in [
        (true, true, false),
        (false, true, false),
        (true, false, false),
        (true, true, true),
    ] {
        let case = format!("apart: {is_apart}, edited: {is_edited}, both: {other_is_edited}");
        let tree = crate::tests::tempdir("issues-row-back-apart");
        let library = store();
        let mut conn = library.conn();
        let issues = [
            "Civil War/Thor v1 001 (1966).cbz",
            "Civil War/Thor v1 002 (1966).cbz",
        ];
        let volume = "Collected/Civil War/Civil War v01.cbz";
        if is_apart {
            comics_in(&conn, tree.path(), "collected", &[volume]);
            comics(&conn, tree.path(), &issues);
        } else {
            comics(&conn, tree.path(), &[&issues[..], &[volume]].concat());
        }
        derived(&conn);
        let before = rows(&conn);
        assert_eq!(before.len(), 1, "the fixture");
        if is_edited {
            a_person_edits(&conn, "Civil War", "Theirs");
        }

        reads_issues(&conn, false);
        settled(&mut conn);
        let apart = rows(&conn);
        assert_eq!(
            apart,
            named(&[(before[0].0, "Thor"), (apart[1].0, "Civil War")])
        );
        if other_is_edited {
            a_person_edits(&conn, "Civil War", "Its own");
        }

        reads_issues(&conn, true);
        settled(&mut conn);

        let named: Vec<_> = (rows(&conn).into_iter())
            .filter(|row| row.1 == "Civil War")
            .collect();
        let has_it = if other_is_edited {
            &apart[1..]
        } else {
            &before[..]
        };
        assert_eq!(named, has_it, "{case}");
        assert_eq!(series(&conn)[&file_name(issues[0])], "Civil War");
        assert_eq!(series(&conn)[&file_name(volume)], "Civil War");
        let theirs = if other_is_edited { "Thor" } else { "Civil War" };
        if is_edited {
            assert_eq!(edits(&conn)[theirs], edited("Theirs"), "{case}");
        }
    }
}

/// A manga in a library directory of its own has the title an edited row of issues goes
/// to with the rule off. It keeps the name with its volumes there, and with them gone.
#[test]
fn a_manga_row_gives_no_name_away_though_its_files_are_gone() {
    for is_gone in [false, true] {
        let tree = crate::tests::tempdir("issues-row-manga-gone");
        let library = store();
        let mut conn = library.conn();
        let issues = [
            "Batman/Hulk v1 001 (1966).cbz",
            "Batman/Hulk v1 002 (1966).cbz",
        ];
        comics(&conn, tree.path(), &issues);
        let volumes = ["Hulk/Hulk v01.cbz", "Hulk/Hulk v02.cbz"];
        let manga = comics_in(&conn, tree.path(), "manga", &volumes);
        derived(&conn);
        a_person_edits(&conn, "Batman", "Theirs");
        let before = rows(&conn);
        if is_gone {
            read_by(&conn, 11, &manga, volumes[0]);
            read_by(&conn, 12, &manga, volumes[1]);
            taken(&conn, &manga, &volumes);
            settled(&mut conn);
            let missing = "SELECT count(*) FROM work WHERE missing_since IS NOT NULL";
            assert_eq!(scalar(&conn, missing), 2, "the fixture");
        }

        reads_issues(&conn, false);
        settled(&mut conn);

        assert_eq!(rows(&conn), before, "gone: {is_gone}");
        assert_eq!(series(&conn)[&file_name(issues[0])], "Hulk");
    }
}

/// A manga in a library directory of its own splits into runs while no issue is read, and
/// the edited row goes with most of its volumes. It stays with them as issues are read
/// again, with a volume missing too, though the volume with no year has the old name. And
/// where an older volume came as the issues did, it has the run's new name. The volumes
/// that a rule files under the old name take the edits along only if they are most: with
/// the run's first among them, no other reads the name the row has either.
#[test]
fn a_manga_row_stays_with_its_volumes_as_issues_return() {
    #[derive(Debug, PartialEq)]
    enum Then {
        Nothing,
        Gone,
        GoneBefore,
        Older,
        /// Those of these years, and the row is to have this name.
        Leave(&'static str, &'static str),
    }
    for by_the_rule in [true, false] {
        for then in [
            Then::Nothing,
            Then::Gone,
            Then::GoneBefore,
            Then::Older,
            Then::Leave("(2011)", "Dororo (2010)"),
            Then::Leave("(2010)", "Dororo (2011)"),
            Then::Leave("(201[01])", "Dororo (2012)"),
            Then::Leave("(201[012])", "Dororo"),
        ] {
            let case = format!("{then:?}, by the rule: {by_the_rule}");
            let tree = crate::tests::tempdir("issues-row-manga-split");
            let library = store();
            let mut conn = library.conn();
            let issues = ["Thor/Thor 001.cbz", "Thor/Thor 002.cbz"];
            let comics = comics(&conn, tree.path(), &issues);
            let volumes = [
                "Dororo/Dororo v01 (2010).cbz",
                "Dororo/Dororo v02 (2011).cbz",
                "Dororo/Dororo v03 (2012).cbz",
                "Dororo/Dororo v04 (2013).cbz",
                "Loose/Dororo v05.cbz",
            ];
            let manga = comics_in(&conn, tree.path(), "manga", &volumes);
            derived(&conn);
            a_person_edits(&conn, "Dororo", "Theirs");
            read_by(&conn, 11, &manga, volumes[3]);

            if by_the_rule {
                reads_issues(&conn, false);
            } else {
                taken(&conn, &comics, &issues);
            }
            settled(&mut conn);
            let another_run = [
                "Other/Dororo v01 (1995).cbz",
                "Other/Dororo v02 (1996).cbz",
                "Other/Dororo v04 (1998).cbz",
            ];
            added(&conn, &manga, &another_run);
            settled(&mut conn);
            assert_eq!(edits(&conn), edits_of(&[("Dororo (2010)", "Theirs")]));
            assert_eq!(series(&conn)[&file_name(volumes[4])], "Dororo");

            if matches!(then, Then::Gone | Then::GoneBefore) {
                taken(&conn, &manga, &volumes[3..4]);
            }
            if then == Then::GoneBefore {
                settled(&mut conn);
            }
            if then == Then::Older {
                added(&conn, &manga, &["Dororo/Dororo v00 (2009).cbz"]);
            }
            if let Then::Leave(years, _) = then {
                a_rule_files(&conn, years, "Dororo");
            }
            if by_the_rule {
                reads_issues(&conn, true);
            } else {
                added(&conn, &comics, &issues[..1]);
            }
            settled(&mut conn);

            let run = match then {
                Then::Older => "Dororo (2009)",
                Then::Leave(_, run) => run,
                _ => "Dororo (2010)",
            };
            assert_eq!(edits(&conn), edits_of(&[(run, "Theirs")]), "{case}");
            assert_eq!(series(&conn)[&file_name(volumes[2])], run, "{case}");
        }
    }
}

/// Rules file volumes of the row in other series as issues return: of another title, or
/// named as a run of its own that the title does not split into, or that has a row. Those
/// take no row along, nor does a run while a volume reads the name the row has, so the
/// edits go where the rest is, however few they are. So they do after a scan that was
/// cancelled part way.
#[test]
fn a_manga_row_goes_by_the_volumes_left_to_its_title() {
    type Rules = &'static [(&'static str, &'static str)];
    // The rules, whether the other run goes, and a volume that is left.
    let cases: [(Rules, bool, usize); 8] = [
        (&[("(201[023])", "Another"), ("(2011)", "Dororo")], false, 1),
        (
            &[("(201[23])", "Joined"), ("(201[01])", "Dororo")],
            false,
            1,
        ),
        (&[("(201[01])", "Joined")], true, 3),
        (&[("(201[012])", "Joined")], true, 3),
        (&[("(201[01])", "Dororo (2011)")], true, 3),
        (
            &[("(201[02])", "Dororo (1995)"), ("(2013)", "Dororo")],
            false,
            3,
        ),
        (
            &[
                ("(2010)", "Dororo (2011)"),
                ("(2012)", "Dororo"),
                ("(2013)", "Joined"),
                ("v05", "Dororo (2010)"),
            ],
            false,
            2,
        ),
        (
            &[("(2010)", "Dororo (2015)"), ("(201[23])", "Dororo")],
            false,
            2,
        ),
    ];
    for (rules, is_whole, left) in cases {
        for cancelled_at in [None, Some(0), Some(1), Some(2), Some(4)] {
            let case = format!("{rules:?}, cancelled at {cancelled_at:?}");
            let tree = crate::tests::tempdir("issues-row-manga-third");
            let library = store();
            let mut conn = library.conn();
            comics(&conn, tree.path(), &["Thor/Thor 001.cbz"]);
            let volumes = [
                "Dororo/Dororo v01 (2010).cbz",
                "Dororo/Dororo v02 (2011).cbz",
                "Dororo/Dororo v03 (2012).cbz",
                "Dororo/Dororo v04 (2013).cbz",
                "Loose/Dororo v05.cbz",
            ];
            let manga = comics_in(&conn, tree.path(), "manga", &volumes);
            derived(&conn);
            a_person_edits(&conn, "Dororo", "Theirs");
            reads_issues(&conn, false);
            let another_run = [
                "Other/Dororo v01 (1995).cbz",
                "Other/Dororo v02 (1996).cbz",
                "Other/Dororo v06 (1997).cbz",
            ];
            added(&conn, &manga, &another_run);
            settled(&mut conn);
            let before = edits_of(&[("Dororo (2010)", "Theirs")]);
            assert_eq!(edits(&conn), before, "the fixture");

            if is_whole {
                taken(&conn, &manga, &another_run);
            }
            for (years, series) in rules {
                a_rule_files(&conn, years, series);
            }
            reads_issues(&conn, true);
            if let Some(books) = cancelled_at {
                let watch = Recording::cancelling(move |(step, done, _)| {
                    step == Step::Writing && done == books
                });
                let outcome =
                    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch)
                        .expect("derives");
                assert!(
                    matches!(outcome, Outcome::Cancelled(Step::Writing)),
                    "{case}: {outcome:?}"
                );
            }
            settled(&mut conn);

            assert_eq!(series(&conn)[&file_name(volumes[left])], "Dororo", "{case}");
            assert_eq!(edits(&conn), edits_of(&[("Dororo", "Theirs")]), "{case}");
        }
    }
}

/// The row took the name that its issues read, and has volumes of its old title by a rule
/// that is gone as issues return. The rules for runs take no row to a run of a title it is
/// not named for, so only the old name brings the edits back.
#[test]
fn a_manga_row_named_for_another_title_goes_back_to_its_own() {
    let tree = crate::tests::tempdir("issues-row-manga-other-title");
    let library = store();
    let mut conn = library.conn();
    let issues = [
        "Dororo/Thor v1 001 (1966).cbz",
        "Dororo/Thor v1 002 (1966).cbz",
        "Hulk/Hulk 001.cbz",
    ];
    let comics = comics(&conn, tree.path(), &issues);
    derived(&conn);
    a_person_edits(&conn, "Dororo", "Theirs");
    reads_issues(&conn, false);
    settled(&mut conn);
    a_rule_files(&conn, "(201[012])", "Thor");
    let volumes = [
        "Dororo/Dororo v01 (2010).cbz",
        "Dororo/Dororo v02 (2011).cbz",
        "Dororo/Dororo v03 (2012).cbz",
        "Other/Dororo v01 (1995).cbz",
        "Other/Dororo v02 (1996).cbz",
    ];
    comics_in(&conn, tree.path(), "manga", &volumes);
    taken(&conn, &comics, &issues[..2]);
    settled(&mut conn);
    assert_eq!(edits(&conn), edits_of(&[("Thor", "Theirs")]), "the fixture");
    assert_eq!(series(&conn)[&file_name(volumes[0])], "Thor", "the fixture");

    conn.execute("DELETE FROM rule WHERE set_series = 'Thor'", [])
        .expect("deletes the rule");
    a_rule_files(&conn, "(2012)", "Dororo");
    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(series(&conn)[&file_name(volumes[0])], "Dororo (2010)");
    assert_eq!(series(&conn)[&file_name(volumes[2])], "Dororo");
    assert_eq!(edits(&conn), edits_of(&[("Dororo", "Theirs")]));
}

const OTHER_RUN: [&str; 5] = [
    "Other/Dororo v01 (1995).cbz",
    "Other/Dororo v02 (2011).cbz",
    "Other/Dororo v03 (2012).cbz",
    "Other/Dororo v05 (2013).cbz",
    "Other/Dororo v06 (2014).cbz",
];
const THIRD_RUN: [&str; 2] = ["Third/Dororo v01 (1980).cbz", "Third/Dororo v02 (1981).cbz"];

/// A manga's row does not get the run most of its books are in, as the row that shows
/// `of_run` does, and a rule files one volume under the title. That one brings the edits
/// back as `issue` is read again, also after a scan that was cancelled. `others` are the
/// title's files beside the row's.
fn the_run_goes_to_another_row(issue: &str, others: &[&str], of_run: &str) {
    for is_cancelled in [false, true] {
        let case = format!("{issue}, cancelled: {is_cancelled}");
        let tree = crate::tests::tempdir("issues-row-manga-no-run");
        let library = store();
        let mut conn = library.conn();
        comics(&conn, tree.path(), &[issue]);
        let volumes = [
            "Dororo/Dororo v01 (2010).cbz",
            "Dororo/Dororo v02 (2011).cbz",
            "Dororo/Dororo v03 (2012).cbz",
            "Dororo/Dororo v04 (2020).cbz",
        ];
        let manga = comics_in(&conn, tree.path(), "manga", &volumes);
        derived(&conn);
        a_person_edits(&conn, "Dororo", "Theirs");
        reads_issues(&conn, false);
        added(&conn, &manga, others);
        settled(&mut conn);
        let before = edits_of(&[("Dororo (2010)", "Theirs")]);
        assert_eq!(edits(&conn), before, "the fixture: {case}");
        let is_a_book = series(&conn).contains_key(&file_name(issue));
        assert_eq!(is_a_book, issue == of_run, "the fixture: {case}");

        // The first volume goes: the run has a later year, and no file reads the row's name.
        taken(&conn, &manga, &volumes[..1]);
        if others.contains(&OTHER_RUN[0]) {
            taken(&conn, &manga, &OTHER_RUN[..1]);
        }
        a_rule_files(&conn, "(2020)", "Dororo");
        reads_issues(&conn, true);
        if is_cancelled {
            let watch = Recording::cancelling(|(step, _, _)| step == Step::Writing);
            let outcome = derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch)
                .expect("derives");
            assert!(
                matches!(outcome, Outcome::Cancelled(Step::Writing)),
                "{case}: {outcome:?}"
            );
        }
        settled(&mut conn);

        let series = series(&conn);
        assert_eq!(series[&file_name(of_run)], "Dororo (2011)", "{case}");
        assert_eq!(series[&file_name(volumes[3])], "Dororo", "{case}");
        assert_eq!(edits(&conn), edits_of(&[("Dororo", "Theirs")]), "{case}");
    }
}

/// The row that gets the run holds more of its books. No row holds an issue: with the rule
/// off this one is a loose chapter, and in no series.
#[test]
fn a_manga_row_whose_run_a_larger_row_takes_goes_back_to_the_title() {
    let others = [&OTHER_RUN[..], &THIRD_RUN].concat();
    the_run_goes_to_another_row("Thor/Thor 001.cbz", &others, OTHER_RUN[4]);
}

/// The row that gets the run holds issues, and goes back to that name in the same scan. No
/// row goes by the rules for runs then.
#[test]
fn a_manga_row_whose_run_issues_take_goes_back_to_the_title() {
    let issue = "Dororo (2011)/Thor v1 001 (1966).cbz";
    the_run_goes_to_another_row(issue, &THIRD_RUN, issue);
}

/// The name kept is a run's, whose other run is edited too, and a rule files the one volume
/// left of it there. The run's first volume is of the title now, which the other run's row
/// takes: nothing but the name kept brings these edits back.
#[test]
fn a_manga_row_goes_back_to_the_name_of_a_run() {
    let tree = crate::tests::tempdir("issues-row-manga-run-name");
    let library = store();
    let mut conn = library.conn();
    comics(&conn, tree.path(), &["Thor/Thor 001.cbz"]);
    let volumes = [
        "Dororo/Dororo v01 (2010).cbz",
        "Dororo/Dororo v02 (2011).cbz",
        "Other/Dororo v01 (1995).cbz",
        "Other/Dororo v02 (1996).cbz",
    ];
    let manga = comics_in(&conn, tree.path(), "manga", &volumes);
    derived(&conn);
    a_person_edits(&conn, "Dororo (2010)", "Theirs");
    a_person_edits(&conn, "Dororo (1995)", "Its own");
    reads_issues(&conn, false);
    settled(&mut conn);
    added(&conn, &manga, &["Dororo/Dororo v00 (2009).cbz"]);
    taken(&conn, &manga, &volumes[..1]);
    settled(&mut conn);
    let renamed = edits_of(&[("Dororo (1995)", "Its own"), ("Dororo (2009)", "Theirs")]);
    assert_eq!(edits(&conn), renamed, "the fixture");

    a_rule_files(&conn, "(2011)", "Dororo (2010)");
    reads_issues(&conn, true);
    settled(&mut conn);

    let back = edits_of(&[("Dororo", "Its own"), ("Dororo (2010)", "Theirs")]);
    assert_eq!(edits(&conn), back);
    assert_eq!(series(&conn)[&file_name(volumes[1])], "Dororo (2010)");
}

/// The row that has its old name has edits too, and a rule files volumes of it in a
/// series with no row: one, or most of them. Without an issue it goes by none of the names
/// its books read.
#[test]
fn a_manga_row_that_is_refused_its_name_goes_to_no_other() {
    for filed in ["^Dororo v01", "^Dororo v0[12]"] {
        let tree = crate::tests::tempdir("issues-row-manga-refused");
        let library = store();
        let mut conn = library.conn();
        comics(&conn, tree.path(), &["Thor/Thor 001.cbz"]);
        let volumes = [
            "Dororo/Dororo v01 (2010).cbz",
            "Dororo/Dororo v02 (2011).cbz",
            "Dororo/Dororo v03 (2012).cbz",
            "Loose/Dororo v05.cbz",
        ];
        let manga = comics_in(&conn, tree.path(), "manga", &volumes);
        derived(&conn);
        a_person_edits(&conn, "Dororo", "Theirs");
        reads_issues(&conn, false);
        let another_run = [
            "Other/Dororo v11 (1995).cbz",
            "Other/Dororo v12 (1996).cbz",
            "Other/Dororo v01 (1994).cbz",
        ];
        added(&conn, &manga, &another_run);
        settled(&mut conn);
        a_person_edits(&conn, "Dororo", "Its own");
        let before = edits(&conn);
        assert_eq!(before["Dororo (2010)"], edited("Theirs"), "the fixture");

        taken(&conn, &manga, &another_run);
        a_rule_files(&conn, filed, "Joined");
        reads_issues(&conn, true);
        settled(&mut conn);

        assert_eq!(series(&conn)[&file_name(volumes[2])], "Dororo", "{filed}");
        assert_eq!(edits(&conn), before, "{filed}");
    }
}

/// The row that kept its name with the rule off has a volume apart, and an edited row's
/// issues read that name again. Nothing is to be given back, so it keeps the name.
#[test]
fn a_row_apart_that_has_its_name_still_gives_it_to_no_edited_row() {
    let tree = crate::tests::tempdir("issues-row-apart-keeps");
    let library = store();
    let mut conn = library.conn();
    let issues = [
        "Civil War/Thor v1 001 (1966).cbz",
        "Civil War/Civil War v1 002 (2006).cbz",
        "Hulk/Civil War v2 003 (2007).cbz",
    ];
    comics_in(
        &conn,
        tree.path(),
        "apart",
        &["Civil War/Civil War v05.cbz"],
    );
    comics(&conn, tree.path(), &issues);
    derived(&conn);
    reads_issues(&conn, false);
    settled(&mut conn);
    a_person_edits(&conn, "Thor", "Theirs");
    let id = |conn: &Connection| {
        let mut found = rows(conn).into_iter().filter(|row| row.1 == "Civil War");
        found.next().expect("the row").0
    };
    let before = id(&conn);

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(id(&conn), before);
    assert_eq!(edits(&conn), edits_of(&[("Thor", "Theirs")]));
}

/// Most of the row's files are renamed within their directory in the scan that starts
/// reading issues, and those that are where they were read its name.
#[test]
fn a_row_goes_with_most_of_its_books_though_they_are_renamed() {
    let tree = crate::tests::tempdir("issues-row-most-renamed");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let files = [
        "Fall/Thor v1 001 (1966).cbz",
        "Fall/Thor v1 002 (1966).cbz",
        "Thor/Thor v1 003 (1966).cbz",
        "Fall/Batman v1 009 (1990).cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    a_person_edits(&conn, "Thor", "Theirs");
    renamed(&conn, &root, files[0], "Fall/Thor v1 011 (1966).cbz");
    renamed(&conn, &root, files[1], "Fall/Thor v1 012 (1966).cbz");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(edits(&conn), edits_of(&[("Fall", "Theirs")]));
}

/// A manga came to a row's old name while the rule was off. It gives the name back, but
/// not with its files gone: it would have the title of the issues till they return. That
/// is for a manga in a library directory of its own.
#[test]
fn a_manga_row_with_its_files_gone_gives_no_name_back() {
    for (is_gone, is_apart) in [(false, true), (true, true), (true, false)] {
        let tree = crate::tests::tempdir("issues-row-manga-came");
        let library = store();
        let mut conn = library.conn();
        let issues = [
            "Batman/Hulk v1 001 (1966).cbz",
            "Batman/Hulk v1 002 (1966).cbz",
        ];
        let comics = comics(&conn, tree.path(), &issues);
        derived(&conn);
        reads_issues(&conn, false);
        settled(&mut conn);
        let volumes = ["Volumes/Batman v01.cbz", "Volumes/Batman v02.cbz"];
        let manga = if is_apart {
            comics_in(&conn, tree.path(), "manga", &volumes)
        } else {
            added(&conn, &comics, &volumes);
            comics
        };
        settled(&mut conn);
        assert_eq!(rows(&conn), named(&[(1, "Hulk"), (2, "Batman")]));
        if is_gone {
            read_by(&conn, 11, &manga, volumes[0]);
            read_by(&conn, 12, &manga, volumes[1]);
            taken(&conn, &manga, &volumes);
            settled(&mut conn);
        }

        reads_issues(&conn, true);
        settled(&mut conn);

        let batman = if is_gone && is_apart { 2 } else { 1 };
        assert!(
            rows(&conn).contains(&(batman, "Batman".to_owned())),
            "gone: {is_gone}, apart: {is_apart}, {:?}",
            rows(&conn)
        );
        let missing = "SELECT count(*) FROM work w JOIN series s ON s.id = w.series_id
                        WHERE w.missing_since IS NOT NULL AND s.sort_title = 'Batman'";
        let stay = if is_gone && is_apart { 2 } else { 0 };
        assert_eq!(scalar(&conn, missing), stay);
        assert_eq!(series(&conn)[&file_name(issues[0])], "Batman");
    }
}

/// Two rows want a name that a volume apart has: the one that had it, and an edited one.
/// The edited one gets it in the first of several passes, or in the only one.
#[test]
fn an_edited_row_goes_before_one_that_gets_its_name_back() {
    for early in [false, true] {
        let tree = crate::tests::tempdir("issues-row-passes");
        let library = store();
        let mut conn = library.conn();
        let issues = [
            "Civil War/Thor v1 001 (1966).cbz",
            "Civil War/Thor v1 002 (1966).cbz",
            "Civil War/Hulk v1 003 (1968).cbz",
            "Civil War/Hulk v1 004 (1968).cbz",
            "Civil War/Hulk v1 005 (1968).cbz",
        ];
        let root = comics(&conn, tree.path(), &issues);
        comics_in(
            &conn,
            tree.path(),
            "apart",
            &["Civil War/Civil War v01.cbz"],
        );
        derived(&conn);
        reads_issues(&conn, false);
        settled(&mut conn);
        assert_eq!(rows(&conn)[0], (1, "Hulk".to_owned()), "the fixture");
        a_person_edits(&conn, "Thor", "Theirs");

        reads_issues(&conn, true);
        for issue in issues {
            rewritten(&conn, &root, issue);
        }
        added(&conn, &root, &["Aaa/Aaa 001.cbz", "Zed/Zed 001.cbz"]);
        if early {
            assert!(filled(&conn).len() > 1, "the fixture");
        } else {
            derived(&conn);
        }
        settled(&mut conn);

        assert_eq!(
            edits(&conn),
            edits_of(&[("Civil War", "Theirs")]),
            "{early}"
        );
        assert_eq!(series(&conn)[&file_name(issues[0])], "Civil War");
    }
}

/// With the rule off three rows want two names, and two of them have each other's books
/// under their own. Nothing a row holds reads its name as the rule returns.
#[test]
fn two_rows_with_each_others_books_keep_their_names_as_the_rule_returns() {
    let tree = crate::tests::tempdir("issues-row-crossed");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Hulk/Hulk v2 (1998-2009)/Hulk 002 (1998).cbz",
        "Hulk/Hulk v2 (1998-2009)/Hulk 003 (1999).cbz",
        "Hulk/Later v1 001 (1990).cbz",
        "Later/Hulk v1 002 (1964).cbz",
    ];
    comics(&conn, tree.path(), &files);
    derived(&conn);
    let before = named(&[(1, "Hulk"), (2, "Hulk v2 (1998-2009)"), (3, "Later")]);
    assert_eq!(rows(&conn), before, "the fixture");
    for (id, name) in &before {
        a_person_edits(&conn, name, &format!("Of {id}"));
    }
    let was = (series(&conn), edits(&conn));

    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(rows(&conn), before);
    assert_ne!(series(&conn), was.0, "the fixture");

    reads_issues(&conn, true);
    settled(&mut conn);
    assert_eq!(rows(&conn), before);
    assert_eq!((series(&conn), edits(&conn)), was);
}

/// The directory of its issues is gone and another's file came to the row while the rule
/// was off, so no book reads the name it had throughout. The directory the file's is in
/// does, and is no book.
#[test]
fn a_row_whose_series_is_gone_goes_with_its_books() {
    let tree = crate::tests::tempdir("issues-row-series-gone");
    let library = store();
    let mut conn = library.conn();
    let issues = ["Daredevil/Daredevil 001.cbz", "Daredevil/Daredevil 002.cbz"];
    let root = comics(&conn, tree.path(), &issues);
    derived(&conn);
    a_person_edits(&conn, "Daredevil", "Theirs");
    reads_issues(&conn, false);
    settled(&mut conn);
    taken(&conn, &root, &issues);
    added(&conn, &root, &FIRST_RUN[..1]);
    settled(&mut conn);
    assert_eq!(rows(&conn), named(&[(1, "Daredevil")]), "the fixture");

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, FIRST)]));
}

/// A file that is no issue reads the name the row leaves, so a later pass must not take it
/// back there.
#[test]
fn no_pass_brings_a_row_back_while_the_rule_goes_off() {
    let tree = crate::tests::tempdir("issues-row-off-passes");
    let library = store();
    let conn = library.conn();
    let files = [
        "Fall/01 Prologue.cbz",
        "Fall/02 Thor v1 126.cbz",
        "Fall/03 Thor v2 127.cbz",
        "Fall/04 Thor v3 128.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    assert_eq!(rows(&conn), named(&[(1, "Fall")]), "the fixture");
    a_person_edits(&conn, "Fall", "Theirs");

    reads_issues(&conn, false);
    added(&conn, &root, &["Aaa/Aaa 001.cbz", "Zed/Zed 001.cbz"]);
    let passes = filled(&conn);

    assert!(!passes.is_empty(), "the fixture");
    for pass in passes.iter().chain([&rows(&conn)]) {
        assert_eq!(pass[0], (1, "Thor".to_owned()));
    }
}

/// The file its row's one book showed is renamed in the scan that starts reading issues,
/// so only the others of its directory say what it is.
#[test]
fn a_row_whose_file_was_renamed_goes_by_its_directory() {
    let tree = crate::tests::tempdir("issues-row-renamed");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(&conn, tree.path(), &FIRST_RUN[..1]);
    derived(&conn);
    a_person_edits(&conn, "Daredevil", "Theirs");
    renamed(&conn, &root, FIRST_RUN[0], FIRST_RUN[1]);

    reads_issues(&conn, true);
    settled(&mut conn);

    assert_eq!(rows(&conn), named(&[(1, FIRST)]));
    assert_eq!(edits(&conn), edits_of(&[(FIRST, "Theirs")]));
}

/// Each chapter is placed in a volume that is an issue while the rule is on, one of the
/// title's and one of a run its years part.
#[test]
fn a_chapter_placed_by_hand_is_back_in_its_volume_with_the_rule_off() {
    let whole = ("Later/Thor v2 001 (1998).cbz", "Thor", 2.0);
    let parted = ("Later/Thor v1 001 (1998).cbz", "Thor (1998)", 1.0);
    for (issue, name, volume) in [whole, parted] {
        let tree = crate::tests::tempdir("issues-row-placement");
        let library = store();
        let mut conn = library.conn();
        reads_issues(&conn, false);
        let files = [
            "First/Thor v1 001 (1966).cbz",
            issue,
            "Thor/Thor v11 (2001).cbz",
            "Thor/Thor c013.cbz",
        ];
        comics(&conn, tree.path(), &files);
        derived(&conn);
        let sha256 = digest_of(&conn, &file_name(files[3]));
        crate::chapter_placements::put(&conn, &sha256, name, volume, None).expect("places it");
        settled(&mut conn);
        let placed = format!(
            "SELECT count(*) FROM work w JOIN edition e ON e.work_id = w.id
               JOIN (SELECT edition_id, sha256 FROM member
                     UNION SELECT edition_id, sha256 FROM spare) f ON f.edition_id = e.id
               JOIN series s ON s.id = w.series_id
              WHERE f.sha256 = '{sha256}' AND w.volume = {volume} AND s.sort_title = '{name}'"
        );
        assert_eq!(scalar(&conn, &placed), 1, "the fixture: {name}");

        reads_issues(&conn, true);
        settled(&mut conn);
        assert_eq!(scalar(&conn, &placed), 0, "it is an issue: {name}");
        assert_eq!(placements(&conn), [(name.to_owned(), volume)]);

        reads_issues(&conn, false);
        settled(&mut conn);
        assert_eq!(placements(&conn), [(name.to_owned(), volume)]);
        assert_eq!(scalar(&conn, &placed), 1, "{name}");
    }
}

/// The chapter is in a volume of the title, whose row goes with the issues. A directory of
/// issues that has the title's name takes it, as the volumes part into two runs.
#[test]
fn a_placement_goes_by_the_row_that_had_its_name() {
    let tree = crate::tests::tempdir("issues-row-placement-swap");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let files = [
        "Collected/A/Daredevil v01 (2001).cbz",
        "Collected/A/Daredevil v02 (2002).cbz",
        "Daredevil/Daredevil c013.cbz",
        "Daredevil/Thor v1 001 (1966).cbz",
        "Daredevil/Thor v1 002 (1966).cbz",
        "Fall/Daredevil v05 001.cbz",
        "Fall/Daredevil v06 002.cbz",
        "Fall/Daredevil v07 003.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let before = named(&[(1, "Daredevil"), (2, "Thor")]);
    assert_eq!(rows(&conn), before, "the fixture");
    a_person_edits(&conn, "Daredevil", "First");
    a_person_edits(&conn, "Thor", "Second");
    let sha256 = digest_of(&conn, &file_name(files[2]));
    crate::chapter_placements::put(&conn, &sha256, "Daredevil", 2.0, None).expect("places it");
    settled(&mut conn);

    reads_issues(&conn, true);
    let second = [
        "Collected/B/Daredevil v01 (2010).cbz",
        "Collected/B/Daredevil v02 (2011).cbz",
    ];
    added(&conn, &root, &second);
    settled(&mut conn);

    assert_eq!(rows(&conn)[..2], named(&[(1, "Fall"), (2, "Daredevil")]));
    let placed = [("Daredevil (2001)".to_owned(), 2.0)];
    assert_eq!(placements(&conn), placed);
}

/// The titles a person typed are in each book's document, by which a document names its
/// series.
#[test]
fn a_document_naming_the_title_undoes_no_rename_by_issues() {
    let tree = crate::tests::tempdir("issues-row-documents");
    let library = store();
    let mut conn = library.conn();
    reads_issues(&conn, false);
    let root = comics(
        &conn,
        tree.path(),
        &[&FIRST_RUN[..3], &SECOND_RUN[..2]].concat(),
    );
    keeps_documents(&conn);
    derived(&conn);
    let typed = ["Daredevil", "Hornhead"].map(|title| crate::librarydoc::SeriesTitle {
        title: title.to_owned(),
        kind: crate::librarydoc::TitleKind::English,
        primary: title == "Daredevil",
    });
    crate::librarydoc::set_series_titles(&conn, 1, &typed).expect("types the titles");
    for work in 1..=5 {
        crate::hand::save(&conn, work).expect("saves the document");
    }
    assert_eq!(documents(&root), 5, "the fixture");
    settled(&mut conn);

    for (on, expected) in [
        (true, [(1, FIRST), (2, SECOND)]),
        (false, [(1, "Daredevil"), (2, SECOND)]),
        (true, [(1, FIRST), (2, SECOND)]),
    ] {
        reads_issues(&conn, on);
        settled(&mut conn);
        assert_eq!(rows(&conn), named(&expected), "turned on: {on}");
        let kept = [(expected[0].1.to_owned(), "Daredevil, Hornhead".to_owned())];
        assert_eq!(edits(&conn), BTreeMap::from(kept), "turned on: {on}");
        assert_eq!(documents(&root), 5);
    }
}

/// The page of the series `name`, as [`browse::one_series`] lists it.
fn page_of(conn: &Connection, name: &str) -> Vec<browse::WorkCard> {
    let id = scalar(
        conn,
        &format!("SELECT id FROM series WHERE sort_title = '{name}'"),
    );
    let page = browse::one_series(conn, &Access::Every, 1, id, None).expect("reads the series");
    page.expect("shows a book").1
}

/// The title of each book on the page of the series `name`, in its order.
fn listed(conn: &Connection, name: &str) -> Vec<String> {
    (page_of(conn, name).into_iter())
        .map(|book| book.title)
        .collect()
}

/// What stands under each issue's cover on the page of the series `name`, and the
/// issues it runs on with.
fn tagged(conn: &Connection, name: &str) -> Vec<(Option<i64>, Option<String>)> {
    (page_of(conn, name).into_iter())
        .filter_map(|book| book.issue)
        .map(|issue| (issue.track, issue.tag))
        .collect()
}

fn tag(track: i64, tag: &str) -> (Option<i64>, Option<String>) {
    (Some(track), (!tag.is_empty()).then(|| tag.to_owned()))
}

/// The works with any part of an order.
fn ordered(conn: &Connection) -> i64 {
    scalar(
        conn,
        "SELECT count(*) FROM work
          WHERE issue_order IS NOT NULL OR issue_track IS NOT NULL OR issue_tag IS NOT NULL",
    )
}

/// Its numbers sort otherwise as text and by path, and so do its titles by name alone.
const BATGIRL: [&str; 9] = [
    "Batgirl/Avengers Annual #3.cbz",
    "Batgirl/Batgirl #-1.cbz",
    "Batgirl/Batgirl #1.cbz",
    "Batgirl/Batgirl #10.cbz",
    "Batgirl/Batgirl #2.cbz",
    "Batgirl/Batgirl #2.1.cbz",
    "Batgirl/Batgirl #2A.cbz",
    "Batgirl/Batgirl Annual #10.cbz",
    "Batgirl/Batgirl Annual #2.cbz",
];

#[test]
fn annuals_follow_the_run() {
    let tree = crate::tests::tempdir("issues-annuals");
    let library = store();
    let mut conn = library.conn();
    comics(&conn, tree.path(), &BATGIRL);
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Batgirl"),
        [
            "Batgirl #-1",
            "Batgirl #1",
            "Batgirl #2",
            "Batgirl #2A",
            "Batgirl #2.1",
            "Batgirl #10",
            "Avengers Annual #3",
            "Batgirl Annual #2",
            "Batgirl Annual #10",
        ]
    );
    let tracks = [0, 0, 0, 0, 0, 0, 1, 2, 2];
    assert_eq!(tagged(&conn, "Batgirl"), tracks.map(|track| tag(track, "")));
}

/// More than half its books carry a place, one of them no issue and two the same one.
const CROSSOVER: [&str; 8] = [
    "Onslaught/01 Uncanny X-Men 335.cbz",
    "Onslaught/02 Avengers 401.cbz",
    "Onslaught/02 Avengers 0400.cbz",
    "Onslaught/03 Sketchbook.cbz",
    "Onslaught/10 Cable 034.cbz",
    "Onslaught/9 X-Man 018.cbz",
    "Onslaught/Afterword.cbz",
    "Onslaught/Avengers 012.cbz",
];

/// As the files say, whatever their titles. What gives no place comes after.
#[test]
fn a_reading_order_directory_lists_by_it() {
    let tree = crate::tests::tempdir("issues-reading-order-listed");
    let library = store();
    let mut conn = library.conn();
    comics(&conn, tree.path(), &CROSSOVER);
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Onslaught"),
        [
            "Uncanny X-Men #335",
            "Avengers #400",
            "Avengers #401",
            "03 Sketchbook",
            "X-Man #18",
            "Cable #34",
            "Avengers #12",
            "Afterword",
        ]
    );
    let tracks = [0, 0, 0, 0, 0, 1];
    assert_eq!(
        tagged(&conn, "Onslaught"),
        tracks.map(|track| tag(track, ""))
    );
}

/// Each place counts within its own directory, so with an issue from another none does.
#[test]
fn two_directories_drop_the_reading_order() {
    let tree = crate::tests::tempdir("issues-two-directories");
    let library = store();
    let mut conn = library.conn();
    let mut files = CROSSOVER.to_vec();
    files.push("Zero/Cable 035.cbz");
    comics(&conn, tree.path(), &files);
    a_rule_files(&conn, "^Cable 035", "Onslaught");
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Onslaught"),
        [
            "Avengers #12",
            "Avengers #400",
            "Avengers #401",
            "Cable #34",
            "Cable #35",
            "Uncanny X-Men #335",
            "X-Man #18",
            "03 Sketchbook",
            "Afterword",
        ]
    );
}

/// Not even one of its own places, for a book another directory gives a series of issues.
#[test]
fn a_place_in_another_directory_is_no_place_here() {
    let tree = crate::tests::tempdir("issues-place-elsewhere");
    let library = store();
    let mut conn = library.conn();
    let mut files = CROSSOVER.to_vec();
    files.extend(["Cable/Cable #1.cbz", "Cable/Cable #2.cbz"]);
    comics(&conn, tree.path(), &files);
    a_rule_files(&conn, "Sketchbook", "Cable");
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Cable"),
        ["Cable #1", "Cable #2", "03 Sketchbook"]
    );
}

#[test]
fn volumes_come_first() {
    let tree = crate::tests::tempdir("issues-volumes-first");
    let library = store();
    let mut conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/Batgirl #1.cbz",
            "Batgirl/Batgirl #2.cbz",
            "Batgirl/Batgirl v01.cbz",
            "Batgirl/Batgirl v02.cbz",
        ],
    );
    // Each run's volumes are a series of their own where nothing says otherwise.
    a_rule_files(&conn, "^Batgirl", "Batgirl");
    settled(&mut conn);

    let page: Vec<(Option<f64>, Option<String>)> = (page_of(&conn, "Batgirl").into_iter())
        .map(|book| (book.volume, book.issue.map(|issue| issue.number)))
        .collect();
    assert_eq!(
        page,
        [
            (Some(1.0), None),
            (Some(2.0), None),
            (None, Some("1".to_owned())),
            (None, Some("2".to_owned())),
        ]
    );
}

/// One title, so its number alone stands under a cover.
#[test]
fn titles_differing_in_case_are_one() {
    let tree = crate::tests::tempdir("issues-title-case");
    let library = store();
    let mut conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/BATGIRL #2.cbz",
            "Batgirl/Batgirl #1.cbz",
            "Batgirl/Batgirl #3A.cbz",
        ],
    );
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Batgirl"),
        ["Batgirl #1", "BATGIRL #2", "Batgirl #3A"]
    );
    assert_eq!(
        tagged(&conn, "Batgirl"),
        [tag(0, "#1"), tag(0, "#2"), tag(0, "#3A")]
    );
}

/// Two covers of one issue too, which their numbers do not tell apart.
#[test]
fn unnumbered_files_come_last_by_name() {
    let tree = crate::tests::tempdir("issues-unnumbered");
    let library = store();
    let mut conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/Afterword.cbz",
            "Batgirl/Batgirl #7 (Cover 10).cbz",
            "Batgirl/Batgirl #7 (Cover 9).cbz",
            "Batgirl/Batgirl #8.cbz",
            "Batgirl/Zatanna Sketchbook.cbz",
        ],
    );
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Batgirl"),
        [
            "Batgirl #7 (Cover 9)",
            "Batgirl #7 (Cover 10)",
            "Batgirl #8",
            "Afterword",
            "Zatanna Sketchbook",
        ]
    );
    assert_eq!(ordered(&conn), 5, "every book has a place");
}

/// A series' chapters and a book between two volumes have places of their own.
#[test]
fn an_entry_and_a_book_between_volumes_are_no_issues() {
    let tree = crate::tests::tempdir("issues-other-places");
    let library = store();
    let conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/Afterword.cbz",
            "Batgirl/Batgirl #7.cbz",
            "Batgirl/Sketchbook.cbz",
        ],
    );
    derived(&conn);
    assert_eq!(ordered(&conn), 3);

    sql(
        &conn,
        "UPDATE work SET chapter_entry = 1 WHERE title = 'Afterword'",
    );
    settle(&conn, None).expect("settles");
    assert_eq!(ordered(&conn), 2);
    sql(
        &conn,
        "UPDATE work SET between_volume = 1, between_side = 1 WHERE title = 'Sketchbook'",
    );
    settle(&conn, None).expect("settles");
    assert_eq!(ordered(&conn), 1);
}

/// Of several editions the one the book opens at names it, as it does its cover.
#[test]
fn a_book_is_placed_by_the_edition_it_opens_at() {
    let tree = crate::tests::tempdir("issues-hub-places");
    let library = store();
    let conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/Afterword.cbz",
            "Batgirl/Batgirl #7.cbz",
            "Batgirl/Sketchbook.cbz",
        ],
    );
    derived(&conn);
    for key in ["!", "~"] {
        sql(
            &conn,
            &format!(
                "INSERT INTO edition (work_id, key, label)
                 SELECT id, '{key}', '{key}' FROM work WHERE title = 'Afterword';
                 INSERT INTO member (edition_id, ordinal, path, sha256, pages)
                 VALUES (last_insert_rowid(), 0, 'Batgirl/Zzz.cbz', '{key}', 2)"
            ),
        );
    }

    settle(&conn, None).expect("settles");

    let books = ["Batgirl #7", "Afterword", "Sketchbook"];
    assert_eq!(listed(&conn, "Batgirl"), books);
}

/// Every reader of `files`, from 11 on, is on the work showing theirs, at their place.
fn assert_read(conn: &Connection, root: &scan::Root, files: &[&str], on: &[i64]) {
    for ((user, file), work) in (11..).zip(files).zip(on) {
        assert_eq!(opens(conn, user), on_its_file(*work, file), "{file}");
    }
    let shown: Vec<i64> = (files.iter())
        .map(|file| showing(conn, root, file).0)
        .collect();
    assert_eq!(shown, on);
}

#[test]
fn an_issue_in_the_middle_moves_only_the_order() {
    let tree = crate::tests::tempdir("issues-middle");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Batgirl/Batgirl #1.cbz",
        "Batgirl/Batgirl #3.cbz",
        "Batgirl/Batgirl Annual #1.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let on: Vec<i64> = ((11..).zip(files))
        .map(|(user, file)| read_by(&conn, user, &root, file))
        .collect();

    added(&conn, &root, &["Batgirl/Batgirl #2.cbz"]);
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Batgirl"),
        [
            "Batgirl #1",
            "Batgirl #2",
            "Batgirl #3",
            "Batgirl Annual #1"
        ]
    );
    assert_read(&conn, &root, &files, &on);
}

#[test]
fn a_title_that_outgrows_the_run_leads() {
    let tree = crate::tests::tempdir("issues-outgrown");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Batgirl/Batgirl #1.cbz",
        "Batgirl/Batgirl #2.cbz",
        "Batgirl/Batgirl Annual #1.cbz",
        "Batgirl/Batgirl Annual #2.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    assert_eq!(
        listed(&conn, "Batgirl"),
        [
            "Batgirl #1",
            "Batgirl #2",
            "Batgirl Annual #1",
            "Batgirl Annual #2"
        ],
        "as many of each, so by name"
    );
    let on: Vec<i64> = ((11..).zip(files))
        .map(|(user, file)| read_by(&conn, user, &root, file))
        .collect();

    added(&conn, &root, &["Batgirl/Batgirl Annual #3.cbz"]);
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Batgirl"),
        [
            "Batgirl Annual #1",
            "Batgirl Annual #2",
            "Batgirl Annual #3",
            "Batgirl #1",
            "Batgirl #2",
        ]
    );
    let tracks = [0, 0, 0, 1, 1];
    assert_eq!(tagged(&conn, "Batgirl"), tracks.map(|track| tag(track, "")));
    assert_read(&conn, &root, &files, &on);
}

/// Asked of every series, of its own and of another, on top of what [`settled`] asks.
#[test]
fn settling_twice_writes_nothing() {
    let tree = crate::tests::tempdir("issues-settled-twice");
    let library = store();
    let mut conn = library.conn();
    let mut files = BATGIRL.to_vec();
    files.extend(CROSSOVER);
    comics(&conn, tree.path(), &files);
    settled(&mut conn);
    assert_eq!(ordered(&conn), 17, "every book has a place");

    let changes = conn.total_changes();
    let batgirl = scalar(&conn, "SELECT id FROM series WHERE sort_title = 'Batgirl'");
    for asked in [None, Some(BTreeSet::from([batgirl])), Some(BTreeSet::new())] {
        let (commits, done) = commits_during(&mut conn, |conn| settle(conn, asked.as_ref()));
        done.expect("settles");
        assert_eq!(commits, 0, "{asked:?}");
    }
    assert_eq!(conn.total_changes(), changes);
}

/// Of the series named alone: the other's order is another caller's to write.
#[test]
fn settling_a_series_leaves_the_others() {
    let tree = crate::tests::tempdir("issues-settled-one");
    let library = store();
    let conn = library.conn();
    comics(
        &conn,
        tree.path(),
        &["Batgirl/Batgirl #1.cbz", "Cable/Cable #1.cbz"],
    );
    derived(&conn);
    sql(
        &conn,
        "UPDATE work SET issue_track = NULL, issue_order = NULL, issue_tag = NULL",
    );
    let cable = scalar(&conn, "SELECT id FROM series WHERE sort_title = 'Cable'");

    settle(&conn, Some(&BTreeSet::from([cable]))).expect("settles");

    assert_eq!(tagged(&conn, "Cable"), [tag(0, "#1")]);
    assert_eq!(tagged(&conn, "Batgirl"), [(None, None)]);
}

/// Of the books each early pass has written, in the order the full derive has them.
#[test]
fn an_early_pass_orders_what_it_wrote() {
    let tree = crate::tests::tempdir("issues-early-order");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    comics(&conn, tree.path(), &CROSSOVER);
    let watch = ListedAtEachPass {
        conn: &conn,
        passes: std::cell::RefCell::default(),
    };

    derive::derive_filling_at(
        &conn,
        derive::Documents::Reconcile,
        &[],
        &watch,
        &derive::Cadence {
            floor: std::time::Duration::ZERO,
            factor: 0,
            now: &std::time::Instant::now,
        },
    )
    .expect("derives");

    let full = listed(&conn, "Onslaught");
    assert_eq!(full.len(), 8);
    let passes = watch.passes.into_inner();
    assert_eq!(passes.len(), 7, "a pass after each book but the last");
    for (written, pass) in (1..).zip(&passes) {
        assert_eq!(pass.len(), written);
        let so_far: Vec<&String> = full.iter().filter(|book| pass.contains(book)).collect();
        assert_eq!(pass.iter().collect::<Vec<_>>(), so_far);
    }
}

/// [`listed`] of the crossover after each early pass that wrote a book.
struct ListedAtEachPass<'c> {
    conn: &'c Connection,
    passes: std::cell::RefCell<Vec<Vec<String>>>,
}

impl crate::progress::Watch for ListedAtEachPass<'_> {
    fn at(&self, _step: crate::progress::Step, _done: u64, _of: Option<u64>) {}

    fn cancelled(&self) -> bool {
        false
    }

    fn written(&self, _works: u64) {
        let listed = listed(self.conn, "Onslaught");
        self.passes.borrow_mut().push(listed);
    }
}

/// A series of a volume, about which the inbox has a question, gets issues, and the derive
/// that writes them is cancelled before each of its books and after the last. What it wrote
/// is in order, and the question is not asked of a series that shows an issue.
#[test]
fn a_cancelled_derive_orders_what_it_wrote() {
    const YELLOW: &str = "Batgirl - Yellow";
    let mut written = Vec::new();
    for books in 1..=5 {
        let tree = crate::tests::tempdir("issues-order-cancelled");
        let library = store();
        let mut conn = library.conn();
        let root = comics(
            &conn,
            tree.path(),
            &[
                "Batgirl/Batgirl - v01.cbz",
                "Batgirl - Yellow/Batgirl - Yellow - v01.cbz",
            ],
        );
        derived(&conn);
        let asked = |conn: &Connection| proposals::open(conn, 0.0).expect("reads the inbox").len();
        assert_eq!(asked(&conn), 1, "the fixture");
        added(
            &conn,
            &root,
            &[
                "Batgirl - Yellow/Batgirl - Yellow #1.cbz",
                "Batgirl - Yellow/Batgirl - Yellow #2.cbz",
                "Batgirl - Yellow/Batgirl - Yellow #10.cbz",
            ],
        );
        let watch =
            Recording::cancelling(move |(step, done, _)| step == Step::Writing && done == books);

        let outcome = derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch)
            .expect("derives");

        assert!(
            matches!(outcome, Outcome::Cancelled(Step::Writing)),
            "{outcome:?}"
        );
        let cancelled = (listed(&conn, YELLOW), tagged(&conn, YELLOW));
        let issues = cancelled.1.len();
        assert_eq!(asked(&conn), usize::from(issues == 0), "after {books}");
        written.push(issues);
        settled(&mut conn);
        let mut whole = (listed(&conn, YELLOW), tagged(&conn, YELLOW));
        whole.0.retain(|book| cancelled.0.contains(book));
        whole.1.retain(|issue| cancelled.1.contains(issue));
        assert_eq!(cancelled, whole, "after {books}");
    }
    assert!(written.contains(&2), "the fixture: {written:?}");
    assert_eq!(written.last(), Some(&3), "the fixture: after the last");
}

/// Another connection writes as a derive is cancelled, before its last book and after it.
/// The books are left with no order, and the cancel is no failure for that.
#[test]
fn a_cancel_that_cannot_write_the_order_is_still_a_cancel() {
    for books in [2, 3] {
        let tree = crate::tests::tempdir("issues-order-cancel-locked");
        let at = tree.path().join("library.db");
        let library = Library::open(&at).expect("open");
        let mut conn = library.conn();
        let files = [
            "Batgirl/Batgirl #1.cbz",
            "Batgirl/Batgirl #2.cbz",
            "Batgirl/Batgirl #10.cbz",
        ];
        comics(&conn, tree.path(), &files);
        conn.busy_timeout(Duration::ZERO).expect("waits for nobody");
        let writer = std::sync::Arc::new(std::sync::Mutex::new(None));
        let watch = Recording::cancelling({
            let writer = writer.clone();
            move |(step, done, _)| {
                let is_there = step == Step::Writing && done == books;
                if is_there {
                    writer.lock().expect("its own").get_or_insert_with(|| {
                        let other = Connection::open(&at).expect("opens it again");
                        other.execute_batch("BEGIN IMMEDIATE").expect("begins");
                        other
                    });
                }
                is_there
            }
        });

        let outcome = derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch);

        assert!(
            matches!(outcome, Ok(Outcome::Cancelled(Step::Writing))),
            "after {books}: {outcome:?}"
        );
        assert_eq!(ordered(&conn), 0, "the fixture: it was locked out");
        drop(writer.lock().expect("its own").take());
        settled(&mut conn);
        assert_eq!(
            listed(&conn, "Batgirl"),
            ["Batgirl #1", "Batgirl #2", "Batgirl #10"]
        );
        assert_eq!(ordered(&conn), 3);
    }
}

/// The rule's preview rolls its derive back, order and all.
#[test]
fn the_order_goes_with_the_rule_and_comes_back() {
    let tree = crate::tests::tempdir("issues-order-off");
    let library = store();
    let mut conn = library.conn();
    let root = comics(&conn, tree.path(), &RUN);
    derived(&conn);
    for (user, file) in (11..).zip(RUN) {
        read_by(&conn, user, &root, file);
    }
    let before = (
        listed(&conn, "X-Men Unlimited"),
        tagged(&conn, "X-Men Unlimited"),
    );
    assert_eq!(before.1.len(), 4);

    reads_issues(&conn, false);
    settled(&mut conn);
    assert_eq!(
        works(&conn),
        4,
        "the fixture: three hold a reader and no file"
    );
    assert_eq!(ordered(&conn), 0);

    reads_issues(&conn, true);
    settled(&mut conn);
    assert_eq!(
        (
            listed(&conn, "X-Men Unlimited"),
            tagged(&conn, "X-Men Unlimited")
        ),
        before
    );
}

/// A run it makes shorter is ordered by what is left of it.
#[test]
fn an_issue_whose_file_is_gone_has_no_place() {
    let tree = crate::tests::tempdir("issues-order-gone");
    let library = store();
    let mut conn = library.conn();
    let root = comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/Batgirl #1.cbz",
            "Batgirl/Batgirl #2.cbz",
            "Batgirl/Batgirl Annual #1.cbz",
            "Batgirl/Batgirl Annual #2.cbz",
        ],
    );
    derived(&conn);

    taken(&conn, &root, &["Batgirl/Batgirl #2.cbz"]);
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Batgirl"),
        ["Batgirl Annual #1", "Batgirl Annual #2", "Batgirl #1"]
    );
    assert_eq!(ordered(&conn), 3);
}

/// A series of two directories goes by title, and by the reading order of the one that is
/// left once the other is gone from the disk.
#[test]
fn a_directory_that_is_gone_leaves_the_order_to_the_rest() {
    let tree = crate::tests::tempdir("issues-order-directory-gone");
    let library = store();
    let mut conn = library.conn();
    let mut files = CROSSOVER.to_vec();
    files.extend(["Zero/Cable 035.cbz", "Zero/Cable 036.cbz"]);
    let root = comics(&conn, tree.path(), &files);
    a_rule_files(&conn, "^Cable 03[56]", "Onslaught");
    settled(&mut conn);
    assert_eq!(listed(&conn, "Onslaught")[0], "Avengers #12", "the fixture");

    std::fs::remove_dir_all(root.path.join("Zero")).expect("removes the directory");
    scan::scan_root(&conn, &root).expect("walks it");
    settled(&mut conn);

    assert_eq!(
        listed(&conn, "Onslaught"),
        [
            "Uncanny X-Men #335",
            "Avengers #400",
            "Avengers #401",
            "03 Sketchbook",
            "X-Man #18",
            "Cable #34",
            "Avengers #12",
            "Afterword",
        ]
    );
    assert_eq!(ordered(&conn), 8, "none for a book whose file is gone");
}

/// The value stands till the next derive reads the file, which then is an issue again.
#[test]
fn an_issue_is_back_in_its_place_once_its_hand_volume_is_cleared() {
    let tree = crate::tests::tempdir("issues-order-hand-cleared");
    let library = store();
    let mut conn = library.conn();
    let files = [
        "Batgirl/Batgirl #1.cbz",
        "Batgirl/Batgirl #2.cbz",
        "Batgirl/Batgirl #3.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let before = (listed(&conn, "Batgirl"), tagged(&conn, "Batgirl"));
    let (work, _) = showing(&conn, &root, files[1]);
    let numbered = |conn: &Connection, volume: Option<f64>| {
        let mut doc = librarydoc::of(conn, work).expect("reads its document");
        doc.volume = volume;
        settling(conn, work, |conn| librarydoc::apply(conn, work, &doc)).expect("edits it");
    };

    numbered(&conn, Some(7.0));
    settled(&mut conn);
    assert_eq!(
        listed(&conn, "Batgirl"),
        ["Batgirl #2", "Batgirl #1", "Batgirl #3"],
        "the fixture: a volume, before the issues"
    );
    assert_eq!(ordered(&conn), 2);
    numbered(&conn, None);
    settled(&mut conn);

    assert_eq!((listed(&conn, "Batgirl"), tagged(&conn, "Batgirl")), before);
}

/// `act` on `conn`, with `other` run as `conn` is about to begin its first write
/// transaction, which is where another connection's edit can land.
fn overtaken(
    conn: &mut Connection,
    other: impl FnOnce() + Send + 'static,
    act: impl FnOnce(&Connection),
) {
    let mut other = Some(other);
    let (ran, has_run) = std::sync::mpsc::channel();
    conn.authorizer(Some(move |context: AuthContext<'_>| {
        if matches!(context.action, AuthAction::Transaction { .. })
            && let Some(other) = other.take()
        {
            other();
            ran.send(()).expect("says so");
        }
        Authorization::Allow
    }))
    .expect("hooks");
    act(conn);
    conn.authorizer(None::<fn(AuthContext<'_>) -> Authorization>)
        .expect("unhooks");
    has_run.try_recv().expect("the fixture: the other ran");
}

/// The derive has the order to write, and an admin gives one of the books a volume
/// between its read and its write.
#[test]
fn an_edit_made_as_the_order_is_written_stands() {
    let tree = crate::tests::tempdir("issues-order-overtaken");
    let at = tree.path().join("library.db");
    let library = Library::open(&at).expect("open");
    let mut conn = library.conn();
    let files = ["Batgirl/Batgirl #1.cbz", "Batgirl/Batgirl #2.cbz"];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let (work, _) = showing(&conn, &root, files[1]);
    sql(
        &conn,
        "UPDATE work SET issue_track = NULL, issue_order = NULL, issue_tag = NULL",
    );
    let admin = Library::open(&at).expect("opens it again");

    overtaken(
        &mut conn,
        move || {
            settling(&admin.conn(), work, |conn| {
                sql(
                    conn,
                    &format!("UPDATE work SET volume_hand = 7, volume = 7 WHERE id = {work}"),
                );
                Ok(())
            })
            .expect("edits it");
        },
        |conn| settle(conn, None).expect("settles"),
    );

    assert_eq!(listed(&conn, "Batgirl"), ["Batgirl #2", "Batgirl #1"]);
    assert_eq!(ordered(&conn), 1);
}

/// Two admins move one issue at the same time. The series the first put it in is in order
/// again once the second has taken it out.
#[test]
fn an_edit_settles_the_series_another_edit_just_moved_the_book_to() {
    let tree = crate::tests::tempdir("issues-edit-overtaken");
    let at = tree.path().join("library.db");
    let library = Library::open(&at).expect("open");
    let mut conn = library.conn();
    let files = [
        "Batgirl/Batgirl #1.cbz",
        "Batgirl/Batgirl #2.cbz",
        "Cable/Cable #5.cbz",
        "Robin/Robin #3.cbz",
    ];
    let root = comics(&conn, tree.path(), &files);
    derived(&conn);
    let (work, _) = showing(&conn, &root, files[1]);
    let files_in = move |conn: &Connection, series: &str| {
        settling(conn, work, |conn| {
            sql(
                conn,
                &format!(
                    "UPDATE work SET series_id = (SELECT id FROM series WHERE sort_title = '{series}')
                      WHERE id = {work}"
                ),
            );
            Ok(())
        })
        .expect("moves it");
    };
    let admin = Library::open(&at).expect("opens it again");

    overtaken(
        &mut conn,
        move || files_in(&admin.conn(), "Cable"),
        |conn| files_in(conn, "Robin"),
    );

    assert_eq!(listed(&conn, "Robin"), ["Batgirl #2", "Robin #3"]);
    assert_eq!(tagged(&conn, "Cable"), [tag(0, "#5")]);
}

/// A book moved by hand has a place in the series it is in now, and in none where it is
/// in no series.
#[test]
fn an_edit_that_moves_an_issue_settles_both_series() {
    let tree = crate::tests::tempdir("issues-edit-settles");
    let library = store();
    let conn = library.conn();
    let root = comics(
        &conn,
        tree.path(),
        &[
            "Batgirl/Batgirl #1.cbz",
            "Batgirl/Batgirl #2.cbz",
            "Batgirl/Batgirl Annual #1.cbz",
            "Batgirl/Batgirl Annual #2.cbz",
            "Cable/Cable #5.cbz",
        ],
    );
    derived(&conn);
    let (moved, _) = showing(&conn, &root, "Batgirl/Batgirl #2.cbz");
    let cable = scalar(&conn, "SELECT id FROM series WHERE sort_title = 'Cable'");
    let moves = |to: &str| {
        settling(&conn, moved, |conn| {
            sql(
                conn,
                &format!("UPDATE work SET series_id = {to} WHERE id = {moved}"),
            );
            Ok(())
        })
        .expect("moves it");
    };

    moves(&cable.to_string());
    assert_eq!(listed(&conn, "Cable"), ["Batgirl #2", "Cable #5"]);
    assert_eq!(tagged(&conn, "Cable"), [tag(0, ""), tag(1, "")]);
    let left = ["Batgirl Annual #1", "Batgirl Annual #2", "Batgirl #1"];
    assert_eq!(listed(&conn, "Batgirl"), left);

    moves("NULL");
    assert_eq!(tagged(&conn, "Cable"), [tag(0, "#5")]);
    assert_eq!(ordered(&conn), 4);
}

/// The edit and the order land together, or neither does.
#[test]
fn an_edit_that_fails_settles_nothing() {
    let tree = crate::tests::tempdir("issues-edit-fails");
    let library = store();
    let conn = library.conn();
    comics(&conn, tree.path(), &["Batgirl/Batgirl #1.cbz"]);
    derived(&conn);

    let refused = settling(&conn, 1, |conn| {
        sql(conn, "UPDATE work SET series_id = NULL");
        Err("no".to_owned())
    });

    assert_eq!(refused, Err("no".to_owned()));
    assert_eq!(listed(&conn, "Batgirl"), ["Batgirl #1"]);
}
