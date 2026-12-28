//! Readers' places and notes as files change places under one edition key: each
//! goes with the file it was made on ([`crate::derive`]'s `joins::follow_files`).

use super::*;
use crate::derive::tests::commits_during;
use crate::progress::{Outcome, Step, Watch};
use crate::proposals::Offer;
use crate::suggestions;

const RAW: &str = "Foobar/Foobar v02 - Raw.cbz";
const FOO: &str = "Foo/Foo v02.cbz";
const FOO_KO: &str = "Foo/Foo v02 - Korean.cbz";
const BAZ_KO: &str = "Foobaz/Foobaz v07 - Korean.cbz";

/// The edition keys the names here give.
fn keyed(conn: &Connection) {
    for (name, key) in [("Raw", "ja"), ("Korean", "ko"), ("French", "fr")] {
        sql(
            conn,
            &format!(
                "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
                 VALUES (100, 'regex', '- {name}', 'name', '{key}')"
            ),
        );
    }
}

/// A library of `files`, eight pages each, a scan and a derive to a file, all of
/// them read for matching.
pub(super) fn arrived(conn: &Connection, tree: &Path, files: &[&str]) -> scan::Root {
    keyed(conn);
    archives(&tree.join("a"), &files[..1], 8);
    let root = shelved_in(conn, tree, "a", &["Comics"], None);
    derived(conn);
    for file in &files[1..] {
        arrives(conn, &root, file);
        derived(conn);
    }
    for file in files {
        read(conn, &digest(&root, file), "whole");
    }
    root
}

fn arrives(conn: &Connection, root: &scan::Root, file: &str) {
    archives(&root.path, &[file], 8);
    scan::scan_root(conn, root).expect("walks it");
}

fn digest(root: &scan::Root, file: &str) -> String {
    taiyaku_read::member_digest(&root.path.join(file)).expect("hashes it")
}

/// The pair of `one` and `two` at `v`.
pub(super) fn paired(conn: &Connection, root: &scan::Root, one: &str, two: &str, v: f64) -> i64 {
    let [one, two] = [one, two].map(|file| digest(root, file));
    pair(conn, &one, &two, v)
}

/// Each of `files` has a reader of its own, at page `n + 1` of the `n`th and with
/// a note there; reader 20 has a place in every one, each a page further on.
pub(super) fn readers(conn: &Connection, files: &[&str]) {
    let place = |user: i64, file: &str, slot: u32| {
        let (work, edition): (i64, String) = conn
            .query_row(
                "SELECT e.work_id, e.key FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.path LIKE '%/' || ?1",
                [file],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect(file);
        let place = crate::Progress { edition, slot };
        crate::state::put_progress(conn, work, user, &place).expect("saves");
        (work, place.edition)
    };
    for user in 20..=20 + files.len() {
        sql(
            conn,
            &format!("INSERT INTO user (id, name, password_hash) VALUES ({user}, 'r{user}', '')"),
        );
    }
    for ((n, file), user) in (0u32..).zip(files).zip(21..) {
        place(20, file, n + 2);
        let (work, edition) = place(user, file, n + 1);
        conn.execute(
            "INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated,
                               at_sha256, at_nth, at_page)
             SELECT user_id, 'note-' || user_id, work_id, edition, slot, '', updated, updated,
                    at_sha256, at_nth, at_page
               FROM progress WHERE user_id = ?1 AND work_id = ?2 AND edition = ?3",
            rusqlite::params![user, work, edition],
        )
        .expect("notes");
    }
}

/// What each reader's places and notes open, by the edition they stand on: the
/// reader, the file and the page in it.
pub(super) fn opens(conn: &Connection) -> Vec<String> {
    let mut opened = Vec::new();
    for table in ["progress", "note"] {
        let rows: Vec<(i64, u32, Option<String>)> = conn
            .prepare(&format!(
                "SELECT r.user_id, r.slot, (SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                                             WHERE e.work_id = r.work_id AND e.key = r.edition)
                   FROM {table} r"
            ))
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .expect("reads the rows");
        opened.extend(rows.into_iter().map(|(user, slot, path)| {
            let file = path.map_or("nothing".to_owned(), |path| file_name(&path));
            format!("{table} {user}: {file} p{slot}")
        }));
    }
    opened.sort();
    opened
}

