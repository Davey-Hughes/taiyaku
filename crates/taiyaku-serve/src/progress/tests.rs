use super::*;

/// A fresh in-memory library, good for nothing but bridging the fixture
/// `Work` this module's tests build. `test_support::library()` is the same
/// helper `ServeState` fixtures use; called directly here since these tests
/// exercise `progress::load`/`store` without a router.
fn library() -> Library {
    taiyaku_library::Library::open_in_memory().expect("in-memory library")
}

#[test]
fn comic_end_evidence_requires_the_terminal_slot_in_the_response_view() {
    let tmp = crate::test_support::Fixture::new("progress-response-end");
    let doc = crate::test_support::work(&tmp).sidecar();
    let edition = &doc.editions["raw"];
    let last = u32::try_from(edition.slots(doc.work.reading).len() - 1).unwrap();
    let at = edition.member_page(last, doc.work.reading).unwrap();
    let position = Position {
        edition: "raw".into(),
        slot: last,
        updated: String::new(),
        at: Some(at.clone()),
        save: None,
        end: Some(EndObservation::Comic { at: at.clone() }),
    };
    let original = View::build(doc.clone(), None).unwrap();
    assert_eq!(
        observation_sent(&position, &original, last, Some(&at)),
        position.end
    );

    let mut appended = (*doc).clone();
    let edition = appended.editions.get_mut("raw").unwrap();
    let extra = edition.members[0].clone();
    edition.members.push(extra);
    let view = View::build(std::sync::Arc::new(appended), None).unwrap();
    assert_eq!(
        view.sidecar().editions["raw"].slot_of(&at, doc.work.reading),
        Some(SlotOf::Exact(last))
    );
    assert_eq!(observation_sent(&position, &view, last, Some(&at)), None);
}

#[test]
fn comic_end_evidence_requires_an_exact_half_instead_of_its_whole_page() {
    let tmp = crate::test_support::Fixture::new("progress-response-half");
    let doc = crate::test_support::work(&tmp).sidecar();
    let reading = doc.work.reading;
    let last = u32::try_from(doc.editions["raw"].slots(reading).len() - 1).unwrap();
    let whole = doc.editions["raw"].member_page(last, reading).unwrap();
    let mut split = (*doc).clone();
    let edition = split.editions.get_mut("raw").unwrap();
    edition.spreads.push(last);
    let half = edition.member_page(last + 1, reading).unwrap();
    let position = Position {
        edition: "raw".into(),
        slot: last + 1,
        updated: String::new(),
        at: Some(half.clone()),
        save: None,
        end: Some(EndObservation::Comic { at: half.clone() }),
    };
    let split = View::build(std::sync::Arc::new(split), None).unwrap();
    assert_eq!(
        observation_sent(&position, &split, last + 1, Some(&half)),
        position.end
    );

    assert_eq!(
        doc.editions["raw"].slot_of(&half, reading),
        Some(SlotOf::PageOnly(last))
    );
    let view = View::build(doc, None).unwrap();
    assert_eq!(observation_sent(&position, &view, last, Some(&whole)), None);
}

#[test]
fn epub_end_evidence_requires_the_response_members_revision() {
    let doc = taiyaku_core::Sidecar::from_json(
        r#"{
          "taiyaku": 1,
          "work": { "title": "T", "reading": "ltr" },
          "editions": {
            "en": { "label": "English", "members": [
              { "path": "book.epub", "sha256": "archive", "pages": 2 }
            ], "spreads": [] }
          },
          "hub": "en",
          "alignments": []
        }"#,
    )
    .unwrap();
    let view = View::build(std::sync::Arc::new(doc), None).unwrap();
    let mut position = Position {
        edition: "en".into(),
        slot: 0,
        updated: String::new(),
        at: None,
        save: None,
        end: Some(EndObservation::Epub {
            revision: "epub-v1:archive:2".into(),
        }),
    };
    assert_eq!(observation_sent(&position, &view, 0, None), position.end);
    position.end = Some(EndObservation::Epub {
        revision: "epub-v1:different-archive:2".into(),
    });
    assert_eq!(observation_sent(&position, &view, 0, None), None);
}

/// The bodies of `docs/contracts/position-saves.json`: the one a client sends
/// is read whole, and each answer is what is sent for the positions it holds.
#[test]
fn the_contracts_bodies_are_read_and_sent() {
    let contract: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../docs/contracts/position-saves.json"
    ))
    .expect("the contract parses");
    let wire = &contract["wire"];

    let put: Body = serde_json::from_value(wire["put"].clone()).expect("a save's body");
    assert_eq!((put.edition.as_str(), put.slot), ("en", 11));
    assert_eq!(put.save.as_ref().map(SaveId::as_str), Some("p1"));
    assert_eq!(put.knew_clear, None);
    let knew = put.knew.expect("the ids the client knew");
    assert!(knew.has("en", "w1") && knew.has("raw", "r1"), "{knew:?}");

    let put_with_clear: Body =
        serde_json::from_value(wire["putWithClear"].clone()).expect("a save with knew_clear");
    assert_eq!(
        put_with_clear.knew_clear,
        Some(KnewClear::Known(
            SaveId::try_from("c1".to_string()).unwrap()
        ))
    );

    let put_null_clear: Body =
        serde_json::from_value(wire["putNullClear"].clone()).expect("a save with null knew_clear");
    assert_eq!(put_null_clear.knew_clear, Some(KnewClear::None));

    for answer in ["get", "refusedEmpty", "getClearedEmpty"] {
        let positions: Vec<Position> =
            serde_json::from_value(wire[answer]["positions"].clone()).expect("positions");
        let cleared = wire[answer]["cleared"].as_str();
        assert_eq!(body_sent(&positions, cleared), wire[answer], "{answer}");
    }
}

