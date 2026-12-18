use super::*;
use crate::scan::tests::write_pages;
use crate::{Library, derive, scan};

pub(crate) fn comic_position(conn: &Connection, work: i64, edition: &str, slot: u32, time: &str) {
    let doc = crate::project::sidecar(conn, work).expect("projects the comic");
    let at = doc.editions[edition]
        .member_page(slot, doc.work.reading)
        .expect("a comic page");
    let progress = crate::Progress {
        edition: edition.into(),
        slot,
    };
    crate::state::put_progress_at_with_end(
        conn,
        work,
        1,
        &progress,
        Some(time),
        crate::state::Numbering::Document(&doc),
        Some(&crate::EndObservation::Comic { at }),
    )
    .expect("stores a comic observation");
}

/// Three directories of one library, each holding a chapter of `Series`
/// volume 1, merged into one edition as `browse::tests`' two-directory
/// fixture merges two: `c001` (2 pages), `c002` (3) and `c003` (4), with
/// spreads on page 3, in `c002`, and page 6, in `c003`. So each directory
/// alone ends on a different slot, and a count that took every spread differs
/// from one that took only those before the end.
pub(crate) fn three_member_edition()
-> (Library, [i64; 3], (i64, String), Vec<crate::tests::TempDir>) {
    let dirs: Vec<_> = [("a", "c001", 2), ("b", "c002", 3), ("c", "c003", 4)]
        .into_iter()
        .map(|(label, chapter, pages)| {
            let dir = crate::tests::tempdir(&format!("finished-merge-{label}"));
            write_pages(
                &dir.path()
                    .join("Series")
                    .join(format!("Series - v01 - {chapter}")),
                pages,
            );
            dir
        })
        .collect();

    let library = Library::open_in_memory().expect("in-memory");
    let (roots, edition) = {
        let conn = library.conn();
        let added: Vec<_> = dirs
            .iter()
            .map(|dir| {
                scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Manga"))
                    .expect("adds a directory")
            })
            .collect();
        for root in &added {
            scan::scan_root(&conn, root).expect("scans");
        }
        derive::derive(&conn).expect("derives");

        let (edition_id, work_id, key): (i64, i64, String) = conn
            .query_row("SELECT id, work_id, key FROM edition", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .expect("reads the edition");
        let editions: i64 = conn
            .query_row("SELECT COUNT(*) FROM edition", [], |row| row.get(0))
            .expect("counts editions");
        assert_eq!(editions, 1, "the three chapters merge into one edition");
        let pages: Vec<u32> = conn
            .prepare("SELECT pages FROM member WHERE edition_id = ?1 ORDER BY ordinal")
            .expect("prepares")
            .query_map([edition_id], |row| row.get(0))
            .expect("lists members")
            .collect::<Result<_, _>>()
            .expect("reads members");
        assert_eq!(pages, [2, 3, 4], "c001, c002 and c003, in that order");

        conn.execute(
            "INSERT INTO page_flag (edition_id, kind, page)
             VALUES (?1, 'spread', 3), (?1, 'spread', 6)",
            [edition_id],
        )
        .expect("plants the spreads");
        ([added[0].id, added[1].id, added[2].id], (work_id, key))
    };
    (library, roots, edition, dirs)
}

/// One directory holding `works`, each a series of one volume with that many
/// pages, derived with no edition key, so every edition is `raw`.
fn one_directory(works: &[(&str, usize)]) -> (Library, crate::tests::TempDir) {
    let dir = crate::tests::tempdir("finished-one");
    for (name, pages) in works {
        write_pages(&dir.path().join(name).join(format!("{name} - v01")), *pages);
    }
    let library = Library::open_in_memory().expect("in-memory");
    {
        let conn = library.conn();
        let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Manga"))
            .expect("adds the directory");
        scan::scan_root(&conn, &root).expect("scans");
        derive::derive(&conn).expect("derives");
    }
    (library, dir)
}

/// The edition whose members hold `pages` pages in all, as its id and the
/// (work id, edition key) `last_slots` is asked with.
fn edition_with_pages(conn: &Connection, pages: u32) -> (i64, (i64, String)) {
    conn.query_row(
        "SELECT e.id, e.work_id, e.key FROM edition e
           JOIN member m ON m.edition_id = e.id
          GROUP BY e.id HAVING SUM(m.pages) = ?1",
        [pages],
        |row| Ok((row.get(0)?, (row.get(1)?, row.get(2)?))),
    )
    .expect("an edition of that many pages")
}

/// A grant that sees only some of a merged edition's members ends on the
/// last slot of the last one it sees, in the whole edition's numbering, which
/// counts the spreads before that slot and none after it.
#[test]
fn a_narrowed_edition_ends_at_its_last_visible_member() {
    let (library, [a, b, c], edition, _dirs) = three_member_edition();
    let conn = library.conn();
    let end = |access: &Access| {
        last_slots(&conn, access, std::slice::from_ref(&edition))
            .expect("reads")
            .get(&edition)
            .copied()
    };

    assert_eq!(
        end(&Access::Every),
        Some(10),
        "nine pages, two of them spreads"
    );
    assert_eq!(
        end(&Access::roots(vec![a, c])),
        Some(10),
        "c003's last page is the edition's own last slot"
    );
    assert_eq!(
        end(&Access::roots(vec![a, b])),
        Some(5),
        "c002's last page, after page 3's spread and before page 6's"
    );
    assert_eq!(
        end(&Access::roots(vec![b])),
        Some(5),
        "c002 alone, still numbered from c001's first page"
    );
    assert_eq!(
        end(&Access::roots(vec![a])),
        Some(1),
        "c001's last page, before either spread"
    );
}

/// The end is the last slot, not the last page: a spread is two slots.
#[test]
fn the_end_counts_a_spread_as_two_slots() {
    let (library, _dir) = one_directory(&[("Series", 3)]);
    let conn = library.conn();
    let (edition_id, edition) = edition_with_pages(&conn, 3);
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page) VALUES (?1, 'spread', 2)",
        [edition_id],
    )
    .expect("makes the last page a spread");

    let ends = last_slots(&conn, &Access::Every, std::slice::from_ref(&edition)).expect("reads");
    assert_eq!(
        ends.get(&edition),
        Some(&3),
        "slots 0, 1 and the spread's 2 and 3, where the last page is 2"
    );
}

