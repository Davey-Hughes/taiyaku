use std::path::Path;

use taiyaku_core::{Direction, Edition, Half, Member, MemberPage};

use super::*;
use crate::{Library, Note, Notes};

/// A work with one edition, `raw-mono`, and one member — enough to hang
/// progress, notes and truth rows off.
fn a_work(conn: &Connection) -> i64 {
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw-mono":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]}},
        "hub":"raw-mono","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    crate::import::sidecar(conn, &doc, Path::new("/x/taiyaku.json")).expect("import")
}

/// `(id, body, updated)` triples into a `Notes` document. `edition`/`slot`
/// are fixed and `region`/`color` absent throughout: nothing in this module's
/// merge rule looks at them, only `id` and `updated`.
fn notes_doc(entries: &[(&str, &str, &str)]) -> Notes {
    Notes {
        taiyaku_notes: crate::NOTES_VERSION,
        work: "t".to_string(),
        notes: entries
            .iter()
            .map(|(id, body, updated)| Note {
                text: None,
                id: (*id).to_string(),
                edition: "raw-mono".to_string(),
                slot: 0,
                region: None,
                color: None,
                body: (*body).to_string(),
                created: (*updated).to_string(),
                updated: (*updated).to_string(),
                stale: false,
                at: None,
            })
            .collect(),
    }
}

/// The rule from §4.3: union by ULID, and per note the later `updated` wins.
#[test]
fn merging_notes_unions_by_id_and_takes_the_later_update() {
    let held = notes_doc(&[
        ("01H", "held", "2026-08-14T10:00:00Z"),
        ("01J", "only in db", "2026-08-14T10:00:00Z"),
    ]);
    let incoming = notes_doc(&[
        ("01H", "newer", "2026-08-14T11:00:00Z"),
        ("01K", "only on disk", "2026-08-14T09:00:00Z"),
    ]);

    let merged = merge_notes(&held, &incoming);
    let ids: Vec<&str> = merged.notes.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(ids, vec!["01H", "01J", "01K"], "the union, in id order");
    assert_eq!(merged.notes[0].body, "newer", "the later update wins");
}

/// An older incoming note must not overwrite a newer held one, the direction
/// `merging_notes_unions_by_id_and_takes_the_later_update` does not exercise:
/// its one shared id (`01H`) always has the incoming side newer.
#[test]
fn merging_notes_keeps_the_held_note_when_it_is_newer() {
    let held = notes_doc(&[("01H", "held, and later", "2026-08-14T12:00:00Z")]);
    let incoming = notes_doc(&[("01H", "incoming, and older", "2026-08-14T09:00:00Z")]);

    let merged = merge_notes(&held, &incoming);
    assert_eq!(merged.notes.len(), 1);
    assert_eq!(merged.notes[0].body, "held, and later");
}

/// The tie itself: `merge_notes`'s doc comment says an exact match on
/// `updated` keeps `held`, deterministically — `held_is_newer` in the
/// implementation is `>=`, not `>`. Neither of the two tests above exercises
/// this: one has the incoming side strictly newer, the other has the held
/// side strictly newer.
#[test]
fn merging_notes_keeps_the_held_note_on_an_exact_tie() {
    let held = notes_doc(&[("01H", "held", "2026-08-14T10:00:00Z")]);
    let incoming = notes_doc(&[("01H", "incoming", "2026-08-14T10:00:00Z")]);

    let merged = merge_notes(&held, &incoming);
    assert_eq!(merged.notes.len(), 1);
    assert_eq!(
        merged.notes[0].body, "held",
        "a tie on `updated` keeps held"
    );
}

#[test]
fn a_whole_slot_note_round_trips_with_no_region() {
    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    let doc = notes_doc(&[("01H", "a note", "2026-08-14T10:00:00Z")]);
    put_notes(&conn, work_id, 1, &doc).expect("write");
    let back = notes(&conn, work_id, 1).expect("read");
    assert_eq!(
        back.notes[0].region, None,
        "all four columns NULL is no region"
    );
}

/// The companion the above test's name promises but does not itself cover: a
/// note anchored to part of a slot must round-trip its region, not just its
/// absence.
#[test]
fn a_note_with_a_region_round_trips() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    let doc = Notes {
        taiyaku_notes: crate::NOTES_VERSION,
        work: "t".to_string(),
        notes: vec![Note {
            text: None,
            id: "01H".to_string(),
            edition: "raw-mono".to_string(),
            slot: 7,
            region: Some(Region {
                x: 0.1,
                y: 0.2,
                w: 0.3,
                h: 0.4,
            }),
            color: Some("amber".to_string()),
            body: "a boxed note".to_string(),
            created: "2026-08-14T10:00:00Z".to_string(),
            updated: "2026-08-14T10:00:00Z".to_string(),
            stale: false,
            at: None,
        }],
    };

    put_notes(&conn, work_id, 1, &doc).expect("write");
    let back = notes(&conn, work_id, 1).expect("read");

    assert_eq!(back.notes.len(), 1);
    assert_eq!(
        back.notes[0].region,
        Some(Region {
            x: 0.1,
            y: 0.2,
            w: 0.3,
            h: 0.4
        })
    );
    assert_eq!(back.notes[0].color.as_deref(), Some("amber"));
    assert_eq!(back.notes[0].slot, 7);
}

/// The invariant `region_from_columns` polices: `put_notes` can never write a
/// partial region, but a hand edit of the database could leave one, and
/// `notes` must refuse to silently guess at it rather than reading it back as
/// either "no region" or a made-up one.
#[test]
fn a_partially_null_region_is_refused_rather_than_guessed_at() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, rx, ry, rw, rh, body, created, updated)
         VALUES ('01H', 1, ?1, 'raw-mono', 0, 0.1, 0.2, NULL, NULL, 'b', 't', 't')",
        [work_id],
    )
    .expect("hand-inserted, bypassing put_notes");

    let result = notes(&conn, work_id, 1);
    assert!(
        result.is_err(),
        "a region with only rx/ry set must not read as anything"
    );
}

/// A highlight's run of text is read back as it was written.
#[test]
fn a_note_on_a_run_of_text_round_trips() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    let mut doc = notes_doc(&[("01H", "a highlight", "2026-08-14T10:00:00Z")]);
    doc.notes[0].text = Some(TextRange { start: 4, end: 19 });

    put_notes(&conn, work_id, 1, &doc).expect("write");
    let back = notes(&conn, work_id, 1).expect("read");

    assert_eq!(back.notes[0].text, Some(TextRange { start: 4, end: 19 }));
}

/// As with a region, a run with one end missing is refused, not guessed at.
#[test]
fn a_run_of_text_with_one_end_is_refused_rather_than_guessed_at() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, ts, body, created, updated)
         VALUES ('01H', 1, ?1, 'raw-mono', 0, 4, 'b', 't', 't')",
        [work_id],
    )
    .expect("hand-inserted, bypassing put_notes");

    assert!(notes(&conn, work_id, 1).is_err());
}

/// Two readers' notes on the same work must not leak into each other.
#[test]
fn notes_are_isolated_per_user() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    // Migration 1 inserts only user 1; a second row for this test alone.
    // `password_hash` is NOT NULL since migration 4, and `'!'` is the locked
    // placeholder that migration gives the seeded row — a value no password
    // verifies against, which is all this test needs from an account it never
    // logs in as.
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'admin')",
        [],
    )
    .expect("second user");

    put_notes(
        &conn,
        work_id,
        1,
        &notes_doc(&[("01H", "mine", "2026-08-14T10:00:00Z")]),
    )
    .expect("write for user 1");
    put_notes(
        &conn,
        work_id,
        2,
        &notes_doc(&[("01K", "theirs", "2026-08-14T10:00:00Z")]),
    )
    .expect("write for user 2");

    let first = notes(&conn, work_id, 1).expect("read for user 1");
    let second = notes(&conn, work_id, 2).expect("read for user 2");
    assert_eq!(first.notes.len(), 1);
    assert_eq!(first.notes[0].id, "01H");
    assert_eq!(second.notes.len(), 1);
    assert_eq!(second.notes[0].id, "01K");
}

/// A second `put_notes` call for the same reader must replace the first
/// wholesale, not accumulate.
#[test]
fn a_second_put_notes_replaces_the_first_rather_than_accumulating() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    put_notes(
        &conn,
        work_id,
        1,
        &notes_doc(&[("01H", "first", "2026-08-14T10:00:00Z")]),
    )
    .expect("first write");
    put_notes(
        &conn,
        work_id,
        1,
        &notes_doc(&[("01K", "second", "2026-08-14T11:00:00Z")]),
    )
    .expect("second write");

    let back = notes(&conn, work_id, 1).expect("read");
    let ids: Vec<&str> = back.notes.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(ids, vec!["01K"], "01H must be gone, not merged with 01K");
}

#[test]
fn progress_round_trips() {
    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    put_progress(
        &conn,
        work_id,
        1,
        &crate::Progress {
            edition: "raw-mono".into(),
            slot: 193,
        },
    )
    .expect("write");
    let back = progress(&conn, work_id, 1).expect("read");
    assert_eq!(back.len(), 1, "one edition written, one position held");
    assert_eq!(back[0].slot, 193);
}

/// "Never opened" and "on the first page" must stay distinguishable (O3):
/// "never opened" is the empty vector.
#[test]
fn progress_is_empty_when_nothing_recorded() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    let back = progress(&conn, work_id, 1).expect("read");
    assert_eq!(back, Vec::new());
}

/// Newest first, so a caller that wants "where was I" takes the head.
///
/// **`ORDER BY updated DESC, edition ASC`.** `updated` has one-second
/// resolution, so two positions written in the same second would otherwise
/// come back in an order SQLite is free to vary — a test that passed on
/// insertion order and failed on a rebuild. The tiebreak makes the order
/// total.
///
/// This test exercises the primary key (`updated DESC`) by choosing edition
/// names whose alphabetical order is the *opposite* of their recency order.
/// `"en-fan"` is written first and aged to 2020; `"raw-mono"` is written
/// last as newest. With correct `ORDER BY updated DESC, edition ASC`, the
/// result is `["raw-mono", "en-fan"]` (newest first). With a broken query
/// that had lost the `updated DESC` key — leaving only `ORDER BY edition ASC`
/// — the result would be `["en-fan", "raw-mono"]` (alphabetical). Only the
/// correct sort produces the asserted order, so this test can fail.
#[test]
fn positions_come_back_newest_first() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    // Create a work with a second edition so we can write to "en-fan".
    // The standard a_work has only "raw-mono", so we construct directly.
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw-mono":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]},
        "en-fan":{"label":"F","members":[
          {"path":"en/v01.cbz","sha256":"cafebabe","pages":300}]}},
        "hub":"raw-mono","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id =
        crate::import::sidecar(&conn, &doc, Path::new("/x/taiyaku.json")).expect("import");

    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "en-fan".into(),
            slot: 1,
        },
    )
    .expect("older");
    // `updated` defaults to `datetime('now')`, whose resolution is one
    // second, so the two rows are separated by hand rather than by waiting.
    conn.execute(
        "UPDATE progress SET updated = '2020-01-01 00:00:00' WHERE edition = 'en-fan'",
        [],
    )
    .expect("ageing the first row");
    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "raw-mono".into(),
            slot: 2,
        },
    )
    .expect("newer");

    let held = progress(&conn, work_id, 1).expect("reading back");
    assert_eq!(
        held.iter().map(|p| p.edition.as_str()).collect::<Vec<_>>(),
        vec!["raw-mono", "en-fan"],
        "the most recently updated position comes first; edition names are chosen \
         so alphabetical order (en-fan < raw-mono) and recency order are opposite, \
         so only a correct ORDER BY updated DESC produces this result"
    );
}

/// The tiebreak: when two positions have the same `updated` timestamp, they
/// must come back in ascending `edition` order.
///
/// `updated` has one-second resolution. Two positions written in the same
/// second (a real case, not contrived) would come back in an undefined order
/// without the `ORDER BY … edition ASC` tiebreak — a test that passes on
/// insertion order and fails on a rebuild. This test explicitly sets both rows'
/// `updated` to an identical value, so the tiebreak is the only thing that
/// can order them. `progress` queries `ORDER BY updated DESC, edition ASC`,
/// so both positions have the same `updated` here, and the result is
/// determined entirely by `edition ASC`.
#[test]
fn positions_with_the_same_updated_come_back_in_ascending_edition_order() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    // Use a work with two editions.
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw-mono":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]},
        "en-fan":{"label":"F","members":[
          {"path":"en/v01.cbz","sha256":"cafebabe","pages":300}]}},
        "hub":"raw-mono","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id =
        crate::import::sidecar(&conn, &doc, Path::new("/x/taiyaku.json")).expect("import");

    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "raw-mono".into(),
            slot: 1,
        },
    )
    .expect("first position");
    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "en-fan".into(),
            slot: 2,
        },
    )
    .expect("second position");

    // Set both rows' `updated` to the same literal value, so the tiebreak is
    // the only thing that can order them.
    conn.execute(
        "UPDATE progress SET updated = '2026-08-27 12:00:00' WHERE work_id = ?1",
        [work_id],
    )
    .expect("synchronizing timestamps");

    let held = progress(&conn, work_id, 1).expect("reading back");
    assert_eq!(
        held.iter().map(|p| p.edition.as_str()).collect::<Vec<_>>(),
        vec!["en-fan", "raw-mono"],
        "with identical updated timestamps, positions come back in ascending edition order; \
         only ORDER BY edition ASC makes this happen"
    );
}

/// **A position on a second edition must not disturb the first.** `progress`'s
/// primary key is `(user_id, work_id, edition)`, so a reader at slot 0 of
/// `raw-mono` who then opens `full-color` and turns one page keeps the
/// `raw-mono` position.
#[test]
fn a_second_put_progress_on_a_different_edition_leaves_the_first_position_standing() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "raw-mono".into(),
            slot: 0,
        },
    )
    .expect("first write");
    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "full-color".into(),
            slot: 12,
        },
    )
    .expect("second write, a different edition");

    let held = progress(&conn, work_id, 1).expect("reading back");
    let mut pairs: Vec<(String, u32)> = held.into_iter().map(|p| (p.edition, p.slot)).collect();
    pairs.sort();
    assert_eq!(
        pairs,
        vec![("full-color".to_string(), 12), ("raw-mono".to_string(), 0)],
        "both editions' positions must stand, not just the one written last"
    );
}

/// **A page turn must not reset the reading history**, which is the one
/// property standing between `put_progress` and the two columns
/// `001_initial.sql` describes as "behavioural data with NOTHING to backfill".
///
/// `progress` is `WITHOUT ROWID` with `PRIMARY KEY (user_id, work_id, edition)`,
/// so `INSERT OR REPLACE` would be the obvious way to write it and would clear
/// `completed_at` and `read_count` on **every page turn** — a reader who
/// finished a volume in March would lose that fact the next time they opened
/// it, silently and permanently. `ON CONFLICT … DO UPDATE` naming the two
/// columns that are not part of the conflict target is what keeps them.
///
/// The two columns are written here by hand because nothing in this module's
/// interface manages them, which is exactly why the guard is needed before
/// something does.
#[test]
fn put_progress_leaves_completed_at_and_read_count_alone() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "raw-mono".into(),
            slot: 0,
        },
    )
    .expect("first write");
    conn.execute(
        "UPDATE progress SET completed_at = '2026-03-01T00:00:00Z', read_count = 2
         WHERE user_id = 1 AND work_id = ?1",
        [work_id],
    )
    .expect("a finished-once, now-re-reading row");

    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "raw-mono".into(),
            slot: 7,
        },
    )
    .expect("a page turn");

    let (edition, slot, completed_at, read_count): (String, u32, Option<String>, i64) = conn
        .query_row(
            "SELECT edition, slot, completed_at, read_count FROM progress
             WHERE user_id = 1 AND work_id = ?1",
            [work_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .expect("the progress row");

    assert_eq!(slot, 7, "the page turn is recorded");
    assert_eq!(edition, "raw-mono");
    assert_eq!(
        completed_at.as_deref(),
        Some("2026-03-01T00:00:00Z"),
        "the date this work was finished must survive a page turn"
    );
    assert_eq!(read_count, 2, "and so must the number of times it was read");
}

#[test]
fn an_ordinary_save_clears_end_evidence_even_on_the_same_slot() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let place = Progress {
        edition: "raw-mono".into(),
        slot: 299,
    };
    let end = r#"{"kind":"comic","at":{"sha256":"deadbeef","nth":0,"page":299}}"#;
    let observation = serde_json::from_str::<EndObservation>(end).expect("a comic observation");
    put_progress_at_with_end(
        &conn,
        work,
        1,
        &place,
        Some("2026-01-02 00:00:00"),
        Numbering::Store,
        Some(&observation),
    )
    .expect("marked save");
    conn.execute(
        "UPDATE progress SET completed_at = '2026-01-01', read_count = 3",
        [],
    )
    .expect("recording reading history");
    let marked = progress_anchored_in(&conn, work, 1, Numbering::Store).expect("marked position");
    let wire = serde_json::to_value(&marked[0]).expect("serialising a position");
    assert_eq!(
        wire["end"],
        serde_json::from_str::<serde_json::Value>(end).unwrap()
    );
    assert_eq!(wire["at"], wire["end"]["at"]);
    assert_eq!(wire["updated"], "2026-01-02 00:00:00");
    assert_eq!(serde_json::from_value::<Position>(wire).unwrap(), marked[0]);

    put_progress(&conn, work, 1, &place).expect("partial save in the same slot");

    let intact: bool = conn
        .query_row(
            "SELECT slot = 299 AND end_observation IS NULL
                    AND at_sha256 = 'deadbeef' AND at_nth = 0 AND at_page = 299
                    AND completed_at = '2026-01-01' AND read_count = 3 FROM progress",
            [],
            |row| row.get(0),
        )
        .expect("reading the updated row");
    assert!(intact);
    let partial = progress(&conn, work, 1).expect("partial position");
    assert!(
        serde_json::to_value(&partial[0])
            .unwrap()
            .get("end")
            .is_none()
    );
}

