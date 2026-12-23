use rusqlite::types::Value;
use rusqlite::{Connection, params};
use taiyaku_core::{Edition, Member, MemberPage};

use super::{
    Carried, Followed, How, Marked, Onto, PageOrder, Row, Waiting, Why, follow, follow_rekeyed,
    mark_read, read_through,
};
use crate::account::{access_for, grant_library};
use crate::browse::{Home, home};
use crate::scan::tests::write_pages;
use crate::state::{
    Numbering, notes, progress, put_notes, put_progress_at, put_progress_at_with_end,
};
use crate::{EndObservation, Library, Note, Notes, Progress, Region, derive, scan};

const S: i64 = 1;
const T: i64 = 2;
const U: i64 = 3;
const T2: i64 = 4;
const U2: i64 = 5;

/// One row as `SELECT *` reads it, each value beside its column's name.
pub(crate) type Stored = Vec<(String, Value)>;

/// A migrated store with foreign keys on, as `fold`'s tests open one: a row
/// a cascade would take shows here as a row gone.
pub(crate) fn open() -> Connection {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.pragma_update(None, "foreign_keys", "ON")
        .expect("enabling foreign keys");
    conn
}

/// Work `id`, read rtl, with one edition `raw` of `members`, each a digest
/// and its page count, in order.
fn a_work(conn: &Connection, id: i64, members: &[(&str, u32)]) {
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (?1, 'work ' || ?1, 'work-' || ?1, 'Work ' || ?1, 'rtl', 'raw')",
        [id],
    )
    .expect("a work");
    conn.execute(
        "INSERT INTO edition (work_id, key, label) VALUES (?1, 'raw', 'Raw')",
        [id],
    )
    .expect("its edition");
    for (ordinal, (sha256, pages)) in (0_i64..).zip(members) {
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages)
             SELECT id, ?2, '/x/' || ?1 || '/' || ?3 || '.cbz', ?3, ?4 FROM edition WHERE work_id = ?1",
            params![id, ordinal, sha256, pages],
        )
        .expect("a member");
    }
}

/// Work `id` = [v (4 pages)], holding y as a spare with two pages of its copy
/// before it, as a derive files a chapter of a volume it does not show: y's
/// page 1 opens v's page 3, slot 3.
fn a_work_holding_y_aside(conn: &Connection, id: i64) {
    a_work(conn, id, &[("v", 4)]);
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before)
         SELECT id, 'y', '/x/' || ?1 || '/y.cbz', 2, 'name', 0, 2 FROM edition WHERE work_id = ?1",
        [id],
    )
    .expect("y as a spare");
}

/// S = [x (3 pages), y (2 pages)] and T = [w (4 pages), y (2 pages)], so y's
/// page 1 is slot 4 on S and slot 5 on T.
fn s_and_t() -> Connection {
    let conn = open();
    a_work(&conn, S, &[("x", 3), ("y", 2)]);
    a_work(&conn, T, &[("w", 4), ("y", 2)]);
    conn
}

fn a_second_reader(conn: &Connection) {
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'reader 2', '!', 'user')",
        [],
    )
    .expect("a second reader");
}

/// y's file leaves work `work`, as a derive that filed it elsewhere leaves it.
fn without_y_on(conn: &Connection, work: i64) {
    conn.execute(
        "DELETE FROM member WHERE sha256 = 'y'
            AND edition_id = (SELECT id FROM edition WHERE work_id = ?1)",
        [work],
    )
    .expect("y gone");
}

fn raw(work_id: i64) -> Onto {
    Onto {
        work_id,
        key: "raw".to_string(),
    }
}

/// Reader `user`'s position on `work`'s `raw` at `slot`, its page found by
/// `state::` as a reader's page turn finds it, at `updated`.
fn place_at(conn: &Connection, work: i64, user: i64, slot: u32, updated: &str) {
    put_progress_at(
        conn,
        work,
        user,
        &Progress {
            edition: "raw".to_string(),
            slot,
        },
        Some(updated),
        Numbering::Store,
    )
    .expect("a position");
}

fn place(conn: &Connection, work: i64, user: i64, slot: u32) {
    place_at(conn, work, user, slot, "2026-12-01 09:00:00");
}

/// A note `id` on `raw` at `slot`, with a region and a colour.
fn a_note(id: &str, slot: u32, body: &str) -> Note {
    Note {
        id: id.to_string(),
        edition: "raw".to_string(),
        slot,
        region: Some(Region {
            x: 0.25,
            y: 0.5,
            w: 0.125,
            h: 0.0625,
        }),
        text: None,
        color: Some("amber".to_string()),
        body: body.to_string(),
        created: "2026-12-01T09:00:00Z".to_string(),
        updated: "2026-12-02T09:00:00Z".to_string(),
        stale: false,
        at: None,
    }
}

fn write_notes(conn: &Connection, work: i64, user: i64, notes: Vec<Note>) {
    put_notes(
        conn,
        work,
        user,
        &Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "ignored".to_string(),
            notes,
        },
    )
    .expect("notes");
}