/// A reader who finished on a whole last page saw both halves of the spread it
/// turns out to be, so the volume stays finished. On the page before it, whole
/// or itself now a spread, it never was.
#[test]
fn a_volume_finished_on_a_page_that_becomes_a_spread_stays_finished() {
    for (slot, spreads, stays) in [
        (3, &[3][..], true),
        (3, &[1, 3], true),
        (2, &[3], false),
        (2, &[2], false),
        (2, &[2, 3], false),
    ] {
        let (library, _dir) = one_directory(&[("Series", 4)]);
        let conn = library.conn();
        let (edition_id, (work, key)) = edition_with_pages(&conn, 4);
        comic_position(&conn, work, &key, slot, "2026-12-01 09:00:00");
        let done = || {
            let newest = newest_positions(&conn, 1).expect("reads the position");
            finished(&conn, &Access::Every, &newest)
                .expect("reads the end")
                .contains(&work)
        };
        assert_eq!(done(), slot == 3, "the fixture: page {slot} of whole pages");

        for page in spreads {
            conn.execute(
                "INSERT INTO page_flag (edition_id, kind, page) VALUES (?1, 'spread', ?2)",
                rusqlite::params![edition_id, page],
            )
            .expect("flags a spread");
        }

        assert_eq!(done(), stays, "page {slot}, spreads {spreads:?}");
    }
}

/// An edition the account sees no member of, and one the work does not have,
/// have no end, and the answer holds no entry for either.
#[test]
fn an_edition_no_member_of_which_is_visible_has_no_end() {
    let (library, [a, ..], edition, _dirs) = three_member_edition();
    let unheld = crate::tests::tempdir("finished-unheld");
    write_pages(&unheld.path().join("Other").join("Other - v01"), 1);
    let conn = library.conn();
    let unheld_id = scan::add_root_in(&conn, unheld.path(), scan::InLibrary::Named("Manga"))
        .expect("adds a fourth directory")
        .id;

    let unseen = last_slots(
        &conn,
        &Access::roots(vec![unheld_id]),
        std::slice::from_ref(&edition),
    )
    .expect("reads");
    assert_eq!(
        unseen.get(&edition),
        None,
        "a directory holding none of the edition sees no end of it"
    );
    assert_eq!(unseen.len(), 0, "and the answer names nothing");

    let gone = (edition.0, "no-such-edition".to_owned());
    let ends = last_slots(
        &conn,
        &Access::roots(vec![a]),
        &[edition.clone(), gone.clone()],
    )
    .expect("reads");
    assert_eq!(
        ends.get(&edition),
        Some(&1),
        "c001's directory sees its end"
    );
    assert_eq!(ends.get(&gone), None, "an edition the work does not have");
    assert_eq!(ends.len(), 1, "only the edition with an end is named");
}