/// Accepting a pair, or the match pass scoring it at the bar, that puts another
/// Korean volume where one was takes no reader off their file, and nor does the
/// undo of the accept.
#[test]
fn readers_stay_with_their_files_as_another_takes_the_key() {
    for accepted in [true, false] {
        let tree = crate::tests::tempdir("places-key-taken");
        let library = store();
        let mut conn = library.conn();
        let files = [RAW, BAZ_KO, FOO, FOO_KO];
        let root = arrived(&conn, tree.path(), &files);
        paired(&conn, &root, RAW, FOO, 0.95);
        derived(&conn);
        let hosted = books(&conn);
        readers(&conn, &files);
        let read_at = opens(&conn);
        let id = paired(
            &conn,
            &root,
            FOO,
            BAZ_KO,
            if accepted { 0.70 } else { 0.96 },
        );
        if accepted {
            assert_eq!(suggestions::accept(&conn, id, None), Ok(Offer::Made(())));
        }

        let report = derived(&conn);

        assert_ne!(books(&conn), hosted, "the fixture: files moved");
        assert_eq!(opens(&conn), read_at, "accepted {accepted}");
        assert_eq!(report.lost_positions, 0);
        let (commits, _) = commits_during(&mut conn, derived);
        assert_eq!(commits, 0, "a second derive writes nothing");
        assert_eq!(opens(&conn), read_at);
        if accepted {
            assert_eq!(suggestions::unaccept(&conn, id), Ok(Offer::Made(())));
            derived(&conn);
            assert_eq!(books(&conn), hosted);
            assert_eq!(opens(&conn), read_at, "undone");
        }
    }
}

/// Where each derive undoes the last (O1040), every reader still opens their file.
#[test]
fn readers_stay_with_their_files_as_two_volumes_take_turns() {
    let tree = crate::tests::tempdir("places-turns");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let files = [
        "Foobaz/Foobaz v03.cbz",
        "Foobar/Foobar v03 - French.cbz",
        "Foobar/Foobar v03 - Raw.cbz",
        "Foobar/Foobar v02 - Raw.cbz",
    ];
    let root = arrived(&conn, tree.path(), &files);
    paired(&conn, &root, files[0], files[1], 0.91);
    derived(&conn);
    readers(&conn, &files);
    let read_at = opens(&conn);
    let id = paired(&conn, &root, files[1], files[3], 0.70);
    assert_eq!(suggestions::accept(&conn, id, None), Ok(Offer::Made(())));
    for turn in 0..6 {
        let report = derived(&conn);
        assert_eq!(opens(&conn), read_at, "derive {turn}");
        assert_eq!(report.lost_positions, 0, "derive {turn}");
    }
    assert_eq!(suggestions::unaccept(&conn, id), Ok(Offer::Made(())));
    derived(&conn);
    assert_eq!(opens(&conn), read_at, "undone");
}

/// Two, then three, volumes' Korean files change places among their hosts in one
/// derive.
#[test]
fn readers_go_round_with_files_that_change_places() {
    for count in [2, 3] {
        let tree = crate::tests::tempdir("places-round");
        let library = store();
        let conn = library.conn();
        let hosts: Vec<String> = (1..=count)
            .map(|n| format!("Foobar/Foobar v0{n} - Raw.cbz"))
            .collect();
        let guests: Vec<String> = (1..=count)
            .map(|n| format!("Foobaz/Foobaz v1{n} - Korean.cbz"))
            .collect();
        let files: Vec<&str> = hosts.iter().chain(&guests).map(String::as_str).collect();
        let root = arrived(&conn, tree.path(), &files);
        let join = |by: usize| {
            sql(&conn, "DELETE FROM content_match");
            for (n, host) in hosts.iter().enumerate() {
                paired(&conn, &root, host, &guests[(n + by) % count], 0.95);
            }
            derived(&conn)
        };
        join(0);
        readers(&conn, &files);
        let (read_at, joined) = (opens(&conn), books(&conn));

        let report = join(1);

        assert_ne!(books(&conn), joined, "the fixture: files changed places");
        assert_eq!(opens(&conn), read_at, "of {count}");
        assert_eq!(report.lost_positions, 0);
    }
}