/// Every row of `table` as stored, in key order.
pub(crate) fn table(conn: &Connection, table: &str) -> Vec<Stored> {
    let order = match table {
        "progress" => "user_id, work_id, edition",
        _ => "user_id, work_id, id",
    };
    let mut statement = conn
        .prepare(&format!("SELECT * FROM {table} ORDER BY {order}"))
        .expect("preparing the read");
    let names: Vec<String> = statement.column_names().map(str::to_string).collect();
    statement
        .query_map([], |row| {
            names
                .iter()
                .enumerate()
                .map(|(i, name)| Ok((name.clone(), row.get::<_, Value>(i)?)))
                .collect::<rusqlite::Result<Stored>>()
        })
        .expect("reading the rows")
        .collect::<rusqlite::Result<Vec<_>>>()
        .expect("each row")
}

pub(crate) fn column<'a>(row: &'a Stored, name: &str) -> &'a Value {
    &row.iter()
        .find(|(column, _)| column == name)
        .unwrap_or_else(|| panic!("no column {name}"))
        .1
}

/// `row` with `work_id` and `slot` set to `work` and `slot`, every other
/// column as it was.
pub(crate) fn moved(row: &Stored, work: i64, slot: i64) -> Stored {
    row.iter()
        .map(|(name, value)| {
            let value = match name.as_str() {
                "work_id" => Value::Integer(work),
                "slot" => Value::Integer(slot),
                _ => value.clone(),
            };
            (name.clone(), value)
        })
        .collect()
}

/// The fixture's own claim about a row: where it stands and the page it names.
pub(crate) fn stands(row: &Stored) -> (Value, Value, Value, Value, Value) {
    (
        column(row, "work_id").clone(),
        column(row, "slot").clone(),
        column(row, "at_sha256").clone(),
        column(row, "at_page").clone(),
        column(row, "at_half").clone(),
    )
}

pub(crate) fn on_y(work: i64, slot: i64, page: i64) -> (Value, Value, Value, Value, Value) {
    (
        Value::Integer(work),
        Value::Integer(slot),
        Value::Text("y".to_string()),
        Value::Integer(page),
        Value::Null,
    )
}

fn waiting(row: Row, why: Why) -> Waiting {
    Waiting { row, why }
}

fn position(user_id: i64) -> Row {
    Row::Position { user_id }
}

fn note(user_id: i64, id: &str) -> Row {
    Row::Note {
        user_id,
        id: id.to_string(),
    }
}

#[test]
fn a_position_follows_its_page_to_the_work_holding_its_file() {
    let conn = s_and_t();
    place(&conn, S, 1, 4);
    let before = table(&conn, "progress");
    assert_eq!(
        before.iter().map(stands).collect::<Vec<_>>(),
        [on_y(S, 4, 1)]
    );
    without_y_on(&conn, S);

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 1,
            notes: 0,
            waiting: vec![],
        }
    );
    assert_eq!(table(&conn, "progress"), [moved(&before[0], T, 5)]);
}

/// S's page 4 is a spread there, so slot 4 is y's page 1's right half; T shows
/// that page whole, so the note reads at its page's slot, its half kept.
#[test]
fn a_note_follows_its_page_and_half() {
    let conn = s_and_t();
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 4 FROM edition WHERE work_id = ?1",
        [S],
    )
    .expect("a spread on S");
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let before = table(&conn, "note");
    assert_eq!(
        before.iter().map(stands).collect::<Vec<_>>(),
        [(
            Value::Integer(S),
            Value::Integer(4),
            Value::Text("y".to_string()),
            Value::Integer(1),
            Value::Text("right".to_string()),
        )]
    );
    without_y_on(&conn, S);

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 0,
            notes: 1,
            waiting: vec![],
        }
    );
    assert_eq!(table(&conn, "note"), [moved(&before[0], T, 5)]);
}

/// S's edition `raw` is renamed `en` under the rows, so their key names no
/// edition and `en` holds their page at the slot they stand at.
#[test]
fn a_row_follows_its_page_to_another_key_of_its_work() {
    let conn = open();
    a_work(&conn, S, &[("x", 3), ("y", 2)]);
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let before = (table(&conn, "progress"), table(&conn, "note"));
    assert_eq!(
        before
            .0
            .iter()
            .chain(&before.1)
            .map(stands)
            .collect::<Vec<_>>(),
        [on_y(S, 4, 1), on_y(S, 4, 1)]
    );
    conn.execute("UPDATE edition SET key = 'en' WHERE work_id = ?1", [S])
        .expect("the edition renamed");

    let en = Onto {
        work_id: S,
        key: "en".to_string(),
    };
    let followed = follow(&conn, (S, "raw"), &[en], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 1,
            notes: 1,
            waiting: vec![],
        }
    );
    let on_en = |rows: &[Stored]| {
        rows.iter()
            .map(|row| {
                row.iter()
                    .map(|(name, value)| {
                        let value = match name.as_str() {
                            "edition" => Value::Text("en".to_string()),
                            _ => value.clone(),
                        };
                        (name.clone(), value)
                    })
                    .collect()
            })
            .collect::<Vec<Stored>>()
    };
    assert_eq!(table(&conn, "progress"), on_en(&before.0));
    assert_eq!(table(&conn, "note"), on_en(&before.1));
}

#[test]
fn a_row_whose_page_its_edition_still_holds_stays() {
    let conn = s_and_t();
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let before = (table(&conn, "progress"), table(&conn, "note"));

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(followed, Followed::default());
    assert_eq!((table(&conn, "progress"), table(&conn, "note")), before);
}