/// An edition whose members hold no page has no last slot, whether the
/// account sees all of it or part of it.
#[test]
fn an_edition_with_no_page_has_no_end() {
    let (library, [a, b, c], edition, _dirs) = three_member_edition();
    let conn = library.conn();
    conn.execute("UPDATE member SET pages = 0", [])
        .expect("empties every member");

    for (access, label) in [
        (Access::Every, "every directory"),
        (Access::roots(vec![a, b, c]), "all three directories"),
        (Access::roots(vec![a]), "c001's directory"),
    ] {
        let ends = last_slots(&conn, &access, std::slice::from_ref(&edition)).expect("reads");
        assert_eq!(ends.get(&edition), None, "{label}: no page, so no end");
    }
}

/// Every work's editions here share the key `raw`, and only the 3-page work
/// has a spread, on its page 1, so an answer that mixed up the works, their
/// members or their spreads gives one of them another's end.
#[test]
fn ends_are_answered_for_many_works_at_once() {
    let (library, _dir) = one_directory(&[("Two", 2), ("Three", 3), ("Four", 4)]);
    let conn = library.conn();
    let [two, three, four] = [2, 3, 4].map(|pages| edition_with_pages(&conn, pages));
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page) VALUES (?1, 'spread', 1)",
        [three.0],
    )
    .expect("makes the 3-page work's page 1 a spread");
    let [two, three, four] = [two.1, three.1, four.1];

    let ends = last_slots(
        &conn,
        &Access::Every,
        &[two.clone(), three.clone(), four.clone()],
    )
    .expect("reads");
    assert_eq!(ends.get(&two), Some(&1), "the 2-page work");
    assert_eq!(
        ends.get(&three),
        Some(&3),
        "the 3-page work, its page 1 two slots"
    );
    assert_eq!(ends.get(&four), Some(&3), "the 4-page work");
}

/// Two positions saved in one second go to the edition `opens` names, `en`
/// before `raw`. So does a pair whose times differ in format: `opens_by_work`
/// compares them as strings, where `…T09:00:00Z` sorts above `… 10:00:00`.
/// Either way the work's card opens the edition whose position decides
/// whether it is finished, and `read_at` is the later time read as a time.
#[test]
fn newest_positions_breaks_a_tie_by_edition_as_opens_does() {
    let (library, _, _, _en, _raw) = crate::browse::tests::two_root_library();
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .expect("the one work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'en', 1, ''), (1, ?1, 'raw', 0, '')",
        [work],
    )
    .expect("a position on each edition");
    comic_position(&conn, work, "en", 1, "");

    for (en, raw, read_at, label) in [
        (
            "2026-08-02 09:00:00",
            "2026-08-02 09:00:00",
            "2026-08-02 09:00:00",
            "one second",
        ),
        (
            "2026-08-02T09:00:00Z",
            "2026-08-02 10:00:00",
            "2026-08-02 10:00:00",
            "a document's time beside SQLite's",
        ),
    ] {
        conn.execute(
            "UPDATE progress SET updated = CASE edition WHEN 'en' THEN ?1 ELSE ?2 END",
            [en, raw],
        )
        .expect("dates the two positions");

        let newest = newest_positions(&conn, 1).expect("reads");
        let at = newest.get(&work).expect("the work has a position");
        assert_eq!(at.edition, "en", "{label}: the edition opens_by_work names");
        assert_eq!(
            at.at.as_ref().map(|at| at.page),
            Some(1),
            "{label}: en's page"
        );
        assert!(at.end.is_some(), "{label}: en's evidence");
        assert_eq!(at.read_at, read_at, "{label}: the later time");

        let home = crate::browse::home(&conn, &Access::Every, 1, None).expect("reads home");
        let card = home
            .continuing
            .iter()
            .chain(&home.read)
            .find(|card| card.id == work)
            .expect("the work is listed");
        assert_eq!(card.opens, "en", "{label}: the card opens en too");
    }
}