/// `slot` on `raw-mono`, put in the order its save arrived in.
fn put_in_order(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    (user_id, work_id): (i64, i64),
    slot: u32,
) -> Result<Landed, String> {
    let progress = Progress {
        edition: "raw-mono".into(),
        slot,
    };
    put_progress_in_order(
        conn,
        order,
        arrival,
        work_id,
        user_id,
        &progress,
        Numbering::Store,
    )
}

/// The slot held on `raw-mono`, if any.
fn held_slot(conn: &Connection, (user_id, work_id): (i64, i64)) -> Option<u32> {
    let held = progress(conn, work_id, user_id).expect("reading back");
    held.iter()
        .find(|position| position.edition == "raw-mono")
        .map(|position| position.slot)
}

#[test]
fn a_live_save_on_a_later_named_edition_wins_a_timestamp_tie() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    conn.execute(
        "INSERT INTO edition (work_id, key, label) VALUES (?1, 'en', 'E')",
        [work],
    )
    .expect("the work has both editions");
    let stamp = "2099-01-01 00:00:00";
    put_progress_at(
        &conn,
        work,
        1,
        &Progress {
            edition: "en".into(),
            slot: 2,
        },
        Some(stamp),
        Numbering::Store,
    )
    .unwrap();
    put_progress_at(
        &conn,
        work,
        1,
        &Progress {
            edition: "raw-mono".into(),
            slot: 5,
        },
        Some(stamp),
        Numbering::Store,
    )
    .unwrap();
    let imported = progress(&conn, work, 1).unwrap();
    assert_eq!(
        (
            &*imported[0].edition,
            &*imported[0].updated,
            &*imported[1].updated
        ),
        ("en", stamp, stamp)
    );

    assert_eq!(
        put_in_order(
            &conn,
            library.progress_order(),
            Arrival::next(),
            (1, work),
            7
        ),
        Ok(Landed::Written)
    );
    let saved = progress(&conn, work, 1).unwrap();
    assert_eq!((&*saved[0].edition, saved[0].slot), ("raw-mono", 7));
    assert_eq!(saved[1], imported[0]);
}

/// A work with `en` and `fr`, and reader 1's places on `fr` and on `raw`,
/// a key it has no edition under, at the times given.
fn beside_a_retired_edition(conn: &Connection, fr: &str, raw: &str) -> i64 {
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{
          "en":{"label":"E","members":[{"path":"en/v01.cbz","sha256":"ee","pages":9}]},
          "fr":{"label":"F","members":[{"path":"fr/v01.cbz","sha256":"ff","pages":9}]}},
        "hub":"en","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work =
        crate::import::sidecar(conn, &doc, Path::new("/x/taiyaku.json")).expect("imports en, fr");
    for (edition, updated) in [("fr", fr), ("raw", raw)] {
        put_progress_at(
            conn,
            work,
            1,
            &Progress {
                edition: edition.into(),
                slot: 2,
            },
            Some(updated),
            Numbering::Store,
        )
        .expect("a place at a time of its own");
    }
    work
}

/// Reader 1's live save of slot 5 on `en`.
fn saved_on_en(library: &Library, conn: &Connection, work: i64) -> Result<Landed, String> {
    put_progress_in_order(
        conn,
        library.progress_order(),
        Arrival::next(),
        work,
        1,
        &Progress {
            edition: "en".into(),
            slot: 5,
        },
        Numbering::Store,
    )
}

fn keys_and_times(conn: &Connection, work: i64) -> Vec<(String, String)> {
    progress(conn, work, 1)
        .expect("reads the places")
        .into_iter()
        .map(|p| (p.edition, p.updated))
        .collect()
}

/// SQLite has no second after the last it can write, so no save goes past a
/// place there by its time. On a retired edition it is behind every place the
/// work can show, so a save on `en` need only go past `fr`'s.
#[test]
fn a_live_save_goes_first_whatever_the_time_of_a_place_on_a_retired_edition() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let last = "9999-12-31 23:59:59";
    let work = beside_a_retired_edition(&conn, "2099-01-01 00:00:00", last);

    assert_eq!(saved_on_en(&library, &conn, work), Ok(Landed::Written));

    let at = |edition: &str, updated: &str| (edition.to_owned(), updated.to_owned());
    assert_eq!(
        keys_and_times(&conn, work),
        [
            at("en", "2099-01-01 00:00:01"),
            at("fr", "2099-01-01 00:00:00"),
            at("raw", last)
        ]
    );
}

/// A save that would land behind a place the work can show is refused as an
/// error, though the newest place of all is on a retired edition.
#[test]
fn a_live_save_that_cannot_go_first_is_an_error_beside_a_newer_retired_editions_place() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = beside_a_retired_edition(&conn, "9999-12-31 23:59:59", "9999-12-31T23:59:59Z");
    let before = keys_and_times(&conn, work);

    assert_eq!(
        saved_on_en(&library, &conn, work),
        Err(format!(
            "cannot put edition `en` ahead of `fr` for work {work}, user 1"
        ))
    );
    assert_eq!(keys_and_times(&conn, work), before, "nothing is written");
}

#[test]
fn superseded_and_rolled_back_saves_leave_the_position_and_end_evidence_intact() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let key = (1, work);
    let order = library.progress_order();
    let (superseded, winner, retry, failing) = (
        Arrival::next(),
        Arrival::next(),
        Arrival::next(),
        Arrival::next(),
    );
    let evidence = r#"{"kind":"comic","at":{"sha256":"deadbeef","nth":0,"page":299}}"#;
    let place = |slot| Progress {
        edition: "raw-mono".into(),
        slot,
    };
    assert_eq!(
        put_progress_in_order_with_end(
            &conn,
            order,
            winner,
            work,
            1,
            &place(299),
            Numbering::Store,
            |tx, at| {
                assert!(!tx.is_autocommit());
                let at = at.expect("the saved anchor").clone();
                assert_eq!((&*at.sha256, at.page), ("deadbeef", 299));
                Ok(Some(EndObservation::Comic { at }))
            },
        ),
        Ok(Landed::Written)
    );
    conn.execute_batch(
        "CREATE TABLE refused_at_commit (
           work_id INTEGER REFERENCES work(id) DEFERRABLE INITIALLY DEFERRED);
         CREATE TRIGGER refuse_slot_99 AFTER UPDATE ON progress WHEN NEW.slot = 99
         BEGIN INSERT INTO refused_at_commit VALUES (-1); END;",
    )
    .expect("a commit that fails for slot 99");

    let held = || {
        conn.query_row("SELECT slot, end_observation FROM progress", [], |row| {
            Ok((row.get::<_, u32>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .expect("reading the held position")
    };
    assert_eq!(
        put_progress_in_order_with_end(
            &conn,
            order,
            superseded,
            work,
            1,
            &place(3),
            Numbering::Store,
            |_, _| panic!("a superseded observation must not be evaluated"),
        ),
        Ok(Landed::Superseded)
    );
    assert_eq!(held(), (299, Some(evidence.to_owned())));

    let failure = put_progress_in_order_with_end(
        &conn,
        order,
        failing,
        work,
        1,
        &place(99),
        Numbering::Store,
        |_, at| {
            Ok(Some(EndObservation::Comic {
                at: at.expect("new anchor").clone(),
            }))
        },
    )
    .expect_err("commit fails");
    assert!(
        failure.starts_with("committing progress for work "),
        "{failure}"
    );
    assert_eq!(held(), (299, Some(evidence.to_owned())));

    assert_eq!(
        put_in_order(&conn, order, retry, key, 7),
        Ok(Landed::Written)
    );
    assert_eq!(held(), (7, None));
}

/// Three of one reader's saves on one work end at the last arrival's slot,
/// in each order they could take the write lock in, and each that lands
/// after a later arrival writes nothing.
#[test]
fn three_saves_end_at_the_last_arrivals_slot_in_every_landing_order() {
    use Landed::{Superseded as S, Written as W};
    for (landing, landed) in [
        ([0, 1, 2], [W, W, W]),
        ([0, 2, 1], [W, W, S]),
        ([1, 0, 2], [W, S, W]),
        ([1, 2, 0], [W, W, S]),
        ([2, 0, 1], [W, S, S]),
        ([2, 1, 0], [W, S, S]),
    ] {
        let library = Library::open_in_memory().expect("library");
        let conn = library.conn();
        let key = (1, a_work(&conn));
        let arrivals = [Arrival::next(), Arrival::next(), Arrival::next()];

        let outcomes: Vec<Landed> = landing
            .iter()
            .map(|&which| {
                put_in_order(
                    &conn,
                    library.progress_order(),
                    arrivals[which],
                    key,
                    [10, 11, 12][which],
                )
                .expect("writes")
            })
            .collect();

        assert_eq!(outcomes, landed, "landing in the order {landing:?}");
        assert_eq!(
            held_slot(&conn, key),
            Some(12),
            "landing in the order {landing:?}"
        );
    }
}

/// A save on another work, or by another reader, never supersedes one that
/// arrived before it: each lands, newest arrival first.
#[test]
fn saves_on_other_works_or_by_other_readers_never_supersede_each_other() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let first = a_work(&conn);
    let json = r#"{"taiyaku":1,"work":{"title":"U","reading":"rtl"},
        "editions":{"raw-mono":{"label":"R","members":[
          {"path":"raw/u01.cbz","sha256":"feedface","pages":300}]}},
        "hub":"raw-mono","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let second = crate::import::sidecar(&conn, &doc, Path::new("/y/taiyaku.json")).expect("import");
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'admin')",
        [],
    )
    .expect("second user");
    let keys = [(1, first), (1, second), (2, first)];
    let arrivals = [Arrival::next(), Arrival::next(), Arrival::next()];

    for which in [2, 1, 0] {
        let landed = put_in_order(
            &conn,
            library.progress_order(),
            arrivals[which],
            keys[which],
            [3, 4, 5][which],
        )
        .expect("writes");
        assert_eq!(landed, Landed::Written, "{:?}", keys[which]);
    }

    let held: Vec<Option<u32>> = keys.iter().map(|&key| held_slot(&conn, key)).collect();
    assert_eq!(held, [Some(3), Some(4), Some(5)]);
}

/// A save whose commit fails leaves no mark, so an older save that lands
/// after it is still written.
#[test]
fn an_older_save_lands_after_a_later_one_failed_to_commit() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let key = (1, a_work(&conn));
    // A row naming no work, checked only at COMMIT, written by slot 99 alone.
    conn.execute_batch(
        "CREATE TABLE refused_at_commit (
           work_id INTEGER REFERENCES work(id) DEFERRABLE INITIALLY DEFERRED);
         CREATE TRIGGER refuse_slot_99 AFTER INSERT ON progress WHEN NEW.slot = 99
         BEGIN INSERT INTO refused_at_commit VALUES (-1); END;",
    )
    .expect("a commit that fails for slot 99");
    let (older, later) = (Arrival::next(), Arrival::next());

    let failed = put_in_order(&conn, library.progress_order(), later, key, 99);
    let landed = put_in_order(&conn, library.progress_order(), older, key, 4);

    let why = failed.expect_err("the later save's commit fails");
    assert!(
        why.starts_with("committing progress for work ")
            && why.ends_with("FOREIGN KEY constraint failed"),
        "{why}"
    );
    assert_eq!(landed, Ok(Landed::Written), "the older save");
    assert_eq!(held_slot(&conn, key), Some(4));
}

#[test]
fn truth_is_none_when_nothing_recorded() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    let back = truth(&conn, work_id).expect("read");
    assert!(
        back.is_none(),
        "TruthDoc has no PartialEq; assert on the variant"
    );
}

/// One box with every field populated — `axis`, `kind`, `ignore` and `text` —
/// on the real `raw-mono` edition `a_work` creates, alongside the member
/// digests the labelling was drawn against.
#[test]
fn truth_round_trips_a_box_and_the_members_it_was_drawn_against() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let mut editions = BTreeMap::new();
    editions.insert(
        "raw-mono".to_string(),
        TruthEdition {
            members: vec![RegionMember {
                sha256: "deadbeef".to_string(),
            }],
            pages: BTreeMap::from([(
                3,
                vec![TruthRegion {
                    x: 0.1,
                    y: 0.2,
                    w: 0.3,
                    h: 0.4,
                    axis: Some(Axis::Vertical),
                    kind: Kind::Dialogue,
                    ignore: true,
                    text: Some("こんにちは".to_string()),
                }],
            )]),
        },
    );
    let doc = TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions,
    };

    put_truth(&conn, work_id, &doc).expect("write");
    let back = truth(&conn, work_id).expect("read").expect("some");

    let edition = back.editions.get("raw-mono").expect("the edition");
    assert_eq!(
        edition.members,
        vec![RegionMember {
            sha256: "deadbeef".to_string()
        }],
        "the digests written with the document come back, unchanged"
    );
    let boxes = edition.pages.get(&3).expect("page 3");
    assert_eq!(boxes.len(), 1);
    assert_eq!(boxes[0].axis, Some(Axis::Vertical));
    assert_eq!(boxes[0].kind, Kind::Dialogue);
    assert!(boxes[0].ignore);
    assert_eq!(boxes[0].text.as_deref(), Some("こんにちは"));
}

/// `TruthEdition::members` is the record of *which archives the boxes were
/// drawn against*, and `TruthEdition::is_stale_for` — the guard `taiyaku score`
/// and `score_corpus` both refuse on — compares it element-wise against the
/// digests of the archives in hand now. Re-projecting `members` from whatever
/// `member` rows exist at read time would make that comparison compare a list
/// against itself: it could never report stale.
///
/// So the archives are replaced here the way a reimport replaces them — same
/// edition, different bytes — and the stored provenance must not follow.
#[test]
fn truth_keeps_the_provenance_it_was_written_with_when_the_archives_change() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let doc = TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions: BTreeMap::from([(
            "raw-mono".to_string(),
            TruthEdition {
                members: vec![RegionMember {
                    sha256: "aaaaaaaa".to_string(),
                }],
                pages: BTreeMap::from([(2, Vec::new())]),
            },
        )]),
    };
    put_truth(&conn, work_id, &doc).expect("write");

    // The archives are replaced under the same edition key — what
    // `import::replace_editions` does on every reimport.
    conn.execute("UPDATE member SET sha256 = 'bbbbbbbb'", [])
        .expect("the archives change");

    let back = truth(&conn, work_id).expect("read").expect("some");
    let edition = &back.editions["raw-mono"];
    assert_eq!(
        edition.members,
        vec![RegionMember {
            sha256: "aaaaaaaa".to_string()
        }],
        "the labels were drawn against `aaaaaaaa`; nothing that happened to \
         the `member` table afterwards can make that untrue"
    );
    assert!(
        edition.is_stale_for(&["bbbbbbbb".to_string()]),
        "the whole point of storing it: the guard that refuses to score labels \
         against archives that have since changed must be able to fire"
    );
}

/// `TruthEdition::pages`'s own doc comment says an absent page key means
/// "never looked at" and a present-but-empty one means "looked at, found
/// nothing" — and calls that the labelling progress tracker. `truth_page`
/// exists precisely so a page with zero boxes still writes a row: `truth`
/// seeds `pages` from `truth_page`, then attaches boxes from `truth_box`, so
/// an examined-and-empty page comes back as a present key with an empty
/// vector rather than vanishing into "nobody has looked".
#[test]
fn a_page_looked_at_and_found_empty_round_trips_as_present_and_empty() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let mut editions = BTreeMap::new();
    editions.insert(
        "raw-mono".to_string(),
        TruthEdition {
            members: Vec::new(),
            pages: BTreeMap::from([(5, Vec::new())]), // looked at page 5, found nothing
        },
    );
    let doc = TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions,
    };

    put_truth(&conn, work_id, &doc).expect("write");
    let back = truth(&conn, work_id).expect("read").expect("some");

    let pages = &back.editions["raw-mono"].pages;
    let boxes = pages.get(&5).expect(
        "page 5 must be a present key — it was looked at, even though nothing was found there",
    );
    assert!(
        boxes.is_empty(),
        "page 5 was found empty; it must not carry a phantom box"
    );
}

/// The composite FK on `truth_box(work_id, edition, page)` is what turns
/// "`put_truth` always writes the page row before its boxes" from a write-order
/// convention this module happens to honour into something the database
/// itself refuses to violate. A box inserted directly, bypassing `put_truth`
/// entirely, on a page nobody has recorded looking at must be rejected by the
/// connection — not merely unreachable through this module's own functions.
#[test]
fn a_truth_box_on_an_unrecorded_page_is_refused() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let result = conn.execute(
        "INSERT INTO truth_box (work_id, edition, page, x, y, w, h, kind)
         VALUES (?1, 'raw-mono', 3, 0.0, 0.0, 1.0, 1.0, 'other')",
        [work_id],
    );

    assert!(
        result.is_err(),
        "a truth_box row on a page with no truth_page row must be refused by \
         the FK, not merely avoided by put_truth's write order"
    );
}