/// y leaves S's members for its copies aside while T shows it as a member: S
/// still holds the page, so the rows stay and are not reported, where T would
/// take them to slot 5.
#[test]
fn a_row_whose_page_its_edition_holds_aside_stays() {
    let conn = s_and_t();
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let before = (table(&conn, "progress"), table(&conn, "note"));
    without_y_on(&conn, S);
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal)
         SELECT id, 'y', '/x/' || ?1 || '/y.cbz', 2, 'name', 0 FROM edition WHERE work_id = ?1",
        [S],
    )
    .expect("y aside on S");

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(followed, Followed::default());
    assert_eq!((table(&conn, "progress"), table(&conn, "note")), before);
}

#[test]
fn a_copy_leaves_the_source_row_waiting() {
    let conn = s_and_t();
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let (positions, notes) = (table(&conn, "progress"), table(&conn, "note"));

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Copy).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 1,
            notes: 1,
            waiting: vec![],
        }
    );
    assert_eq!(
        table(&conn, "progress"),
        [positions[0].clone(), moved(&positions[0], T, 5)]
    );
    assert_eq!(
        table(&conn, "note"),
        [notes[0].clone(), moved(&notes[0], T, 5)]
    );
}

/// Past S's last page a row names no page. It stays unreported while S holds
/// its edition, and waits once S holds none.
#[test]
fn a_row_naming_no_page_waits() {
    let conn = s_and_t();
    place(&conn, S, 1, 9);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 9, "a sign")]);
    let before = (table(&conn, "progress"), table(&conn, "note"));
    for row in before.0.iter().chain(&before.1) {
        assert_eq!(
            column(row, "at_sha256"),
            &Value::Null,
            "the fixture: no page"
        );
    }

    let standing = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");
    conn.execute("DELETE FROM edition WHERE work_id = ?1", [S])
        .expect("S holds no edition");
    let emptied = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(standing, Followed::default());
    assert_eq!(
        emptied,
        Followed {
            positions: 0,
            notes: 0,
            waiting: vec![
                waiting(position(1), Why::NamesNoPage),
                waiting(note(1, "01NOTE"), Why::NamesNoPage),
            ],
        }
    );
    assert_eq!((table(&conn, "progress"), table(&conn, "note")), before);
}

#[test]
fn a_row_no_edition_holds_waits() {
    let conn = s_and_t();
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let before = (table(&conn, "progress"), table(&conn, "note"));
    without_y_on(&conn, S);
    without_y_on(&conn, T);

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 0,
            notes: 0,
            waiting: vec![
                waiting(position(1), Why::NoHolder),
                waiting(note(1, "01NOTE"), Why::NoHolder),
            ],
        }
    );
    assert_eq!((table(&conn, "progress"), table(&conn, "note")), before);
}

/// T and T2 both show y, or, where neither does, U and U2 both hold it aside:
/// nothing says which series the page was read in.
#[test]
fn a_row_two_editions_hold_waits() {
    for holders in [[T, T2], [U, U2]] {
        let conn = s_and_t();
        a_work(&conn, T2, &[("y", 2), ("z", 3)]);
        a_work_holding_y_aside(&conn, U);
        a_work_holding_y_aside(&conn, U2);
        place(&conn, S, 1, 4);
        write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
        let before = (table(&conn, "progress"), table(&conn, "note"));
        without_y_on(&conn, S);

        let followed = follow(&conn, (S, "raw"), &holders.map(raw), How::Move).expect("follows");

        assert_eq!(
            followed,
            Followed {
                positions: 0,
                notes: 0,
                waiting: vec![
                    waiting(position(1), Why::SeveralHolders),
                    waiting(note(1, "01NOTE"), Why::SeveralHolders),
                ],
            },
            "holders {holders:?}"
        );
        assert_eq!(
            (table(&conn, "progress"), table(&conn, "note")),
            before,
            "holders {holders:?}"
        );
    }
}

#[test]
fn a_member_is_preferred_over_a_copy_aside() {
    let conn = s_and_t();
    a_work_holding_y_aside(&conn, U);
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let (positions, notes) = (table(&conn, "progress"), table(&conn, "note"));
    without_y_on(&conn, S);

    let followed = follow(&conn, (S, "raw"), &[raw(U), raw(T)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 1,
            notes: 1,
            waiting: vec![],
        }
    );
    assert_eq!(table(&conn, "progress"), [moved(&positions[0], T, 5)]);
    assert_eq!(table(&conn, "note"), [moved(&notes[0], T, 5)]);
}

/// Neither reading wins: the target's row may be the one the reader is in the
/// middle of, whichever is newer.
#[test]
fn a_position_the_reader_holds_on_the_target_waits() {
    for (on_s, on_t) in [
        ("2026-12-02 09:00:00", "2026-12-01 09:00:00"),
        ("2026-12-01 09:00:00", "2026-12-02 09:00:00"),
    ] {
        let conn = s_and_t();
        place_at(&conn, S, 1, 4, on_s);
        place_at(&conn, T, 1, 1, on_t);
        let before = table(&conn, "progress");
        without_y_on(&conn, S);

        let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

        assert_eq!(
            followed,
            Followed {
                positions: 0,
                notes: 0,
                waiting: vec![waiting(position(1), Why::PositionHeld)],
            },
            "S at {on_s}, T at {on_t}"
        );
        assert_eq!(table(&conn, "progress"), before, "S at {on_s}, T at {on_t}");
    }
}