/// A position whose time `datetime` cannot read gives its work the earliest
/// `read_at` rather than failing every listing that reads positions.
#[test]
fn a_time_datetime_cannot_read_is_the_earliest() {
    let (library, _dir) = one_directory(&[("Series", 2)]);
    let conn = library.conn();
    let (_, (work, _)) = edition_with_pages(&conn, 2);
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, 'not a time')",
        [work],
    )
    .expect("a position with an unreadable time");

    let newest = newest_positions(&conn, 1).expect("reads");
    assert_eq!(
        newest.get(&work).map(|at| at.read_at.as_str()),
        Some(""),
        "no time, so the earliest"
    );
}

/// A position past the end the account now sees is not finished: a grant
/// narrowed after the reading must not take the work out of Continue. Slot 5
/// is the end under c001 and c002, and past c001's alone, which ends on 1.
#[test]
fn a_position_past_the_end_the_grant_now_shows_is_not_finished() {
    let (library, [a, b, _], edition, _dirs) = three_member_edition();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 4 FROM edition",
        [],
    )
    .expect("c002 ends in a spread");
    let doc = crate::project::sidecar(&conn, edition.0).expect("current numbering");
    let at = |slot| {
        doc.editions[&edition.1]
            .member_page(slot, doc.work.reading)
            .expect("a page")
    };
    let sees_b = Access::roots(vec![b]);
    for (slot, proof, completes) in [
        (6, None, false),
        (5, Some(at(5)), false),
        (6, Some(at(5)), false),
        (5, Some(at(6)), false),
        (6, Some(at(6)), true),
        (7, Some(at(7)), false),
    ] {
        let progress = crate::Progress {
            edition: edition.1.clone(),
            slot,
        };
        let end = proof.map(|at| crate::EndObservation::Comic { at });
        crate::state::put_progress_at_with_end(
            &conn,
            edition.0,
            1,
            &progress,
            None,
            crate::state::Numbering::Store,
            end.as_ref(),
        )
        .expect("stores the row");
        let newest = newest_positions(&conn, 1).expect("reads");
        let done = |access: &Access| {
            finished(&conn, access, &newest)
                .expect("reads")
                .contains(&edition.0)
        };
        assert_eq!(done(&sees_b), completes, "slot {slot}, evidence {end:?}");
        assert!(!done(&Access::roots(vec![a])), "the saved page is hidden");
    }
}

/// A comic end is proved on a member whose row says PDF in a build that reads
/// PDFs, whose pages are paged as a directory's are; a build without a PDF
/// backend has no paged member there, so no end. The volume is a directory of
/// pages, scanned as one, whose row is then stored as a PDF.
#[test]
fn a_pdf_edition_is_finished_as_a_paged_one_in_a_build_that_reads_pdfs() {
    let (library, _dir) = one_directory(&[("Series", 3)]);
    let conn = library.conn();
    let (_, (work, key)) = edition_with_pages(&conn, 3);
    comic_position(&conn, work, &key, 2, "2026-12-13 09:00:00");
    let done = || {
        let newest = newest_positions(&conn, 1).expect("reads");
        finished(&conn, &Access::Every, &newest)
            .expect("reads")
            .contains(&work)
    };
    let as_a_directory = done();
    let stored = conn
        .execute(
            "UPDATE scan_entry SET format = 'pdf' WHERE rel_path = 'Series/Series - v01'",
            [],
        )
        .expect("stores the volume as a PDF");
    assert_eq!(stored, 1, "the fixture: the volume's row");

    assert_eq!(
        taiyaku_read::Format::Pdf.is_readable(),
        taiyaku_read::reader_signature("pdf").is_some(),
        "a build admits PDFs exactly where it reads them"
    );
    assert_eq!(
        (as_a_directory, done()),
        (true, taiyaku_read::Format::Pdf.is_readable())
    );
}

fn scanned_book() -> (Library, scan::Root, crate::tests::TempDir) {
    let dir = crate::tests::tempdir("finished-book");
    let _ = taiyaku_read::test_support::epub(dir.path(), "Story.epub", &["First.", "Last."]);
    let library = Library::open_in_memory().expect("in-memory");
    let root = {
        let conn = library.conn();
        let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Books"))
            .expect("adds the directory");
        scan::scan_root(&conn, &root).expect("scans");
        derive::derive(&conn).expect("derives");
        root
    };
    (library, root, dir)
}

fn book_digest(conn: &Connection) -> String {
    conn.query_row("SELECT sha256 FROM member", [], |row| row.get(0))
        .expect("the book's member digest")
}