/// A second `put_truth` must replace the first wholesale — §4.3's
/// whole-document rule, applied here to the write this module actually does
/// rather than to which of two documents to keep.
#[test]
fn a_second_put_truth_replaces_the_first_rather_than_accumulating() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    let a_box = || TruthRegion {
        x: 0.0,
        y: 0.0,
        w: 1.0,
        h: 1.0,
        axis: None,
        kind: Kind::Other,
        ignore: false,
        text: None,
    };
    let doc_with_page = |page: u32| TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions: BTreeMap::from([(
            "raw-mono".to_string(),
            TruthEdition {
                members: Vec::new(),
                pages: BTreeMap::from([(page, vec![a_box()])]),
            },
        )]),
    };

    put_truth(&conn, work_id, &doc_with_page(0)).expect("first write");
    put_truth(&conn, work_id, &doc_with_page(9)).expect("second write");

    let back = truth(&conn, work_id).expect("read").expect("some");
    let pages: Vec<&u32> = back.editions["raw-mono"].pages.keys().collect();
    assert_eq!(
        pages,
        vec![&9],
        "page 0's box must be gone, not merged with page 9's"
    );
}

/// An edition the sidecar no longer holds — the shape a reimport that drops
/// or renames an edition leaves behind, since `put_truth` never clears truth
/// rows when `import::replace_editions` deletes and reinserts editions. The
/// labels are still there and so is the provenance they were drawn against;
/// nothing here consults `edition` or `member` at all, which is what lets a
/// caller ask `is_stale_for` about labels whose archives are gone.
#[test]
fn truth_keeps_an_edition_and_its_provenance_after_the_edition_row_is_gone() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let doc = TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions: BTreeMap::from([(
            "renamed-away".to_string(),
            TruthEdition {
                members: vec![RegionMember {
                    sha256: "cafebabe".to_string(),
                }],
                pages: BTreeMap::from([(0, Vec::new())]),
            },
        )]),
    };
    put_truth(&conn, work_id, &doc).expect("write");

    let back = truth(&conn, work_id).expect("read").expect("some");
    let edition = back
        .editions
        .get("renamed-away")
        .expect("the edition key survives even though the edition row does not");
    assert_eq!(
        edition.members,
        vec![RegionMember {
            sha256: "cafebabe".to_string()
        }],
        "no `edition` row of this name has ever existed in this work, and the \
         provenance is still exactly what was labelled against"
    );
}

/// Both axes and all six kinds, written and read back — the closed sets
/// `axis_text`/`kind_text` and `parse_axis`/`parse_kind` encode, in the one
/// place where a mismatch between the two halves would be silent.
///
/// A box stored as the wrong kind is not a crash: it is a labelled dialogue
/// balloon that scores as an SFX.
#[test]
fn every_axis_and_every_kind_round_trips_through_the_rows() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let cases = [
        (Some(Axis::Vertical), Kind::Dialogue),
        (Some(Axis::Horizontal), Kind::Narration),
        (None, Kind::Sfx),
        (Some(Axis::Vertical), Kind::Logo),
        (Some(Axis::Horizontal), Kind::Credits),
        (None, Kind::Other),
    ];
    let pages: BTreeMap<u32, Vec<TruthRegion>> = cases
        .iter()
        .enumerate()
        .map(|(page, (axis, kind))| {
            (
                u32::try_from(page).expect("six pages"),
                vec![TruthRegion {
                    x: 0.0,
                    y: 0.0,
                    w: 0.5,
                    h: 0.5,
                    axis: *axis,
                    kind: *kind,
                    ignore: false,
                    text: None,
                }],
            )
        })
        .collect();
    let doc = TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions: BTreeMap::from([(
            "raw-mono".to_string(),
            TruthEdition {
                members: Vec::new(),
                pages,
            },
        )]),
    };

    put_truth(&conn, work_id, &doc).expect("write");
    let back = truth(&conn, work_id).expect("read").expect("some");
    let pages = &back.editions["raw-mono"].pages;

    for (page, (axis, kind)) in cases.iter().enumerate() {
        let page = u32::try_from(page).expect("six pages");
        let region = &pages.get(&page).expect("the page")[0];
        assert_eq!(region.axis, *axis, "page {page}'s axis");
        assert_eq!(region.kind, *kind, "page {page}'s kind");
    }
}

/// An edition whose provenance was recorded before any page was opened is a
/// present, empty-paged key — not a document that vanished. The same
/// absent-versus-empty discipline `truth_page` keeps for pages, one level up:
/// `truth` seeds its edition map from `truth_member` as well as `truth_page`,
/// so the only `None` is a work with no truth rows of either kind.
#[test]
fn an_edition_with_provenance_and_no_pages_survives_the_round_trip() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let doc = TruthDoc {
        taiyaku_truth: taiyaku_core::TRUTH_VERSION,
        editions: BTreeMap::from([(
            "raw-mono".to_string(),
            TruthEdition {
                members: vec![RegionMember {
                    sha256: "deadbeef".to_string(),
                }],
                pages: BTreeMap::new(),
            },
        )]),
    };
    put_truth(&conn, work_id, &doc).expect("write");

    let back = truth(&conn, work_id)
        .expect("read")
        .expect("recorded provenance is a document, not nothing at all");
    let edition = &back.editions["raw-mono"];
    assert_eq!(edition.members.len(), 1);
    assert!(
        edition.pages.is_empty(),
        "nobody has looked at a page yet; none may be invented"
    );
}

/// Every closed set this module reads back out of a text column must refuse a
/// value none of its own writers ever puts there, the same rule
/// `region_from_columns` polices for a note's region — applied here to a hand
/// edit that reaches `truth_box.axis`.
#[test]
fn truth_refuses_a_stored_box_with_an_axis_put_truth_never_writes() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    conn.execute(
        "INSERT INTO truth_page (work_id, edition, page) VALUES (?1, 'raw-mono', 0)",
        [work_id],
    )
    .expect("page");
    conn.execute(
        "INSERT INTO truth_box (work_id, edition, page, x, y, w, h, axis, kind)
         VALUES (?1, 'raw-mono', 0, 0.0, 0.0, 1.0, 1.0, 'diagonal', 'other')",
        [work_id],
    )
    .expect("hand-inserted, bypassing put_truth");

    let result = truth(&conn, work_id);
    assert!(
        result.is_err(),
        "an axis value put_truth never writes must not be silently accepted"
    );
}

/// The `truth_box.kind` analogue of
/// `truth_refuses_a_stored_box_with_an_axis_put_truth_never_writes`.
#[test]
fn truth_refuses_a_stored_box_with_a_kind_put_truth_never_writes() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    conn.execute(
        "INSERT INTO truth_page (work_id, edition, page) VALUES (?1, 'raw-mono', 0)",
        [work_id],
    )
    .expect("page");
    conn.execute(
        "INSERT INTO truth_box (work_id, edition, page, x, y, w, h, kind)
         VALUES (?1, 'raw-mono', 0, 0.0, 0.0, 1.0, 1.0, 'watermark')",
        [work_id],
    )
    .expect("hand-inserted, bypassing put_truth");

    let result = truth(&conn, work_id);
    assert!(
        result.is_err(),
        "a kind value put_truth never writes must not be silently accepted"
    );
}

/// **Box order within a page survives an index on `truth_box.work_id`.**
/// Without an `ORDER BY`, a bare `WHERE work_id = ?1` is a table scan only
/// while nothing indexes that column, and a table scan returns rowid order,
/// which is the order `put_truth` inserted. That is a property of the *plan*,
/// not of the query, and the plan is one `CREATE INDEX` away from changing —
/// for a `work_id` lookup on a large library, the obvious optimisation.
///
/// So the index is created here rather than waited for. The three boxes are
/// written in an order no sort would reproduce — their `x` values descend, and
/// their `text` labels are what the assertion reads — and the index is keyed
/// `(work_id, page, x)` so that if SQLite prefers it, it hands back ascending
/// `x` and the labelling comes out backwards. With `ORDER BY id` the plan
/// cannot matter.
#[test]
fn box_order_within_a_page_survives_an_index_that_would_reorder_the_scan() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let region = |x: f64, text: &str| TruthRegion {
        x,
        y: 0.0,
        w: 0.1,
        h: 0.1,
        axis: None,
        kind: Kind::Dialogue,
        ignore: false,
        text: Some(text.to_string()),
    };
    let mut editions = BTreeMap::new();
    editions.insert(
        "raw-mono".to_string(),
        TruthEdition {
            members: vec![RegionMember {
                sha256: "deadbeef".to_string(),
            }],
            pages: BTreeMap::from([(
                7,
                vec![
                    region(0.9, "drawn first"),
                    region(0.5, "drawn second"),
                    region(0.1, "drawn third"),
                ],
            )]),
        },
    );
    put_truth(
        &conn,
        work_id,
        &TruthDoc {
            taiyaku_truth: taiyaku_core::TRUTH_VERSION,
            editions,
        },
    )
    .expect("write");

    conn.execute(
        "CREATE INDEX idx_truth_box_work ON truth_box (work_id, page, x)",
        [],
    )
    .expect("the index a later commit adds for speed");

    let back = truth(&conn, work_id).expect("read").expect("some");
    let boxes = &back.editions["raw-mono"].pages[&7];
    let labels: Vec<&str> = boxes
        .iter()
        .map(|b| b.text.as_deref().expect("every box carries its label"))
        .collect();
    assert_eq!(
        labels,
        vec!["drawn first", "drawn second", "drawn third"],
        "boxes come back in the order they were drawn, not in whatever order \
         the index makes cheapest"
    );
}

/// A two-edition work with one solved edge, for the alignment writer below.
///
/// `a_work` above has one edition and no alignments, which is right for
/// progress, notes and truth and useless here: the row set this function
/// exists to replace has to be non-empty before the replacement, or "replaced"
/// and "appended to" look the same.
fn a_work_with_an_edge(conn: &Connection) -> (i64, Sidecar) {
    let json = r#"{"taiyaku":1,"work":{"title":"E","reading":"rtl"},
        "editions":{
          "raw":{"label":"R","members":[{"path":"raw/v01.cbz","sha256":"aa","pages":4}]},
          "en":{"label":"E","members":[{"path":"en/v01.cbz","sha256":"bb","pages":4}]}},
        "hub":"raw",
        "alignments":[{"from":"raw","to":"en","by":"solver",
          "runs":[{"a":"0-3","b":"0-3"}]}]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id = crate::import::sidecar(conn, &doc, Path::new("/e/taiyaku.json")).expect("import");
    (work_id, doc)
}

/// **`put_alignments` replaces, it does not append.** The one property that is
/// this function's own rather than `import::replace_alignments`': a correction
/// arrives as a whole document every time, so writing the same document twice
/// has to leave the same rows, not two copies of them. Without the `DELETE`
/// the second write doubles every run and `project::sidecar` reads back a
/// document asserting each pairing twice.
#[test]
fn put_alignments_replaces_the_stored_edges_rather_than_adding_to_them() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, doc) = a_work_with_an_edge(&conn);

    let runs_now = || {
        crate::project::sidecar(&conn, work_id)
            .expect("projection")
            .alignments
            .iter()
            .map(|a| a.runs.len())
            .sum::<usize>()
    };
    let imported = runs_now();
    assert_eq!(imported, 1, "the import wrote the one solved run");

    put_alignments(&conn, work_id, &doc).expect("write");
    assert_eq!(
        runs_now(),
        imported,
        "the same document again is the same rows"
    );
}

/// The write itself, seen through the projection: a corrected document's runs
/// are what comes back out, hand attribution and all.
#[test]
fn put_alignments_writes_a_hand_corrected_document_back_out_intact() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let (work_id, mut doc) = a_work_with_an_edge(&conn);

    doc.correct(
        "raw",
        "en",
        taiyaku_core::Slot {
            page: 2,
            half: None,
        },
        Some(taiyaku_core::Slot {
            page: 1,
            half: None,
        }),
        Some("checked"),
    )
    .expect("the fixture's edge can be corrected");
    put_alignments(&conn, work_id, &doc).expect("write");

    let back = crate::project::sidecar(&conn, work_id).expect("projection");
    let hand: Vec<&str> = back
        .alignments
        .iter()
        .flat_map(|a| &a.runs)
        .filter(|r| r.by == Some(taiyaku_core::Source::Hand))
        .map(|r| r.note.as_deref().unwrap_or(""))
        .collect();
    assert_eq!(
        hand,
        vec!["checked", "checked"],
        "both the asserted run and the one it displaced are stored hand-decided, \
         each carrying the note the correction was made with"
    );
}

/// **Two readers may hold the same note id.**
///
/// The write is whole-document, so an id reader A already holds must not
/// reject reader B's entire notes document.
///
/// Reachable without anyone acting oddly: B imports a `taiyaku.notes.json` A
/// exported, or both accounts receive the same sidecar.
#[test]
fn two_readers_can_hold_the_same_note_id() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
        [],
    )
    .expect("second user");

    let shared = "01HSHAREDID";
    put_notes(
        &conn,
        work_id,
        1,
        &notes_doc(&[(shared, "alice's", "2026-08-18T10:00:00Z")]),
    )
    .expect("alice writes");
    put_notes(
        &conn,
        work_id,
        2,
        &notes_doc(&[(shared, "bob's", "2026-08-18T10:00:00Z")]),
    )
    .expect("bob writes a note with the id alice already holds");

    let alice = notes(&conn, work_id, 1).expect("reads");
    let bob = notes(&conn, work_id, 2).expect("reads");
    assert_eq!(alice.notes.len(), 1);
    assert_eq!(bob.notes.len(), 1);
    assert_eq!(alice.notes[0].body, "alice's");
    assert_eq!(bob.notes[0].body, "bob's");
}

/// One reader cannot hold one id twice, so `put_notes`'s own `# Errors` about
/// a repeated id holds within a document.
#[test]
fn one_reader_still_cannot_hold_one_id_twice() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work(&conn);

    let doubled = notes_doc(&[
        ("01HSAME", "first", "2026-08-18T10:00:00Z"),
        ("01HSAME", "second", "2026-08-18T10:00:00Z"),
    ]);
    assert!(
        put_notes(&conn, work_id, 1, &doubled).is_err(),
        "a document repeating an id must still be refused"
    );
}

/// **One reader may hold one note id on two different works.**
///
/// `put_notes` replaces one reader's notes on one work, so that is the
/// scope an id is unique in. Reachable by copying a `taiyaku.notes.json`
/// between volumes.
#[test]
fn one_reader_can_hold_one_note_id_on_two_works() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let first = a_work(&conn);
    let second = {
        let json = r#"{"taiyaku":1,"work":{"title":"Second","reading":"rtl"},
            "editions":{"raw-mono":{"label":"R","members":[
              {"path":"raw/v02.cbz","sha256":"cafebabe","pages":200}]}},
            "hub":"raw-mono","alignments":[]}"#;
        let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
        crate::import::sidecar(&conn, &doc, Path::new("/y/taiyaku.json")).expect("import")
    };

    let shared = "01HSAMEIDTWOWORKS";
    put_notes(
        &conn,
        first,
        1,
        &notes_doc(&[(shared, "on volume one", "2026-08-19T10:00:00Z")]),
    )
    .expect("writes on the first work");
    put_notes(
        &conn,
        second,
        1,
        &notes_doc(&[(shared, "on volume two", "2026-08-19T10:00:00Z")]),
    )
    .expect("the same reader, the same id, a different work");

    assert_eq!(
        notes(&conn, first, 1).expect("reads").notes[0].body,
        "on volume one"
    );
    assert_eq!(
        notes(&conn, second, 1).expect("reads").notes[0].body,
        "on volume two"
    );
}

// --- anchors (O244) ------------------------------------------------------------

fn an_anchor(sha256: &str, nth: u32, page: u32, half: Option<Half>) -> MemberPage {
    MemberPage {
        sha256: sha256.into(),
        nth,
        page,
        half,
    }
}

/// `a` (3 pages, page 1 a spread) then `b` (2 pages). Under rtl the slots are
/// page 0, page 1's right then left half, then pages 2, 3 and 4: slots 0-5.
fn a_layout() -> Edition {
    let member = |sha256: &str, pages: u32| Member {
        path: format!("{sha256}.cbz"),
        sha256: sha256.into(),
        pages,
    };
    Edition {
        label: "R".into(),
        members: vec![member("a", 3), member("b", 2)],
        spreads: vec![1],
        credits: Vec::new(),
    }
}