/// A host's own Korean volume arrives, which its guest makes way for.
#[test]
fn a_guests_readers_leave_with_it_as_the_host_gets_a_file_of_its_key() {
    let tree = crate::tests::tempdir("places-own-file");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let files = [RAW, BAZ_KO];
    let root = arrived(&conn, tree.path(), &files);
    paired(&conn, &root, RAW, BAZ_KO, 0.95);
    derived(&conn);
    readers(&conn, &files);
    let (read_at, joined) = (opens(&conn), books(&conn));
    arrives(&conn, &root, "Foobar/Foobar v02 - Korean.cbz");

    let report = derived(&conn);

    assert_ne!(books(&conn), joined, "the fixture: the guest left");
    assert_eq!(opens(&conn), read_at);
    assert_eq!(report.moved_positions, 2);
}

/// A derive stopped after its works are written leaves the rows to the next.
#[test]
fn a_derive_stopped_before_the_rows_follow_leaves_them_to_the_next() {
    let tree = crate::tests::tempdir("places-stopped");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let files = [RAW, BAZ_KO, FOO, FOO_KO];
    let root = arrived(&conn, tree.path(), &files);
    paired(&conn, &root, RAW, FOO, 0.95);
    derived(&conn);
    readers(&conn, &files);
    let read_at = opens(&conn);
    paired(&conn, &root, FOO, BAZ_KO, 0.96);
    sql(
        &conn,
        "CREATE TRIGGER stop BEFORE UPDATE ON note BEGIN SELECT RAISE(ABORT, 'stopped'); END",
    );
    derive::derive(&conn).expect_err("stops");
    assert_ne!(opens(&conn), read_at, "the fixture: a file moved");
    sql(&conn, "DROP TRIGGER stop");

    derived(&conn);

    assert_eq!(opens(&conn), read_at);
}

/// How many places and notes the store holds.
fn saved(conn: &Connection) -> i64 {
    scalar(
        conn,
        "SELECT (SELECT count(*) FROM progress) + (SELECT count(*) FROM note)",
    )
}

