//! Rows whose file left their edition: each test puts a reader's rows on a file,
//! has a derive show the file under another key, and asks where the rows are.

use std::cell::{Cell, RefCell};
use std::path::Path;
use std::time::{Duration, Instant};

use rusqlite::types::Value;

use super::*;
use crate::derive::chapter_tests::{entry_id, shelved_in};
use crate::derive::placement::tests::volume_pair_runs;
use crate::derive::rekey_tests::{
    a_note, cards, every_row, first_work, hand_labelled, keyed, place, rows, rule, shelf,
    two_volumes, under, work_of,
};
use crate::derive::tests::commits_during;
use crate::derive::{Cadence, Documents, derive, derive_filling_at, stored_editions};
use crate::follow::tests::{Stored, column, moved, table};
use crate::progress::{Outcome, Step, Watch};
use crate::scan::tests::{write_archive, write_archive_labelled};
use crate::state::{Numbering, put_progress, put_progress_at_with_end};
use crate::tests::{VolumeAcrossTwoDirectories, a_volume_across_two_directories, tempdir};
use crate::{EndObservation, Library, Progress, scan};

const NOVEMBER: &str = "2026-11-01 00:00:00";
const DECEMBER: &str = "2026-12-01 00:00:00";

/// (moved positions, moved notes, waiting rows).
fn sent(report: &DeriveReport) -> (usize, usize, usize) {
    (
        report.moved_positions,
        report.moved_notes,
        report.waiting_rows,
    )
}

/// Every place and every note, as stored.
fn stored(conn: &Connection) -> [Vec<Stored>; 2] {
    ["progress", "note"].map(|of| table(conn, of))
}

/// `row` on edition `key` of its work at `slot`, every other column as it was.
fn on(row: &Stored, key: &str, slot: i64) -> Stored {
    let Value::Integer(work) = column(row, "work_id") else {
        panic!("a row on a work: {row:?}");
    };
    under(&moved(row, *work, slot), key)
}

/// Account `id`, seeing every library.
fn an_account(conn: &Connection, id: i64) {
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role, every_library)
         VALUES (?1, 'reader ' || ?1, '!', 'user', 1)",
        [id],
    )
    .expect("another account");
}

/// A place of `user` on `key` at `slot`, saved at `updated`, that names page
/// `page` of the file whose path ends in `file`.
fn place_naming(
    conn: &Connection,
    (user, key, slot): (i64, &str, u32),
    (file, page): (&str, u32),
    updated: &str,
) {
    let placed = conn
        .execute(
            "INSERT INTO progress
               (user_id, work_id, edition, slot, updated, save_id, at_sha256, at_nth, at_page)
             SELECT ?1, e.work_id, ?2, ?3, ?4, ?1 || ' ' || ?2, h.sha256, 0, ?6
               FROM (SELECT edition_id, sha256, path FROM member
                     UNION ALL SELECT edition_id, sha256, path FROM spare) h
               JOIN edition e ON e.id = h.edition_id
              WHERE h.path LIKE '%' || ?5",
            params![user, key, slot, updated, file, page],
        )
        .expect("a place");
    assert_eq!(placed, 1, "one file ends in {file}");
}

/// [`send_home`] by itself, with no row counted waiting before it.
fn sent_home(conn: &Connection, written_editions: &BTreeSet<At>) -> (usize, usize, usize) {
    let mut report = DeriveReport::default();
    let counted = Counted {
        followed_off: &[],
        before: &reading::Before::default(),
    };
    send_home(conn, written_editions, &counted, &mut report).expect("sends rows home");
    sent(&report)
}

/// A place and a note on part2 go with it as its directory takes a key, and a
/// place on part1, which stays, does not.
#[test]
fn rows_go_with_the_file_that_left_their_edition() {
    let volume = a_volume_across_two_directories();
    let conn = volume.conn();
    an_account(&conn, 2);
    place(&conn, volume.work_id, "raw", 5);
    a_note(&conn, volume.work_id, "raw", 5);
    let on_part1 = Progress {
        edition: "raw".to_owned(),
        slot: 1,
    };
    put_progress(&conn, volume.work_id, 2, &on_part1).expect("a place on part1");
    let before = stored(&conn);
    let [places, notes] = &before;
    let b = keyed(&conn, &volume.b, Some("en"));

    let report = derive(&conn).expect("derives the key");

    let after = stored(&conn);
    assert_eq!(
        after,
        [
            vec![on(&places[0], "en", 2), places[1].clone()],
            vec![on(&notes[0], "en", 2)]
        ]
    );
    assert_eq!(
        rows(&conn, volume.work_id).1,
        [("en".to_owned(), 2, false)],
        "the note reads at its page"
    );
    assert_eq!(sent(&report), (1, 1, 0));
    let again = derive(&conn).expect("derives again");
    assert_eq!((stored(&conn), sent(&again)), (after, (0, 0, 0)));

    keyed(&conn, &b, None);
    derive(&conn).expect("derives the undo");
    assert_eq!(stored(&conn), before, "the key taken back");
}

/// Reads the rows after each early pass of a filling derive, and cancels its full
/// derive once the last work is written.
struct CancelledAfterItsPasses<'c> {
    conn: &'c Connection,
    passes: RefCell<Vec<[Vec<Stored>; 2]>>,
    stop: Cell<bool>,
}

impl Watch for CancelledAfterItsPasses<'_> {
    fn at(&self, step: Step, done: u64, of: Option<u64>) {
        if step == Step::Writing && done > 0 && Some(done) == of {
            self.stop.set(true);
        }
    }

    fn cancelled(&self) -> bool {
        self.stop.get()
    }

    fn written(&self, _works: u64) {
        self.passes.borrow_mut().push(stored(self.conn));
    }
}

/// One place names a file another key shows throughout. The other names a chapter no
/// edition shows until an early pass writes one, which runs as the chapter is hashed
/// and a volume of another series is not.
#[test]
fn an_early_pass_and_a_cancelled_derive_leave_strays_to_the_next_full_one() {
    let volume = a_volume_across_two_directories();
    let conn = volume.conn();
    let work = volume.work_id;
    place_naming(&conn, (1, "old", 1), ("part2.cbz", 2), NOVEMBER);
    let chapter = volume.a.path.join("Foo/Foo - c009.cbz");
    write_archive(&chapter, 4);
    write_archive(&volume.a.path.join("Goo/Goo v01.cbz"), 2);
    let sha256 = taiyaku_read::member_digest(&chapter).expect("hashes the chapter");
    conn.execute(
        "INSERT INTO progress
           (user_id, work_id, edition, slot, updated, save_id, at_sha256, at_nth, at_page)
         VALUES (1, ?1, 'older', 0, ?2, 's', ?3, 0, 2)",
        params![work, NOVEMBER, sha256],
    )
    .expect("a place on the chapter");
    scan::scan_root(&conn, &volume.a).expect("scans the new files");
    let before = stored(&conn);
    let watch = CancelledAfterItsPasses {
        conn: &conn,
        passes: RefCell::default(),
        stop: Cell::default(),
    };

    let ended = derive_filling_at(
        &conn,
        Documents::Reconcile,
        &[],
        &watch,
        &Cadence {
            floor: Duration::ZERO,
            factor: 0,
            now: &Instant::now,
        },
    );

    assert!(matches!(ended, Ok(Outcome::Cancelled(Step::Writing))));
    let entry = entry_id(&conn, "Foo");
    assert_eq!(
        watch.passes.into_inner(),
        std::slice::from_ref(&before),
        "one early pass"
    );
    assert_eq!(
        stored(&conn),
        before,
        "cancelled once its works are written"
    );

    let report = derive(&conn).expect("derives in full");

    let [places, _] = before;
    let [of_part2, of_chapter] = places.as_slice() else {
        panic!("two places, by key: {places:?}");
    };
    assert_eq!(
        table(&conn, "progress"),
        [
            on(of_part2, "raw", 5),
            under(&moved(of_chapter, entry, 2), "raw")
        ]
    );
    assert_eq!(sent(&report), (2, 0, 0));
}

/// Directory `name` of `tree` in the library Manga, under `key`.
fn directory(conn: &Connection, tree: &Path, name: &str, key: Option<&str>) -> scan::Root {
    shelved_in(conn, tree, name, &["Manga"], key)
}