#[test]
fn manual_end_matches_the_readers_end() {
    use taiyaku_core::Half;

    let (library, [a, b, _], edition, _dirs) = three_member_edition();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 4 FROM edition UNION ALL SELECT id, 'credit', 4 FROM edition",
        [],
    )
    .expect("c002 ends in a spread marked as a credit");
    let digest: String = conn
        .query_row("SELECT sha256 FROM member WHERE ordinal = 1", [], |r| {
            r.get(0)
        })
        .expect("c002's digest");
    let grant = Access::roots(vec![b]);
    let resolve = || {
        manual_ends(&conn, &grant, std::slice::from_ref(&edition))
            .expect("resolves the manual end")
            .remove(&edition)
    };
    let candidate = resolve().expect("c002 has a grant-visible end");
    let at = MemberPage {
        sha256: digest,
        nth: 0,
        page: 2,
        half: Some(Half::Left),
    };
    assert_eq!(
        candidate,
        ManualEnd {
            slot: 6,
            at: at.clone(),
            proof: ManualProof::Paged(EndObservation::Comic { at: at.clone() })
        },
        "hidden prefix and tail, full slot numbering, last half of the final credit"
    );
    let accepts = |access: &Access, at: &MemberPage| {
        accepts_observation(
            &conn,
            access,
            edition.0,
            &edition.1,
            Some(at),
            &EndObservation::Comic { at: at.clone() },
        )
        .expect("checks proof")
    };
    assert!(accepts(&grant, &at));
    assert!(!accepts(&Access::roots(vec![a]), &at));
    assert!(
        !accepts(&Access::Every, &at),
        "a grant that sees the tail has a later end"
    );
    assert!(!accepts(
        &grant,
        &MemberPage {
            half: Some(Half::Right),
            ..at
        }
    ));
    conn.execute(
        "UPDATE scan_entry SET format = 'pdf' WHERE root_id = ?1",
        [b],
    )
    .expect("stores the visible member as PDF");
    assert_eq!(resolve().is_some(), Format::Pdf.is_readable());
    conn.execute(
        "UPDATE scan_entry SET format = '7z' WHERE root_id = ?1",
        [b],
    )
    .expect("sets an unsupported format");
    assert!(resolve().is_none());
    conn.execute(
        "UPDATE scan_entry SET format = 'dir' WHERE root_id = ?1",
        [b],
    )
    .expect("restores the paged format");
    conn.execute("UPDATE member SET pages = 0 WHERE ordinal = 1", [])
        .expect("empties the sole visible member");
    assert!(resolve().is_none());
}

#[test]
fn manual_book_end_is_a_candidate_for_one_block_and_rejects_a_changed_revision() {
    let (library, root, dir) = scanned_book();
    let conn = library.conn();
    let _ = taiyaku_read::test_support::epub(dir.path(), "Story.epub", &["Only block."]);
    scan::scan_root(&conn, &root).expect("scans the one-block book");
    derive::derive(&conn).expect("derives the one-block book");
    let (_, edition) = edition_with_pages(&conn, 1);
    let grant = Access::roots(vec![root.id]);
    let digest = book_digest(&conn);
    let revision = format!("epub-v1:{digest}:1");
    let resolve = || {
        manual_ends(&conn, &grant, std::slice::from_ref(&edition))
            .expect("resolves the book end")
            .remove(&edition)
    };
    let candidate = resolve().expect("a one-block EPUB has a candidate at zero");
    let prepared = crate::marks::prepare(
        &conn,
        1,
        None,
        &crate::marks::Selection {
            works: vec![edition.0],
            series: vec![],
        },
        crate::marks::Action::Read,
    )
    .expect("prepares the book without opening its file");
    assert_eq!(
        prepared.books(),
        [crate::marks::BookInput {
            work: edition.0,
            edition: edition.1.clone(),
            path: dir.path().join("Story.epub").to_str().unwrap().into(),
            digest: digest.clone(),
            block_count: 1,
            revision: revision.clone(),
        }]
    );
    assert_eq!(
        candidate,
        ManualEnd {
            slot: 0,
            at: MemberPage {
                sha256: digest,
                nth: 0,
                page: 0,
                half: None
            },
            proof: ManualProof::Book {
                path: dir.path().join("Story.epub").to_str().unwrap().into(),
                block_count: 1,
                revision: revision.clone(),
            },
        }
    );
    let observation = EndObservation::Epub { revision };
    let accepts = || {
        accepts_observation(
            &conn,
            &grant,
            edition.0,
            &edition.1,
            Some(&candidate.at),
            &observation,
        )
        .expect("checks the book's current DB identity")
    };
    assert!(accepts());
    let _ = taiyaku_read::test_support::epub(dir.path(), "Story.epub", &["Changed block."]);
    assert_eq!(
        resolve().as_ref(),
        Some(&candidate),
        "the DB candidate alone cannot detect changes on disk"
    );
    scan::scan_root(&conn, &root).expect("scans the same-count replacement before derive");
    assert!(resolve().is_none());
    assert!(!accepts());
}