/// T's y goes to S's `en` as S's own `raw` takes that key. S's place, the
/// newer, ends there, and T's waits on T at its own slot, whichever is carried
/// first: a place carried from another work goes back to it.
#[test]
fn an_older_place_from_another_work_waits_there_whichever_is_carried_first() {
    for order in [[S, T], [T, S]] {
        let conn = s_and_t();
        place_at(&conn, S, 1, 4, "2026-12-02 09:00:00");
        place_at(&conn, T, 1, 5, "2026-12-01 09:00:00");
        let before = table(&conn, "progress");
        conn.execute("UPDATE edition SET key = 'en' WHERE work_id = ?1", [S])
            .expect("S's edition renamed");
        without_y_on(&conn, T);
        let en = [Onto {
            work_id: S,
            key: "en".to_string(),
        }];
        let mut carried = Carried::default();

        let positions: usize = order
            .iter()
            .map(|work| {
                follow_rekeyed(&conn, (*work, "raw"), &en, &[], &mut carried)
                    .expect("follows")
                    .positions
            })
            .sum();

        let on_en = before[0]
            .iter()
            .map(|(name, value)| match name.as_str() {
                "edition" => (name.clone(), Value::Text("en".to_string())),
                _ => (name.clone(), value.clone()),
            })
            .collect();
        assert_eq!(
            table(&conn, "progress"),
            [on_en, before[1].clone()],
            "{order:?}"
        );
        assert_eq!(positions - carried.returned, 1, "{order:?}");
    }
}

/// Places change keys on one work alone. T's place, the newest, waits where S's
/// `en` now holds its page and its reader's place too, though T has an older one
/// of theirs under `en`.
#[test]
fn a_newer_place_from_another_work_waits_beside_an_older_one_of_the_key_it_names() {
    let conn = s_and_t();
    place_at(&conn, S, 1, 4, "2026-12-01 09:00:00");
    place_at(&conn, T, 1, 5, "2026-12-02 09:00:00");
    conn.execute_batch(&format!(
        "UPDATE edition SET key = 'en' WHERE work_id = {S};
         UPDATE progress SET edition = 'en' WHERE work_id = {S};
         INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, {T}, 'en', 0, '2026-11-01 09:00:00');"
    ))
    .expect("S under en, and an old place on T's");
    without_y_on(&conn, T);
    let before = table(&conn, "progress");
    let en = [Onto {
        work_id: S,
        key: "en".to_string(),
    }];
    let mut carried = Carried::default();

    let followed = follow_rekeyed(&conn, (T, "raw"), &en, &[], &mut carried).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 0,
            notes: 0,
            waiting: vec![waiting(position(1), Why::PositionHeld)],
        }
    );
    assert_eq!(table(&conn, "progress"), before);
}

/// A row goes to one of the editions beside those that took its key's files
/// only where none of these has its page, shown or aside, and one of them alone
/// shows it: having it aside is not enough.
#[test]
fn a_row_goes_beside_only_to_the_one_edition_that_shows_its_page() {
    type Case<'a> = (&'a [i64], &'a [i64], Result<(i64, i64), Why>);
    let cases: [Case; 5] = [
        (&[], &[T], Ok((T, 5))),
        (&[T], &[T2], Ok((T, 5))),
        (&[U], &[T], Ok((U, 3))),
        (&[], &[U], Err(Why::NoHolder)),
        (&[], &[T, T2], Err(Why::SeveralHolders)),
    ];
    for (onto, beside, ends) in cases {
        let what = format!("onto {onto:?}, beside {beside:?}");
        let conn = s_and_t();
        a_work(&conn, T2, &[("y", 2), ("z", 3)]);
        a_work_holding_y_aside(&conn, U);
        place(&conn, S, 1, 4);
        write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
        let before = (table(&conn, "progress"), table(&conn, "note"));
        conn.execute("DELETE FROM edition WHERE work_id = ?1", [S])
            .expect("S's edition gone");
        let [onto, beside] =
            [onto, beside].map(|works| works.iter().copied().map(raw).collect::<Vec<_>>());

        let followed = follow_rekeyed(&conn, (S, "raw"), &onto, &beside, &mut Carried::default())
            .expect("follows");

        let (rows, waits) = match ends {
            Ok((work, slot)) => (
                (
                    vec![moved(&before.0[0], work, slot)],
                    vec![moved(&before.1[0], work, slot)],
                ),
                vec![],
            ),
            Err(why) => (
                before,
                vec![waiting(position(1), why), waiting(note(1, "01NOTE"), why)],
            ),
        };
        assert_eq!(
            (table(&conn, "progress"), table(&conn, "note")),
            rows,
            "{what}"
        );
        assert_eq!(followed.waiting, waits, "{what}");
    }
}

/// A copied notes sidecar puts one id on both works: identical or not, both
/// copies stay, neither re-keyed nor dropped.
#[test]
fn a_note_id_the_reader_holds_on_the_target_waits() {
    for on_t in ["a sign", "a different sign"] {
        let conn = s_and_t();
        write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
        write_notes(&conn, T, 1, vec![a_note("01NOTE", 5, on_t)]);
        let before = table(&conn, "note");
        without_y_on(&conn, S);

        let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

        assert_eq!(
            followed,
            Followed {
                positions: 0,
                notes: 0,
                waiting: vec![waiting(note(1, "01NOTE"), Why::NoteIdHeld)],
            },
            "T's copy says {on_t:?}"
        );
        assert_eq!(table(&conn, "note"), before, "T's copy says {on_t:?}");
    }
}