/// Files change places in one derive, in a round or in two, and reader 20's
/// place on the first, on which nothing holds the page it names, cannot follow.
/// No place or note is given up for it: that reader's others of the same round
/// keep their keys, every other row goes with its file, and once the files are
/// back so is every row.
#[test]
fn a_place_that_cannot_follow_costs_no_other() {
    let no_page = "at_sha256 = NULL, at_nth = NULL, at_page = NULL, at_half = NULL";
    for (after, held) in [
        (&[1, 0][..], 2),
        (&[1, 2, 0], 3),
        (&[1, 2, 3, 0], 4),
        (&[1, 0, 3, 2], 2),
    ] {
        for stale in [None, Some(no_page), Some("at_page = 99")] {
            let case = format!("{after:?}, {}", stale.unwrap_or("rewritten"));
            let tree = crate::tests::tempdir("places-held-up");
            let library = store();
            let conn = library.conn();
            let hosts: Vec<String> = (1..=after.len())
                .map(|n| format!("Foobar/Foobar v0{n} - Raw.cbz"))
                .collect();
            let guests: Vec<String> = (1..=after.len())
                .map(|n| format!("Foobaz/Foobaz v1{n} - Korean.cbz"))
                .collect();
            let files: Vec<&str> = hosts.iter().chain(&guests).map(String::as_str).collect();
            let root = arrived(&conn, tree.path(), &files);
            let join = |order: &[usize]| {
                sql(&conn, "DELETE FROM content_match");
                for (host, guest) in hosts.iter().zip(order) {
                    paired(&conn, &root, host, &guests[*guest], 0.95);
                }
                derived(&conn)
            };
            let together: Vec<usize> = (0..after.len()).collect();
            join(&together);
            readers(&conn, &files[after.len()..]);
            sql(
                &conn,
                "INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated,
                                   at_sha256, at_nth, at_page)
                 SELECT user_id, 'one id', work_id, edition, slot, '', updated, updated,
                        at_sha256, at_nth, at_page
                   FROM progress WHERE user_id = 20 AND edition = 'ko'",
            );
            let first = digest(&root, &guests[0]);
            if let Some(set) = stale {
                for table in ["progress", "note"] {
                    let stales = format!("UPDATE {table} SET {set} WHERE at_sha256 = ?1");
                    assert_eq!(conn.execute(&stales, [&first]), Ok(2), "the fixture");
                }
            } else {
                archives(&root.path, &[&guests[0]], 9);
                scan::scan_root(&conn, &root).expect("walks it");
                derived(&conn);
                read(&conn, &digest(&root, &guests[0]), "whole");
                join(&together);
            }
            let (read_at, had, joined) = (opens(&conn), saved(&conn), books(&conn));

            let report = join(after);

            assert_ne!(books(&conn), joined, "the fixture: files changed places");
            assert_eq!(report.lost_positions, 0, "{case}");
            assert_eq!(saved(&conn), had, "{case}");
            let now = opens(&conn);
            for row in &read_at {
                let on = |guest: &String| row.contains(&file_name(guest));
                let stays = on(&guests[0])
                    || row.starts_with("progress 20") && guests[..held].iter().any(on)
                    || row.starts_with("note 20");
                assert!(stays || now.contains(row), "{case}: {row} of {now:?}");
            }
            join(&together);
            assert_eq!(saved(&conn), had, "{case}");
            assert_eq!(opens(&conn), read_at, "{case}: the files are back");
        }
    }
}

/// A place on one volume's edition that names another's file, as a derive that
/// could not move it leaves one, does not go ahead to where that file joins a
/// third: the reader's place on the file's own volume moves there, and the fold
/// would give one of the two up.
#[test]
fn a_place_does_not_take_the_key_a_fold_brings_another_to() {
    let tree = crate::tests::tempdir("places-awaited");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let third = "Foobar/Foobar v03 - Raw.cbz";
    let files = [RAW, BAZ_KO, FOO, FOO_KO, third];
    let root = arrived(&conn, tree.path(), &files);
    paired(&conn, &root, RAW, BAZ_KO, 0.95);
    derived(&conn);
    readers(&conn, &files);
    let (theirs, own) = (digest(&root, BAZ_KO), digest(&root, FOO_KO));
    conn.execute(
        "UPDATE progress SET at_sha256 = ?2 WHERE user_id = 20 AND at_sha256 = ?1",
        [theirs, own],
    )
    .expect("goes astray");
    let (read_at, had) = (opens(&conn), saved(&conn));
    let joined = books(&conn);
    paired(&conn, &root, third, FOO_KO, 0.96);

    let report = derived(&conn);

    assert_ne!(books(&conn), joined, "the fixture: the file moved");
    assert_eq!(report.lost_positions, 0);
    assert_eq!(saved(&conn), had);
    assert_eq!(opens(&conn), read_at, "each opens the file it did");
}

/// Cancels a derive once its last work is written.
struct CancelledAtTheEnd(std::cell::Cell<bool>);

impl Watch for CancelledAtTheEnd {
    fn at(&self, step: Step, done: u64, of: Option<u64>) {
        if step == Step::Writing && done > 0 && Some(done) == of {
            self.0.set(true);
        }
    }