/// One case per row of the resolution table, for a position. Every stored
/// slot differs from the slot the anchor would give, so each arm's answer is
/// its own.
#[test]
fn a_position_answers_its_page_or_falls_back_to_its_slot_clamped() {
    let layout = a_layout();
    let rtl = Direction::RightToLeft;
    let on = Some((&layout, rtl));
    let gone = an_anchor("z", 0, 0, None);

    assert_eq!(
        resolve_position(None, 9, Some(&an_anchor("b", 0, 1, None))),
        9,
        "an edition key the work no longer has: the stored slot, unclamped"
    );
    assert_eq!(
        resolve_position(on, 9, None),
        9,
        "no anchor: the stored slot, unclamped"
    );
    assert_eq!(
        resolve_position(on, 2, Some(&an_anchor("b", 0, 1, None))),
        5,
        "the page: `b`'s second page is the last slot"
    );
    assert_eq!(
        resolve_position(on, 3, Some(&an_anchor("a", 0, 1, None))),
        1,
        "a whole page that is now a spread: the page's first slot"
    );
    assert_eq!(
        resolve_position(on, 9, Some(&gone)),
        5,
        "the page gone: the stored slot clamped to the last slot"
    );
    let empty = Edition {
        members: Vec::new(),
        spreads: Vec::new(),
        ..a_layout()
    };
    assert_eq!(
        resolve_position(Some((&empty, rtl)), 9, Some(&gone)),
        9,
        "the page gone from an edition with no slots: the stored slot"
    );
}

/// One case per row of the resolution table, for a note: it never moves to a
/// slot off the page it was written on, and is `stale` wherever it stays for
/// want of its page or its half.
#[test]
fn a_note_answers_its_exact_page_or_stays_at_its_slot_stale() {
    let layout = a_layout();
    let rtl = Direction::RightToLeft;
    let on = Some((&layout, rtl));

    assert_eq!(
        resolve_note(None, 9, Some(&an_anchor("b", 0, 1, None))),
        (9, true),
        "an edition key the work no longer has: the stored slot, stale"
    );
    assert_eq!(
        resolve_note(None, 9, None),
        (9, true),
        "stale there whatever its anchor"
    );
    assert_eq!(
        resolve_note(on, 9, None),
        (9, false),
        "no anchor: the stored slot"
    );
    assert_eq!(
        resolve_note(on, 2, Some(&an_anchor("b", 0, 1, None))),
        (5, false),
        "the page: `b`'s second page"
    );
    assert_eq!(
        resolve_note(on, 3, Some(&an_anchor("a", 0, 1, None))),
        (1, false),
        "a whole page that is now a spread: the spread's first slot"
    );
    assert_eq!(
        resolve_note(on, 3, Some(&an_anchor("a", 0, 2, Some(Half::Left)))),
        (3, true),
        "a half of a page that is not a spread: the stored slot, stale"
    );
    assert_eq!(
        resolve_note(on, 9, Some(&an_anchor("z", 0, 0, None))),
        (9, true),
        "the page gone: the stored slot, unclamped, stale"
    );
}

/// `aa` (3 pages) then `bb` (4 pages, its page 1 a spread), read rtl: slots
/// 0-2 are `aa`'s, 3 is `bb`'s first page, 4 and 5 its spread's right and
/// left halves, 6 and 7 its last two pages.
fn a_work_of_two_members(conn: &Connection) -> i64 {
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/c001.cbz","sha256":"aa","pages":3},
          {"path":"raw/c002.cbz","sha256":"bb","pages":4}],
          "spreads":[4]}},
        "hub":"raw","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    crate::import::sidecar(conn, &doc, Path::new("/x/taiyaku.json")).expect("import")
}

type StoredAnchor = (Option<String>, Option<u32>, Option<u32>, Option<String>);

/// The four anchor columns of one reader's `raw` position, read by SQL: the
/// columns themselves are what these tests check.
fn stored_anchor(conn: &Connection, work_id: i64, user_id: i64) -> StoredAnchor {
    conn.query_row(
        "SELECT at_sha256, at_nth, at_page, at_half FROM progress
          WHERE work_id = ?1 AND user_id = ?2 AND edition = 'raw'",
        params![work_id, user_id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .expect("the position's row")
}

fn put_raw(conn: &Connection, work_id: i64, user_id: i64, slot: u32) {
    put_progress(
        conn,
        work_id,
        user_id,
        &Progress {
            edition: "raw".into(),
            slot,
        },
    )
    .expect("writes the position");
}

/// Every position `state::` writes names its page, on a page turn as on the
/// first write, and a position past the end names none.
#[test]
fn every_position_write_names_the_page_it_stands_on() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work_of_two_members(&conn);

    put_raw(&conn, work_id, 1, 1);
    assert_eq!(
        stored_anchor(&conn, work_id, 1),
        (Some("aa".into()), Some(0), Some(1), None),
        "the first write names `aa`'s second page"
    );
    put_raw(&conn, work_id, 1, 5);
    assert_eq!(
        stored_anchor(&conn, work_id, 1),
        (Some("bb".into()), Some(0), Some(1), Some("left".into())),
        "a page turn names the page it turned to: `bb`'s spread, its left half"
    );

    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'admin')",
        [],
    )
    .expect("a second reader, for a row of its own");
    put_raw(&conn, work_id, 2, 8);
    assert_eq!(
        stored_anchor(&conn, work_id, 2),
        (None, None, None, None),
        "slot 8 is past the last slot (7), so it names no page"
    );

    let (rows, mixed): (i64, i64) = conn
        .query_row(
            "SELECT count(*),
                    count(*) FILTER (WHERE NOT (
                      (at_sha256 IS NULL AND at_nth IS NULL AND at_page IS NULL)
                      OR (at_sha256 IS NOT NULL AND at_nth IS NOT NULL
                          AND at_page IS NOT NULL)))
               FROM progress",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("counts the rows");
    assert_eq!((rows, mixed), (2, 0), "both rows hold all three or none");
}

/// A row whose anchor is part set is refused rather than read as no anchor,
/// as a part-set region is: no write makes one.
#[test]
fn a_position_whose_anchor_is_part_set_is_refused() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work_of_two_members(&conn);
    put_raw(&conn, work_id, 1, 1);
    conn.execute(
        "UPDATE progress SET at_nth = NULL WHERE work_id = ?1",
        [work_id],
    )
    .expect("part-sets the anchor");

    assert_eq!(
        progress(&conn, work_id, 1),
        Err(format!(
            "the position of user 1 on work {work_id}, edition `raw`, has an anchor with \
             only some of at_sha256, at_nth and at_page set (at_sha256=Some(\"aa\"), \
             at_nth=None, at_page=Some(1), at_half=None); an anchor is all three or none"
        ))
    );
}

/// A half with no page is refused too, in words of its own: none of the
/// three is set, so "only some of" them would be untrue.
#[test]
fn a_position_with_a_half_and_no_page_is_refused() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work_of_two_members(&conn);
    put_raw(&conn, work_id, 1, 5);
    let changed = conn
        .execute(
            "UPDATE progress SET at_sha256 = NULL, at_nth = NULL, at_page = NULL
              WHERE work_id = ?1 AND at_half = 'left'",
            [work_id],
        )
        .expect("leaves the half alone");
    assert_eq!(changed, 1, "the fixture: slot 5 is a left half");

    assert_eq!(
        progress(&conn, work_id, 1),
        Err(format!(
            "the position of user 1 on work {work_id}, edition `raw`, has a half with no \
             page (at_half=\"left\"); at_half is set only beside at_sha256, at_nth and at_page"
        ))
    );
}

/// `raw`'s position as `state::progress` answers it.
fn raw_slot(conn: &Connection, work_id: i64) -> Vec<(String, u32)> {
    progress(conn, work_id, 1)
        .expect("reads the positions")
        .into_iter()
        .map(|p| (p.edition, p.slot))
        .collect()
}

/// O244's own case: a position on part2's second page (slot 4) stays on that
/// page when part1's directory goes and part2's pages move down three slots.
#[test]
fn a_position_stays_on_its_page_when_a_directory_before_it_goes() {
    let volume = crate::tests::a_volume_across_two_directories();
    put_raw(&volume.conn(), volume.work_id, 1, 4);

    crate::scan::remove_root(&volume.conn(), volume.a.id).expect("removes a");

    assert_eq!(
        raw_slot(&volume.conn(), volume.work_id),
        vec![("raw".to_string(), 1)],
        "part2's second page, now slot 1"
    );
}

/// A position whose file goes falls back to its stored slot, clamped into
/// what is left, and the row is not rewritten: the page comes back with the
/// file. On part2's last page (slot 6), so the stored slot falls out of the
/// three slots part1 leaves.
#[test]
fn a_position_whose_file_goes_is_clamped_and_finds_its_page_when_it_returns() {
    let volume = crate::tests::a_volume_across_two_directories();
    put_raw(&volume.conn(), volume.work_id, 1, 6);

    crate::scan::remove_root(&volume.conn(), volume.b.id).expect("removes b");
    assert_eq!(
        raw_slot(&volume.conn(), volume.work_id),
        vec![("raw".to_string(), 2)],
        "part1's last slot, the clamp"
    );

    volume.put_back(&volume.b);
    assert_eq!(
        raw_slot(&volume.conn(), volume.work_id),
        vec![("raw".to_string(), 6)],
        "part2's last page again"
    );
}

/// Decision 6: a position on a half the layout no longer holds goes to its
/// page. On the left half, second under rtl, so the page's one slot is one
/// below the stored slot and the stored slot is the next page's.
#[test]
fn a_position_on_a_half_goes_to_its_page_when_the_spread_flag_goes() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"hh","pages":4}],
          "spreads":[1]}},
        "hub":"raw","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id =
        crate::import::sidecar(&conn, &doc, Path::new("/x/taiyaku.json")).expect("import");
    put_raw(&conn, work_id, 1, 2);
    assert_eq!(
        stored_anchor(&conn, work_id, 1),
        (Some("hh".into()), Some(0), Some(1), Some("left".into())),
        "the fixture: slot 2 is page 1's left half"
    );

    conn.execute("DELETE FROM page_flag", [])
        .expect("clears the spread flag");

    assert_eq!(
        raw_slot(&conn, work_id),
        vec![("raw".to_string(), 1)],
        "page 1's one slot, not page 2 (the stored slot)"
    );
}

/// A work read rtl, its one edition `raw` holding `hh` of `pages` whole pages.
fn a_work_of_whole_pages(conn: &Connection, pages: u32) -> i64 {
    let doc = taiyaku_core::Sidecar::from_json(&format!(
        r#"{{"taiyaku":1,"work":{{"title":"T","reading":"rtl"}},
            "editions":{{"raw":{{"label":"R","members":[
              {{"path":"raw/v01.cbz","sha256":"hh","pages":{pages}}}]}}}},
            "hub":"raw","alignments":[]}}"#
    ))
    .expect("parses");
    crate::import::sidecar(conn, &doc, Path::new("/x/taiyaku.json")).expect("import")
}

/// Flag each of `pages` as a spread of the store's one edition, as a scan that
/// measures them does.
fn flag_spreads(conn: &Connection, pages: &[u32]) {
    for page in pages {
        let flagged = conn
            .execute(
                "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', ?1 FROM edition",
                [page],
            )
            .expect("flags a spread");
        assert_eq!(flagged, 1, "the fixture: one edition");
    }
}

/// O244: a flag set on a page before the reader's moves every slot after it,
/// and the position goes with its page.
#[test]
fn a_position_on_a_page_past_a_new_spread_keeps_its_page() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work_of_whole_pages(&conn, 8);
    put_raw(&conn, work_id, 1, 5);

    flag_spreads(&conn, &[2]);

    assert_eq!(
        raw_slot(&conn, work_id),
        vec![("raw".to_string(), 6)],
        "page 5, after page 2's two slots"
    );
}

/// Decision 10: a position on an edition key the work no longer has answers
/// its stored slot, with nothing to clamp it into.
#[test]
fn a_position_on_an_edition_the_work_no_longer_has_answers_its_slot() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let two = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{
          "raw":{"label":"R","members":[
            {"path":"raw/v01.cbz","sha256":"hh","pages":10}]},
          "en":{"label":"En","members":[
            {"path":"en/v01.cbz","sha256":"ee","pages":10}]}},
        "hub":"raw","alignments":[]}"#;
    let raw_alone = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"hh","pages":10}]}},
        "hub":"raw","alignments":[]}"#;
    let at = Path::new("/x/taiyaku.json");
    let work_id = crate::import::sidecar(
        &conn,
        &taiyaku_core::Sidecar::from_json(two).expect("parses"),
        at,
    )
    .expect("imports raw and en");
    put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "en".into(),
            slot: 3,
        },
    )
    .expect("a position on en");

    let again = crate::import::sidecar(
        &conn,
        &taiyaku_core::Sidecar::from_json(raw_alone).expect("parses"),
        at,
    )
    .expect("imports raw alone");
    assert_eq!(again, work_id, "the same work");
    let editions: i64 = conn
        .query_row(
            "SELECT count(*) FROM edition WHERE work_id = ?1 AND key = 'en'",
            [work_id],
            |r| r.get(0),
        )
        .expect("counts");
    assert_eq!(editions, 0, "the fixture: en is gone");

    let held: Vec<(String, u32)> = progress(&conn, work_id, 1)
        .expect("reads")
        .into_iter()
        .map(|p| (p.edition, p.slot))
        .collect();
    assert_eq!(held, vec![("en".to_string(), 3)], "its stored slot");
}

/// Note `id` on `raw`'s `slot`, its words its own.
fn a_raw_note(id: &str, slot: u32) -> Note {
    Note {
        text: None,
        id: id.into(),
        edition: "raw".into(),
        slot,
        region: None,
        color: None,
        body: format!("{id}'s words"),
        created: "2026-11-10T10:00:00Z".into(),
        updated: "2026-11-10T10:00:00Z".into(),
        stale: false,
        at: None,
    }
}

fn hold_notes(conn: &Connection, work_id: i64, notes: Vec<Note>) {
    put_notes(
        conn,
        work_id,
        1,
        &Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "foo".into(),
            notes,
        },
    )
    .expect("writes the notes");
}

/// Each note as `state::notes` answers it: id, edition, slot and `stale`.
fn answered(notes: &Notes) -> Vec<(String, String, u32, bool)> {
    notes
        .notes
        .iter()
        .map(|note| (note.id.clone(), note.edition.clone(), note.slot, note.stale))
        .collect()
}

fn note_slots(conn: &Connection, work_id: i64) -> Vec<(String, String, u32, bool)> {
    answered(&notes(conn, work_id, 1).expect("reads the notes"))
}

fn on(id: &str, edition: &str, slot: u32, stale: bool) -> (String, String, u32, bool) {
    (id.into(), edition.into(), slot, stale)
}

/// Decision 2: a note whose file goes stays at its stored slot, `stale`,
/// and finds its page again when the file returns. On part2's last page (slot
/// 6), past the three slots part1 leaves, so a clamp would show.
#[test]
fn a_note_whose_file_goes_stays_at_its_slot_stale_and_finds_its_page_when_it_returns() {
    let volume = crate::tests::a_volume_across_two_directories();
    hold_notes(&volume.conn(), volume.work_id, vec![a_raw_note("n", 6)]);

    crate::scan::remove_root(&volume.conn(), volume.b.id).expect("removes b");
    assert_eq!(
        note_slots(&volume.conn(), volume.work_id),
        vec![on("n", "raw", 6, true)],
        "its stored slot, not part1's last (2), and stale"
    );

    volume.put_back(&volume.b);
    assert_eq!(
        note_slots(&volume.conn(), volume.work_id),
        vec![on("n", "raw", 6, false)],
        "part2's last page again"
    );
}

/// A rule that moves part1 to another edition takes the note on its page along,
/// so reading the note still asks its own edition alone.
#[test]
fn a_note_goes_with_its_file_to_another_edition() {
    let volume = crate::tests::a_volume_across_two_directories();
    hold_notes(&volume.conn(), volume.work_id, vec![a_raw_note("n", 1)]);
    {
        let conn = volume.conn();
        crate::rules::create(
            &conn,
            &crate::rules::NewRule {
                ordinal: None,
                enabled: true,
                root_id: None,
                kind: crate::rules::RuleKind::Regex,
                pattern: "part1".into(),
                match_on: crate::rules::MatchOn::Path,
                set_edition_key: Some("colour".into()),
                set_kind: None,
                set_language: None,
                set_series: None,
                note: None,
            },
        )
        .expect("a rule sending part1 to colour");
        crate::scan::scan_root(&conn, &volume.a).expect("scans a again");
        crate::derive::derive(&conn).expect("derives with the rule");

        let members: Vec<(i64, String, i64)> = conn
            .prepare(
                "SELECT e.work_id, e.key, count(*) FROM member m
                   JOIN edition e ON e.id = m.edition_id
                  GROUP BY e.work_id, e.key ORDER BY e.key",
            )
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .expect("lists the editions");
        assert_eq!(
            members,
            vec![
                (volume.work_id, "colour".to_string(), 1),
                (volume.work_id, "raw".to_string(), 1),
            ],
            "the fixture: one work, part1 on colour and part2 left on raw"
        );
    }

    assert_eq!(
        note_slots(&volume.conn(), volume.work_id),
        vec![on("n", "colour", 1, false)],
        "on colour at its page, and nothing on raw"
    );
}