#[test]
fn accepts_only_current_epub_evidence_with_an_anchor_in_the_readers_grant() {
    let (library, root, _dir) = scanned_book();
    let conn = library.conn();
    let (_, (work, key)) = edition_with_pages(&conn, 2);
    let digest = book_digest(&conn);
    let resume = MemberPage {
        sha256: digest.clone(),
        nth: 0,
        page: 0,
        half: None,
    };
    let last = MemberPage {
        page: 1,
        ..resume.clone()
    };
    let current = EndObservation::Epub {
        revision: format!("epub-v1:{digest}:2"),
    };
    let stale = EndObservation::Epub {
        revision: "epub-v1:old-digest:2".into(),
    };
    let comic = EndObservation::Comic { at: last.clone() };
    let granted = Access::roots(vec![root.id]);
    let hidden = Access::roots(vec![]);
    for (claim, access, anchor, end, expected) in [
        (
            "current EPUB, earlier resume block",
            &granted,
            Some(&resume),
            &current,
            true,
        ),
        (
            "comic claim on the EPUB's last block",
            &granted,
            Some(&last),
            &comic,
            false,
        ),
        (
            "stale EPUB revision",
            &granted,
            Some(&resume),
            &stale,
            false,
        ),
        ("missing resume anchor", &granted, None, &current, false),
        (
            "valid claim outside the grant",
            &hidden,
            Some(&resume),
            &current,
            false,
        ),
    ] {
        assert_eq!(
            accepts_observation(&conn, access, work, &key, anchor, end).expect("checks the claim"),
            expected,
            "{claim}"
        );
    }
}

#[test]
fn epub_revisions_names_only_the_requested_visible_book_edition() {
    let (library, root, _dir) = scanned_book();
    let conn = library.conn();
    let (_, (work, key)) = edition_with_pages(&conn, 2);
    let digest = book_digest(&conn);
    let keys = HashSet::from([key.clone(), "absent".into()]);
    let granted = Access::roots(vec![root.id]);
    assert_eq!(
        epub_revisions(&conn, &granted, work, &keys).expect("reads the book revision"),
        HashMap::from([(key, format!("epub-v1:{digest}:2"))])
    );
    assert!(
        epub_revisions(&conn, &Access::roots(vec![]), work, &keys)
            .expect("reads under the empty grant")
            .is_empty()
    );
    assert!(
        epub_revisions(&conn, &granted, work + 1, &keys)
            .expect("reads for another work")
            .is_empty()
    );
}

#[test]
fn reader_progress_keeps_its_place_when_a_scan_makes_end_evidence_stale() {
    use crate::state::{Numbering, progress_anchored_for_reader, put_progress_at_with_end};

    let (library, root, dir) = scanned_book();
    let conn = library.conn();
    let (_, (work, key)) = edition_with_pages(&conn, 2);
    let digest = book_digest(&conn);
    let end = EndObservation::Epub {
        revision: format!("epub-v1:{digest}:2"),
    };
    let place = crate::Progress {
        edition: key.clone(),
        slot: 1,
    };
    let time = "2026-01-02 00:00:00";
    put_progress_at_with_end(
        &conn,
        work,
        1,
        &place,
        Some(time),
        Numbering::Store,
        Some(&end),
    )
    .expect("stores the place with current evidence");
    let granted = Access::roots(vec![root.id]);
    let read = || {
        progress_anchored_for_reader(&conn, work, 1, Numbering::Store, &granted)
            .expect("reads the reader's place")
    };
    let mut expected = vec![Position {
        edition: key.clone(),
        slot: 1,
        updated: time.into(),
        at: Some(MemberPage {
            sha256: digest,
            nth: 0,
            page: 1,
            half: None,
        }),
        save: crate::test_support::save_id(&conn, 1, work, &key),
        end: Some(end),
    }];
    assert_eq!(
        read(),
        expected,
        "current evidence accompanies the saved slot"
    );

    let _ = taiyaku_read::test_support::epub(
        dir.path(),
        "Story.epub",
        &["A different opening paragraph.", "A different ending."],
    );
    scan::scan_root(&conn, &root).expect("scans the same-count replacement before derive");
    expected[0].end = None;
    assert_eq!(
        read(),
        expected,
        "stale evidence does not accompany the saved slot"
    );
}