/// A work with nothing recorded must be distinguishable from one recorded
/// at slot 0 — "never opened" and "on the first page" are different, and a
/// reader that conflates them reopens at the cover forever.
#[test]
fn absent_progress_is_not_the_same_as_slot_zero() {
    let tmp = crate::test_support::Fixture::new("progress");
    let work = crate::test_support::work(&tmp);
    let library = library();

    let before = load(&library, &work, 1, &work.sidecar()).unwrap();
    store(
        &library,
        &work,
        1,
        &Progress {
            edition: "raw".into(),
            slot: 0,
        },
        &work.sidecar(),
        Arrival::next(),
        crate::works::Mint::Bridge,
        None,
    )
    .unwrap();
    let after = load(&library, &work, 1, &work.sidecar()).unwrap();

    assert_eq!(before, Vec::new(), "nothing recorded yet");
    assert_eq!(
        after.len(),
        1,
        "on the first page: exactly one position held"
    );
    assert_eq!(after[0].edition, "raw");
    assert_eq!(after[0].slot, 0);
}

/// The sidecar must not gain a progress field. It is an alignment document
/// and a reading position churns it on every page turn.
#[test]
fn progress_is_written_to_the_library_not_into_the_sidecar() {
    let tmp = crate::test_support::Fixture::new("progress-beside");
    let work = crate::test_support::work(&tmp);
    let library = library();
    let sidecar_before = std::fs::read_to_string(&work.path).unwrap();

    store(
        &library,
        &work,
        1,
        &Progress {
            edition: "raw".into(),
            slot: 12,
        },
        &work.sidecar(),
        Arrival::next(),
        crate::works::Mint::Bridge,
        None,
    )
    .unwrap();

    let sidecar_after = std::fs::read_to_string(&work.path).unwrap();
    assert_eq!(sidecar_before, sidecar_after, "the sidecar must not change");
}

/// The bridge from a slug-keyed `Work` to the library's numeric `work.id`. A
/// work this library has never heard of gets a row minted for it on its first
/// write, and every read and write after that resolves back onto that same row
/// rather than a fresh one each time.
#[test]
fn storing_progress_mints_exactly_one_bridge_row_for_a_work_the_library_never_imported() {
    let tmp = crate::test_support::Fixture::new("progress-bridge");
    let work = crate::test_support::work(&tmp);
    let library = library();

    assert_eq!(
        crate::works::find_row(&library.conn(), &work).unwrap(),
        None,
        "nothing has been written yet, so no row exists"
    );

    store(
        &library,
        &work,
        1,
        &Progress {
            edition: "raw".into(),
            slot: 1,
        },
        &work.sidecar(),
        Arrival::next(),
        crate::works::Mint::Bridge,
        None,
    )
    .unwrap();
    let first_id = crate::works::find_row(&library.conn(), &work)
        .unwrap()
        .expect("a row now exists");

    store(
        &library,
        &work,
        1,
        &Progress {
            edition: "raw".into(),
            slot: 2,
        },
        &work.sidecar(),
        Arrival::next(),
        crate::works::Mint::Bridge,
        None,
    )
    .unwrap();
    let second_id = crate::works::find_row(&library.conn(), &work)
        .unwrap()
        .expect("still there");

    assert_eq!(
        first_id, second_id,
        "the second write reuses the first's row"
    );
    let loaded = load(&library, &work, 1, &work.sidecar()).unwrap();
    assert_eq!(loaded.len(), 1);
    assert_eq!(loaded[0].edition, "raw");
    assert_eq!(loaded[0].slot, 2);
}

/// A read must never mint a bridge row as a side effect — `works::find_row`'s
/// own doc comment states the rule; this is what proves `progress::load`
/// actually honours it rather than merely being written next to it.
#[test]
fn loading_progress_for_an_unregistered_work_creates_no_row() {
    let tmp = crate::test_support::Fixture::new("progress-read-only");
    let work = crate::test_support::work(&tmp);
    let library = library();

    let loaded = load(&library, &work, 1, &work.sidecar()).unwrap();

    let row = crate::works::find_row(&library.conn(), &work).unwrap();
    assert_eq!(loaded, Vec::new());
    assert_eq!(row, None, "a GET must not write");
}

/// Settled call 9a–c over a page whose half the layout no longer holds:
/// found, a position goes to the page's first slot; not found, it is kept
/// only where it names the page its row stores.
#[test]
fn a_position_is_placed_by_its_page_and_kept_only_on_its_own_lost_one() {
    let view = crate::test_support::z_with_a_spread();
    let page = |sha256: &str, page, half| taiyaku_core::MemberPage {
        sha256: sha256.into(),
        nth: 0,
        page,
        half,
    };
    let left = Some(taiyaku_core::Half::Left);

    assert_eq!(
        place(&view, "raw", &page("z", 1, left), None),
        Placed::Slot(2),
        "page 1's left half"
    );
    assert_eq!(
        place(&view, "raw", &page("z", 0, left), None),
        Placed::Slot(0),
        "page 0 is not a spread, so its first slot"
    );
    assert_eq!(
        place(&view, "raw", &page("z", 1, None), None),
        Placed::Slot(1),
        "all of page 1, so the spread's first slot"
    );
    let gone = page("gone", 0, None);
    assert_eq!(
        place(&view, "raw", &gone, Some(&gone)),
        Placed::Kept,
        "the page its row stores"
    );
    assert_eq!(
        place(&view, "raw", &gone, Some(&page("z", 0, None))),
        Placed::Refused,
        "another page"
    );
    assert_eq!(place(&view, "raw", &gone, None), Placed::Refused, "no row");
}