/// Decision 6: a note on a half the layout no longer holds stays at its
/// stored slot, `stale`. On the left half, second under rtl, so the page's
/// one slot is one below the stored slot.
#[test]
fn a_note_on_a_half_stays_at_its_slot_stale_when_the_spread_flag_goes() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"hh","pages":4}],
          "spreads":[1]}},
        "hub":"raw","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id =
        crate::import::sidecar(&conn, &doc, Path::new("/x/taiyaku.json")).expect("import");
    hold_notes(&conn, work_id, vec![a_raw_note("n", 2)]);
    assert_eq!(
        note_anchor(&conn, "n"),
        (Some("hh".into()), Some(0), Some(1), Some("left".into())),
        "the fixture: slot 2 is page 1's left half"
    );

    conn.execute("DELETE FROM page_flag", [])
        .expect("clears the spread flag");

    assert_eq!(
        note_slots(&conn, work_id),
        vec![on("n", "raw", 2, true)],
        "its stored slot, stale, not page 1's one slot (1)"
    );
}

/// A note on a whole page is still on it once the page is a spread: at the
/// spread's first slot, not `stale`, its region as drawn, and no removal counts
/// its page as lost. Page 1 is flagged too, so that slot is not the stored one.
#[test]
fn a_note_on_a_page_that_becomes_a_spread_is_not_stale() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work_of_whole_pages(&conn, 4);
    let region = Region {
        x: 0.5,
        y: 0.25,
        w: 0.25,
        h: 0.125,
    };
    hold_notes(
        &conn,
        work_id,
        vec![Note {
            region: Some(region),
            ..a_raw_note("n", 2)
        }],
    );
    let before = resolving(&conn).expect("reads what resolves");

    flag_spreads(&conn, &[1, 2]);

    let read = notes(&conn, work_id, 1).expect("reads the notes");
    assert_eq!(
        answered(&read),
        vec![on("n", "raw", 3, false)],
        "page 2's first slot, after page 1's two"
    );
    assert_eq!(read.notes[0].region, Some(region));
    assert_eq!(
        resolving(&conn).expect("reads again").lost_since(&before),
        (0, 0),
        "a removal counts the note as on its page"
    );
}

/// Decision 10: a note on an edition key the work no longer has answers its
/// stored slot, `stale`.
#[test]
fn a_note_on_an_edition_the_work_no_longer_has_is_stale() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let two = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{
          "raw":{"label":"R","members":[
            {"path":"raw/v01.cbz","sha256":"hh","pages":10}]},
          "en":{"label":"En","members":[
            {"path":"en/v01.cbz","sha256":"ee","pages":10}]}},
        "hub":"raw","alignments":[]}"#;
    let raw_alone = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"hh","pages":10}]}},
        "hub":"raw","alignments":[]}"#;
    let at = Path::new("/x/taiyaku.json");
    let work_id = crate::import::sidecar(
        &conn,
        &taiyaku_core::Sidecar::from_json(two).expect("parses"),
        at,
    )
    .expect("imports raw and en");
    hold_notes(
        &conn,
        work_id,
        vec![Note {
            edition: "en".into(),
            ..a_raw_note("n", 3)
        }],
    );
    assert_eq!(
        note_slots(&conn, work_id),
        vec![on("n", "en", 3, false)],
        "the fixture: on en's fourth page"
    );

    crate::import::sidecar(
        &conn,
        &taiyaku_core::Sidecar::from_json(raw_alone).expect("parses"),
        at,
    )
    .expect("imports raw alone");

    assert_eq!(
        note_slots(&conn, work_id),
        vec![on("n", "en", 3, true)],
        "its stored slot, stale"
    );
}

type NoteAnchor = (Option<String>, Option<u32>, Option<u32>, Option<String>);

/// The digest of the member whose file names `part`.
fn digest_of(conn: &Connection, part: &str) -> String {
    conn.query_row(
        "SELECT sha256 FROM member WHERE path LIKE '%' || ?1 || '.cbz'",
        [part],
        |r| r.get(0),
    )
    .expect("the member's digest")
}

/// The four anchor columns of note `id`, read by SQL: the columns themselves
/// are what these tests check.
fn note_anchor(conn: &Connection, id: &str) -> NoteAnchor {
    conn.query_row(
        "SELECT at_sha256, at_nth, at_page, at_half FROM note WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .expect("the note's row")
}

/// Trap 1: saving the document keeps the page of a note nobody moved, so a
/// lost note finds its page again when its file returns. A is removed, not
/// B, so n1's stored slot (1) names one of part2's pages in what is left: an
/// anchor made again from it would name that page instead of part1's.
#[test]
fn saving_the_notes_keeps_the_page_of_a_lost_note_nobody_moved() {
    let volume = crate::tests::a_volume_across_two_directories();
    hold_notes(
        &volume.conn(),
        volume.work_id,
        vec![a_raw_note("n1", 1), a_raw_note("n2", 4)],
    );
    crate::scan::remove_root(&volume.conn(), volume.a.id).expect("removes a");
    assert_eq!(
        note_slots(&volume.conn(), volume.work_id),
        vec![on("n1", "raw", 1, true), on("n2", "raw", 1, false)],
        "the fixture: n1 lost, n2 on part2's second page, now slot 1"
    );

    {
        let conn = volume.conn();
        let mut doc = notes(&conn, volume.work_id, 1).expect("reads the notes");
        doc.notes[1].body = "n2, retyped".into();
        put_notes(&conn, volume.work_id, 1, &doc).expect("writes the notes back");
    }
    volume.put_back(&volume.a);

    assert_eq!(
        note_slots(&volume.conn(), volume.work_id),
        vec![on("n1", "raw", 1, false), on("n2", "raw", 4, false)],
        "n1 on part1's second page again, n2 on part2's"
    );
}

/// A note that moves is anchored to the page it moved to, though its id is
/// one the store holds; and every write leaves a row's first three anchor
/// columns all set or all NULL.
#[test]
fn a_note_moved_to_another_page_names_that_page() {
    let volume = crate::tests::a_volume_across_two_directories();
    let conn = volume.conn();
    hold_notes(
        &conn,
        volume.work_id,
        vec![
            a_raw_note("n1", 1),
            a_raw_note("n2", 4),
            a_raw_note("n3", 9),
        ],
    );
    assert_eq!(
        note_anchor(&conn, "n2"),
        (Some(digest_of(&conn, "part2")), Some(0), Some(1), None),
        "the fixture: n2 names part2's second page"
    );

    hold_notes(
        &conn,
        volume.work_id,
        vec![
            a_raw_note("n1", 1),
            a_raw_note("n2", 6),
            a_raw_note("n3", 9),
        ],
    );

    assert_eq!(
        note_anchor(&conn, "n2"),
        (Some(digest_of(&conn, "part2")), Some(0), Some(3), None),
        "n2 names part2's last page, where it moved"
    );
    assert_eq!(
        note_anchor(&conn, "n3"),
        (None, None, None, None),
        "slot 9 is past the last slot (6), so it names no page"
    );
    let (rows, mixed): (i64, i64) = conn
        .query_row(
            "SELECT count(*),
                    count(*) FILTER (WHERE NOT (
                      (at_sha256 IS NULL AND at_nth IS NULL AND at_page IS NULL)
                      OR (at_sha256 IS NOT NULL AND at_nth IS NOT NULL
                          AND at_page IS NOT NULL)))
               FROM note",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("counts the rows");
    assert_eq!((rows, mixed), (3, 0), "every row holds all three or none");
}

/// `same_anchor` compares slots, so a write reads the notes it holds in the
/// numbering it was handed. Here the server's document (after B went) lacks
/// part2, which the store (B back, A gone) holds: n2 is lost in the document
/// at its stored slot 4 and is on slot 1 in the store.
#[test]
fn a_write_reads_the_notes_it_holds_in_the_numbering_it_was_handed() {
    let volume = crate::tests::a_volume_across_two_directories();
    hold_notes(
        &volume.conn(),
        volume.work_id,
        vec![a_raw_note("n1", 0), a_raw_note("n2", 4)],
    );
    crate::scan::remove_root(&volume.conn(), volume.b.id).expect("removes b");
    let sent = crate::project::sidecar(&volume.conn(), volume.work_id).expect("the document");
    volume.put_back(&volume.b);
    crate::scan::remove_root(&volume.conn(), volume.a.id).expect("removes a");

    let conn = volume.conn();
    let mut doc =
        notes_in(&conn, volume.work_id, 1, Numbering::Document(&sent)).expect("reads the notes");
    assert_eq!(
        answered(&doc),
        vec![on("n1", "raw", 0, false), on("n2", "raw", 4, true)],
        "the fixture: in the document sent, n2 is lost at its stored slot"
    );
    assert_eq!(
        note_slots(&conn, volume.work_id),
        vec![on("n1", "raw", 0, true), on("n2", "raw", 1, false)],
        "the fixture: in the store, n2 is on part2's second page, slot 1"
    );

    doc.notes[0].body = "n1, retyped".into();
    put_notes_in(&conn, volume.work_id, 1, &doc, Numbering::Document(&sent))
        .expect("writes the notes back");

    assert_eq!(
        note_slots(&conn, volume.work_id),
        vec![on("n1", "raw", 0, true), on("n2", "raw", 1, false)],
        "n2 still on part2's second page"
    );
}

/// A note whose anchor is part set is refused, naming the note, as a
/// part-set region is: no write makes one.
#[test]
fn a_note_whose_anchor_is_part_set_is_refused() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work_id = a_work_of_two_members(&conn);
    hold_notes(&conn, work_id, vec![a_raw_note("n", 1)]);
    conn.execute("UPDATE note SET at_page = NULL", [])
        .expect("part-sets the anchor");

    assert_eq!(
        notes(&conn, work_id, 1),
        Err(
            "note `n` has an anchor with only some of at_sha256, at_nth and at_page set \
             (at_sha256=Some(\"aa\"), at_nth=Some(0), at_page=None, at_half=None); an anchor \
             is all three or none"
                .to_string()
        )
    );
}

/// Stamp both of the volume's archives, as the metadata editor's write to
/// files does: each archive's digest moves and its pages stay byte for byte.
fn stamp_the_volume(volume: &crate::tests::VolumeAcrossTwoDirectories) {
    let conn = volume.conn();
    let planned = crate::stamp::plan(&conn, volume.work_id).expect("plans the stamp");
    assert_eq!(
        planned.len(),
        2,
        "the fixture: the stamp rewrites part1 and part2"
    );
    crate::stamp::apply(&conn, volume.work_id, 1, &planned).expect("stamps");
}

/// A stamp remembers each archive's digest before it and after it, on the
/// work and edition it moved the anchors on, so a save from a tab that read
/// before the stamp can be forwarded (O240); a digest it moved to is no alias.
#[test]
fn a_stamp_remembers_each_digest_it_moved() {
    let volume = crate::tests::a_volume_across_two_directories();
    let was: Vec<String> = ["part1", "part2"]
        .iter()
        .map(|part| digest_of(&volume.conn(), part))
        .collect();

    stamp_the_volume(&volume);

    let conn = volume.conn();
    for (part, was) in ["part1", "part2"].iter().zip(&was) {
        let now = digest_of(&conn, part);
        assert_ne!(&now, was, "the fixture: the stamp moved {part}'s digest");
        assert_eq!(
            crate::stamp::alias_of(&conn, volume.work_id, "raw", was, 0),
            Ok(Some((now, 0))),
            "{part}'s digest before the stamp names its digest after it"
        );
    }
    assert_eq!(
        crate::stamp::alias_of(&conn, volume.work_id, "raw", &digest_of(&conn, "part1"), 0),
        Ok(None),
        "a digest no stamp moved names nothing"
    );
}

/// Both directories scanned again and the library derived, which records
/// each stamped archive's new digest.
fn rescan_the_volume(volume: &crate::tests::VolumeAcrossTwoDirectories) {
    let conn = volume.conn();
    crate::scan::scan_root(&conn, &volume.a).expect("scans a again");
    crate::scan::scan_root(&conn, &volume.b).expect("scans b again");
    crate::derive::derive(&conn).expect("derives");
}

/// The notes as `note_slots` answers them, and the positions as `raw_slot` does.
type NotesAndPositions = (Vec<(String, String, u32, bool)>, Vec<(String, u32)>);

/// A note and a position on part2's second page (slot 4), and A removed after
/// `before_a_goes`: what `state::` answers for them then.
fn after_a_stamp_and_a_removal(
    before_a_goes: impl FnOnce(&crate::tests::VolumeAcrossTwoDirectories),
) -> NotesAndPositions {
    let volume = crate::tests::a_volume_across_two_directories();
    put_raw(&volume.conn(), volume.work_id, 1, 4);
    hold_notes(&volume.conn(), volume.work_id, vec![a_raw_note("n1", 4)]);
    before_a_goes(&volume);
    crate::scan::remove_root(&volume.conn(), volume.a.id).expect("removes a");
    let conn = volume.conn();
    (
        note_slots(&conn, volume.work_id),
        raw_slot(&conn, volume.work_id),
    )
}

/// O244's own case after a stamp: the stamp gives part2 a new digest and
/// keeps its pages, so a note and a position on its second page still name
/// that page, and stay on it when A goes.
#[test]
fn a_stamp_keeps_a_note_and_a_position_on_their_page() {
    let answered = after_a_stamp_and_a_removal(|volume| {
        stamp_the_volume(volume);
        assert_eq!(
            note_slots(&volume.conn(), volume.work_id),
            vec![on("n1", "raw", 4, false)],
            "the stamped note still names its page"
        );
        rescan_the_volume(volume);
    });

    assert_eq!(
        answered,
        (
            vec![on("n1", "raw", 1, false)],
            vec![("raw".to_string(), 1)]
        ),
        "part2's second page, now slot 1"
    );
}

/// A derive before the next scan keeps part2's new digest, which the stamp
/// wrote to the scan's entry too (O270), so the rows the stamp moved to it
/// stay on their page through the scan.
#[test]
fn a_derive_between_a_stamp_and_the_next_scan_leaves_the_rows_on_their_page() {
    let answered = after_a_stamp_and_a_removal(|volume| {
        let unstamped = digest_of(&volume.conn(), "part2");
        stamp_the_volume(volume);
        let stamped = digest_of(&volume.conn(), "part2");
        assert_ne!(
            stamped, unstamped,
            "the fixture: the stamp moved part2's digest"
        );
        crate::derive::derive(&volume.conn()).expect("derives before the next scan");
        assert_eq!(
            digest_of(&volume.conn(), "part2"),
            stamped,
            "the derive keeps part2's stamped digest"
        );
        rescan_the_volume(volume);
    });

    assert_eq!(
        answered,
        (
            vec![on("n1", "raw", 1, false)],
            vec![("raw".to_string(), 1)]
        ),
        "part2's second page, now slot 1"
    );
}

/// The volume with a note `n` and a position on part2's second page (slot 4),
/// then the directory `gone` picks removed; beside it the page both rows were
/// written with, read before the directory went.
fn on_part2s_second_page_then_without(
    gone: fn(&crate::tests::VolumeAcrossTwoDirectories) -> i64,
) -> (crate::tests::VolumeAcrossTwoDirectories, MemberPage) {
    let volume = crate::tests::a_volume_across_two_directories();
    put_raw(&volume.conn(), volume.work_id, 1, 4);
    hold_notes(&volume.conn(), volume.work_id, vec![a_raw_note("n", 4)]);
    let page = an_anchor(&digest_of(&volume.conn(), "part2"), 0, 1, None);
    crate::scan::remove_root(&volume.conn(), gone(&volume)).expect("removes the directory");
    (volume, page)
}

type NoteAt = (u32, bool, Option<MemberPage>);

/// One of `state::`'s reads of one reader's rows on one work.
type Read<T> = fn(&Connection, i64, i64, Numbering<'_>) -> Result<T, String>;

/// Each note's slot, `stale` and `at` as `read` answers them.
fn notes_at(volume: &crate::tests::VolumeAcrossTwoDirectories, read: Read<Notes>) -> Vec<NoteAt> {
    read(&volume.conn(), volume.work_id, 1, Numbering::Store)
        .expect("reads the notes")
        .notes
        .into_iter()
        .map(|note| (note.slot, note.stale, note.at))
        .collect()
}

/// Each position's edition, slot and `at` as `read` answers them.
fn positions_at(
    volume: &crate::tests::VolumeAcrossTwoDirectories,
    read: Read<Vec<Position>>,
) -> Vec<(String, u32, Option<MemberPage>)> {
    read(&volume.conn(), volume.work_id, 1, Numbering::Store)
        .expect("reads the positions")
        .into_iter()
        .map(|position| (position.edition, position.slot, position.at))
        .collect()
}

/// The anchored read answers a note's page as stored, found or not (O240).
/// With B gone the note is stale at slot 4, past part1's three slots, so no
/// page derived from its slot could be the one answered.
#[test]
fn the_anchored_notes_read_answers_each_notes_stored_page() {
    let (volume, page) = on_part2s_second_page_then_without(|volume| volume.a.id);
    assert_eq!(
        notes_at(&volume, notes_anchored_in),
        vec![(1, false, Some(page))],
        "part2's second page, now slot 1"
    );

    let (volume, page) = on_part2s_second_page_then_without(|volume| volume.b.id);
    assert_eq!(
        notes_at(&volume, notes_anchored_in),
        vec![(4, true, Some(page))],
        "stale at its stored slot, its page as stored"
    );
}

/// The anchored read answers a position's page as stored, found or not
/// (O240). With B gone the position is clamped to part1's last slot (2),
/// whose own page is part1's, not the one answered.
#[test]
fn the_anchored_progress_read_answers_each_positions_stored_page() {
    let (volume, page) = on_part2s_second_page_then_without(|volume| volume.a.id);
    assert_eq!(
        positions_at(&volume, progress_anchored_in),
        vec![("raw".to_string(), 1, Some(page))],
        "part2's second page, now slot 1"
    );

    let (volume, page) = on_part2s_second_page_then_without(|volume| volume.b.id);
    assert_eq!(
        positions_at(&volume, progress_anchored_in),
        vec![("raw".to_string(), 2, Some(page))],
        "clamped to part1's last slot, its page as stored"
    );
}

/// The plain reads answer no `at` for the same rows: an export and every
/// other caller but serve read through them (O240).
#[test]
fn the_plain_reads_answer_no_page() {
    let (volume, _) = on_part2s_second_page_then_without(|volume| volume.a.id);
    assert_eq!(notes_at(&volume, notes_in), vec![(1, false, None)]);
    assert_eq!(
        positions_at(&volume, progress_in),
        vec![("raw".to_string(), 1, None)]
    );

    let (volume, _) = on_part2s_second_page_then_without(|volume| volume.b.id);
    assert_eq!(notes_at(&volume, notes_in), vec![(4, true, None)]);
    assert_eq!(
        positions_at(&volume, progress_in),
        vec![("raw".to_string(), 2, None)]
    );
}

// --- anchors past spares (copies spec §6) --------------------------------------

/// Work `T`, read rtl, with a spare on each of its two editions, the spare
/// rows set by SQL as a derive writes them. `raw` shows `aa` (10 pages, page 3
/// a spread, so page 7 is slot 8) then `xx` (4 pages: its page 1 is edition
/// page 11, slot 12), and holds `sp` (12 pages) and a second file of `xx`'s
/// bytes as its spares. `small` shows `bb` (6 pages, slots 0-5) and holds
/// `sq` (12 pages).
fn a_work_with_spares(conn: &Connection) -> i64 {
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{
          "raw":{"label":"R","members":[
            {"path":"raw/v01.cbz","sha256":"aa","pages":10},
            {"path":"raw/v01 extra.cbz","sha256":"xx","pages":4}],
            "spreads":[3]},
          "small":{"label":"S","members":[
            {"path":"small/v01.cbz","sha256":"bb","pages":6}]}},
        "hub":"raw","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    let work_id = crate::import::sidecar(conn, &doc, Path::new("/x/taiyaku.json")).expect("import");
    for (key, sha256, path, pages, how, ordinal) in [
        ("raw", "sp", "/x/raw/v01b.cbz", 12, "name", 0),
        ("raw", "xx", "/x/raw/again/v01 extra.cbz", 4, "bytes", 1),
        ("small", "sq", "/x/small/v01b.cbz", 12, "name", 0),
    ] {
        conn.execute(
            "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal)
             SELECT id, ?3, ?4, ?5, ?6, ?7 FROM edition WHERE work_id = ?1 AND key = ?2",
            params![work_id, key, sha256, path, pages, how, ordinal],
        )
        .expect("a spare");
    }
    work_id
}

/// Reader `user_id`'s position on edition `key`, stored at `slot` and anchored
/// on page `page` of `sha256`: a place written while that file showed.
fn a_place_on(
    conn: &Connection,
    (work_id, user_id): (i64, i64),
    key: &str,
    slot: u32,
    at: (&str, u32),
) {
    conn.execute(
        "INSERT OR IGNORE INTO user (id, name, password_hash, role)
         VALUES (?1, 'reader ' || ?1, '!', 'user')",
        [user_id],
    )
    .expect("the reader");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page)
         VALUES (?1, ?2, ?3, ?4, '2026-11-22 00:00:00', ?5, 0, ?6)",
        params![user_id, work_id, key, slot, at.0, at.1],
    )
    .expect("the place");
}