/// y's page 1 opens v's page 3 and its page 0 v's page 2. Reader 2's row is
/// what tells the shown copy's page from the last slot a gone page clamps to.
#[test]
fn a_position_on_a_spare_opens_its_page_of_the_shown_copy() {
    let conn = s_and_t();
    a_work_holding_y_aside(&conn, U);
    a_second_reader(&conn);
    place(&conn, S, 1, 4);
    place(&conn, S, 2, 3);
    let before = table(&conn, "progress");
    assert_eq!(
        before.iter().map(stands).collect::<Vec<_>>(),
        [on_y(S, 4, 1), on_y(S, 3, 0)]
    );
    without_y_on(&conn, S);

    let followed = follow(&conn, (S, "raw"), &[raw(U)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 2,
            notes: 0,
            waiting: vec![],
        }
    );
    assert_eq!(
        table(&conn, "progress"),
        [moved(&before[0], U, 3), moved(&before[1], U, 2)]
    );
    let opens = |user| {
        progress(&conn, U, user)
            .expect("reads")
            .into_iter()
            .map(|position| (position.edition, position.slot))
            .collect::<Vec<_>>()
    };
    assert_eq!(opens(1), [("raw".to_string(), 3)]);
    assert_eq!(opens(2), [("raw".to_string(), 2)]);
}

#[test]
fn a_note_on_a_spare_lands_stale_at_the_shown_copys_page() {
    let conn = s_and_t();
    a_work_holding_y_aside(&conn, U);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    let before = table(&conn, "note");
    without_y_on(&conn, S);

    let followed = follow(&conn, (S, "raw"), &[raw(U)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 0,
            notes: 1,
            waiting: vec![],
        }
    );
    assert_eq!(table(&conn, "note"), [moved(&before[0], U, 3)]);
    let read = notes(&conn, U, 1).expect("reads");
    assert_eq!(
        read.notes
            .iter()
            .map(|note| (note.id.as_str(), note.slot, note.stale))
            .collect::<Vec<_>>(),
        [("01NOTE", 3, true)]
    );
}

/// The evidence names y's last page. T shows that page, so it stays; U holds
/// y only as a copy aside, so the row opens v's page and the evidence, which
/// names a page U does not show, goes (finished.rs judges the end on read).
#[test]
fn end_evidence_stays_only_where_its_page_is_a_member() {
    let last = MemberPage {
        sha256: "y".to_string(),
        nth: 0,
        page: 1,
        half: None,
    };
    let evidence =
        serde_json::to_string(&EndObservation::Comic { at: last.clone() }).expect("serialises");
    for (target, slot, kept) in [(T, 5, true), (U, 3, false)] {
        let conn = s_and_t();
        a_work_holding_y_aside(&conn, U);
        put_progress_at_with_end(
            &conn,
            S,
            1,
            &Progress {
                edition: "raw".to_string(),
                slot: 4,
            },
            None,
            Numbering::Store,
            Some(&EndObservation::Comic { at: last.clone() }),
        )
        .expect("a finished position");
        let before = table(&conn, "progress");
        assert_eq!(
            column(&before[0], "end_observation"),
            &Value::Text(evidence.clone()),
            "the fixture: the evidence on S"
        );
        without_y_on(&conn, S);

        follow(&conn, (S, "raw"), &[raw(target)], How::Move).expect("follows");

        let mut expected = moved(&before[0], target, slot);
        if !kept {
            for (name, value) in &mut expected {
                if name == "end_observation" {
                    *value = Value::Null;
                }
            }
        }
        assert_eq!(table(&conn, "progress"), [expected], "onto work {target}");
    }
}

/// y's last page is a spread on T and was whole on S. The place lands on the
/// spread's first slot, and its evidence stays, since it named the whole page.
#[test]
fn a_finished_place_lands_on_the_spread_its_whole_page_is_there() {
    let conn = s_and_t();
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', page FROM edition, (SELECT 1 AS page UNION SELECT 5)
          WHERE work_id = ?1",
        [T],
    )
    .expect("spreads on T");
    put_progress_at_with_end(
        &conn,
        S,
        1,
        &Progress {
            edition: "raw".to_string(),
            slot: 4,
        },
        None,
        Numbering::Store,
        Some(&EndObservation::Comic {
            at: MemberPage {
                sha256: "y".to_string(),
                nth: 0,
                page: 1,
                half: None,
            },
        }),
    )
    .expect("a finished position");
    let before = table(&conn, "progress");
    without_y_on(&conn, S);

    follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(
        table(&conn, "progress"),
        [moved(&before[0], T, 6)],
        "page 5's first slot, after page 1's two"
    );
}