/// Two directories change keys in one derive, and each place its reader has goes
/// with its own file, though each lands on the key the other leaves.
#[test]
fn directories_that_swap_keys_take_their_rows_along() {
    let dir = tempdir("strays-swap");
    write_archive(&dir.path().join("one/Foo/Foo v01.cbz"), 6);
    write_archive(&dir.path().join("two/Foo/Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let one = directory(&conn, dir.path(), "one", None);
    let two = directory(&conn, dir.path(), "two", Some("en"));
    derive(&conn).expect("derives");
    let work = first_work(&conn);
    place(&conn, work, "raw", 4);
    place(&conn, work, "en", 1);
    let before = table(&conn, "progress");
    let [on_three, on_six] = before.as_slice() else {
        panic!("two places, by key: {before:?}");
    };
    let one = keyed(&conn, &one, Some("en"));
    let two = keyed(&conn, &two, None);

    let report = derive(&conn).expect("derives the swap");

    assert_eq!(
        table(&conn, "progress"),
        [on(on_six, "en", 4), on(on_three, "raw", 1)]
    );
    assert_eq!(sent(&report), (2, 0, 0));

    keyed(&conn, &one, None);
    keyed(&conn, &two, Some("en"));
    derive(&conn).expect("derives the swap back");
    assert_eq!(table(&conn, "progress"), before, "swapped back");
}

/// Reader `user`'s place on `from`, bound for `onto`, saved at `updated`.
fn bound(user: i64, from: (i64, &str), onto: (i64, &str), updated: &str) -> Stray {
    Stray {
        row: Row::Position { user_id: user },
        from: (from.0, from.1.to_owned()),
        onto: (onto.0, onto.1.to_owned()),
        slot: 0,
        updated: updated.to_owned(),
        at: MemberPage {
            sha256: String::new(),
            nth: 0,
            page: 0,
            half: None,
        },
    }
}

/// Reader 1's note `id` on work `from`, bound for `onto`.
fn note_bound(id: &str, from: (i64, &str), onto: (i64, &str)) -> Stray {
    Stray {
        row: Row::Note {
            user_id: 1,
            id: id.to_owned(),
        },
        ..bound(1, from, onto, DECEMBER)
    }
}

/// Every seat `strays` leave, and reader 1's places on `others`, which stay.
fn seats(strays: &[Stray], others: &[((i64, &str), &str)]) -> BTreeMap<Seat, String> {
    let left = strays
        .iter()
        .map(|stray| (seat_on(&stray.row, &stray.from), stray.updated.clone()));
    let stay = others.iter().map(|((work, key), updated)| {
        let row = Row::Position { user_id: 1 };
        (
            seat_on(&row, &(*work, (*key).to_owned())),
            (*updated).to_owned(),
        )
    });
    left.chain(stay).collect()
}

/// What goes home of `strays`, by the keys they leave, and what steps aside, by
/// the keys it leaves and takes, beside reader 1's places on `others`.
type Went = (Vec<String>, Vec<(String, String)>);

fn went(strays: &[Stray], others: &[((i64, &str), &str)]) -> Went {
    let plan = going(strays.to_vec(), &seats(strays, others));
    let home = plan.home.into_iter().map(|stray| stray.from.1).collect();
    let aside = plan
        .aside
        .into_iter()
        .map(|older| (older.from.1, older.onto.1))
        .collect();
    (home, aside)
}

fn only_home(keys: &[&str]) -> Went {
    (keys.iter().map(|&key| key.to_owned()).collect(), vec![])
}

#[test]
fn going_takes_a_ring_round_and_stops_a_chain_at_a_held_key() {
    let (a, b, c) = ((7, "a"), (7, "b"), (7, "c"));
    let ring = [
        bound(1, a, b, NOVEMBER),
        bound(1, b, c, DECEMBER),
        bound(1, c, a, NOVEMBER),
    ];
    assert_eq!(went(&ring, &[]), only_home(&["a", "b", "c"]), "a ring");

    let chain = [bound(1, a, b, NOVEMBER), bound(1, b, c, DECEMBER)];
    let held = [(c, "2026-12-02 00:00:00")];
    assert_eq!(went(&chain, &held), only_home(&[]), "a chain to a held key");

    let another = [bound(2, a, b, NOVEMBER), bound(2, b, c, DECEMBER)];
    let both = [chain.as_slice(), another.as_slice()].concat();
    let plan = going(both.clone(), &seats(&both, &held));
    assert_eq!(
        plan,
        Plan {
            home: another.to_vec(),
            aside: vec![]
        },
        "another reader's go"
    );

    assert_eq!(
        went(&[note_bound("n", a, b)], &[(b, DECEMBER)]),
        only_home(&["a"]),
        "a note within its work"
    );
    let swapped = [
        note_bound("n", (7, "a"), (8, "b")),
        note_bound("n", (8, "b"), (7, "a")),
    ];
    assert_eq!(went(&swapped, &[]), only_home(&[]), "one id on two works");
    let newer = note_bound("n", (8, "b"), (9, "c"));
    let follower = note_bound("n", (7, "a"), (8, "b"));
    assert_eq!(
        went(&[follower, newer.clone()], &[]),
        only_home(&["b"]),
        "a note stays off the work another with its id left"
    );
    let older = Stray {
        updated: NOVEMBER.to_owned(),
        ..note_bound("n", (7, "a"), (9, "c"))
    };
    assert_eq!(
        went(&[older, newer], &[]),
        only_home(&["b"]),
        "the newer alone of two notes with one id bound for one work"
    );
}

#[test]
fn a_newer_place_pushes_the_older_to_the_key_left_free() {
    const LATER: &str = "2026-12-02 00:00:00";
    const BETWEEN: &str = "2026-11-15 00:00:00";
    let (a, b, c, other) = ((7, "a"), (7, "b"), (7, "c"), (8, "k"));
    let newer = bound(1, a, b, DECEMBER);
    let older = [(b, NOVEMBER)];
    let aside = |onto: &str| vec![("b".to_owned(), onto.to_owned())];
    let home = |keys: &[&str]| only_home(keys).0;

    assert_eq!(
        went(std::slice::from_ref(&newer), &older),
        (home(&["a"]), aside("a")),
        "to the key left"
    );
    assert_eq!(
        went(&[newer.clone(), bound(1, c, a, NOVEMBER)], &older),
        (home(&["a", "c"]), aside("c")),
        "to the end of a chain"
    );
    assert_eq!(
        went(&[newer.clone(), bound(1, other, a, NOVEMBER)], &older),
        (home(&["a"]), aside("a")),
        "a place off another work is no part of a chain"
    );
    assert_eq!(
        went(&[newer.clone(), bound(1, other, b, LATER)], &older),
        (home(&["a"]), aside("a")),
        "a newer place off another work pushes none aside"
    );
    assert_eq!(
        went(&[newer.clone(), bound(1, c, b, BETWEEN)], &older),
        (home(&["a"]), aside("a")),
        "the newest of three"
    );
    assert_eq!(
        went(std::slice::from_ref(&newer), &[(b, DECEMBER)]),
        only_home(&[]),
        "as new as the one there"
    );
    assert_eq!(
        went(&[bound(1, other, b, DECEMBER)], &older),
        only_home(&[]),
        "off another work"
    );
}

/// Where a row of an arrangement is bound: a seat, its own or another, or nowhere.
type Bound = Option<usize>;

/// Reader 1's rows by seat, each the time it was saved and where it is bound.
type Arrangement = [Option<(usize, Bound)>; 4];

/// Three keys of a work and one of another.
const SEATS: [(i64, &str); 4] = [(7, "a"), (7, "b"), (7, "c"), (8, "a")];

/// Whether `a` is shown with `b` a copy set apart from it, so a row on either stays
/// there while its file is on the other.
type Apart = bool;

/// Whether a row on seat `at` with its file on `onto` is no stray.
const fn stays(at: usize, onto: usize, apart: Apart) -> bool {
    at == onto || (apart && at < 2 && onto < 2)
}

/// Where the row on each seat of `rows` is once [`going`] had them.
fn ends(rows: &Arrangement, apart: Apart) -> [usize; 4] {
    const TIMES: [&str; 3] = [NOVEMBER, DECEMBER, "2026-12-02 00:00:00"];
    let mut strays = Vec::new();
    let mut others = Vec::new();
    for (at, row) in rows.iter().enumerate() {
        match *row {
            Some((time, Some(onto))) if !stays(at, onto, apart) => {
                strays.push(bound(1, SEATS[at], SEATS[onto], TIMES[time]));
            }
            Some((time, _)) => others.push((SEATS[at], TIMES[time])),
            None => {}
        }
    }
    let plan = going(strays.clone(), &seats(&strays, &others));
    let seat = |(work, key): &At| {
        SEATS
            .iter()
            .position(|seat| *seat == (*work, key.as_str()))
            .expect("a seat of the arrangement")
    };
    let mut ends = [0, 1, 2, 3];
    for stray in &plan.home {
        ends[seat(&stray.from)] = seat(&stray.onto);
    }
    for older in &plan.aside {
        ends[seat(&older.from)] = seat(&older.onto);
    }
    ends
}

/// `rows`, each on the seat `ends` gives it.
fn moved_to(rows: &Arrangement, ends: [usize; 4]) -> Arrangement {
    let mut after = [None; 4];
    for (row, end) in rows.iter().zip(ends).filter(|(row, _)| row.is_some()) {
        assert_eq!(after[end], None, "two rows on one seat, of {rows:?}");
        after[end] = *row;
    }
    after
}

/// Where the row on each seat of `rows` is once a look finds none to move, as
/// [`send_home`] looks: once more after each that moved some.
fn settled(rows: &Arrangement, apart: Apart) -> [usize; 4] {
    // Only a row pushed off the key that held it asks for a second.
    let enough = if apart { 2 } else { 1 };
    let mut stand = *rows;
    let mut all = [0, 1, 2, 3];
    for _ in 0..=enough {
        let went = ends(&stand, apart);
        if went == [0, 1, 2, 3] {
            return all;
        }
        stand = moved_to(&stand, went);
        all = all.map(|seat| went[seat]);
    }
    panic!("rows still move after {enough} looks, of {rows:?}, apart {apart}")
}

/// No arrangement has two rows end on one seat, a place that a second look would
/// move, or one kept off its own work's key by an older place alone; and rows sent
/// away from where they began go back once they are bound for there again. Nor where
/// one key is a copy set apart from another: a place such a copy held on the other
/// asks for one look more once it is pushed off, and none after that.
#[test]
fn a_second_look_at_any_small_arrangement_moves_nothing() {
    // Each seat empty, or with a row of one of three times bound for one of the
    // four seats or for none.
    const STATES: usize = 1 + 3 * 5;
    let mut looked = 0;
    for code in 1..STATES.pow(4) {
        let mut left = code;
        let rows: Arrangement = std::array::from_fn(|_| {
            let state = left % STATES;
            left /= STATES;
            let state = state.checked_sub(1)?;
            Some((state / 5, (state % 5).checked_sub(1)))
        });
        looked += 1;

        for apart in [false, true] {
            let went = settled(&rows, apart);
            let after = moved_to(&rows, went);

            for (at, row) in after.iter().enumerate() {
                let Some((time, Some(onto))) = *row else {
                    continue;
                };
                let Some((there, _)) = after[onto] else {
                    continue;
                };
                let waits_too = after.iter().enumerate().any(|(from, row)| {
                    from != at
                        && from != onto
                        && row.is_some_and(|(rival, to)| to == Some(onto) && rival >= time)
                });
                assert!(
                    stays(at, onto, apart)
                        || SEATS[at].0 != SEATS[onto].0
                        || time <= there
                        || waits_too,
                    "{at} waits behind an older place in {after:?}, of {rows:?}, apart {apart}"
                );
            }

            // The undo takes the copy set apart back in too.
            let began: Arrangement =
                std::array::from_fn(|at| rows[at].map(|(time, _)| (time, Some(at))));
            let bound_back = moved_to(&began, went);
            let back = moved_to(&bound_back, settled(&bound_back, false));
            assert_eq!(
                back, began,
                "sent and sent back, of {rows:?}, apart {apart}"
            );
        }
    }
    assert_eq!(looked, 65_535);
}

/// A place blocked for good is asked again by every derive, so many of them cost a
/// look each and not one for each other: among them those that can go still go.
#[test]
fn places_blocked_for_good_are_looked_at_once_each() {
    const BLOCKED: i64 = 200;
    let strays: Vec<Stray> = (0..=BLOCKED)
        .map(|work| bound(1, (work, "old"), (work, "en"), NOVEMBER))
        .collect();
    let others: Vec<((i64, &str), &str)> =
        (1..=BLOCKED).map(|work| ((work, "en"), DECEMBER)).collect();
    let seats = seats(&strays, &others);
    LOOKED_AT.with(|looked| looked.set(0));

    let plan = going(strays.clone(), &seats);

    assert_eq!(plan.home, [strays[0].clone()], "nothing is in its way");
    assert_eq!(plan.aside, []);
    assert_eq!(LOOKED_AT.with(Cell::get), strays.len());
}

/// A row stays where its key has the file in an edition of another kind than the
/// one that shows it: in one kept for what a person set, as a copy shown apart, or
/// behind the copy shown.
#[test]
fn a_row_stays_where_its_file_is_shown_behind_or_apart() {
    // Where the place's file is, by edition.
    let held_in = |conn: &Connection| -> Vec<(String, String)> {
        conn.prepare(
            "SELECT e.key, h.kind FROM edition e JOIN (
                 SELECT edition_id, sha256, 'member' AS kind FROM member
                 UNION ALL SELECT edition_id, sha256, 'spare' FROM spare) h ON h.edition_id = e.id
              WHERE h.sha256 = (SELECT at_sha256 FROM progress) ORDER BY e.key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the editions with the place's file")
    };
    let held = |of: &[(&str, &str)]| -> Vec<(String, String)> {
        of.iter()
            .map(|(key, kind)| ((*key).to_owned(), (*kind).to_owned()))
            .collect()
    };

    // Kept: `raw` stands for its label, unwritten, and its file is where it was.
    let (_dir, library, root) = two_volumes("strays-kept");
    let conn = library.conn();
    let work = first_work(&conn);
    hand_labelled(&conn, work, "raw", "Kanzenban");
    place(&conn, work, "raw", 2);
    a_note(&conn, work, "raw", 1);
    let before = stored(&conn);
    keyed(&conn, &root, Some("en"));
    let report = derive(&conn).expect("derives the key");
    assert_eq!(
        shelf(&conn)[0],
        "Foo v1 raw: en[Foo v01.cbz] raw[Foo v01.cbz]",
        "the fixture"
    );
    assert_eq!(
        held_in(&conn),
        held(&[("en", "member"), ("raw", "member")]),
        "the fixture"
    );
    assert_eq!(
        (stored(&conn), sent(&report)),
        (before, (0, 0, 0)),
        "a kept edition"
    );

    let dir = tempdir("strays-copies");
    write_archive(&dir.path().join("one/Foo/Foo v01.cbz"), 6);
    write_archive(&dir.path().join("two/Foo/Foo v01.cbz"), 8);
    write_archive(&dir.path().join("two/Foo/Foo v01b.cbz"), 4);
    for apart in [true, false] {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let one = directory(&conn, dir.path(), "one", Some("ja"));
        directory(&conn, dir.path(), "two", Some("en"));
        crate::libraries::set_each_copy_an_edition(&conn, one.libraries[0], apart)
            .expect("switches the library");
        derive(&conn).expect("derives");
        let copy = if apart { " en-2[Foo v01b.cbz]" } else { "" };
        assert_eq!(
            shelf(&conn),
            [format!("Foo v1 en: en[Foo v01.cbz]{copy} ja[Foo v01.cbz]")],
            "the fixture"
        );
        place_naming(&conn, (1, "en", 2), ("Foo v01b.cbz", 2), NOVEMBER);
        if !apart {
            // No derive files one digest in two editions, so this is planted.
            let planted = conn.execute(
                "UPDATE member SET (sha256, pages) = (SELECT sha256, pages FROM spare)
                  WHERE edition_id = (SELECT id FROM edition WHERE key = 'ja')",
                [],
            );
            assert_eq!(planted, Ok(1), "the fixture: ja shows en's spare");
        }
        let places: &[_] = if apart {
            &[("en-2", "member")]
        } else {
            &[("en", "spare"), ("ja", "member")]
        };
        assert_eq!(held_in(&conn), held(places), "the fixture");
        let before = stored(&conn);

        let sent = if apart {
            sent(&derive(&conn).expect("derives again"))
        } else {
            let written = stored_editions(&conn).expect("every edition");
            sent_home(&conn, &written)
        };

        assert_eq!(
            (stored(&conn), sent),
            (before, (0, 0, 0)),
            "copies apart {apart}"
        );
    }
}

#[test]
fn a_page_two_editions_show_takes_no_row() {
    let dir = tempdir("strays-two-show");
    write_archive(&dir.path().join("one/Foo/Foo v01.cbz"), 6);
    write_archive(&dir.path().join("two/Foo/Foo v01.cbz"), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    directory(&conn, dir.path(), "one", Some("ja"));
    directory(&conn, dir.path(), "two", Some("en"));
    derive(&conn).expect("derives");
    place_naming(&conn, (1, "old", 2), ("two/Foo/Foo v01.cbz", 2), NOVEMBER);
    // No derive files one digest in two editions, so this is planted.
    conn.execute(
        "UPDATE member SET (sha256, pages) =
             (SELECT sha256, pages FROM member WHERE path LIKE '%two/Foo/Foo v01.cbz')",
        [],
    )
    .expect("one file in both");
    let shown: i64 = conn
        .query_row(
            "SELECT count(*) FROM member WHERE sha256 = (SELECT at_sha256 FROM progress)",
            [],
            |r| r.get(0),
        )
        .expect("the editions showing it");
    assert_eq!(shown, 2, "the fixture");
    let before = stored(&conn);

    let sent = sent_home(&conn, &stored_editions(&conn).expect("every edition"));

    assert_eq!((stored(&conn), sent), (before, (0, 0, 0)));
}

/// The volume of [`a_volume_across_two_directories`], its readers each with a
/// place on `raw` at part2's third page and one on `en`, a key no edition has yet,
/// at part2's first; saved when `times` says, those on `raw` first.
fn with_a_place_ahead(times: &[(i64, [&str; 2])]) -> VolumeAcrossTwoDirectories {
    let volume = a_volume_across_two_directories();
    {
        let conn = volume.conn();
        for &(user, [on_raw, on_en]) in times {
            if user != 1 {
                an_account(&conn, user);
            }
            place_naming(&conn, (user, "raw", 5), ("part2.cbz", 2), on_raw);
            place_naming(&conn, (user, "en", 0), ("part2.cbz", 0), on_en);
        }
    }
    volume
}

/// The edition a newer place goes to can hold an older one of its reader: the two
/// change keys. One as new, or older, waits, and no reader's places touch
/// another's.
#[test]
fn a_newer_place_takes_its_seat_and_the_older_the_key_it_left() {
    let volume = with_a_place_ahead(&[
        (1, [DECEMBER, NOVEMBER]),
        (2, [DECEMBER, DECEMBER]),
        (3, [NOVEMBER, DECEMBER]),
    ]);
    let conn = volume.conn();
    let before = table(&conn, "progress");
    let [older, newer, others @ ..] = before.as_slice() else {
        panic!("six places: {before:?}");
    };
    let b = keyed(&conn, &volume.b, Some("en"));

    let report = derive(&conn).expect("derives the key");

    let after = table(&conn, "progress");
    assert_eq!(after[..2], [on(newer, "en", 2), under(older, "raw")]);
    assert_eq!(after[2..], *others, "readers 2 and 3");
    assert_eq!(sent(&report), (1, 0, 1));
    let again = derive(&conn).expect("derives again");
    assert_eq!(sent(&again), (0, 0, 0));
    assert_eq!(table(&conn, "progress"), after, "a second derive");

    keyed(&conn, &b, None);
    derive(&conn).expect("derives the undo");
    assert_eq!(
        table(&conn, "progress")[..2],
        before[..2],
        "the key taken back"
    );
}

/// A place stands on a key whose own file changes, held there by the copy shown apart
/// from it that has its file. Pushed off by a newer place, it goes on to that copy in
/// the same derive and is counted moved, not waiting; and comes back with the keys.
#[test]
fn a_place_pushed_off_a_copys_key_goes_on_to_the_copy_in_one_derive() {
    for one_library in [true, false] {
        let dir = tempdir("strays-pushed-on");
        for (name, pages) in [("a", 3), ("b", 6), ("c", 5)] {
            write_archive(&dir.path().join(name).join("Foo/Foo v01.cbz"), pages);
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let a = directory(&conn, dir.path(), "a", Some("fan"));
        let other = if one_library { "Manga" } else { "Other" };
        let b = shelved_in(&conn, dir.path(), "b", &[other], Some("en"));
        let c = directory(&conn, dir.path(), "c", Some("raw"));
        if one_library {
            crate::libraries::set_each_copy_an_edition(&conn, a.libraries[0], true)
                .expect("shows each copy");
        }
        derive(&conn).expect("derives");
        place_naming(&conn, (1, "fan", 0), ("a/Foo/Foo v01.cbz", 2), NOVEMBER);
        place_naming(&conn, (1, "en", 0), ("b/Foo/Foo v01.cbz", 1), DECEMBER);
        let before = table(&conn, "progress");
        let [newer, older] = before.as_slice() else {
            panic!("two places, by key: {before:?}");
        };
        let b = keyed(&conn, &b, Some("fan"));
        let c = keyed(&conn, &c, Some("en"));

        let report = derive(&conn).expect("derives the keys");

        let files: Vec<(String, String)> = conn
            .prepare(
                "SELECT e.key, substr(m.path, -17, 1) FROM edition e
                   JOIN member m ON m.edition_id = e.id ORDER BY e.key",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("the directory of each edition's file");
        let expected = [("en", "c"), ("fan", "b"), ("fan-2", "a")]
            .map(|(key, of)| (key.to_owned(), of.to_owned()));
        assert_eq!(files, expected, "the fixture, one library {one_library}");
        let after = [on(newer, "fan", 1), on(older, "fan-2", 2)];
        assert_eq!(table(&conn, "progress"), after, "one library {one_library}");
        assert_eq!(sent(&report), (2, 0, 0), "one library {one_library}");
        let again = derive(&conn).expect("derives again");
        assert_eq!(sent(&again), (0, 0, 0), "a second derive");
        assert_eq!(table(&conn, "progress"), after, "a second derive");

        keyed(&conn, &b, Some("en"));
        keyed(&conn, &c, Some("raw"));
        derive(&conn).expect("derives the undo");
        assert_eq!(
            table(&conn, "progress"),
            [on(newer, "en", 1), on(older, "fan", 2)],
            "the keys taken back"
        );
    }
}

/// A volume whose `fan` shows b's six pages, with a's three apart from it as
/// `fan-2`, and whose `en` shows c's five.
fn a_copy_shown_apart(label: &str) -> (crate::tests::TempDir, Library) {
    let dir = tempdir(label);
    for (name, pages) in [("a", 3), ("b", 6), ("c", 5)] {
        write_archive(&dir.path().join(name).join("Foo/Foo v01.cbz"), pages);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        let a = directory(&conn, dir.path(), "a", Some("fan"));
        directory(&conn, dir.path(), "b", Some("fan"));
        directory(&conn, dir.path(), "c", Some("en"));
        crate::libraries::set_each_copy_an_edition(&conn, a.libraries[0], true)
            .expect("shows each copy");
        derive(&conn).expect("derives");
        let shown: Vec<(String, u32)> = conn
            .prepare(
                "SELECT e.key, m.pages FROM edition e JOIN member m ON m.edition_id = e.id
                  ORDER BY e.key",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("the editions");
        let expected = [("en", 5), ("fan", 6), ("fan-2", 3)].map(|(key, of)| (key.to_owned(), of));
        assert_eq!(shown, expected, "the fixture");
    }
    (dir, library)
}

/// A place the step moves twice is counted once, from the key it began on: as moved
/// where it ends on its file, and as waiting where a newer one pushed it off again.
#[test]
fn a_place_moved_twice_is_counted_from_where_it_began() {
    let (_dir, library) = a_copy_shown_apart("strays-moved-twice");
    let conn = library.conn();
    let work = first_work(&conn);
    place_naming(&conn, (1, "en", 0), ("b/Foo/Foo v01.cbz", 4), DECEMBER);
    place_naming(&conn, (1, "fan", 0), ("a/Foo/Foo v01.cbz", 2), NOVEMBER);
    let october = "2026-10-01 00:00:00";
    place_naming(&conn, (1, "old", 0), ("a/Foo/Foo v01.cbz", 1), october);
    let before = table(&conn, "progress");
    let [newest, held, oldest] = before.as_slice() else {
        panic!("three places, by key: {before:?}");
    };

    let mut report = DeriveReport {
        waiting_rows: 2,
        ..DeriveReport::default()
    };
    let counted = Counted {
        followed_off: &[(work, "en".to_owned())],
        before: &reading::Before::default(),
    };
    let written = stored_editions(&conn).expect("every edition");
    send_home(&conn, &written, &counted, &mut report).expect("sends rows home");

    assert_eq!(
        table(&conn, "progress"),
        [
            on(oldest, "en", 1),
            on(newest, "fan", 4),
            on(held, "fan-2", 2)
        ]
    );
    // Of the two counted before, the newest, on `en`, waits no more; the oldest,
    // which was not, now does.
    assert_eq!(sent(&report), (2, 0, 2));
}

/// Four places of one reader pass their keys on, and a newer place then sends the
/// oldest back to the key it began on: that one is counted neither moved nor waiting.
#[test]
fn a_place_that_ends_where_it_began_is_not_counted() {
    let (_dir, library) = a_copy_shown_apart("strays-back-again");
    let conn = library.conn();
    let (october, later) = ("2026-10-01 00:00:00", "2026-12-02 00:00:00");
    place_naming(&conn, (1, "en", 0), ("b/Foo/Foo v01.cbz", 4), later);
    place_naming(&conn, (1, "fan", 0), ("a/Foo/Foo v01.cbz", 2), DECEMBER);
    place_naming(&conn, (1, "fan-2", 0), ("c/Foo/Foo v01.cbz", 3), NOVEMBER);
    place_naming(&conn, (1, "old", 1), ("a/Foo/Foo v01.cbz", 1), october);
    let before = table(&conn, "progress");
    let [of_b, of_a, of_c, oldest] = before.as_slice() else {
        panic!("four places, by key: {before:?}");
    };
    let written = stored_editions(&conn).expect("every edition");

    // The first look moves all four, the place of `fan` to `old`, the last key left,
    // and the second sends that one on to `fan-2`.
    let sent = sent_home(&conn, &written);

    assert_eq!(
        table(&conn, "progress"),
        [
            on(of_c, "en", 3),
            on(of_b, "fan", 4),
            on(of_a, "fan-2", 2),
            oldest.clone()
        ]
    );
    assert_eq!(sent, (3, 0, 0));
}

/// Two places on one file, neither on the edition that shows it: the newer goes,
/// the other waits for it, and of two as new neither goes.
#[test]
fn of_two_places_bound_for_one_edition_the_newer_goes() {
    for (on_raw, on_old, goes) in [
        (DECEMBER, NOVEMBER, Some("raw")),
        (NOVEMBER, DECEMBER, Some("old")),
        (DECEMBER, DECEMBER, None),
    ] {
        let volume = a_volume_across_two_directories();
        let conn = volume.conn();
        place_naming(&conn, (1, "old", 1), ("part2.cbz", 1), on_old);
        place_naming(&conn, (1, "raw", 5), ("part2.cbz", 2), on_raw);
        let before = table(&conn, "progress");
        let [old, raw] = before.as_slice() else {
            panic!("two places, by key: {before:?}");
        };
        keyed(&conn, &volume.b, Some("en"));

        let report = derive(&conn).expect("derives the key");

        let after = match goes {
            Some("raw") => vec![on(raw, "en", 2), old.clone()],
            Some(_) => vec![on(old, "en", 1), raw.clone()],
            None => before.clone(),
        };
        assert_eq!(table(&conn, "progress"), after, "{goes:?} goes");
        assert_eq!(report.moved_positions, usize::from(goes.is_some()));
    }
}

/// A place read to the end goes with its end, dates and count, and a note with its
/// text: only the key and the slot are written.
#[test]
fn a_row_sent_home_changes_only_its_key_and_slot() {
    let volume = a_volume_across_two_directories();
    let conn = volume.conn();
    let doc = crate::project::sidecar(&conn, volume.work_id).expect("projects the volume");
    let at = doc.editions["raw"]
        .member_page(6, doc.work.reading)
        .expect("part2's last page");
    put_progress_at_with_end(
        &conn,
        volume.work_id,
        1,
        &Progress {
            edition: "raw".to_owned(),
            slot: 6,
        },
        Some(NOVEMBER),
        Numbering::Store,
        Some(&EndObservation::Comic { at }),
    )
    .expect("a place at the end");
    conn.execute(
        "UPDATE progress SET save_id = 'asave', completed_at = ?1, read_count = 3",
        [NOVEMBER],
    )
    .expect("counts the reading");
    a_note(&conn, volume.work_id, "raw", 5);
    let [places, notes] = stored(&conn);
    assert_ne!(
        column(&places[0], "end_observation"),
        &Value::Null,
        "the fixture"
    );
    keyed(&conn, &volume.b, Some("en"));

    derive(&conn).expect("derives the key");

    assert_eq!(
        stored(&conn),
        [vec![on(&places[0], "en", 3)], vec![on(&notes[0], "en", 2)]]
    );
    let [works, ..] = cards(&conn);
    assert_eq!(
        (works[0].1.as_str(), works[0].3),
        ("en", true),
        "opens en, finished"
    );
}

/// The page a place was read to the end at is kept only where the place still names
/// it, and asked of the places that land alone: another reader's there is as it was.
#[test]
fn an_end_at_another_page_is_not_kept_by_the_place_that_lands() {
    let volume = with_a_place_ahead(&[(2, [DECEMBER, NOVEMBER])]);
    let conn = volume.conn();
    place(&conn, volume.work_id, "raw", 5);
    conn.execute(
        "DELETE FROM progress WHERE user_id = 2 AND edition = 'raw'",
        [],
    )
    .expect("reader 2 is on en alone");
    let doc = crate::project::sidecar(&conn, volume.work_id).expect("projects the volume");
    let at = doc.editions["raw"]
        .member_page(6, doc.work.reading)
        .expect("part2's last page");
    let end = serde_json::to_string(&EndObservation::Comic { at }).expect("serialises");
    conn.execute("UPDATE progress SET end_observation = ?1", [&end])
        .expect("an end neither place names");
    keyed(&conn, &volume.b, Some("en"));

    derive(&conn).expect("derives the key");

    let ends: Vec<(i64, String, Option<String>)> = conn
        .prepare("SELECT user_id, edition, end_observation FROM progress ORDER BY user_id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("the places");
    assert_eq!(
        ends,
        [(1, "en".to_owned(), None), (2, "en".to_owned(), Some(end))]
    );
}

/// The same is asked of a place that made way first and then went on to its file: of
/// two readers with one, only the reader whose end is at the page the place names
/// keeps it.
#[test]
fn an_end_at_another_page_is_not_kept_by_a_place_moved_twice() {
    let (_dir, library) = a_copy_shown_apart("strays-end-moved-twice");
    let conn = library.conn();
    let doc = crate::project::sidecar(&conn, first_work(&conn)).expect("projects the volume");
    let [another, named] = [1, 2].map(|slot| {
        let at = doc.editions["fan-2"]
            .member_page(slot, doc.work.reading)
            .expect("a page of a's");
        serde_json::to_string(&EndObservation::Comic { at }).expect("serialises")
    });
    an_account(&conn, 2);
    for (user, end) in [(1, &another), (2, &named)] {
        place_naming(&conn, (user, "fan", 0), ("a/Foo/Foo v01.cbz", 2), NOVEMBER);
        conn.execute(
            "UPDATE progress SET end_observation = ?1 WHERE user_id = ?2",
            params![end, user],
        )
        .expect("an end");
        place_naming(&conn, (user, "en", 0), ("b/Foo/Foo v01.cbz", 4), DECEMBER);
    }
    let written = stored_editions(&conn).expect("every edition");

    assert_eq!(sent_home(&conn, &written), (4, 0, 0));

    let ends: Vec<(i64, Option<String>)> = conn
        .prepare("SELECT user_id, end_observation FROM progress WHERE edition = 'fan-2' ORDER BY 1")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("the places on their file");
    assert_eq!(ends, [(1, None), (2, Some(named))]);
}

/// A chapter's rows are weighed before this step does: those it then sends home are
/// not left counted waiting.
#[test]
fn a_row_sent_home_is_not_counted_waiting() {
    let dir = tempdir("strays-counted");
    for n in 1..=3 {
        write_archive(&dir.path().join(format!("fan/Foo/Foo c00{n}.cbz")), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    directory(&conn, dir.path(), "fan", Some("fan"));
    derive(&conn).expect("derives");
    let work = work_of(&conn, "Foo");
    place(&conn, work, "fan", 7);
    a_note(&conn, work, "fan", 7);
    let [places, notes] = stored(&conn);
    rule(&conn, 50, "c003", "en");

    let report = derive(&conn).expect("derives the rule");

    assert_eq!(
        stored(&conn),
        [vec![on(&places[0], "en", 1)], vec![on(&notes[0], "en", 1)]]
    );
    assert_eq!(sent(&report), (1, 1, 0));
    let again = derive(&conn).expect("derives again");
    assert_eq!(sent(&again), (0, 0, 0));
}

/// An older place whose own chapter is deleted was counted waiting before it makes
/// way for a newer one, and is counted once.
#[test]
fn an_older_place_counted_waiting_already_is_counted_once() {
    let dir = tempdir("strays-aside-counted");
    for file in [
        "fan/Foo/Foo c001.cbz",
        "fan/Foo/Foo c002.cbz",
        "en/Foo/Foo c003.cbz",
    ] {
        write_archive(&dir.path().join(file), 3);
    }
    let gone = dir.path().join("en/Foo/Foo c004.cbz");
    write_archive(&gone, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    directory(&conn, dir.path(), "fan", Some("fan"));
    let en = directory(&conn, dir.path(), "en", Some("en"));
    derive(&conn).expect("derives");
    let work = work_of(&conn, "Foo");
    for (key, updated) in [("en", NOVEMBER), ("fan", DECEMBER)] {
        place(&conn, work, key, 4);
        conn.execute(
            "UPDATE progress SET updated = ?1 WHERE edition = ?2",
            [updated, key],
        )
        .expect("dates the place");
    }
    std::fs::remove_file(&gone).expect("deletes the older place's chapter");
    scan::scan_root(&conn, &en).expect("scans again");
    rule(&conn, 50, "c002", "en");

    let report = derive(&conn).expect("derives the rule");

    assert_eq!(every_row(&conn), ["Foo v- en 1", "Foo v- fan 4"]);
    assert_eq!(sent(&report), (1, 0, 1));
}

#[test]
fn a_row_naming_no_page_is_left() {
    let volume = a_volume_across_two_directories();
    let conn = volume.conn();
    place(&conn, volume.work_id, "raw", 5);
    a_note(&conn, volume.work_id, "raw", 5);
    for of in ["progress", "note"] {
        conn.execute(
            &format!("UPDATE {of} SET at_sha256 = NULL, at_nth = NULL, at_page = NULL"),
            [],
        )
        .expect("forgets the page");
    }
    let before = stored(&conn);
    keyed(&conn, &volume.b, Some("en"));

    let report = derive(&conn).expect("derives the key");

    assert_eq!((stored(&conn), sent(&report)), (before, (0, 0, 0)));
}

#[test]
fn a_stray_blocked_for_good_costs_a_derive_no_commit() {
    let [with_a_reader, without] = [&[(2, [DECEMBER, DECEMBER])][..], &[]].map(|times| {
        let volume = with_a_place_ahead(times);
        let mut conn = volume.conn();
        keyed(&conn, &volume.b, Some("en"));
        derive(&conn).expect("derives the key");
        let before = table(&conn, "progress");
        let (commits, _) = commits_during(&mut conn, |conn| derive(conn).expect("derives again"));
        assert_eq!(table(&conn, "progress"), before, "the places wait");
        commits
    });
    assert_eq!(with_a_reader, without);
}

/// What a reader does to a place between the step's reads of the store: the step
/// answers from one state, and moves only what can still go as it writes.
#[test]
fn a_save_while_the_step_looks_is_not_overruled() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    thread_local! {
        static SAVE: RefCell<Option<(Library, &'static str)>> = const { RefCell::new(None) };
    }

    /// Saves as the step begins to read what stands on the seats of the strays it
    /// has found.
    fn save_between_the_reads(event: TraceEvent<'_>) {
        if let TraceEvent::Stmt(_, sql) = event
            && sql.starts_with("SELECT edition, updated FROM progress")
            && let Some((writer, save)) = SAVE.with(|save| save.borrow_mut().take())
        {
            writer.conn().execute_batch(save).expect("saves");
        }
    }

    for (what, save, expected) in [
        ("marked unread", "DELETE FROM progress", &[][..]),
        (
            "a newer place on the key it is bound for",
            "INSERT INTO progress (user_id, work_id, edition, slot, updated, save_id)
             SELECT user_id, work_id, 'raw', 1, '2026-12-02 00:00:00', 'newer' FROM progress",
            &["gone", "raw"],
        ),
    ] {
        let dir = tempdir("strays-save-between");
        write_archive(&dir.path().join("one/Foo/Foo v01.cbz"), 6);
        let db = dir.path().join("library.db");
        let library = Library::open(&db).expect("opens the store");
        let mut conn = library.conn();
        directory(&conn, dir.path(), "one", None);
        derive(&conn).expect("derives");
        place_naming(&conn, (1, "gone", 2), ("Foo v01.cbz", 2), NOVEMBER);
        let written_editions = stored_editions(&conn).expect("the editions");
        let writer = Library::open(&db).expect("opens a second connection");
        SAVE.with(|pending| *pending.borrow_mut() = Some((writer, save)));

        conn.trace_v2(
            TraceEventCodes::SQLITE_TRACE_STMT,
            Some(save_between_the_reads),
        )
        .expect("installs the trace");
        let sent = sent_home(&conn, &written_editions);
        conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
            .expect("clears the trace");

        assert!(SAVE.with(|save| save.borrow().is_none()), "saved: {what}");
        assert_eq!(sent, (0, 0, 0), "{what}");
        let left: Vec<String> = conn
            .prepare("SELECT edition FROM progress ORDER BY edition")
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .expect("the places left");
        assert_eq!(left, expected, "{what}");
    }
}

/// One file in two libraries is one member. As one library's scan of the volume
/// is replaced, the file is in the other's edition alone, and a row goes there only
/// if its reader is sent that library: an administrator is sent every one.
#[test]
fn a_row_goes_only_where_its_reader_is_sent_the_page() {
    let dir = tempdir("strays-granted");
    for of in ["a", "b"] {
        let file = dir.path().join(of).join("Foo/Foo v01.cbz");
        write_archive_labelled(&file, 6, "jpg", "X");
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved_in(&conn, dir.path(), "a", &["A"], None);
    let b = shelved_in(&conn, dir.path(), "b", &["B"], Some("en"));
    derive(&conn).expect("derives");
    let work = first_work(&conn);
    an_account(&conn, 2);
    an_account(&conn, 3);
    conn.execute_batch(
        "UPDATE user SET role = 'user' WHERE id = 1;
         UPDATE user SET role = 'admin' WHERE id = 3;",
    )
    .expect("the third administers");
    for reader in [1, 3] {
        crate::account::grant_library(&conn, reader, a.libraries[0]).expect("grants A");
    }
    for reader in 1..=3 {
        let at = Progress {
            edition: "raw".to_owned(),
            slot: 4,
        };
        put_progress(&conn, work, reader, &at).expect("a place");
    }
    a_note(&conn, work, "raw", 4);
    conn.execute_batch(
        "CREATE TEMP TABLE another AS SELECT * FROM note;
         UPDATE another SET user_id = 2; INSERT INTO note SELECT * FROM another;
         UPDATE another SET user_id = 3; INSERT INTO note SELECT * FROM another;
         DROP TABLE another;",
    )
    .expect("a note of each");
    let files = |conn: &Connection| -> Vec<(String, String, i64)> {
        conn.prepare(
            "SELECT e.key, m.sha256, (SELECT count(*) FROM member_root r WHERE r.member_id = m.id)
               FROM member m JOIN edition e ON e.id = m.edition_id ORDER BY e.key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("the members")
    };
    let [(key, x, directories)] = <[_; 1]>::try_from(files(&conn)).expect("one member");
    assert_eq!((key.as_str(), directories), ("raw", 2), "the fixture");
    let [places, notes] = stored(&conn);
    write_archive_labelled(&dir.path().join("a/Foo/Foo v01.cbz"), 6, "jpg", "X2");
    scan::scan_root(&conn, &a).expect("scans the new file");

    let report = derive(&conn).expect("derives the new file");

    let shelved = files(&conn);
    assert_eq!(
        shelved
            .iter()
            .map(|(key, sha256, _)| (key.as_str(), *sha256 == x))
            .collect::<Vec<_>>(),
        [("en", true), ("raw", false)],
        "the fixture"
    );
    let after = [&places, &notes].map(|rows| {
        vec![
            rows[0].clone(),
            on(&rows[1], "en", 4),
            on(&rows[2], "en", 4),
        ]
    });
    assert_eq!(stored(&conn), after);
    assert_eq!(sent(&report), (2, 2, 0));
    let access = reader_access(&conn, 1).expect("reads the grants");
    let still: Vec<(String, u32)> =
        crate::state::progress_anchored_for_reader(&conn, work, 1, Numbering::Store, &access)
            .expect("reads the place")
            .into_iter()
            .map(|place| (place.edition, place.slot))
            .collect();
    assert_eq!(still, [("raw".to_owned(), 4)], "reader 1's place");
    let again = derive(&conn).expect("derives again");
    assert_eq!((stored(&conn), sent(&again)), (after, (0, 0, 0)));

    // An edition of both libraries' files is seen by a reader of one, who is sent
    // only that one's.
    write_archive(&dir.path().join("a/Bar/Bar - v01 - part1.cbz"), 3);
    write_archive(&dir.path().join("b/Bar/Bar - v01 - part2.cbz"), 3);
    scan::scan_root(&conn, &a).expect("scans a part");
    keyed(&conn, &b, None);
    derive(&conn).expect("derives the parts");
    let bar = work_of(&conn, "Bar");
    let parts: Vec<String> = conn
        .prepare(
            "SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = 'raw' ORDER BY m.ordinal",
        )
        .and_then(|mut stmt| stmt.query_map([bar], |r| r.get(0))?.collect())
        .expect("the parts");
    let is_sent: Vec<bool> = parts
        .iter()
        .map(|part| crate::browse::sends_file(&conn, &access, (bar, "raw"), part).expect("asks"))
        .collect();
    assert_eq!(is_sent, [true, false]);
}

/// A file moved to a directory of another key leaves the edition that showed it
/// standing with a path nothing is at. Its readers go with it, and back with it.
#[test]
fn rows_follow_a_file_moved_between_two_keyed_directories_and_back() {
    let dir = tempdir("strays-file-moved");
    let [here, there] = ["one", "two"].map(|of| dir.path().join(of).join("Foo/Foo v01.cbz"));
    write_archive(&here, 5);
    write_archive(&dir.path().join("one/Foo/Foo v02.cbz"), 3);
    write_archive(&dir.path().join("two/Foo/Foo v03.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let one = directory(&conn, dir.path(), "one", None);
    let two = directory(&conn, dir.path(), "two", Some("en"));
    derive(&conn).expect("derives");
    let work = first_work(&conn);
    place(&conn, work, "raw", 3);
    a_note(&conn, work, "raw", 2);
    let before = stored(&conn);
    let file_moved = |from: &Path, onto: &Path| {
        std::fs::rename(from, onto).expect("moves the file");
        for root in [&one, &two] {
            scan::scan_root(&conn, root).expect("scans again");
        }
        derive(&conn).expect("derives the move")
    };

    let report = file_moved(&here, &there);

    let in_both = "Foo v1 raw: en[Foo v01.cbz] raw[Foo v01.cbz]";
    assert_eq!(shelf(&conn)[0], in_both, "the fixture: raw stands");
    let after = [
        vec![on(&before[0][0], "en", 3)],
        vec![on(&before[1][0], "en", 2)],
    ];
    assert_eq!((stored(&conn), sent(&report)), (after.clone(), (1, 1, 0)));
    let again = derive(&conn).expect("derives again");
    assert_eq!((stored(&conn), sent(&again)), (after.clone(), (0, 0, 0)));

    // The rows on `raw` again and its entry back, but emptied, as a walk leaves one
    // for a file that lost its pages.
    conn.execute_batch("SAVEPOINT emptied")
        .expect("a savepoint");
    for of in ["progress", "note"] {
        conn.execute(&format!("UPDATE {of} SET edition = 'raw'"), [])
            .expect("back on raw");
    }
    let emptied = conn.execute(
        "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, pages, held_sha256)
         SELECT ?1, 'Foo/Foo v01.cbz', 'file', 'zip', 0, 0, 0, at_sha256 FROM progress",
        [one.id],
    );
    assert_eq!(emptied, Ok(1), "the fixture");
    let mut written = stored_editions(&conn).expect("every edition");
    assert!(written.remove(&(work, "raw".to_owned())), "the fixture");
    assert_eq!(
        (sent_home(&conn, &written), stored(&conn)),
        ((1, 1, 0), after),
        "its entry emptied"
    );
    conn.execute_batch("ROLLBACK TO emptied; RELEASE emptied")
        .expect("as it was");

    file_moved(&there, &here);
    assert_eq!(stored(&conn), before, "moved back");
}

/// So do the readers of a file renamed within its directory as that takes a key.
#[test]
fn rows_follow_a_file_renamed_as_its_directory_takes_a_key() {
    let (dir, library, root) = two_volumes("strays-renamed");
    let conn = library.conn();
    let work = first_work(&conn);
    place(&conn, work, "raw", 2);
    a_note(&conn, work, "raw", 1);
    let [places, notes] = stored(&conn);
    std::fs::rename(
        dir.path().join("Foo/Foo v01.cbz"),
        dir.path().join("Foo/Foo - v01.cbz"),
    )
    .expect("renames");
    keyed(&conn, &root, Some("en"));

    let report = derive(&conn).expect("derives the key");

    assert_eq!(
        shelf(&conn)[0],
        "Foo v1 raw: en[Foo - v01.cbz] raw[Foo v01.cbz]",
        "the fixture"
    );
    assert_eq!(
        stored(&conn),
        [vec![on(&places[0], "en", 2)], vec![on(&notes[0], "en", 1)]]
    );
    assert_eq!(sent(&report), (1, 1, 0));
}

/// And of one that stood in two directories, once the directory whose key showed it
/// loses it: the other's bytes are not at the path that edition has.
#[test]
fn rows_follow_a_file_to_the_directory_that_still_has_it() {
    let dir = tempdir("strays-in-both");
    let [here, there] = ["one", "two"].map(|of| dir.path().join(of).join("Foo/Foo v01.cbz"));
    for file in [&here, &there] {
        write_archive_labelled(file, 5, "jpg", "X");
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    write_archive(&dir.path().join("one/Foo/Foo v02.cbz"), 3);
    let one = directory(&conn, dir.path(), "one", None);
    directory(&conn, dir.path(), "two", Some("en"));
    derive(&conn).expect("derives");
    let held = |conn: &Connection| -> Vec<(String, String, i64)> {
        conn.prepare(
            "SELECT e.key, m.path, (SELECT count(*) FROM member_root r WHERE r.member_id = m.id)
               FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE '%v01.cbz' ORDER BY e.key",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("the members")
    };
    let path = |of: &Path| of.to_string_lossy().into_owned();
    let as_it_began = [("raw".to_owned(), path(&here), 2)];
    assert_eq!(held(&conn), as_it_began, "the fixture");
    let work = first_work(&conn);
    place(&conn, work, "raw", 3);
    a_note(&conn, work, "raw", 2);
    let before = stored(&conn);
    std::fs::remove_file(&here).expect("deletes one of them");
    scan::scan_root(&conn, &one).expect("scans again");

    let report = derive(&conn).expect("derives the deletion");

    let stand: Vec<(String, String)> = held(&conn)
        .into_iter()
        .map(|(key, path, _)| (key, path))
        .collect();
    let en = ("en".to_owned(), path(&there));
    assert_eq!(stand, [en, ("raw".to_owned(), path(&here))], "the fixture");
    assert_eq!(
        stored(&conn),
        [
            vec![on(&before[0][0], "en", 3)],
            vec![on(&before[1][0], "en", 2)]
        ]
    );
    assert_eq!(sent(&report), (1, 1, 0));

    write_archive_labelled(&here, 5, "jpg", "X");
    scan::scan_root(&conn, &one).expect("scans it back");
    derive(&conn).expect("derives it back");
    assert_eq!(held(&conn), as_it_began, "en goes again");
    assert_eq!(stored(&conn), before, "put back");
}

/// A chapter's row is passed over by the step before this one where its edition
/// stands with its files gone, so it was not counted waiting and none is taken off:
/// not the place on a deleted chapter, which was.
#[test]
fn a_chapters_row_on_an_edition_kept_without_its_files_is_not_taken_off_the_count() {
    let dir = tempdir("strays-chapters-moved");
    for file in [
        "one/Foo/Foo c001.cbz",
        "two/Foo/Foo c002.cbz",
        "one/Bar/Bar v01.cbz",
        "one/Zed/Zed c001.cbz",
        "one/Zed/Zed c002.cbz",
    ] {
        write_archive(&dir.path().join(file), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let one = directory(&conn, dir.path(), "one", None);
    let two = directory(&conn, dir.path(), "two", Some("en"));
    derive(&conn).expect("derives");
    let work = work_of(&conn, "Foo");
    place(&conn, work, "raw", 1);
    place(&conn, work_of(&conn, "Zed"), "raw", 4);
    std::fs::remove_file(dir.path().join("one/Zed/Zed c002.cbz")).expect("deletes a chapter");
    std::fs::rename(
        dir.path().join("one/Foo/Foo c001.cbz"),
        dir.path().join("two/Foo/Foo c001.cbz"),
    )
    .expect("moves the chapter");
    for root in [&one, &two] {
        scan::scan_root(&conn, root).expect("scans again");
    }

    let report = derive(&conn).expect("derives the move");

    assert_eq!(
        shelf(&conn)[1],
        "Foo v- en: en[Foo c001.cbz, Foo c002.cbz] raw[Foo c001.cbz]",
        "the fixture"
    );
    assert_eq!(every_row(&conn), ["Foo v- en 1", "Zed v- raw 4"]);
    assert_eq!(sent(&report), (1, 0, 1));
}

/// `raw/S/S v01`, whose pages hold c002 [Y]'s, and `fan/S` with that chapter and c001:
/// derived with both chapters the entry's, then paired and, by a rule, keyed `en`,
/// for the next derive to file in the volume.
fn a_chapter_bound_for_its_volume(label: &str) -> (crate::tests::TempDir, Library) {
    let dir = tempdir(label);
    write_archive(&dir.path().join("raw/S/S v01.cbz"), 14);
    for chapter in ["S - c001.cbz", "S - c002 [Y].cbz"] {
        write_archive(&dir.path().join("fan/S").join(chapter), 3);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        directory(&conn, dir.path(), "raw", None);
        directory(&conn, dir.path(), "fan", Some("fan"));
        derive(&conn).expect("derives");
        volume_pair_runs(
            &conn,
            "S - c002 [Y].cbz",
            "S v01.cbz",
            0.95,
            &[((0, 2), (8, 10))],
            (3, 14),
        );
        rule(&conn, 90, r"\[Y\]", "en");
    }
    (dir, library)
}

/// Its shelf once the chapter is filed.
const IN_ITS_VOLUME: [&str; 2] = [
    "S v- fan: fan[S - c001.cbz]",
    "S v1 raw: en[S - c002 [Y].cbz] raw[S v01.cbz]",
];

/// Another work of the series can hold a note of the same id, which a note arriving
/// there would take the place of: it waits, and the place beside it goes.
#[test]
fn a_note_whose_id_is_taken_on_the_other_work_waits() {
    let (_dir, library) = a_chapter_bound_for_its_volume("strays-id-taken");
    let conn = library.conn();
    let (entry, v01) = (entry_id(&conn, "S"), volumes_work(&conn, 1));
    place(&conn, entry, "fan", 4);
    a_note(&conn, entry, "fan", 4);
    a_note(&conn, v01, "raw", 0);
    let [places, notes] = stored(&conn);
    assert_eq!(
        column(&notes[0], "id"),
        column(&notes[1], "id"),
        "the fixture"
    );

    let report = derive(&conn).expect("derives the match and the key");

    assert_eq!(shelf(&conn), IN_ITS_VOLUME, "the fixture");
    assert_eq!(
        stored(&conn),
        [vec![under(&moved(&places[0], v01, 1), "en")], notes]
    );
    assert_eq!(sent(&report), (1, 0, 1));
}

/// Three chapters each go one volume on as a rule keys them, with a note of one id on
/// each. Each can go only once the next has left its volume, so the step moves one a
/// look, and all go in the same derive. The volumes keep another chapter, so no step
/// before this one takes the notes along.
#[test]
fn a_note_goes_where_another_of_its_id_has_left_in_one_derive() {
    let dir = tempdir("strays-id-left");
    for volume in 1..=4 {
        write_archive(&dir.path().join(format!("raw/S/S v0{volume}.cbz")), 14);
    }
    for chapter in 1..=6 {
        write_archive(&dir.path().join(format!("fan/S/S - c00{chapter}.cbz")), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    directory(&conn, dir.path(), "raw", None);
    directory(&conn, dir.path(), "fan", Some("fan"));
    derive(&conn).expect("derives");
    let filed = |volumes: [i64; 6]| {
        conn.execute("DELETE FROM chapter_match", [])
            .expect("the chapters looked up anew");
        for (chapter, volume) in (1..).zip(volumes) {
            let at = if chapter < 4 { (2, 4) } else { (8, 10) };
            volume_pair_runs(
                &conn,
                &format!("S - c00{chapter}.cbz"),
                &format!("S v0{volume}.cbz"),
                0.95,
                &[((0, 2), at)],
                (3, 14),
            );
        }
        derive(&conn).expect("derives the matches")
    };
    filed([1, 2, 3, 1, 2, 3]);
    let volumes = [1, 2, 3, 4].map(|volume| volumes_work(&conn, volume));
    for work in &volumes[..3] {
        a_note(&conn, *work, "fan", 1);
    }
    let [_, notes] = stored(&conn);
    for note in &notes[1..] {
        assert_eq!(column(note, "id"), column(&notes[0], "id"), "the fixture");
    }
    rule(&conn, 90, "c00[123]", "en");

    let report = filed([2, 3, 4, 1, 2, 3]);

    assert_eq!(
        shelf(&conn),
        [
            "S v- fan:",
            "S v1 raw: fan[S - c004.cbz] raw[S v01.cbz]",
            "S v2 raw: en[S - c001.cbz] fan[S - c005.cbz] raw[S v02.cbz]",
            "S v3 raw: en[S - c002.cbz] fan[S - c006.cbz] raw[S v03.cbz]",
            "S v4 raw: en[S - c003.cbz] raw[S v04.cbz]",
        ],
        "the fixture"
    );
    let after = [
        under(&moved(&notes[0], volumes[1], 1), "en"),
        under(&moved(&notes[1], volumes[2], 1), "en"),
        under(&moved(&notes[2], volumes[3], 1), "en"),
    ];
    assert_eq!(stored(&conn)[1], after);
    assert_eq!(sent(&report), (0, 3, 0));
    let again = derive(&conn).expect("derives again");
    assert_eq!(sent(&again), (0, 0, 0), "a second derive");
    assert_eq!(stored(&conn)[1], after, "a second derive");
}

/// The work of the volume numbered `volume`.
fn volumes_work(conn: &Connection, volume: i64) -> i64 {
    conn.query_row("SELECT id FROM work WHERE volume = ?1", [volume], |r| {
        r.get(0)
    })
    .expect("the volume's work")
}

/// A place of reader 1 on `work`, under a key it has no edition of, at the second page
/// of the file whose path ends in `file`, which another work has.
fn place_on_another_work(conn: &Connection, work: i64, file: &str) {
    place_naming(conn, (1, "old", 1), (file, 1), NOVEMBER);
    let there = conn.execute("UPDATE progress SET work_id = ?1", [work]);
    assert_eq!(there, Ok(1), "one place");
}

/// A chapter's place goes to the volume its chapter is filed in though its reader is
/// past that volume's chapters on another key: a read-through mark written before it
/// would hold the key against it, as a place off another work pushes none aside. Its
/// old edition stands for another chapter, so no step before this one takes it along.
#[test]
fn a_place_lands_on_a_volume_its_reader_has_read_past() {
    let dir = tempdir("strays-read-past");
    write_archive(&dir.path().join("raw/S/S v01.cbz"), 14);
    for chapter in [
        "fan/S/S - c001.cbz",
        "fan/S/S - c003.cbz",
        "en/S/S - c002 [Y].cbz",
        "en/S/S - c004.cbz",
    ] {
        write_archive(&dir.path().join(chapter), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    directory(&conn, dir.path(), "raw", None);
    directory(&conn, dir.path(), "fan", Some("fan"));
    directory(&conn, dir.path(), "en", Some("en"));
    derive(&conn).expect("derives");
    let entry = entry_id(&conn, "S");
    place(&conn, entry, "en", 1);
    place(&conn, entry, "fan", 4);
    let before = table(&conn, "progress");
    let [on_second, on_third] = before.as_slice() else {
        panic!("two places, by key: {before:?}");
    };
    for (chapter, volume) in [("S - c001.cbz", (2, 4)), ("S - c002 [Y].cbz", (8, 10))] {
        let runs = [((0, 2), volume)];
        volume_pair_runs(&conn, chapter, "S v01.cbz", 0.95, &runs, (3, 14));
    }
    rule(&conn, 90, r"\[Y\]", "fan");

    let report = derive(&conn).expect("derives the matches and the key");

    assert_eq!(
        shelf(&conn),
        [
            "S v- en: en[S - c004.cbz] fan[S - c003.cbz]",
            "S v1 raw: fan[S - c001.cbz, S - c002 [Y].cbz] raw[S v01.cbz]",
        ],
        "the fixture"
    );
    let v01 = volumes_work(&conn, 1);
    let landed = under(&moved(on_second, v01, 4), "fan");
    assert_eq!(table(&conn, "progress"), [on_third.clone(), landed]);
    assert_eq!(report.read_through, 0, "the volume has the reader's place");
}

/// The series of each work, by work.
fn series_of(conn: &Connection) -> Vec<Option<i64>> {
    conn.prepare("SELECT series_id FROM work ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("the works' series")
}

/// A volume's file on another volume of its series takes no row of this one: only a
/// chapter's readers, and those off a chapter entry, go from work to work with it.
#[test]
fn a_volumes_rows_do_not_go_to_another_work() {
    let (_dir, library, _root) = two_volumes("strays-other-volume");
    let conn = library.conn();
    place_on_another_work(&conn, volumes_work(&conn, 1), "Foo v02.cbz");
    let series = series_of(&conn);
    assert!(
        matches!(series[..], [Some(of), Some(too)] if of == too),
        "the fixture: {series:?}"
    );
    let before = stored(&conn);

    let report = derive(&conn).expect("derives");

    assert_eq!((stored(&conn), sent(&report)), (before, (0, 0, 0)));
}

/// Nor does a chapter, or a file that is a volume now, take its readers out of the
/// series they read it in.
#[test]
fn an_entrys_rows_do_not_go_to_another_series() {
    for (other, waiting) in [("Bar c001.cbz", 1), ("Bar v01.cbz", 0)] {
        let dir = tempdir("strays-other-series");
        for file in ["Foo/Foo c001.cbz".to_owned(), format!("Bar/{other}")] {
            write_archive(&dir.path().join("one").join(file), 3);
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        directory(&conn, dir.path(), "one", None);
        derive(&conn).expect("derives");
        place_on_another_work(&conn, entry_id(&conn, "Foo"), other);
        let before = stored(&conn);

        let report = derive(&conn).expect("derives");

        assert_eq!(
            (stored(&conn), sent(&report)),
            (before, (0, 0, waiting)),
            "{other}"
        );
    }
}

/// `from` moved to `onto` under `tree`, with every directory walked and derived.
fn renamed(conn: &Connection, tree: &Path, from: &str, onto: &str) -> DeriveReport {
    std::fs::rename(tree.join(from), tree.join(onto)).expect("renames");
    for root in scan::roots(conn).expect("lists") {
        scan::scan_root(conn, &root).expect("scans again");
    }
    derive(conn).expect("derives the rename")
}

/// A book renamed to a chapter, in a directory of another key so that no step before
/// this one takes its readers along, takes them to its series' chapter entry, and back
/// off it as it is renamed back. Those of the entry's other chapters stay.
#[test]
fn rows_leave_a_chapter_entry_as_their_file_is_a_book_again() {
    for (book, chapter) in [
        ("Foo v01.cbz", "Foo c003.cbz"),
        ("Foo.cbz", "Foo c003.cbz"),
        ("Foo v01.cbz", "Foo 239 (c3).cbz"),
    ] {
        let when = format!("{book} as {chapter}");
        let dir = tempdir("strays-off-an-entry");
        write_archive(&dir.path().join("fan/Foo").join(book), 5);
        write_archive(&dir.path().join("fan/Foo/Foo v02.cbz"), 3);
        write_archive(&dir.path().join("en/Foo/Foo c001.cbz"), 3);
        write_archive(&dir.path().join("raw/Foo/Foo c009.cbz"), 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        conn.execute(
            "UPDATE rule SET enabled = 0 WHERE kind = 'builtin-issue'",
            [],
        )
        .expect("reads no file as an issue");
        directory(&conn, dir.path(), "fan", Some("fan"));
        directory(&conn, dir.path(), "en", Some("en"));
        directory(&conn, dir.path(), "raw", None);
        derive(&conn).expect("derives");
        an_account(&conn, 2);
        let entry = entry_id(&conn, "Foo");
        for key in ["en", "raw"] {
            place(&conn, entry, key, 1);
        }
        a_note(&conn, entry, "en", 1);
        conn.execute_batch(
            "UPDATE progress SET user_id = 2 WHERE edition = 'en'; UPDATE note SET user_id = 2;",
        )
        .expect("another reader's");
        let of_book = conn
            .query_row(
                "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.path LIKE '%/' || ?1",
                [book],
                |r| r.get(0),
            )
            .expect("the book's work");
        place(&conn, of_book, "fan", 2);
        a_note(&conn, of_book, "fan", 4);
        let before = stored(&conn);
        let with_the_file = before.clone().map(|rows| -> Vec<Stored> {
            let of = Value::Integer(of_book);
            let went = |row: &Stored| {
                let Value::Integer(slot) = column(row, "slot") else {
                    panic!("a row on a slot: {row:?}");
                };
                under(&moved(row, entry, 3 + slot), "en")
            };
            let mut rows: Vec<Stored> = (rows.iter())
                .map(|row| {
                    if *column(row, "work_id") == of {
                        went(row)
                    } else {
                        row.clone()
                    }
                })
                .collect();
            rows.sort_by_key(|row| format!("{row:?}"));
            rows
        });
        let sorted = |rows: [Vec<Stored>; 2]| {
            rows.map(|mut rows| {
                rows.sort_by_key(|row| format!("{row:?}"));
                rows
            })
        };
        let (book, chapter) = (format!("fan/Foo/{book}"), format!("en/Foo/{chapter}"));

        for (from, onto, expected) in [
            (&book, &chapter, with_the_file),
            (&chapter, &book, sorted(before)),
        ] {
            let report = renamed(&conn, dir.path(), from, onto);

            assert_eq!(
                sorted(stored(&conn)),
                expected,
                "{when}: {onto}, {:?}",
                shelf(&conn)
            );
            assert_eq!(sent(&report), (1, 1, 0), "{when}: {onto}");
            let again = derive(&conn).expect("derives again");
            assert_eq!(sent(&again), (0, 0, 0), "{when}: {onto}, again");
            assert_eq!(sorted(stored(&conn)), expected, "{when}: {onto}, again");
        }
    }
}

/// A place off the entry takes no other's seat on the volume, though it is the newer:
/// it waits, and goes once that is free. The note beside it goes at once.
#[test]
fn a_place_waits_on_the_entry_for_its_seat_on_the_volume() {
    let dir = tempdir("strays-entry-seat");
    let [chapter, volume] = ["en/Foo/Foo c003.cbz", "fan/Foo/Foo v01.cbz"];
    for file in [chapter, volume, "en/Foo/Foo c001.cbz"] {
        write_archive(
            &dir.path().join(file),
            3 + u32::from(file == volume) as usize,
        );
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    directory(&conn, dir.path(), "en", Some("en"));
    directory(&conn, dir.path(), "fan", Some("fan"));
    derive(&conn).expect("derives");
    let (entry, v01) = (entry_id(&conn, "Foo"), volumes_work(&conn, 1));
    place(&conn, entry, "en", 4);
    place(&conn, v01, "fan", 1);
    conn.execute(
        "UPDATE progress SET updated = ?1 WHERE work_id = ?2",
        params![NOVEMBER, v01],
    )
    .expect("the older");
    a_note(&conn, entry, "en", 5);
    let [places, notes] = stored(&conn);
    std::fs::remove_file(dir.path().join(volume)).expect("deletes the volume's file");

    let report = renamed(&conn, dir.path(), chapter, volume);

    let landed = vec![under(&moved(&notes[0], v01, 2), "fan")];
    assert_eq!(
        stored(&conn),
        [places.clone(), landed.clone()],
        "{:?}",
        shelf(&conn)
    );
    assert_eq!(sent(&report), (0, 1, 1));
    let again = derive(&conn).expect("derives again");
    assert_eq!(sent(&again), (0, 0, 1), "again");
    assert_eq!(stored(&conn), [places.clone(), landed.clone()], "again");

    let freed = conn.execute("DELETE FROM progress WHERE work_id = ?1", [v01]);
    assert_eq!(freed, Ok(1), "the seat's row");
    let report = derive(&conn).expect("derives with the seat free");
    let of_chapter = (places.iter())
        .find(|row| *column(row, "work_id") == Value::Integer(entry))
        .expect("the place on the entry");
    assert_eq!(
        stored(&conn),
        [vec![under(&moved(of_chapter, v01, 1), "fan")], landed]
    );
    assert_eq!(sent(&report), (1, 0, 0), "the seat free");
}

/// A chapter's file goes to a volume of another library. Its reader given both goes
/// with it; the one given only the entry's keeps their place and note there.
#[test]
fn a_row_stays_on_the_entry_where_its_reader_is_not_sent_the_volume() {
    let dir = tempdir("strays-entry-granted");
    for file in [
        "en/Foo/Foo c001.cbz",
        "en/Foo/Foo c003.cbz",
        "fan/Foo/Foo v02.cbz",
    ] {
        write_archive(&dir.path().join(file), 3);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let en = shelved_in(&conn, dir.path(), "en", &["A"], Some("en"));
    shelved_in(&conn, dir.path(), "fan", &["B"], Some("fan"));
    derive(&conn).expect("derives");
    let entry = entry_id(&conn, "Foo");
    an_account(&conn, 2);
    conn.execute_batch("UPDATE user SET role = 'user' WHERE id = 1")
        .expect("no administrator");
    crate::account::grant_library(&conn, 1, en.libraries[0]).expect("grants A");
    place(&conn, entry, "en", 4);
    a_note(&conn, entry, "en", 5);
    for of in ["progress", "note"] {
        conn.execute_batch(&format!(
            "CREATE TEMP TABLE another AS SELECT * FROM {of}; UPDATE another SET user_id = 2;
             INSERT INTO {of} SELECT * FROM another; DROP TABLE another;"
        ))
        .expect("a row of each");
    }
    let before = stored(&conn);

    let report = renamed(
        &conn,
        dir.path(),
        "en/Foo/Foo c003.cbz",
        "fan/Foo/Foo v01.cbz",
    );

    let v01 = volumes_work(&conn, 1);
    let after = [(&before[0], 1), (&before[1], 2)]
        .map(|(rows, slot)| vec![rows[0].clone(), under(&moved(&rows[1], v01, slot), "fan")]);
    assert_eq!(stored(&conn), after, "{:?}", shelf(&conn));
    assert_eq!(sent(&report), (1, 1, 2));
    let again = derive(&conn).expect("derives again");
    assert_eq!((stored(&conn), sent(&again)), (after, (0, 0, 2)));
}

/// A chapter's row goes to another work only where no edition of its own shows the
/// chapter, and only to an edition the derive wrote, never to one it left standing on
/// a work it filed nothing in.
#[test]
fn another_work_is_asked_only_where_its_own_does_not_show_the_chapter() {
    let (_dir, library) = a_chapter_bound_for_its_volume("strays-own-work-first");
    let conn = library.conn();
    derive(&conn).expect("derives the match and the key");
    assert_eq!(shelf(&conn), IN_ITS_VOLUME, "the fixture");
    let (entry, v01) = (entry_id(&conn, "S"), volumes_work(&conn, 1));
    let written = stored_editions(&conn).expect("every edition");
    let mut but_the_volumes = written.clone();
    assert!(
        but_the_volumes.remove(&(v01, "en".to_owned())),
        "the fixture"
    );
    place_on_another_work(&conn, entry, "c002 [Y].cbz");
    let before = stored(&conn);

    assert_eq!(sent_home(&conn, &but_the_volumes), (0, 0, 0));
    assert_eq!(stored(&conn), before, "to an edition not written");

    // No derive files one digest in two editions, so this is planted.
    conn.execute_batch("SAVEPOINT planted").expect("begins");
    let planted = conn.execute(
        "UPDATE member SET sha256 = (SELECT at_sha256 FROM progress)
          WHERE path LIKE '%/S - c001.cbz'",
        [],
    );
    assert_eq!(planted, Ok(1), "the fixture: the entry shows c002 too");
    let mut but_the_entrys = written.clone();
    assert!(
        but_the_entrys.remove(&(entry, "fan".to_owned())),
        "the fixture"
    );
    assert_eq!(sent_home(&conn, &but_the_entrys), (0, 0, 0));
    assert_eq!(stored(&conn), before, "its own work's edition not written");
    assert_eq!(sent_home(&conn, &written), (1, 0, 0));
    assert_eq!(
        stored(&conn)[0],
        [on(&before[0][0], "fan", 1)],
        "its own work's edition"
    );
    conn.execute_batch("ROLLBACK TO planted; RELEASE planted")
        .expect("as it was");

    // A copy set apart keeps its rows from the edition of its own work it is a copy
    // of. One of the same key on another work is not that edition.
    let apart = conn.execute(
        "INSERT INTO edition (work_id, key, label, copy_of) VALUES (?1, 'old', '', 'en')",
        [entry],
    );
    assert_eq!(apart, Ok(1), "the fixture");
    assert_eq!(sent_home(&conn, &written), (1, 0, 0));
    assert_eq!(
        stored(&conn)[0],
        [under(&moved(&before[0][0], v01, 1), "en")],
        "the volume's"
    );
}