#[test]
fn epub_evidence_belongs_to_the_one_visible_epub_member() {
    let (library, [a, b, c], edition, _dirs) = three_member_edition();
    let conn = library.conn();
    let digest: String = conn
        .query_row("SELECT sha256 FROM member WHERE root_id = ?1", [a], |row| {
            row.get(0)
        })
        .expect("first member");
    conn.execute(
        "UPDATE scan_entry SET format = 'epub-reflow' WHERE root_id = ?1",
        [a],
    )
    .expect("records the first member as a recognized EPUB");
    let progress = crate::Progress {
        edition: edition.1.clone(),
        slot: 0,
    };
    let end = crate::EndObservation::Epub {
        revision: crate::EndObservation::epub_revision(&digest, 2),
    };
    crate::state::put_progress_at_with_end(
        &conn,
        edition.0,
        1,
        &progress,
        None,
        crate::state::Numbering::Store,
        Some(&end),
    )
    .expect("stores evidence independently of the resume block");
    let newest = newest_positions(&conn, 1).expect("reads");
    let done = |access: &Access| {
        finished(&conn, access, &newest)
            .expect("reads")
            .contains(&edition.0)
    };
    assert!(
        done(&Access::roots(vec![a])),
        "one visible EPUB, even with a nonterminal resume block"
    );
    assert!(!done(&Access::roots(vec![a, b])), "mixed visible formats");
    assert!(!done(&Access::roots(vec![b])), "the EPUB is hidden");
    assert!(
        !done(&Access::roots(vec![c])),
        "a different visible member is not a book"
    );

    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition",
        [],
    )
    .expect("expands a visible block");
    assert!(!done(&Access::roots(vec![a])), "expanded EPUB numbering");
    conn.execute("DELETE FROM page_flag WHERE page = 1", [])
        .expect("restores numbering");
    conn.execute("UPDATE scan_entry SET pages = 3 WHERE root_id = ?1", [a])
        .expect("scan finds a different block count");
    assert!(
        !done(&Access::roots(vec![a])),
        "scan and member counts disagree"
    );
    conn.execute("UPDATE member SET pages = 3 WHERE root_id = ?1", [a])
        .expect("imports the grown book");
    assert!(
        !done(&Access::roots(vec![a])),
        "a now-agreeing larger block count needs a new revision"
    );
    conn.execute("UPDATE member SET pages = 2 WHERE root_id = ?1", [a])
        .expect("restores the earlier catalog count");
    conn.execute(
        "UPDATE scan_entry SET pages = 2, sha256 = NULL WHERE root_id = ?1",
        [a],
    )
    .expect("the new scan count has no confirmed digest");
    assert!(
        !done(&Access::roots(vec![a])),
        "a same-count scan without a digest cannot confirm the old revision"
    );
    conn.execute(
        "UPDATE scan_entry SET pages = 2, sha256 = NULL, held_sha256 = ?2 WHERE root_id = ?1",
        rusqlite::params![a, digest],
    )
    .expect("a scan held the old digest pending derive");
    assert!(
        !done(&Access::roots(vec![a])),
        "a held digest does not attest to current bytes"
    );
    conn.execute(
        "UPDATE scan_entry SET sha256 = 'replacement' WHERE root_id = ?1",
        [a],
    )
    .expect("the new digest is known before derive");
    assert!(
        !done(&Access::roots(vec![a])),
        "even a same-count replacement invalidates old evidence"
    );
}