/// Reader `user_id`'s position on edition `key` as [`progress`] answers it,
/// and the page that slot shows in the store's layout.
fn opens(conn: &Connection, work_id: i64, user_id: i64, key: &str) -> (u32, Option<MemberPage>) {
    let slot = progress(conn, work_id, user_id)
        .expect("reads the positions")
        .into_iter()
        .find(|position| position.edition == key)
        .expect("a position on the edition")
        .slot;
    let (edition, reading) = crate::project::layout(conn, work_id, key)
        .expect("reads the layout")
        .expect("the edition");
    (slot, edition.member_page(slot, reading))
}

/// Copies spec §6: a place on a spare of its own edition opens that page number
/// of the shown copy, clamped; no other anchor moves, and each stored slot
/// differs from what a wrong reading gives. Reader 1 on `sp`'s page 7 in `raw`:
/// `aa`'s page 7, slot 8, not the stored 2; on `sq`'s page 9 in `small`, past
/// `bb`'s six pages: the last slot, 5, not the stored 1. Reader 2 on page 1 of
/// `xx`, a member and a spare alike: its own page, slot 12, not the edition's
/// page 1; on `sp`'s page 2 in `small`, a spare of `raw` only: the stored 4.
/// Reader 3 on the left half of `sp`'s page 3: that half of `aa`'s spread, 4.
#[test]
fn a_position_on_a_spare_opens_its_page_on_the_shown_copy() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    a_place_on(&conn, (work, 1), "raw", 2, ("sp", 7));
    a_place_on(&conn, (work, 1), "small", 1, ("sq", 9));
    a_place_on(&conn, (work, 2), "raw", 2, ("xx", 1));
    a_place_on(&conn, (work, 2), "small", 4, ("sp", 2));
    a_place_on(&conn, (work, 3), "raw", 0, ("sp", 3));
    conn.execute("UPDATE progress SET at_half = 'left' WHERE user_id = 3", [])
        .expect("on the left half of the spare's page 3");

    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (8, Some(an_anchor("aa", 0, 7, None))),
        "the spare's page 7: the shown copy's page 7"
    );
    assert_eq!(
        opens(&conn, work, 1, "small"),
        (5, Some(an_anchor("bb", 0, 5, None))),
        "the spare's page 9, past the shown copy's end: its last page"
    );
    assert_eq!(
        opens(&conn, work, 2, "raw"),
        (12, Some(an_anchor("xx", 0, 1, None))),
        "a member's page whose bytes are also a spare: that member's own page"
    );
    assert_eq!(
        opens(&conn, work, 2, "small"),
        (4, Some(an_anchor("bb", 0, 4, None))),
        "another edition's spare: the stored slot"
    );
    assert_eq!(
        opens(&conn, work, 3, "raw"),
        (4, Some(an_anchor("aa", 0, 3, Some(Half::Left)))),
        "a half of the spare's page: that half of the shown copy's spread"
    );
}

/// Copies spec §6: a place on a spare's page past the shown copy's first file
/// opens that page of its second, the first of that file's bytes in the
/// edition: reader 4 on `sp`'s page 11 in `raw` opens `xx`'s page 1, slot
/// 12, not the stored 2.
#[test]
fn a_position_on_a_spares_page_past_the_first_member_opens_the_next_members_page() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    a_place_on(&conn, (work, 4), "raw", 2, ("sp", 11));

    assert_eq!(
        opens(&conn, work, 4, "raw"),
        (12, Some(an_anchor("xx", 0, 1, None))),
        "the spare's page 11: page 1 of the shown copy's second file"
    );
    conn.execute("UPDATE spare SET copy_chapter = 1 WHERE sha256 = 'sp'", [])
        .expect("the spare is a chapter filed under the volume");
    assert_eq!(
        opens(&conn, work, 4, "raw"),
        (12, Some(an_anchor("xx", 0, 1, None))),
        "a chapter filed under the volume still opens across its parts"
    );
}

#[test]
fn a_position_on_a_chapter_spare_clamps_before_the_next_chapter() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    conn.execute(
        "UPDATE member SET copy_chapter = 1 WHERE sha256 IN ('aa', 'xx')",
        [],
    )
    .expect("raw shows two chapters");
    conn.execute("UPDATE spare SET copy_chapter = 1 WHERE sha256 = 'sp'", [])
        .expect("sp is a chapter copy filed under aa");
    a_place_on(&conn, (work, 4), "raw", 2, ("sp", 11));

    assert_eq!(
        opens(&conn, work, 4, "raw"),
        (10, Some(an_anchor("aa", 0, 9, None))),
        "the spare's page 11 stops at aa's last page"
    );
    assert_eq!(
        progress_anchored_in(&conn, work, 4, Numbering::Store).expect("reads the place")[0].at,
        Some(an_anchor("sp", 0, 11, None))
    );

    let mut doc = crate::project::sidecar(&conn, work).expect("reads the reader's layout");
    let raw = doc.editions.get_mut("raw").expect("raw");
    raw.members.swap(0, 1);
    raw.spreads.clear();
    let position = &progress_anchored_in(&conn, work, 4, Numbering::Document(&doc))
        .expect("reads the place")[0];
    assert_eq!(
        (position.slot, position.at.clone()),
        (13, Some(an_anchor("sp", 0, 11, None))),
        "the document's earlier chapter does not change which chapter the spare opens"
    );
}

/// Copies spec §6: a note on a spare's page stays at its stored slot, `stale`,
/// as a note never moves to a page it was not written on. On `sp`'s page 7,
/// stored at slot 2, where a position opens slot 8.
#[test]
fn a_note_on_a_spares_page_is_stale_at_its_slot() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    hold_notes(&conn, work, vec![a_raw_note("on-sp", 2)]);
    conn.execute(
        "UPDATE note SET at_sha256 = 'sp', at_nth = 0, at_page = 7, at_half = NULL
          WHERE id = 'on-sp'",
        [],
    )
    .expect("anchors the note on the spare's page 7");

    assert_eq!(
        note_slots(&conn, work),
        vec![on("on-sp", "raw", 2, true)],
        "its stored slot, stale"
    );
}

/// [`a_work_with_spares`]' `raw` with a copy shown as an edition of its own,
/// the rows set by SQL as a derive with the copies switch on writes them:
/// `raw-2`, a copy of `raw`, shows `cc` (12 pages) and holds `cs` (12 pages)
/// as its spare.
fn a_copy_edition_of_raw(conn: &Connection, work_id: i64) {
    conn.execute(
        "INSERT INTO edition (work_id, key, label, copy_of) VALUES (?1, 'raw-2', 'R', 'raw')",
        [work_id],
    )
    .expect("the copy's edition");
    let edition = conn.last_insert_rowid();
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages)
         VALUES (?1, 0, '/x/raw/v01c.cbz', 'cc', 12)",
        [edition],
    )
    .expect("its member");
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal)
         VALUES (?1, 'cs', '/x/raw/v01d.cbz', 12, 'name', 0)",
        [edition],
    )
    .expect("its spare");
}

/// Copies spec §6 with each copy an edition (§5): a place on a page of a copy
/// shown as an edition of its own opens that page number of the edition it
/// copies, as while the copy is its spare. Reader 1 on `raw`, at page 7 of
/// `cc`, `raw-2`'s member: `aa`'s page 7, slot 8, not the stored 2 nor the
/// last slot. Reader 2 on `raw`, at page 9 of `cs`, `raw-2`'s spare: slot 10.
/// Reader 3 on `small`, at `cc`'s page 2: `raw-2` is no copy of `small`, so
/// the stored 4. Reader 4 on `raw-2`, at page 7 of `aa`, which it copies: a
/// row on a key whose file went to another keeps its slot (§5), the stored 3.
#[test]
fn a_position_on_a_copy_editions_page_opens_its_page_on_the_edition_it_copies() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    a_copy_edition_of_raw(&conn, work);
    a_place_on(&conn, (work, 1), "raw", 2, ("cc", 7));
    a_place_on(&conn, (work, 2), "raw", 2, ("cs", 9));
    a_place_on(&conn, (work, 3), "small", 4, ("cc", 2));
    a_place_on(&conn, (work, 4), "raw-2", 3, ("aa", 7));

    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (8, Some(an_anchor("aa", 0, 7, None))),
        "the copy edition's page 7: the shown copy's page 7"
    );
    assert_eq!(
        opens(&conn, work, 2, "raw"),
        (10, Some(an_anchor("aa", 0, 9, None))),
        "its spare's page 9: the shown copy's page 9"
    );
    assert_eq!(
        opens(&conn, work, 3, "small"),
        (4, Some(an_anchor("bb", 0, 4, None))),
        "a copy of another edition: the stored slot"
    );
    assert_eq!(
        opens(&conn, work, 4, "raw-2"),
        (3, Some(an_anchor("cc", 0, 3, None))),
        "the copied edition's own member, read from its copy: the stored slot"
    );
}

/// A copy made an edition of its own costs no place: `sp`, a spare of `raw`
/// with reader 1 on its page 7, becomes the member of `raw-2`, a copy of
/// `raw`, as the copies switch makes it, and the place still resolves, so a
/// removal's count of the places it lost ([`resolving`]) does not take the
/// switch for a loss. A note there is stale at its slot before and after.
#[test]
fn a_spare_made_an_edition_of_its_own_loses_no_place() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    a_place_on(&conn, (work, 1), "raw", 2, ("sp", 7));
    hold_notes(&conn, work, vec![a_raw_note("on-sp", 2)]);
    conn.execute(
        "UPDATE note SET at_sha256 = 'sp', at_nth = 0, at_page = 7, at_half = NULL
          WHERE id = 'on-sp'",
        [],
    )
    .expect("anchors the note on the spare's page 7");
    let before = resolving(&conn).expect("reads what resolves");
    assert_eq!(
        (
            opens(&conn, work, 1, "raw").0,
            note_slots(&conn, work),
            before.positions.values().collect::<Vec<_>>(),
        ),
        (8, vec![on("on-sp", "raw", 2, true)], vec![&true]),
        "the fixture: on a spare, the place opens page 7 and resolves"
    );

    conn.execute_batch(
        "DELETE FROM spare WHERE sha256 = 'sp';
         INSERT INTO edition (work_id, key, label, copy_of)
           SELECT work_id, 'raw-2', 'R', 'raw' FROM edition WHERE key = 'raw';
         INSERT INTO member (edition_id, ordinal, path, sha256, pages)
           SELECT id, 0, '/x/raw/v01b.cbz', 'sp', 12 FROM edition WHERE key = 'raw-2';",
    )
    .expect("the spare becomes raw-2's member");

    let after = resolving(&conn).expect("reads what resolves");
    assert_eq!(
        (
            opens(&conn, work, 1, "raw"),
            note_slots(&conn, work),
            after.lost_since(&before),
        ),
        (
            (8, Some(an_anchor("aa", 0, 7, None))),
            vec![on("on-sp", "raw", 2, true)],
            (0, 0)
        ),
        "(the place, the note, the rows lost)"
    );
}

/// Copies spec §6: an undone pick sends the anchor back to its file. Reader 1
/// stands on page 4 of v01 (5 pages, shown by its pages). A pick of v01b (3
/// pages) makes v01 a spare, so the place opens v01b's last page, page 2. Once
/// the pick is undone v01 shows again and the place opens its own page 4,
/// slot 4, where an anchor rewritten onto v01b would open slot 2. The stored
/// anchor never moves.
#[test]
fn an_undone_pick_sends_the_anchor_back() {
    let dir = crate::tests::tempdir("state-undone-pick");
    let foo = dir.path().join("Foo");
    crate::scan::tests::write_archive(&foo.join("Foo v01.cbz"), 5);
    crate::scan::tests::write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let root = crate::scan::add_root(&conn, dir.path()).expect("adds the directory");
    crate::scan::scan_root(&conn, &root).expect("walks it");
    crate::derive::derive(&conn).expect("derives");
    let digest = |rel_path: &str| -> String {
        conn.query_row(
            "SELECT sha256 FROM scan_entry WHERE rel_path = ?1",
            [rel_path],
            |r| r.get(0),
        )
        .unwrap_or_else(|e| panic!("{rel_path} is hashed: {e}"))
    };
    let (v01, v01b) = (digest("Foo/Foo v01.cbz"), digest("Foo/Foo v01b.cbz"));
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work");
    a_place_on(&conn, (work, 1), "raw", 4, (&v01, 4));
    let stored = |conn: &Connection| -> (String, u32) {
        conn.query_row(
            "SELECT at_sha256, at_page FROM progress WHERE user_id = 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the place")
    };
    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (4, Some(an_anchor(&v01, 0, 4, None))),
        "the fixture: v01 shows, and the place is its page 4"
    );

    crate::copies::put_pick(&conn, &v01b, None, &[]).expect("picks v01b");
    crate::derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (2, Some(an_anchor(&v01b, 0, 2, None))),
        "v01 a spare: v01b's last page"
    );
    assert_eq!(stored(&conn), (v01.clone(), 4), "the anchor stays on v01");

    assert_eq!(
        crate::copies::drop_pick(&conn, &v01b),
        Ok(true),
        "undoes the pick"
    );
    crate::derive::derive(&conn).expect("derives the automatic pick");

    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (4, Some(an_anchor(&v01, 0, 4, None))),
        "v01 shows again: its own page 4"
    );
    assert_eq!(stored(&conn), (v01, 4), "never rewritten");
}

/// `Foo/<name>` under `dir`, of `pages` pages each.
fn foo_files(dir: &Path, files: &[(&str, usize)]) {
    for (name, pages) in files {
        crate::scan::tests::write_archive(&dir.join("Foo").join(name), *pages);
    }
}