    fn cancelled(&self) -> bool {
        self.0.get()
    }

    fn reading(&self, _: &Connection, _: Option<i64>) {}
}

/// A guest makes way for its host's own Korean volume in a derive cancelled once
/// its works are written, which leaves no mark of the join for the next to read.
#[test]
fn a_cancel_after_the_last_work_leaves_a_guests_readers_on_their_file() {
    let tree = crate::tests::tempdir("places-cancelled");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let files = [RAW, BAZ_KO];
    let root = arrived(&conn, tree.path(), &files);
    paired(&conn, &root, RAW, BAZ_KO, 0.95);
    derived(&conn);
    readers(&conn, &files);
    let (read_at, joined) = (opens(&conn), books(&conn));
    arrives(&conn, &root, "Foobar/Foobar v02 - Korean.cbz");

    let stop = CancelledAtTheEnd(std::cell::Cell::new(false));
    let ended = derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &stop);

    assert!(matches!(ended, Ok(Outcome::Cancelled(Step::Writing))));
    assert_ne!(books(&conn), joined, "the fixture: the guest left");
    assert_eq!(opens(&conn), read_at);
    derived(&conn);
    assert_eq!(opens(&conn), read_at, "after the next");
}

/// The Korean edition of a volume joins another volume, and the plain one, whose
/// key is taken there, gets a work of its own, so the work they shared is left
/// with no edition (O1044). A preview names that volume where a place or a note is
/// saved in it, by the series a pair at the bar put it in, and where neither is, or
/// an earlier accept did it, names none.
#[test]
fn a_preview_names_the_volume_it_leaves_with_places_and_no_edition() {
    let files = [
        "Foo/Foo v03 - Korean.cbz",
        "Foobar/Foobar v02 - Korean.cbz",
        "Foobar/Foobar v02.cbz",
        "Foobar/Foobar v01 - French.cbz",
        "Foo/Foo v01.cbz",
        "Foobaz/Foobaz v05.cbz",
        "Other/Other v05 - Korean.cbz",
    ];
    let left = suggestions::Stranded {
        series: "Foo".to_owned(),
        volume: Some(2.0),
        volume_end: None,
    };
    for (gone, warned) in [
        (&["note"][..], true),
        (&["progress"], true),
        (&["note", "progress"], false),
    ] {
        let tree = crate::tests::tempdir("places-stranded");
        let library = store();
        let conn = library.conn();
        let root = arrived(&conn, tree.path(), &files);
        paired(&conn, &root, files[3], files[4], 0.89);
        derived(&conn);
        readers(&conn, &files);
        for table in gone {
            sql(&conn, &format!("DELETE FROM {table}"));
        }
        let read_at = opens(&conn);
        let leaves = paired(&conn, &root, files[1], files[4], 0.70);
        let another = paired(&conn, &root, files[5], files[6], 0.70);

        let preview = suggestions::preview(&conn, leaves).expect("previews");

        let named: &[_] = if warned {
            std::slice::from_ref(&left)
        } else {
            &[]
        };
        assert_eq!(preview.stranded, named, "without {gone:?}");
        let accepted = suggestions::accept(&conn, leaves, None);
        assert_eq!(accepted, Ok(Offer::Made(())));
        derived(&conn);
        let nothing = opens(&conn).iter().any(|row| row.contains("nothing"));
        assert_eq!(nothing, warned, "what the derive then does");
        let preview = suggestions::preview(&conn, another).expect("previews");
        assert_eq!(preview.moves.len(), 1, "the fixture: it moves a file");
        assert_eq!(preview.stranded, [], "the other accept did it");
        let undone = suggestions::unaccept(&conn, leaves);
        assert_eq!(undone, Ok(Offer::Made(())));
        derived(&conn);
        assert_eq!(opens(&conn), read_at, "undone");
    }
}