#[test]
fn another_readers_rows_are_untouched() {
    let conn = s_and_t();
    a_second_reader(&conn);
    place(&conn, S, 1, 4);
    write_notes(&conn, S, 1, vec![a_note("01NOTE", 4, "a sign")]);
    place(&conn, S, 2, 0);
    write_notes(&conn, S, 2, vec![a_note("01OTHER", 1, "a door")]);
    place(&conn, T, 2, 2);
    // Evidence naming a page reader 2's place no longer names: a pass over
    // every row on T, rather than the rows the follow carried, clears it.
    let stale = r#"{"kind":"comic","at":{"sha256":"w","nth":0,"page":3}}"#;
    conn.execute(
        "UPDATE progress SET end_observation = ?1 WHERE user_id = 2 AND work_id = ?2",
        params![stale, T],
    )
    .expect("stale evidence on T");
    write_notes(
        &conn,
        T,
        2,
        vec![a_note("01NOTE", 2, "the same id, another reader")],
    );
    let readers = |user: i64| {
        let of = |table_name| {
            table(&conn, table_name)
                .into_iter()
                .filter(|row| column(row, "user_id") == &Value::Integer(user))
                .collect::<Vec<_>>()
        };
        (of("progress"), of("note"))
    };
    let (first, second) = (readers(1), readers(2));
    assert_eq!(
        second
            .0
            .iter()
            .map(|row| (column(row, "work_id"), column(row, "end_observation")))
            .collect::<Vec<_>>(),
        [
            (&Value::Integer(S), &Value::Null),
            (&Value::Integer(T), &Value::Text(stale.to_string())),
        ],
        "the fixture: reader 2's evidence on T"
    );
    without_y_on(&conn, S);

    let followed = follow(&conn, (S, "raw"), &[raw(T)], How::Move).expect("follows");

    assert_eq!(
        followed,
        Followed {
            positions: 1,
            notes: 1,
            waiting: vec![],
        }
    );
    assert_eq!(readers(2), second);
    assert_eq!(
        readers(1),
        (
            vec![moved(&first.0[0], T, 5)],
            vec![moved(&first.1[0], T, 5)]
        )
    );
}

/// An edition of `members`, each a digest and its page count, in order.
fn an_edition(members: &[(&str, u32)]) -> Edition {
    Edition {
        label: String::new(),
        members: members
            .iter()
            .map(|&(sha256, pages)| Member {
                path: format!("/x/{sha256}.cbz"),
                sha256: sha256.to_string(),
                pages,
            })
            .collect(),
        spreads: Vec::new(),
        credits: Vec::new(),
    }
}

fn page_of(sha256: &str, page: u32) -> MemberPage {
    MemberPage {
        sha256: sha256.to_string(),
        nth: 0,
        page,
        half: None,
    }
}

/// A piece is the members named; a position reads through it only where
/// every page of it lies before the position's own page.
#[test]
fn a_position_reads_through_only_a_piece_wholly_before_it() {
    // Pages 0 and 1 are a's, 2 to 4 b's, 5 and 6 c's.
    let source = PageOrder::of(&an_edition(&[("a", 2), ("b", 3), ("c", 2)]));
    // One archive twice: pages 0 and 1 are a's first copy, 5 and 6 its second.
    let repeated = PageOrder::of(&an_edition(&[("a", 2), ("b", 3), ("a", 2)]));
    let on_a_spread = MemberPage {
        half: Some(taiyaku_core::Half::Left),
        ..page_of("c", 0)
    };
    let second = |sha256, page| MemberPage {
        nth: 1,
        ..page_of(sha256, page)
    };
    let cases: [(&str, &PageOrder, MemberPage, &[&str], bool); 16] = [
        ("c p0, {a, b}", &source, page_of("c", 0), &["a", "b"], true),
        ("c p0, {b}", &source, page_of("c", 0), &["b"], true),
        ("c p0, {a}", &source, page_of("c", 0), &["a"], true),
        (
            "b p1, {b}: inside it",
            &source,
            page_of("b", 1),
            &["b"],
            false,
        ),
        (
            "b p1, {c}: after it",
            &source,
            page_of("b", 1),
            &["c"],
            false,
        ),
        ("b p1, {a}", &source, page_of("b", 1), &["a"], true),
        (
            "b p2, {b}: a chapter's last page is inside it",
            &source,
            page_of("b", 2),
            &["b"],
            false,
        ),
        ("b p0, {a}", &source, page_of("b", 0), &["a"], true),
        (
            "c p1, {}: no page collected",
            &source,
            page_of("c", 1),
            &[],
            false,
        ),
        ("a p0, {}", &source, page_of("a", 0), &[], false),
        (
            "d p0, {a}: no member d",
            &source,
            page_of("d", 0),
            &["a"],
            false,
        ),
        (
            "b p3, {a}: past b's last page",
            &source,
            page_of("b", 3),
            &["a"],
            false,
        ),
        (
            "c p0 named as c's second copy, {a}: c stands once, so no page is it",
            &source,
            second("c", 0),
            &["a"],
            false,
        ),
        (
            "c p0's left half, {a, b}: the page, not the slot",
            &source,
            on_a_spread,
            &["a", "b"],
            true,
        ),
        (
            "a's second copy p0, {b}: after b",
            &repeated,
            second("a", 0),
            &["b"],
            true,
        ),
        (
            "a's first copy p0, {b}: before b",
            &repeated,
            page_of("a", 0),
            &["b"],
            false,
        ),
    ];

    let answered: Vec<(&str, bool)> = cases
        .iter()
        .map(|(case, source, at, piece, _)| {
            (
                *case,
                read_through(source, at, |page| piece.contains(&page.sha256.as_str())),
            )
        })
        .collect();

    let expected: Vec<(&str, bool)> = cases
        .iter()
        .map(|(case, _, _, _, read)| (*case, *read))
        .collect();
    assert_eq!(answered, expected);
}