/// The digest the walk stored for `rel_path`.
fn walked_digest(conn: &Connection, rel_path: &str) -> String {
    conn.query_row(
        "SELECT sha256 FROM scan_entry WHERE rel_path = ?1",
        [rel_path],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("{rel_path} is hashed: {e}"))
}

/// The one work in the store.
fn the_work(conn: &Connection) -> i64 {
    conn.query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work")
}

/// The parts `Foo v03 part1.cbz` and `Foo v03 part2.cbz` (3 pages each)
/// derived as volume 3's one copy, and reader 1 on part2's page 1: the copy's
/// page 4, slot 4. Answers the work.
fn on_part2s_first_page(conn: &Connection) -> i64 {
    crate::derive::derive(conn).expect("derives the parts");
    let work = the_work(conn);
    let part2 = walked_digest(conn, "Foo/Foo v03 part2.cbz");
    a_place_on(conn, (work, 1), "raw", 4, (&part2, 1));
    assert_eq!(
        opens(conn, work, 1, "raw"),
        (4, Some(an_anchor(&part2, 0, 1, None))),
        "the fixture: the parts show, and the place is part2's page 1"
    );
    work
}

/// `Foo v03.cbz` (7 pages) arrives after the place, and shows by its pages.
fn a_better_copy(conn: &Connection, dir: &Path, root: &crate::scan::Root) -> i64 {
    foo_files(dir, &[("Foo v03 part1.cbz", 3), ("Foo v03 part2.cbz", 3)]);
    crate::scan::scan_root(conn, root).expect("walks the parts");
    let work = on_part2s_first_page(conn);
    foo_files(dir, &[("Foo v03.cbz", 7)]);
    crate::scan::scan_root(conn, root).expect("walks v03");
    crate::derive::derive(conn).expect("derives v03");
    work
}

/// `Foo v03.cbz` (5 pages) stands beside the parts, which show by their
/// pages until an admin picks it.
fn a_pick_of_the_whole_file(conn: &Connection, dir: &Path, root: &crate::scan::Root) -> i64 {
    foo_files(
        dir,
        &[
            ("Foo v03 part1.cbz", 3),
            ("Foo v03 part2.cbz", 3),
            ("Foo v03.cbz", 5),
        ],
    );
    crate::scan::scan_root(conn, root).expect("walks the three files");
    let work = on_part2s_first_page(conn);
    let v03 = walked_digest(conn, "Foo/Foo v03.cbz");
    crate::copies::put_pick(conn, &v03, None, &[]).expect("picks v03");
    crate::derive::derive(conn).expect("derives the pick");
    work
}

/// The library shows each copy as an edition, and `Foo v03.cbz` (7 pages)
/// arrives: it shows as `raw`, and the parts are `raw-2`'s members.
fn the_copies_switch_on(conn: &Connection, dir: &Path, root: &crate::scan::Root) -> i64 {
    the_switch_on_beside(conn, dir, root, false)
}

/// As [`the_copies_switch_on`], with part2's bytes again beside it, its spare
/// in `raw-2`, named to follow part2 in walk order.
fn the_copies_switch_on_beside_part2s_bytes(
    conn: &Connection,
    dir: &Path,
    root: &crate::scan::Root,
) -> i64 {
    the_switch_on_beside(conn, dir, root, true)
}

fn the_switch_on_beside(
    conn: &Connection,
    dir: &Path,
    root: &crate::scan::Root,
    bytes_again: bool,
) -> i64 {
    foo_files(dir, &[("Foo v03 part1.cbz", 3), ("Foo v03 part2.cbz", 3)]);
    crate::scan::scan_root(conn, root).expect("walks the parts");
    let work = on_part2s_first_page(conn);
    let library = *root.libraries.first().expect("a directory is in a library");
    crate::libraries::set_each_copy_an_edition(conn, library, true).expect("switches it on");
    foo_files(dir, &[("Foo v03.cbz", 7)]);
    if bytes_again {
        let part2 = dir.join("Foo").join("Foo v03 part2.cbz");
        crate::scan::tests::write_archive_labelled(
            &dir.join("Foo").join("Foo v03 part2b.cbz"),
            3,
            "jpg",
            &part2.to_string_lossy(),
        );
    }
    crate::scan::scan_root(conn, root).expect("walks v03");
    crate::derive::derive(conn).expect("derives v03");
    let copy: Vec<(String, String, bool)> = conn
        .prepare(
            "SELECT e.key, m.path, 0 FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.copy_of = 'raw'
             UNION ALL
             SELECT e.key, s.path, 1 FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE e.copy_of = 'raw'
             ORDER BY 3, 2",
        )
        .and_then(|mut s| {
            s.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads raw-2");
    let named: Vec<(&str, String, bool)> = copy
        .iter()
        .map(|(key, path, spare)| {
            let name = path.rsplit('/').next().unwrap_or_default().to_owned();
            (key.as_str(), name, *spare)
        })
        .collect();
    let mut expected = vec![
        ("raw-2", "Foo v03 part1.cbz".to_owned(), false),
        ("raw-2", "Foo v03 part2.cbz".to_owned(), false),
    ];
    if bytes_again {
        expected.push(("raw-2", "Foo v03 part2b.cbz".to_owned(), true));
    }
    assert_eq!(named, expected, "the fixture: the parts are raw-2's");
    work
}

/// A store from before copies: `Foo v03.cbz` (7 pages) and the parts
/// stitched into one edition of three members, and reader 1 on part2's page 1,
/// slot 11. The first derive after the upgrade shows v03 and files the
/// parts as its spares.
fn the_first_derive_after_the_upgrade(
    conn: &Connection,
    dir: &Path,
    root: &crate::scan::Root,
) -> i64 {
    foo_files(
        dir,
        &[
            ("Foo v03 part1.cbz", 3),
            ("Foo v03 part2.cbz", 3),
            ("Foo v03.cbz", 7),
        ],
    );
    crate::scan::scan_root(conn, root).expect("walks the three files");
    crate::derive::derive(conn).expect("derives");
    let work = the_work(conn);
    conn.execute_batch(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1 + ordinal, path, sha256, pages, root_id FROM spare;
         DELETE FROM spare;
         UPDATE edition SET shown_by = NULL;",
    )
    .expect("stitches the parts in after v03");
    let stitched = crate::project::sidecar(conn, work).expect("projects the stitched work");
    conn.execute(
        "UPDATE work SET content_key = ?1 WHERE id = ?2",
        params![
            crate::identity::content_key(&stitched).expect("hashes it"),
            work
        ],
    )
    .expect("the key a stitched store hashed");
    let part2 = walked_digest(conn, "Foo/Foo v03 part2.cbz");
    a_place_on(conn, (work, 1), "raw", 11, (&part2, 1));
    assert_eq!(
        opens(conn, work, 1, "raw"),
        (11, Some(an_anchor(&part2, 0, 1, None))),
        "the fixture: stitched, the place is part2's page 1, slot 11"
    );
    crate::derive::derive(conn).expect("the first derive after the upgrade");
    work
}

/// Copies spec §6 for a copy of several files: a place on a file after the
/// first opens its page within the whole copy, the pages of the copy's files
/// before it added, through each route that makes the copy one its edition
/// does not show. Reader 1 stands on part2's page 1 of the parts
/// `Foo v03 part1.cbz` and `Foo v03 part2.cbz`: page 4 of their copy, which
/// opens page 4 of `Foo v03.cbz`, slot 4. Read as part2's own page 1 it opens
/// slot 1. Each work keeps its id, and a second derive writes nothing.
#[test]
fn a_place_on_a_later_file_of_a_copy_of_several_files_opens_its_page_in_the_copy() {
    type Route = fn(&Connection, &Path, &crate::scan::Root) -> i64;
    let cases: [(&str, Route); 5] = [
        ("a better copy", a_better_copy),
        ("a pick of the whole file", a_pick_of_the_whole_file),
        ("the copies switch on", the_copies_switch_on),
        (
            "the switch on beside part2's bytes",
            the_copies_switch_on_beside_part2s_bytes,
        ),
        (
            "the first derive after the upgrade",
            the_first_derive_after_the_upgrade,
        ),
    ];
    let (mut answers, mut expected) = (Vec::new(), Vec::new());
    for (at, (route, run)) in cases.into_iter().enumerate() {
        let dir = crate::tests::tempdir(&format!("state-parts-place-{at}"));
        let library = Library::open_in_memory().expect("library");
        let conn = library.conn();
        let root = crate::scan::add_root(&conn, dir.path()).expect("adds the directory");

        let work = run(&conn, dir.path(), &root);

        let shown: Vec<String> = conn
            .prepare(
                "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE e.key = 'raw' ORDER BY m.ordinal",
            )
            .and_then(|mut s| s.query_map([], |r| r.get(0))?.collect())
            .expect("reads raw");
        let v03 = walked_digest(&conn, "Foo/Foo v03.cbz");
        let (slot, page) = opens(&conn, work, 1, "raw");
        let kept = the_work(&conn) == work;
        let changes = conn.total_changes();
        crate::derive::derive(&conn).expect("derives again");
        answers.push((
            route,
            shown
                .iter()
                .map(|path| path.ends_with("Foo v03.cbz"))
                .collect::<Vec<_>>(),
            kept,
            slot,
            page,
            conn.total_changes() - changes,
        ));
        expected.push((
            route,
            vec![true],
            true,
            4,
            Some(an_anchor(&v03, 0, 4, None)),
            0,
        ));
    }

    assert_eq!(
        answers, expected,
        "(the route, v03 alone shows as raw, the work keeps its id, the slot, its page, \
         the rows a second derive changes)"
    );
}

/// The digests of each spare of each edition of a work, and of no other
/// work's: `d-c`, spared by two editions of work 7, is read once.
#[test]
fn spare_digests_are_each_spare_of_each_of_the_works_editions() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 'foo-1', 'Foo 1', 'rtl', 'raw'),
                (8, 'k8', 'foo-2', 'Foo 2', 'rtl', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (70, 7, 'raw', 'Raw'), (71, 7, 'en', 'English'), (80, 8, 'raw', 'Raw');
         INSERT INTO spare (edition_id, sha256, path, pages, how, pair_id, ordinal) VALUES
           (70, 'd-b', '/srv/raw/Foo v01b.cbz', 213, 'name', NULL, 0),
           (70, 'd-c', '/srv/raw/Foo v01c.cbz', 200, 'name', NULL, 1),
           (71, 'd-c', '/srv/en/Foo v01c.cbz', 200, 'bytes', NULL, 0),
           (71, 'd-e', '/srv/en/Foo v01 (1).cbz', 190, 'name', NULL, 1),
           (80, 'd-f', '/srv/raw/Foo v02b.cbz', 180, 'name', NULL, 0);",
    )
    .expect("seeds two works and their spares");

    assert_eq!(
        spare_digests_of(&conn, 7),
        Ok(BTreeSet::from([
            "d-b".to_owned(),
            "d-c".to_owned(),
            "d-e".to_owned()
        ])),
        "work 7's spares, and not work 8's"
    );
    assert_eq!(
        spare_digests_of(&conn, 9),
        Ok(BTreeSet::new()),
        "no work 9, so no spares"
    );
}

#[test]
fn copies_aside_picks_the_earliest_offset_and_prefers_a_chapter_match() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    conn.execute(
        "UPDATE member SET copy_chapter = 1 WHERE sha256 IN ('aa', 'xx')",
        [],
    )
    .expect("raw shows two chapters");
    for (sha256, path, ordinal, pages_before, copy_chapter) in [
        ("sp_early", "/x/raw/sp_early_a.cbz", 2, 0, None),
        ("sp_early", "/x/raw/sp_early_b.cbz", 3, 10, None),
        ("sp_chap", "/x/raw/sp_chap_a.cbz", 4, 0, None),
        ("sp_chap", "/x/raw/sp_chap_b.cbz", 5, 0, Some(1)),
    ] {
        conn.execute(
            "INSERT INTO spare (edition_id, sha256, path, pages, how, ordinal, pages_before, copy_chapter)
             SELECT id, ?2, ?3, 12, 'name', ?4, ?5, ?6 FROM edition WHERE work_id = ?1 AND key = 'raw'",
            params![work, sha256, path, ordinal, pages_before, copy_chapter],
        )
        .expect("inserts spare");
    }
    a_place_on(&conn, (work, 1), "raw", 2, ("sp_early", 1));
    a_place_on(&conn, (work, 2), "raw", 2, ("sp_chap", 11));

    let aside = copies_aside(&conn, work, "raw").expect("reads copies aside");
    let early = aside.get("sp_early").expect("sp_early entry");
    assert_eq!(
        (early.before, early.chapter.as_ref()),
        (0, None),
        "same digest at two offsets keeps the earliest offset"
    );
    let chap = aside.get("sp_chap").expect("sp_chap entry");
    assert_eq!(
        (chap.before, chap.chapter.as_ref()),
        (0, Some(&("aa".to_owned(), 0))),
        "at the same offset, a chapter-matched row wins over an unmatched one"
    );
    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (1, Some(an_anchor("aa", 0, 1, None))),
        "sp_early opens at offset 0 on aa, not offset 10 on xx"
    );
    assert_eq!(
        opens(&conn, work, 2, "raw"),
        (10, Some(an_anchor("aa", 0, 9, None))),
        "sp_chap clamps to aa's last page rather than spilling into xx"
    );
}

/// A chapter set apart that no stored link joins to a shown chapter opens the first
/// one, by the pages before it in its own edition, though another has its number:
/// the wrong page wherever it is a copy of a later chapter (O946). A number is no
/// link, as two shown chapters can each have the number of the other's copy.
#[test]
fn copies_aside_pairs_a_chapter_set_apart_without_a_link_with_the_first_shown() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work_with_spares(&conn);
    for (sha256, number) in [("aa", 1.0), ("xx", 2.0)] {
        conn.execute(
            "UPDATE member SET copy_chapter = 1, chapter_declared = ?2 WHERE sha256 = ?1",
            params![sha256, number],
        )
        .expect("a chapter of raw");
    }
    conn.execute(
        "INSERT INTO edition (work_id, key, label, copy_of) VALUES (?1, 'raw-2', 'R', 'raw')",
        [work],
    )
    .expect("a copy's own edition");
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, copy_chapter, chapter_declared)
         VALUES (?1, 0, '/x/own/cc.cbz', 'cc', 3, 1, 2.0)",
        [conn.last_insert_rowid()],
    )
    .expect("a chapter set apart");
    a_place_on(&conn, (work, 1), "raw", 11, ("cc", 1));

    assert_eq!(
        opens(&conn, work, 1, "raw"),
        (1, Some(an_anchor("aa", 0, 1, None)))
    );
}

#[test]
fn every_write_of_a_position_gives_it_a_new_id() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let at = |conn: &Connection| {
        crate::test_support::save_id(conn, 1, work, "raw-mono")
            .expect("a written position has an id")
    };
    let progress = Progress {
        edition: "raw-mono".into(),
        slot: 2,
    };
    put_progress_at(&conn, work, 1, &progress, None, Numbering::Store).unwrap();
    let mut ids = vec![at(&conn)];
    for _ in 0..2 {
        put_progress_in_order(
            &conn,
            library.progress_order(),
            Arrival::next(),
            work,
            1,
            &progress,
            Numbering::Store,
        )
        .unwrap();
        ids.push(at(&conn));
    }
    for (i, id) in ids.iter().enumerate() {
        assert!(
            id.len() == 32 && id.chars().all(|c| matches!(c, '0'..='9' | 'a'..='f')),
            "{id}"
        );
        assert!(!ids[..i].contains(id), "three writes, three ids: {ids:?}");
    }
}

fn a_save_id(id: &str) -> SaveId {
    SaveId::try_from(id.to_string()).expect("a valid save id")
}

/// The saves `ids` known on `raw-mono`, the edition [`a_work`] has.
fn knew(ids: &[&str]) -> Knew {
    let ids = ids.iter().map(|id| (*id).to_string()).collect();
    Knew::try_from(BTreeMap::from([("raw-mono".to_string(), ids)])).expect("valid ids")
}

fn on_raw_mono(slot: u32) -> Progress {
    Progress {
        edition: "raw-mono".into(),
        slot,
    }
}

/// Reader 1's `slot` on `raw-mono` as the save `id`, from a client that knew
/// the saves `known` there and is shown every position.
fn put_checked(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    work: i64,
    slot: u32,
    (id, known): (&str, &[&str]),
) -> Checked {
    put_checked_progress(
        conn,
        order,
        arrival,
        work,
        1,
        Put::Place(&on_raw_mono(slot)),
        Some(&a_save_id(id)),
        Some(&knew(known)),
        None,
        Numbering::Store,
        |tx| progress_anchored_in(tx, work, 1, Numbering::Store),
        |_, _| Ok(None),
    )
    .expect("a checked save is answered")
}

/// Every column of every position, as stored.
fn stored_rows(conn: &Connection) -> Vec<Vec<rusqlite::types::Value>> {
    let mut statement = conn
        .prepare("SELECT * FROM progress ORDER BY user_id, work_id, edition")
        .expect("prepares the read of every column");
    let columns = statement.column_count();
    statement
        .query_map([], |row| (0..columns).map(|i| row.get(i)).collect())
        .and_then(Iterator::collect)
        .expect("reads every column")
}