#[test]
fn finished_chunks_across_mark_batch_boundary() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};
    use std::sync::atomic::{AtomicUsize, Ordering};

    static BATCH_STATEMENTS: AtomicUsize = AtomicUsize::new(0);
    static MAX_VALUES_IN_STMT: AtomicUsize = AtomicUsize::new(0);

    fn trace_stmt(event: TraceEvent<'_>) {
        if let TraceEvent::Stmt(_, sql) = event
            && sql.contains("IN (VALUES ")
        {
            BATCH_STATEMENTS.fetch_add(1, Ordering::SeqCst);
            let pairs = sql.matches("(?, ?)").count();
            MAX_VALUES_IN_STMT.fetch_max(pairs, Ordering::SeqCst);
        }
    }

    let library = Library::open_in_memory().expect("in-memory");
    let mut conn = library.conn();
    let total_finished = crate::browse::MARK_BATCH + 15;
    let unfinished_id = i64::try_from(total_finished + 1).expect("fits i64");

    conn.execute("INSERT INTO root (id, path) VALUES (1, '/library')", [])
        .expect("inserts root");
    for i in 1..=total_finished {
        let id = i64::try_from(i).expect("fits i64");
        let sha = format!("sha-{id:04}");
        let rel = format!("vol-{id:04}.cbz");
        let path = format!("/library/{rel}");
        conn.execute(
            "INSERT INTO work (id, content_key, slug, title, reading, hub)
             VALUES (?1, ?2, ?3, ?4, 'ltr', 'raw')",
            rusqlite::params![
                id,
                format!("ck-{id}"),
                format!("vol-{id}"),
                format!("Vol {id}")
            ],
        )
        .expect("inserts work");
        conn.execute(
            "INSERT INTO edition (id, work_id, key, label) VALUES (?1, ?1, 'raw', 'Raw')",
            [id],
        )
        .expect("inserts edition");
        conn.execute(
            "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
             VALUES (?1, ?1, 0, ?2, ?3, 5, 1)",
            rusqlite::params![id, path, sha],
        )
        .expect("inserts member");
        conn.execute(
            "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
             VALUES (1, ?1, 'file', 'zip', 100, 0)",
            [&rel],
        )
        .expect("inserts scan_entry");
        let at = taiyaku_core::MemberPage {
            sha256: sha.clone(),
            nth: 0,
            page: 4,
            half: None,
        };
        let end = serde_json::to_string(&crate::EndObservation::Comic { at: at.clone() })
            .expect("serializes end");
        conn.execute(
            "INSERT INTO progress
                (user_id, work_id, edition, slot, updated, at_sha256, at_nth, at_page, at_half, end_observation)
             VALUES (1, ?1, 'raw', 4, '2026-12-17 10:00:00', ?2, 0, 4, NULL, ?3)",
            rusqlite::params![id, sha, end],
        )
        .expect("inserts finished progress");
    }

    // One unfinished work alongside the finished batch must stay out of `done`.
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (?1, 'ck-mid', 'vol-mid', 'Vol Mid', 'ltr', 'raw')",
        [unfinished_id],
    )
    .expect("inserts unfinished work");
    conn.execute(
        "INSERT INTO edition (id, work_id, key, label) VALUES (?1, ?1, 'raw', 'Raw')",
        [unfinished_id],
    )
    .expect("inserts unfinished edition");
    conn.execute(
        "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (?1, ?1, 0, '/library/vol-mid.cbz', 'sha-mid', 5, 1)",
        [unfinished_id],
    )
    .expect("inserts unfinished member");
    conn.execute(
        "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'vol-mid.cbz', 'file', 'zip', 100, 0)",
        [],
    )
    .expect("inserts unfinished scan_entry");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 2, '2026-12-17 10:00:00')",
        [unfinished_id],
    )
    .expect("inserts unfinished progress");

    let newest = newest_positions(&conn, 1).expect("reads newest positions");
    BATCH_STATEMENTS.store(0, Ordering::SeqCst);
    MAX_VALUES_IN_STMT.store(0, Ordering::SeqCst);
    conn.trace_v2(TraceEventCodes::SQLITE_TRACE_STMT, Some(trace_stmt))
        .expect("enables SQL trace");
    let done =
        finished(&conn, &Access::Every, &newest).expect("chunks finished queries past MARK_BATCH");
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears SQL trace");

    assert_eq!(done.len(), total_finished);
    assert!(done.contains(&1));
    assert!(done.contains(&i64::try_from(total_finished).expect("fits i64")));
    assert!(!done.contains(&unfinished_id));
    assert_eq!(
        BATCH_STATEMENTS.load(Ordering::SeqCst),
        4,
        "two chunks (400 + 15) run members_of and spreads_of twice each"
    );
    assert!(
        MAX_VALUES_IN_STMT.load(Ordering::SeqCst) <= crate::browse::MARK_BATCH,
        "no VALUES statement may exceed MARK_BATCH pairs"
    );
}