/// When a reader read the entry a mark is dated by, long before the test runs.
const READ_AT: &str = "2025-03-04 05:06:07";

/// Volume 1 of `Series` as two chapter directories of one library, merged
/// into one edition: c001 (2 pages) in directory a, then c002 (3 pages) in b,
/// with a spread on page 3, c002's page 1. Library A shows a alone. The whole
/// edition ends on slot 5, c002's page 2; a alone on slot 1, c001's page 1.
struct VolumeInTwoDirectories {
    library: Library,
    work: i64,
    key: String,
    /// Library A, showing directory a alone.
    a: i64,
    _dirs: [crate::tests::TempDir; 2],
}

fn a_volume_in_two_directories() -> VolumeInTwoDirectories {
    let a = crate::tests::tempdir("follow-mark-a");
    let b = crate::tests::tempdir("follow-mark-b");
    write_pages(&a.path().join("Series").join("Series - v01 - c001"), 2);
    write_pages(&b.path().join("Series").join("Series - v01 - c002"), 3);
    let library = Library::open_in_memory().expect("in-memory");
    let (work, key, a_id) = {
        let conn = library.conn();
        let roots = [&a, &b].map(|dir| {
            scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Manga"))
                .expect("adds a directory")
        });
        for root in &roots {
            scan::scan_root(&conn, root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        scan::add_root_checked_in(&conn, a.path(), scan::InLibrary::Named("A"))
            .expect("links a into library A");
        let editions: Vec<(i64, i64, String)> = conn
            .prepare("SELECT id, work_id, key FROM edition")
            .expect("prepares")
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
            .expect("lists editions")
            .collect::<Result<_, _>>()
            .expect("reads editions");
        let [(edition_id, work, key)] = editions.as_slice() else {
            panic!("the two chapters merge into one edition: {editions:?}");
        };
        assert_eq!(
            members(&conn),
            [(roots[0].id, 2), (roots[1].id, 3)],
            "c001 in a, then c002 in b"
        );
        conn.execute(
            "INSERT INTO page_flag (edition_id, kind, page) VALUES (?1, 'spread', 3)",
            [edition_id],
        )
        .expect("c002's page 1 is a spread");
        let a_id: i64 = conn
            .query_row("SELECT id FROM library WHERE name = 'A'", [], |row| {
                row.get(0)
            })
            .expect("library A");
        (*work, key.clone(), a_id)
    };
    VolumeInTwoDirectories {
        library,
        work,
        key,
        a: a_id,
        _dirs: [a, b],
    }
}

/// Each member's directory and page count, in ordinal order.
fn members(conn: &Connection) -> Vec<(i64, u32)> {
    conn.prepare("SELECT root_id, pages FROM member ORDER BY ordinal")
        .expect("prepares")
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .expect("lists members")
        .collect::<Result<_, _>>()
        .expect("reads members")
}

/// Page `page` of the member at `ordinal`, by its digest.
fn page_of_member(conn: &Connection, ordinal: i64, page: u32) -> MemberPage {
    MemberPage {
        sha256: conn
            .query_row(
                "SELECT sha256 FROM member WHERE ordinal = ?1",
                [ordinal],
                |row| row.get(0),
            )
            .expect("the member's digest"),
        nth: 0,
        page,
        half: None,
    }
}

/// The row a mark writes: reader `user` on `key` of `work` at `slot`,
/// anchored on `at` with comic end evidence there, dated `updated`.
pub(crate) fn a_mark(
    user: i64,
    work: i64,
    key: &str,
    slot: i64,
    at: &MemberPage,
    updated: &str,
    save: &str,
) -> Stored {
    let evidence =
        serde_json::to_string(&EndObservation::Comic { at: at.clone() }).expect("serialises");
    [
        ("user_id", Value::Integer(user)),
        ("work_id", Value::Integer(work)),
        ("edition", Value::Text(key.to_string())),
        ("slot", Value::Integer(slot)),
        ("updated", Value::Text(updated.to_string())),
        ("completed_at", Value::Null),
        ("read_count", Value::Integer(0)),
        ("at_sha256", Value::Text(at.sha256.clone())),
        ("at_nth", Value::Integer(at.nth.into())),
        ("at_page", Value::Integer(at.page.into())),
        ("at_half", Value::Null),
        ("end_observation", Value::Text(evidence)),
        ("save_id", Value::Text(save.to_string())),
    ]
    .into_iter()
    .map(|(name, value)| (name.to_string(), value))
    .collect()
}

/// The works Home lists in Continue, and in Read.
pub(crate) fn shelves(home: &Home) -> (Vec<i64>, Vec<i64>) {
    let ids = |cards: &[crate::browse::WorkCard]| cards.iter().map(|card| card.id).collect();
    (ids(&home.continuing), ids(&home.read))
}

pub(crate) fn home_of(conn: &Connection, user: i64) -> Home {
    let access = access_for(conn, user).expect("reads the grant");
    home(conn, &access, user, None).expect("reads Home")
}

#[test]
fn a_marked_volume_is_finished_and_dated_when_read() {
    let volume = a_volume_in_two_directories();
    let conn = volume.library.conn();

    let marked = mark_read(&conn, 1, volume.work, &volume.key, READ_AT).expect("marks");

    assert_eq!(marked, Marked::Marked);
    assert_eq!(
        table(&conn, "progress"),
        [a_mark(
            1,
            volume.work,
            &volume.key,
            5,
            &page_of_member(&conn, 1, 2),
            READ_AT,
            &crate::test_support::save_id(&conn, 1, volume.work, &volume.key).expect("an id")
        )],
        "slot 5, after the spread: c002's page 2"
    );
    assert_eq!(
        shelves(&home_of(&conn, 1)),
        (vec![], vec![volume.work]),
        "read, not continuing"
    );
}

/// The held row may be the reading the reader is in the middle of.
#[test]
fn a_held_position_is_never_overwritten() {
    let volume = a_volume_in_two_directories();
    let conn = volume.library.conn();
    put_progress_at(
        &conn,
        volume.work,
        1,
        &Progress {
            edition: volume.key.clone(),
            slot: 2,
        },
        Some("2026-12-01 09:00:00"),
        Numbering::Store,
    )
    .expect("a position mid-way");
    let before = table(&conn, "progress");
    assert_eq!(
        before
            .iter()
            .map(|row| column(row, "slot"))
            .collect::<Vec<_>>(),
        [&Value::Integer(2)],
        "the fixture: one position, short of the end"
    );

    let marked = mark_read(&conn, 1, volume.work, &volume.key, READ_AT).expect("answers");

    assert_eq!(marked, Marked::Held);
    assert_eq!(table(&conn, "progress"), before);
}

#[test]
fn a_narrowed_grant_marks_the_last_page_it_sees() {
    let volume = a_volume_in_two_directories();
    let conn = volume.library.conn();
    a_second_reader(&conn);
    grant_library(&conn, 2, volume.a).expect("grants A alone");

    let marked = mark_read(&conn, 2, volume.work, &volume.key, READ_AT).expect("marks");

    assert_eq!(marked, Marked::Marked);
    assert_eq!(
        table(&conn, "progress"),
        [a_mark(
            2,
            volume.work,
            &volume.key,
            1,
            &page_of_member(&conn, 0, 1),
            READ_AT,
            &crate::test_support::save_id(&conn, 2, volume.work, &volume.key).expect("an id")
        )],
        "slot 1, before the spread: c001's page 1"
    );
    assert_eq!(
        shelves(&home_of(&conn, 2)),
        (vec![], vec![volume.work]),
        "read under A's grant"
    );
}

#[test]
fn nothing_is_marked_where_the_grant_sees_no_page_or_a_member_is_not_paged() {
    let unseen = {
        let volume = a_volume_in_two_directories();
        let conn = volume.library.conn();
        let other = crate::tests::tempdir("follow-mark-other");
        write_pages(&other.path().join("Other").join("Other - v01"), 1);
        scan::add_root_in(&conn, other.path(), scan::InLibrary::Named("C"))
            .expect("adds a directory holding none of the volume");
        let c: i64 = conn
            .query_row("SELECT id FROM library WHERE name = 'C'", [], |row| {
                row.get(0)
            })
            .expect("library C");
        a_second_reader(&conn);
        grant_library(&conn, 2, c).expect("grants C alone");
        (
            mark_read(&conn, 2, volume.work, &volume.key, READ_AT).expect("answers"),
            table(&conn, "progress"),
        )
    };
    let unpaged = {
        let volume = a_volume_in_two_directories();
        let conn = volume.library.conn();
        let changed = conn
            .execute(
                "UPDATE scan_entry SET format = '7z' WHERE rel_path LIKE '%c002'",
                [],
            )
            .expect("c002 read as a 7-Zip file");
        assert_eq!(changed, 1, "the fixture: c002 alone is not paged");
        (
            mark_read(&conn, 1, volume.work, &volume.key, READ_AT).expect("answers"),
            table(&conn, "progress"),
        )
    };

    assert_eq!(unseen, (Marked::NoEnd, vec![]), "a grant of C sees no page");
    assert_eq!(
        unpaged,
        (Marked::NoEnd, vec![]),
        "every library, c002 seen and not paged"
    );
}

#[test]
fn mark_read_gives_the_position_an_id_and_a_later_put_a_new_one() {
    let volume = a_volume_in_two_directories();
    let conn = volume.library.conn();
    let id = || crate::test_support::save_id(&conn, 1, volume.work, &volume.key);

    mark_read(&conn, 1, volume.work, &volume.key, READ_AT).expect("marks");
    let marked = id().expect("a marked position carries an id");

    put_progress_at(
        &conn,
        volume.work,
        1,
        &Progress {
            edition: volume.key.clone(),
            slot: 5,
        },
        None,
        Numbering::Store,
    )
    .expect("puts");
    assert_ne!(id().expect("an id"), marked);
}

#[test]
fn a_followed_position_takes_its_id_along_whether_moved_or_copied() {
    for how in [How::Move, How::Copy] {
        let conn = s_and_t();
        place(&conn, S, 1, 4);
        let carried = crate::test_support::save_id(&conn, 1, S, "raw").expect("an id");
        without_y_on(&conn, S);

        let followed = follow(&conn, (S, "raw"), &[raw(T)], how).expect("follows");

        assert_eq!(followed.positions, 1, "{how:?}");
        assert_eq!(
            crate::test_support::save_id(&conn, 1, T, "raw"),
            Some(carried),
            "{how:?}"
        );
    }
}