/// The answer is what the account was shown, not the rows: the slot shown here
/// is in no row. The refusal leaves no arrival either, so a save that arrived
/// before it is still written.
#[test]
fn a_refused_save_changes_nothing() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let order = library.progress_order();
    let end = EndObservation::Comic {
        at: an_anchor("deadbeef", 0, 299, None),
    };
    put_progress_at_with_end(
        &conn,
        work,
        1,
        &on_raw_mono(299),
        Some("2026-01-02 00:00:00"),
        Numbering::Store,
        Some(&end),
    )
    .expect("a finished position");
    conn.execute(
        "UPDATE progress SET completed_at = '2026-01-01', read_count = 3, save_id = 'w1'",
        [],
    )
    .expect("its reading history");
    let before = stored_rows(&conn);
    let mut shown = progress_anchored_in(&conn, work, 1, Numbering::Store).expect("positions");
    shown[0].slot = 7;
    let (earlier, refused) = (Arrival::next(), Arrival::next());

    let answer = put_checked_progress(
        &conn,
        order,
        refused,
        work,
        1,
        Put::Place(&on_raw_mono(12)),
        Some(&a_save_id("p1")),
        Some(&knew(&["w0"])),
        None,
        Numbering::Store,
        |_| Ok(shown.clone()),
        |_, _| panic!("a refused save's end must not be evaluated"),
    );

    assert_eq!(
        answer,
        Ok(Checked::Refused {
            positions: shown,
            cleared: None,
        })
    );
    assert_eq!(stored_rows(&conn), before);
    assert_eq!(
        put_in_order(&conn, order, earlier, (1, work), 4),
        Ok(Landed::Written)
    );
}

/// The position already stored is one the account is not shown, so the save
/// need not know it.
#[test]
fn a_checked_save_stores_its_id_and_its_evidence() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    put_progress(&conn, work, 1, &on_raw_mono(3)).expect("a position not shown");

    let answer = put_checked_progress(
        &conn,
        library.progress_order(),
        Arrival::next(),
        work,
        1,
        Put::Place(&on_raw_mono(299)),
        Some(&a_save_id("p1")),
        Some(&knew(&[])),
        None,
        Numbering::Store,
        |_| Ok(Vec::new()),
        |_, at| Ok(at.cloned().map(|at| EndObservation::Comic { at })),
    );

    assert_eq!(answer, Ok(Checked::Stored));
    let held = progress_anchored_in(&conn, work, 1, Numbering::Store).expect("positions");
    let end = EndObservation::Comic {
        at: an_anchor("deadbeef", 0, 299, None),
    };
    assert_eq!(held.len(), 1);
    assert_eq!(
        (held[0].slot, held[0].save.as_deref(), &held[0].end),
        (299, Some("p1"), &Some(end))
    );
}

/// Neither kind of retry writes or leaves an arrival, so a save that arrived
/// between the first send and the retry is still written.
#[test]
fn a_landed_retry_writes_nothing() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let order = library.progress_order();
    let [first, between, retry, same_page_retry] = [(); 4].map(|()| Arrival::next());
    assert_eq!(
        put_checked(&conn, order, first, work, 299, ("p1", &[])),
        Checked::Stored
    );
    conn.execute("UPDATE progress SET updated = '2026-01-02 00:00:00'", [])
        .expect("sets the time back");
    let before = stored_rows(&conn);
    let place = on_raw_mono(299);
    let at = an_anchor("deadbeef", 0, 299, None);

    for (arrival, put) in [
        (retry, Put::Place(&place)),
        (
            same_page_retry,
            Put::SamePage {
                edition: "raw-mono",
                at: &at,
            },
        ),
    ] {
        let answer = put_checked_progress(
            &conn,
            order,
            arrival,
            work,
            1,
            put,
            Some(&a_save_id("p1")),
            Some(&knew(&[])),
            None,
            Numbering::Store,
            |tx| progress_anchored_in(tx, work, 1, Numbering::Store),
            |_, _| panic!("a landed save's end must not be evaluated"),
        );
        assert_eq!(answer, Ok(Checked::Stored), "{put:?}");
        assert_eq!(stored_rows(&conn), before, "{put:?}");
    }

    assert_eq!(
        put_in_order(&conn, order, between, (1, work), 4),
        Ok(Landed::Written)
    );
}

/// The second save knew the first, so it replaces it even where it arrived
/// first; the first did not know the second, so it never does.
#[test]
fn a_readers_own_saves_end_at_the_newest_in_either_landing_order() {
    for (arrives_first, lands_first) in [("s1", "s1"), ("s1", "s2"), ("s2", "s1"), ("s2", "s2")] {
        let case = format!("{arrives_first} arrived first, {lands_first} landed first");
        let library = Library::open_in_memory().expect("library");
        let conn = library.conn();
        let work = a_work(&conn);
        let order = library.progress_order();
        let [w, earlier, later] = [(); 3].map(|()| Arrival::next());
        let (at_s1, at_s2) = if arrives_first == "s1" {
            (earlier, later)
        } else {
            (later, earlier)
        };
        let s1 = || put_checked(&conn, order, at_s1, work, 11, ("s1", &["w"]));
        let s2 = || put_checked(&conn, order, at_s2, work, 12, ("s2", &["w", "s1"]));
        let held = || progress_anchored_in(&conn, work, 1, Numbering::Store).expect("positions");
        assert_eq!(
            put_checked(&conn, order, w, work, 10, ("w", &[])),
            Checked::Stored
        );

        if lands_first == "s1" {
            assert_eq!(s1(), Checked::Stored, "{case}");
            assert_eq!(s2(), Checked::Stored, "{case}");
        } else {
            assert_eq!(s2(), Checked::Stored, "{case}");
            assert_eq!(
                s1(),
                Checked::Refused {
                    positions: held(),
                    cleared: None,
                },
                "{case}"
            );
        }

        let held = held();
        assert_eq!(held.len(), 1, "{case}");
        assert_eq!(
            (held[0].slot, held[0].save.as_deref()),
            (12, Some("s2")),
            "{case}"
        );
    }
}

/// A checked save may replace one that arrived after it. An unchecked save
/// that arrived between the two is still older than what was written.
#[test]
fn an_arrival_never_goes_back() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let order = library.progress_order();
    let [a, b, c] = [(); 3].map(|()| Arrival::next());

    assert_eq!(
        put_checked(&conn, order, c, work, 10, ("c", &[])),
        Checked::Stored
    );
    assert_eq!(
        put_checked(&conn, order, a, work, 11, ("a", &["c"])),
        Checked::Stored
    );

    assert_eq!(
        put_in_order(&conn, order, b, (1, work), 12),
        Ok(Landed::Superseded)
    );
    assert_eq!(held_slot(&conn, (1, work)), Some(11));
}

/// The row keeps its time, its history and its evidence. One that names
/// another page by now, or is gone, refuses the save and takes no arrival. The
/// same page in another reader's row or another work's is not touched, and a
/// save that sends no id still gives the row a new one.
#[test]
fn the_same_page_takes_only_the_id() {
    use rusqlite::types::Value;

    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    conn.execute(
        "INSERT INTO work (content_key, slug, title, reading, hub)
         SELECT 'second-content', 'second-work', 'Second', reading, hub FROM work",
        [],
    )
    .expect("a second work");
    let second = conn.last_insert_rowid();
    let order = library.progress_order();
    for place in [(work, 1), (work, 2), (second, 1)] {
        a_place_on(&conn, place, "raw-mono", 7, ("gone", 3));
    }
    conn.execute(
        r#"UPDATE progress SET completed_at = '2026-01-01', read_count = 3, save_id = 'w1',
             end_observation = '{"kind":"comic","at":{"sha256":"gone","nth":0,"page":3}}'
           WHERE user_id = 1 AND work_id = ?1"#,
        [work],
    )
    .expect("its id, history and evidence");
    let before = stored_rows(&conn);
    let shown = progress_anchored_in(&conn, work, 1, Numbering::Store).expect("positions");
    let [earlier, same, unnamed, between, refused] = [(); 5].map(|()| Arrival::next());
    let put = |arrival, edition, at: &MemberPage, save: Option<&SaveId>| {
        put_checked_progress(
            &conn,
            order,
            arrival,
            work,
            1,
            Put::SamePage { edition, at },
            save,
            Some(&knew(&["w1", "p1"])),
            None,
            Numbering::Store,
            |tx| progress_anchored_in(tx, work, 1, Numbering::Store),
            |_, _| panic!("a page on no slot has no end to evaluate"),
        )
        .expect("a checked save is answered")
    };
    let p1 = a_save_id("p1");

    for (edition, at) in [
        ("raw-mono", an_anchor("other", 0, 3, None)),
        ("raw-mono", an_anchor("gone", 1, 3, None)),
        ("raw-mono", an_anchor("gone", 0, 4, None)),
        ("raw-mono", an_anchor("gone", 0, 3, Some(Half::Left))),
        ("en", an_anchor("gone", 0, 3, None)),
    ] {
        assert_eq!(
            put(refused, edition, &at, Some(&p1)),
            Checked::Refused {
                positions: shown.clone(),
                cleared: None,
            },
            "{edition} {at:?}"
        );
        assert_eq!(stored_rows(&conn), before, "{edition} {at:?}");
    }

    let at = an_anchor("gone", 0, 3, None);
    assert_eq!(put(same, "raw-mono", &at, Some(&p1)), Checked::Stored);
    let mut renamed = before;
    for value in renamed.iter_mut().flatten() {
        if *value == Value::Text("w1".into()) {
            *value = Value::Text("p1".into());
        }
    }
    assert_eq!(stored_rows(&conn), renamed);

    assert_eq!(put(unnamed, "raw-mono", &at, None), Checked::Stored);
    let id = crate::test_support::save_id(&conn, 1, work, "raw-mono");
    assert!(id.as_deref().is_some_and(|id| id != "p1"), "{id:?}");
    assert_eq!(
        put_in_order(&conn, order, earlier, (1, work), 4),
        Ok(Landed::Superseded)
    );
    assert_eq!(
        put_in_order(&conn, order, between, (1, work), 4),
        Ok(Landed::Written)
    );
}

/// Reader 1's `put` as the save `id`, from a client that sent no list and is
/// shown every position.
fn put_unlisted(
    conn: &Connection,
    order: &ProgressOrder,
    arrival: Arrival,
    work: i64,
    put: Put<'_>,
    id: &str,
) -> Checked {
    put_checked_progress(
        conn,
        order,
        arrival,
        work,
        1,
        put,
        Some(&a_save_id(id)),
        None,
        None,
        Numbering::Store,
        |tx| progress_anchored_in(tx, work, 1, Numbering::Store),
        |_, _| Ok(None),
    )
    .expect("a save that sent its id is answered")
}

/// A 204 would tell the finish's client that the finish is stored. Whether the
/// turn that landed first is another device's or the reader's own shows in the
/// id the client is answered.
#[test]
fn a_finish_without_a_list_is_refused_where_a_later_save_stands() {
    for (later, known) in [("t1", ["w1"].as_slice()), ("p2", &["w1", "f1"])] {
        let library = Library::open_in_memory().expect("library");
        let conn = library.conn();
        let work = a_work(&conn);
        let order = library.progress_order();
        let [w, finish, turn] = [(); 3].map(|()| Arrival::next());
        assert_eq!(
            put_checked(&conn, order, w, work, 10, ("w1", &[])),
            Checked::Stored
        );
        assert_eq!(
            put_checked(&conn, order, turn, work, 12, (later, known)),
            Checked::Stored
        );
        conn.execute("UPDATE progress SET updated = '2026-01-02 00:00:00'", [])
            .expect("sets the time back");
        let before = stored_rows(&conn);

        let place = on_raw_mono(299);
        let answer = put_unlisted(&conn, order, finish, work, Put::Place(&place), "f1");

        let Checked::Refused { positions, .. } = answer else {
            panic!("{later}: the finish was answered as stored");
        };
        assert_eq!(positions.len(), 1, "{later}");
        assert_eq!(
            (positions[0].slot, positions[0].save.as_deref()),
            (12, Some(later))
        );
        assert_eq!(stored_rows(&conn), before, "{later}");
    }
}

/// Written again, the finish would take the time of its retry and go ahead of
/// the turn made since in another edition, where the reader is.
#[test]
fn a_landed_retry_without_a_list_writes_nothing() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let order = library.progress_order();
    let [first, overtaken, turn, retry] = [(); 4].map(|()| Arrival::next());
    let place = on_raw_mono(299);
    let finish = |arrival| put_unlisted(&conn, order, arrival, work, Put::Place(&place), "f1");
    assert_eq!(finish(first), Checked::Stored);
    let en = Progress {
        edition: "en".into(),
        slot: 3,
    };
    assert_eq!(
        put_progress_in_order(&conn, order, turn, work, 1, &en, Numbering::Store),
        Ok(Landed::Written)
    );
    conn.execute_batch(
        "UPDATE progress SET updated = '2026-01-01 00:00:00' WHERE edition = 'raw-mono';
         UPDATE progress SET updated = '2026-01-02 00:00:00' WHERE edition = 'en';",
    )
    .expect("sets the times back");
    let before = stored_rows(&conn);

    for (case, arrival) in [("overtaken", overtaken), ("the newest arrival", retry)] {
        assert_eq!(finish(arrival), Checked::Stored, "{case}");
        assert_eq!(stored_rows(&conn), before, "{case}");
    }
}

/// The client knew nothing of the stored place. The row takes the id and keeps
/// the rest, unless a later save stands or it names another page by now.
#[test]
fn a_lost_page_takes_the_id_of_a_save_without_a_list() {
    use rusqlite::types::Value;

    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let order = library.progress_order();
    a_place_on(&conn, (work, 1), "raw-mono", 7, ("gone", 3));
    conn.execute(
        "UPDATE progress SET completed_at = '2026-01-01', read_count = 3, save_id = 'w1'",
        [],
    )
    .expect("its id and history");
    let mut rows = stored_rows(&conn);
    let [overtaken, first, moved] = [(); 3].map(|()| Arrival::next());
    let put = |arrival, page, id| {
        let at = an_anchor("gone", 0, page, None);
        let edition = "raw-mono";
        put_unlisted(
            &conn,
            order,
            arrival,
            work,
            Put::SamePage { edition, at: &at },
            id,
        )
    };

    assert_eq!(put(first, 3, "f1"), Checked::Stored);
    for value in rows.iter_mut().flatten() {
        if *value == Value::Text("w1".into()) {
            *value = Value::Text("f1".into());
        }
    }
    assert_eq!(stored_rows(&conn), rows);

    let shown = progress_anchored_in(&conn, work, 1, Numbering::Store).expect("positions");
    for (case, arrival, page) in [("overtaken", overtaken, 3), ("another page", moved, 4)] {
        assert_eq!(
            put(arrival, page, "f2"),
            Checked::Refused {
                positions: shown.clone(),
                cleared: None,
            },
            "{case}"
        );
        assert_eq!(stored_rows(&conn), rows, "{case}");
    }
}

#[test]
fn checked_progress_enforces_and_preserves_progress_clear() {
    let library = Library::open_in_memory().expect("library");
    let conn = library.conn();
    let work = a_work(&conn);
    let order = library.progress_order();
    conn.execute(
        "INSERT INTO progress_clear (user_id, work_id, clear_id) VALUES (1, ?1, 'c2')",
        [work],
    )
    .expect("plants clear id");
    let c1 = KnewClear::Known(a_save_id("c1"));
    let c2 = KnewClear::Known(a_save_id("c2"));
    let send = |id: &str, listed: Option<&[&str]>, knew_clear: Option<&KnewClear>| {
        let knew_val = listed.map(knew);
        put_checked_progress(
            &conn,
            order,
            Arrival::next(),
            work,
            1,
            Put::Place(&on_raw_mono(5)),
            Some(&a_save_id(id)),
            knew_val.as_ref(),
            knew_clear,
            Numbering::Store,
            |tx| progress_anchored_in(tx, work, 1, Numbering::Store),
            |_, _| Ok(None),
        )
        .expect("answers checked save")
    };

    for (label, listed, knew_clear) in [
        ("listed null", Some([].as_slice()), Some(&KnewClear::None)),
        ("listed stale", Some([].as_slice()), Some(&c1)),
        ("unlisted null", None, Some(&KnewClear::None)),
        ("unlisted stale", None, Some(&c1)),
    ] {
        assert_eq!(
            send("p1", listed, knew_clear),
            Checked::Refused {
                positions: vec![],
                cleared: Some("c2".into()),
            },
            "{label}"
        );
    }

    assert_eq!(send("p2", Some(&[]), None), Checked::Stored);
    assert_eq!(
        progress_clear_in(&conn, work, 1).unwrap().as_deref(),
        Some("c2"),
        "writing progress keeps progress_clear"
    );

    assert_eq!(send("p3", None, Some(&c2)), Checked::Stored);
    assert_eq!(
        progress_clear_in(&conn, work, 1).unwrap().as_deref(),
        Some("c2"),
        "matching clear write keeps progress_clear"
    );

    let shown = progress_anchored_in(&conn, work, 1, Numbering::Store).expect("positions");
    assert_eq!(
        send("p4", None, Some(&KnewClear::None)),
        Checked::Refused {
            positions: shown,
            cleared: Some("c2".into()),
        },
        "unlisted save without clear is still refused after a post-clear reread"
    );
}
