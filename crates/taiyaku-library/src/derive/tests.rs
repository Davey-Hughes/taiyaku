use std::collections::{BTreeMap, BTreeSet};

use rusqlite::Connection;

use crate::progress::{Outcome, Step};
use crate::scan::tests::{
    DOUBLE, SEVEN_ZIP, SINGLE, fixture, write_archive, write_archive_labelled, write_archive_of,
    write_pages, write_sized,
};
use crate::test_support::{Recording, Report};
use crate::{Library, derive, scan};

/// A root whose volumes are **archives inside volume directories** —
/// `Series/v01/Series v01.cbz` — which is the layout this project's own
/// corpus uses.
///
/// Every other fixture here builds members out of directories of page images.
/// A volume directory holding archives rather than loose images is counted by
/// the walk as holding no pages of its own.
fn archived_volumes() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-archived");
    let series = dir.path().join("Series");
    write_archive(&series.join("v01").join("Series v01.cbz"), 3);
    write_archive(&series.join("v02").join("Series v02.cbz"), 4);
    dir
}

/// A root holding two directories that each name volume 3 and a chapter, `c9`
/// and `c10`, which sort the other way round as text: `builtin-volume` and
/// `builtin-chapter` both read the one name. [`beside_their_volume`] makes
/// them join volume 3 by their names, so derive writes the chapter each
/// resolves onto its member as `chapter_declared` from `filename`. The tests
/// that read that number use it; a volume merely arriving in several files is
/// [`in_parts`].
fn chaptered() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-chaptered");
    let series = dir.path().join("Chaptered");
    write_pages(&series.join("Chaptered - v03 - c9"), 1);
    write_pages(&series.join("Chaptered - v03 - c10"), 2);
    dir
}

/// [`chaptered`]'s two chapters, each name marking its part of the volume as
/// well: with no rule reading a chapter, two files of one volume and key that
/// mark neither a chapter nor a part are two copies of it, not one page
/// sequence.
fn chaptered_in_parts() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-chaptered-parts");
    let series = dir.path().join("Chaptered");
    write_pages(&series.join("Chaptered - v03 - part1 - c9"), 1);
    write_pages(&series.join("Chaptered - v03 - part2 - c10"), 2);
    dir
}

/// Volume 3's own file, keyed `volume`, in a directory added to
/// `chapters`'s library, whose matching by content is then switched off:
/// [`chaptered`]'s chapters join volume 3 by their names, an edition of their
/// own under their directory's key, rather than going to their series' entry.
fn beside_their_volume(conn: &Connection, chapters: &scan::Root) -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-chaptered-volume");
    write_archive(&dir.path().join("Chaptered").join("Chaptered - v03.cbz"), 3);
    let library = crate::test_support::library_of_root(conn, chapters.id);
    let root = scan::add_root_in(conn, dir.path(), scan::InLibrary::Id(library))
        .expect("adds the volume's directory");
    scan::update_root(
        conn,
        root.id,
        &scan::RootPatch {
            edition_key: Some(Some("volume".to_string())),
            ..Default::default()
        },
    )
    .expect("keys it");
    scan::scan_root(conn, &root).expect("walks it");
    crate::libraries::set_match_by_content(conn, library, false).expect("switches matching off");
    dir
}

/// Each chapter member's number and its source, the chapters' edition in
/// member order, each asserted a member of volume 3's work.
fn chapters_on_record(conn: &Connection) -> Vec<(Option<f64>, Option<String>)> {
    let read: Vec<(Option<f64>, Option<String>, Option<f64>)> = conn
        .prepare(
            "SELECT m.chapter_declared, m.chapter_source, w.volume FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              WHERE m.path LIKE '%/Chaptered - v03 - %' ORDER BY m.ordinal",
        )
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert!(
        read.iter().all(|(_, _, volume)| *volume == Some(3.0)),
        "the fixture: the chapters are members of volume 3: {read:?}"
    );
    read.into_iter()
        .map(|(chapter, source, _)| (chapter, source))
        .collect()
}

/// A root whose one volume arrives as two part directories, named so that
/// natural order and lexical order disagree — `part9` sorts after `part10`
/// as text and before it as a number. Each name reads volume 3 and a part
/// and no chapter, so the two are one page sequence.
fn in_parts() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-in-parts");
    let series = dir.path().join("Split");
    write_pages(&series.join("Split - v03 - part9"), 1);
    write_pages(&series.join("Split - v03 - part10"), 2);
    dir
}

/// A root whose one member sits directly under it, with no series directory
/// above — the layout seeded rule 4 exists for, `^(?<series>.+?)[ _-]+v` over
/// the *name*, since a filename does not always repeat what a directory would
/// have said.
fn flat() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-flat");
    write_pages(&dir.path().join("Alone - v01"), 2);
    dir
}

/// One volume-less work — a one-shot — in each of two roots, the second under
/// a rule naming an edition key that sorts before the first's, and holding a
/// different number of pages so the two editions' digests differ.
fn oneshot(label: &str, pages: usize) -> crate::tests::TempDir {
    let dir = crate::tests::tempdir(label);
    write_pages(&dir.path().join("Oneshot").join("Some Oneshot"), pages);
    dir
}

/// A root whose one series arrives as four **bare-numbered** directories,
/// which is a layout the rules deliberately resolve nothing from:
/// `volume_number_marked` refuses a number with no `v`, `vol` or `第` in front
/// of it in any name but an EPUB's or a PDF's, precisely so every `c001` file in the
/// corpus does not acquire volume 1, and `chapter_number` has no fallback either. So all four resolve
/// a series and nothing else.
///
/// Different page counts per directory, so a merge is visible in the totals
/// as well as in the row count.
fn bare_numbered() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-bare-numbers");
    let series = dir.path().join("ONE PIECE");
    for (name, pages) in [("001", 3), ("002", 4), ("003", 5), ("004", 6)] {
        write_pages(&series.join(name), pages);
    }
    dir
}

/// A root whose one series arrives as three chapter directories under one
/// parent and no volume, enough of them that a count of their directory and a
/// count of their files differ.
fn chapters() -> crate::tests::TempDir {
    let dir = crate::tests::tempdir("derive-chapters");
    let series = dir.path().join("Kaguya-sama - Alt Translated");
    write_pages(&series.join("Kaguya-sama - c001"), 1);
    write_pages(&series.join("Kaguya-sama - c002"), 1);
    write_pages(&series.join("Kaguya-sama - c003"), 1);
    dir
}

#[test]
fn editing_a_rule_re_derives_the_library_without_touching_the_filesystem() {
    // §2's claim, and the reason the fact layer is persisted at all. The tree
    // is DELETED between the scan and the second derive: if anything reopens
    // an archive to recount pages or rehash bytes, this fails.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    assert_eq!(
        edition_keys(&conn),
        vec!["raw", "raw", "raw"],
        "the two volumes' editions and the chapter entry's"
    );

    std::fs::remove_dir_all(tree.path()).expect("remove the tree entirely");

    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'prefix', '', 'path', 'colour')",
        [],
    )
    .expect("new rule");
    let report = derive::derive(&conn).expect("re-derive with no filesystem at all");

    assert_eq!(report.works, 3);
    // **Every key, sorted, rather than `SELECT key FROM edition LIMIT 1`.**
    // That query would answer `colour` from the `(work_id, key)` index — where
    // `colour` sorts before `raw` — whether or not the rename had replaced
    // anything.
    assert_eq!(
        edition_keys(&conn),
        vec!["colour", "colour", "colour"],
        "the rule decided a new key, and the old edition is retired"
    );
}

/// Every `edition.key` in the library, sorted — the shape an assertion needs
/// when the interesting outcome is which keys exist rather than which one a
/// query happened to answer with first.
fn edition_keys(conn: &rusqlite::Connection) -> Vec<String> {
    conn.prepare("SELECT key FROM edition ORDER BY key, id")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect")
}

#[test]
fn a_rule_edit_that_renames_an_edition_key_retires_the_old_edition_and_counts_it() {
    // `import::scanned` leaves an edition the scan did not name, and
    // `derive::retire` takes it once its files show under the new key. Without
    // the counter, "the rule edit renamed the edition" and "the rule edit
    // added a second one beside the first" read identically from the summary.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    let first = derive::derive(&conn).expect("first");
    assert_eq!(
        first.kept_editions, 0,
        "nothing was standing before this derive ran"
    );

    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'prefix', '', 'path', 'colour')",
        [],
    )
    .expect("a rule that renames every edition key");
    let report = derive::derive(&conn).expect("second");

    assert_eq!(
        (report.retired_editions, report.kept_editions),
        (3, 0),
        "the `raw` edition of each of the three works: the two volumes and the chapter entry"
    );
    assert_eq!(
        report.editions, 3,
        "and `editions` still counts what this derive wrote, which is why it \
         cannot answer the same question"
    );
}

#[test]
fn re_deriving_keeps_a_series_row_so_a_dismissal_still_points_at_something() {
    // `proposal.subject_id` keys on the series row. If derivation deleted and
    // re-inserted series, every dismissal would be orphaned on the next scan
    // and §6's "dismissal has to persist" would quietly stop being true.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");

    let first: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'Go-Toubun no Hanayome'",
            [],
            |r| r.get(0),
        )
        .expect("series");

    let second_report = derive::derive(&conn).expect("second");

    let second: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'Go-Toubun no Hanayome'",
            [],
            |r| r.get(0),
        )
        .expect("series");
    assert_eq!(
        first, second,
        "the same row, reconciled rather than re-minted"
    );

    // **The identity assertion above cannot fail on its own**:
    // `series.sort_title` carries no unique constraint, so a derive that
    // inserted unconditionally would leave two rows for one series and
    // `SELECT id FROM series WHERE sort_title = …` would still answer with the
    // first — the same id, both times, forever. The count is what actually
    // sees it.
    //
    // `derive_with`'s own doc claims a derive is "idempotent by construction".
    // Every table derivation writes is counted here, because each is reconciled
    // by a different identity — `series` on `sort_title`, `work` on
    // `content_key` and then on `(series_id, volume)`, and `edition`/`member`
    // by being replaced wholesale under a work — so three of the four could
    // grow while the fourth stayed put.
    let counts: (i64, i64, i64, i64) = conn
        .query_row(
            "SELECT (SELECT count(*) FROM series), (SELECT count(*) FROM work),
                    (SELECT count(*) FROM edition), (SELECT count(*) FROM member)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .expect("count");
    assert_eq!(
        counts,
        (2, 3, 3, 3),
        "one row per series, work, edition and member — not one per derive: two \
         series, the two volumes and Kaguya's chapter entry, each with its one \
         edition and member"
    );
    assert_eq!(
        second_report.rekeyed, 0,
        "nothing's files moved, so nothing's identity did"
    );
}

#[test]
fn a_works_hub_survives_a_second_edition_arriving_in_another_root() {
    // The identity hazard, from the side that would bite: adding an edition
    // whose key sorts BEFORE the hub must not change what the work is.
    //
    // Both roots are directories of one library: an edition arriving in another
    // library's directory is another work, and no hazard to this one.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root_in(&conn, tree.path(), scan::InLibrary::Named("Manga")).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");

    let (id, hub): (i64, String) = conn
        .query_row("SELECT id, hub FROM work ORDER BY id LIMIT 1", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("work");
    assert_eq!(hub, "raw");

    // A second root whose rule names an edition key sorting before "raw":
    // the same series, the same two volumes, under a rule scoped to this root
    // alone so the first root's editions keep the key they already have.
    let second = crate::tests::tempdir("derive-second-root");
    let series = second.path().join("Go-Toubun no Hanayome");
    write_pages(&series.join("Go-Toubun no Hanayome - v01 (2019)"), 3);
    write_pages(&series.join("Go-Toubun no Hanayome - v02 (2019)"), 4);
    let other =
        scan::add_root_in(&conn, second.path(), scan::InLibrary::Named("Manga")).expect("add");
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_edition_key)
         VALUES (99, ?1, 'prefix', '', 'path', 'colour')",
        [other.id],
    )
    .expect("a rule scoped to the second root");
    scan::scan_root(&conn, &other).expect("scan");
    derive::derive(&conn).expect("second");

    let (still, hub_now): (i64, String) = conn
        .query_row("SELECT id, hub FROM work WHERE id = ?1", [id], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("the same work");
    assert_eq!(still, id);
    assert_eq!(
        hub_now, "raw",
        "the hub was fixed when the work was created"
    );
    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 3, "two volumes and the chapter entry, not five");
    let editions: i64 = conn
        .query_row(
            "SELECT count(*) FROM edition WHERE work_id = ?1",
            [id],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(
        editions, 2,
        "the arriving edition joined rather than forked"
    );
}

#[test]
fn a_format_nothing_reads_is_counted_and_produces_no_structure() {
    // §3: recorded, not skipped — the walk kept `notes.7z` with its format
    // and no page count, and derivation is where "recorded" stops meaning
    // "turned into a work". Counted rather than dropped in silence, because
    // an epub root that produces nothing at all has to say so.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        report.unreadable,
        derive::Unreadable {
            by_format: formats(&[("7z", 1)]),
            ..derive::Unreadable::default()
        },
        "notes.7z, and nothing else"
    );
    let members: i64 = conn
        .query_row(
            "SELECT count(*) FROM member WHERE path LIKE '%notes.7z'",
            [],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(members, 0);
}

#[test]
fn a_members_digest_is_written_back_and_nothing_elses_is() {
    // §3's laziness ends here and nowhere else. The digest goes back onto
    // `scan_entry` so the next derive does not need the file — which is what
    // the deleted-tree test above actually depends on — and an entry that
    // became no member is not hashed at all, since hashing a series to decide
    // it is not a member is the cost the fact layer exists to avoid.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    derive::derive(&conn).expect("derive");

    let hashed: Vec<String> = conn
        .prepare("SELECT rel_path FROM scan_entry WHERE sha256 IS NOT NULL ORDER BY rel_path")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        hashed,
        vec![
            "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v01 (2019)".to_string(),
            "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v02 (2019)".to_string(),
            "Kaguya-sama - Alt Translated/Kaguya-sama - c001".to_string(),
        ],
        "the three members, the chapter entry's among them, and not the container or the 7-Zip file"
    );
}

#[test]
fn an_entry_whose_bytes_have_gone_before_its_first_derive_is_counted_not_an_error() {
    // The other half of the deleted-tree case, and the half that would be a
    // hard failure if `member_digest`'s refusal were propagated: an entry
    // nothing has ever hashed, whose file is no longer there to hash. A
    // library where one share is unmounted must still derive the rest.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    std::fs::remove_dir_all(tree.path()).expect("remove the tree before anything is hashed");

    let report = derive::derive(&conn).expect("a missing file is not a failed derive");

    assert_eq!(
        report.works, 0,
        "nothing could be hashed, so nothing became a work"
    );
    assert_eq!(
        report.unreadable,
        derive::Unreadable {
            by_format: formats(&[("7z", 1)]),
            vanished: vec![
                under(
                    &root,
                    "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v01 (2019)"
                ),
                under(
                    &root,
                    "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v02 (2019)"
                ),
                under(&root, "Kaguya-sama - Alt Translated/Kaguya-sama - c001"),
            ],
            ..derive::Unreadable::default()
        },
        "the 7-Zip file, and the three members whose bytes are no longer there to hash, \
         the chapter among them, each named by its path so a person can go and look"
    );
    assert_eq!(
        report.chapters_in_entries, 0,
        "the vanished chapter has no placement"
    );
}

#[test]
fn members_of_one_edition_are_ordered_naturally_rather_than_lexically() {
    // `part9` sorts after `part10` as text. Member order is page order — every
    // offset in every alignment is computed from it — so a lexical sort here
    // would silently interleave the wrong pages.
    let tree = in_parts();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        report.works, 1,
        "one volume, split across two part directories"
    );
    assert_eq!(report.members, 2);
    let paths: Vec<String> = conn
        .prepare("SELECT path FROM member ORDER BY ordinal")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert!(paths[0].ends_with("Split - v03 - part9"), "{paths:?}");
    assert!(paths[1].ends_with("Split - v03 - part10"), "{paths:?}");
}

#[test]
fn a_chapter_number_the_rules_resolved_lands_on_the_member() {
    // §7's "the members are recorded with `chapter_declared`", reached the
    // only way the schema allows: a member row exists once the entry also
    // resolved a volume, so the number the `builtin-chapter` rule read out of
    // the filename has somewhere to go. `chapter_source` says where it came
    // from, and `filename` is what distinguishes it from a person's own
    // answer — which derivation must never overwrite.
    let tree = chaptered();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    let _volume = beside_their_volume(&conn, &root);

    derive::derive(&conn).expect("derive");

    let chapters = chapters_on_record(&conn);
    assert_eq!(
        chapters,
        vec![
            (Some(9.0), Some("filename".to_string())),
            (Some(10.0), Some("filename".to_string())),
        ]
    );
}

#[test]
fn a_hand_set_chapter_number_outlives_a_re_derive_that_no_longer_resolves_one() {
    // Derivation owns what derivation wrote and nothing else. It clears its
    // own `filename` rows so a rule edit cannot leave a stale chapter number
    // behind, and that clear is scoped by `chapter_source` precisely so it
    // cannot reach a number a person entered — which no re-derive could
    // recover, and which is why `member.chapter_declared` is in migration 1.
    let tree = chaptered_in_parts();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    let _volume = beside_their_volume(&conn, &root);
    derive::derive(&conn).expect("first");

    conn.execute(
        "UPDATE member SET chapter_declared = 99.0, chapter_source = 'hand'
          WHERE ordinal = 0 AND path LIKE '%/Chaptered - v03 - %'",
        [],
    )
    .expect("a person disagrees with the filename");
    // Disable the chapter rule, so a re-derive resolves no chapter at all.
    conn.execute(
        "UPDATE rule SET enabled = 0 WHERE kind = 'builtin-chapter'",
        [],
    )
    .expect("disable");

    derive::derive(&conn).expect("second");

    let chapters = chapters_on_record(&conn);
    assert_eq!(
        chapters,
        vec![(Some(99.0), Some("hand".to_string())), (None, None)],
        "the hand answer stayed and the scanner's own stale one went"
    );
}

#[test]
fn a_hand_set_chapter_number_survives_a_re_derive_that_still_resolves_one() {
    // The clear above is scoped to `chapter_source = 'filename'`, so a hand
    // value survives it, and so must the write beneath it: `builtin-chapter`
    // is a seeded rule, so the very re-derive a person runs right after
    // correcting a chapter is the one that would revert it, silently, whenever
    // the filename still parses.
    let tree = chaptered();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    let _volume = beside_their_volume(&conn, &root);
    derive::derive(&conn).expect("first");

    conn.execute(
        "UPDATE member SET chapter_declared = 99.0, chapter_source = 'hand'
          WHERE ordinal = 0 AND path LIKE '%/Chaptered - v03 - %'",
        [],
    )
    .expect("a person disagrees with the filename");

    derive::derive(&conn).expect("second");

    let chapters = chapters_on_record(&conn);
    assert_eq!(
        chapters,
        vec![
            (Some(99.0), Some("hand".to_string())),
            (Some(10.0), Some("filename".to_string())),
        ],
        "the hand answer should survive even though the filename still parses"
    );
}

#[test]
fn a_comicinfo_chapter_number_survives_a_re_derive_that_still_resolves_one() {
    // `comicinfo` survives the clear, which is scoped by `chapter_source`
    // exactly as `hand` is, and so must the write beneath it: unscoped, it
    // would overwrite a `comicinfo` number on the next scan of a member whose
    // filename happens to parse. The same hazard as the hand case.
    let tree = chaptered();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    let _volume = beside_their_volume(&conn, &root);
    derive::derive(&conn).expect("first");

    conn.execute(
        "UPDATE member SET chapter_declared = 5.0, chapter_source = 'comicinfo'
          WHERE ordinal = 0 AND path LIKE '%/Chaptered - v03 - %'",
        [],
    )
    .expect("a comicinfo document disagrees with the filename");

    derive::derive(&conn).expect("second");

    let chapters = chapters_on_record(&conn);
    assert_eq!(
        chapters,
        vec![
            (Some(5.0), Some("comicinfo".to_string())),
            (Some(10.0), Some("filename".to_string())),
        ],
        "the comicinfo answer should survive even though the filename still parses"
    );
}

#[test]
fn a_derived_series_is_findable_by_title_so_a_document_does_not_mint_a_second_one() {
    // `series.sort_title` is not what a document looks a series up by:
    // `librarydoc::find_series_by_title` reads `series_title`, and
    // `series_fts` is fed from it by trigger. A series row with no title row
    // is invisible to both, so applying a `taiyaku.library.json` over a
    // scanned work would mint a second series beside the derived one.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    derive::derive(&conn).expect("derive");

    let found: i64 = conn
        .query_row(
            "SELECT series_id FROM series_title WHERE title = 'Go-Toubun no Hanayome'
               AND is_primary = 1",
            [],
            |r| r.get(0),
        )
        .expect("title");
    let series: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'Go-Toubun no Hanayome'",
            [],
            |r| r.get(0),
        )
        .expect("series");
    assert_eq!(found, series);
    let hits: i64 = conn
        .query_row(
            "SELECT count(*) FROM series_fts WHERE series_fts MATCH 'Hanayome'",
            [],
            |r| r.get(0),
        )
        .expect("search");
    assert_eq!(hits, 1, "and the search index followed");
}

#[test]
fn a_series_that_only_holds_chapters_gets_a_series_row_and_an_entry() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.series, 2);
    let held: i64 = conn
        .query_row(
            "SELECT count(*) FROM series JOIN work ON work.series_id = series.id
             WHERE sort_title = 'Kaguya-sama - Alt Translated' AND work.chapter_entry = 1",
            [],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(held, 1, "the chapter-only series has a readable entry");
}

#[test]
fn a_work_carries_the_series_and_volume_the_rules_resolved() {
    // The two columns `import::scanned` cannot write, because the sidecar
    // format has no field for either — and the two the hub lookup reads back
    // to find a work it already minted. A derive that left them NULL would
    // mint a second work for every volume on every rescan.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.editions, 3);
    assert_eq!(report.members, 3);
    assert_eq!(
        report.suppressed, 0,
        "nothing in this tree sits inside anything else the rules named"
    );
    let volumes: Vec<(String, Option<f64>)> = conn
        .prepare(
            "SELECT series.sort_title, work.volume FROM work
             JOIN series ON series.id = work.series_id ORDER BY work.volume",
        )
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        volumes,
        vec![
            ("Kaguya-sama - Alt Translated".to_string(), None),
            ("Go-Toubun no Hanayome".to_string(), Some(1.0)),
            ("Go-Toubun no Hanayome".to_string(), Some(2.0)),
        ],
        "each volume with its series and number, and the chapter entry with its series and none"
    );
}

#[test]
fn a_hand_set_volume_outlives_a_re_derive_once_a_library_document_is_absorbed() {
    // `librarydoc::apply` — reached through `migrate::work`, §4.4 — is the
    // documented mechanism for hand-setting `work.volume`/`work.series_id`, and
    // `<stem>.library.json` exists precisely so that survives a re-derivation.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    // **`volume_hand`, not `volume` — O80, migration 011.** A hand-set volume
    // lives in its own provenance column: `derive` writes
    // `COALESCE(volume_hand, <derived>)`, so a value parked in `volume` alone
    // is exactly what a re-derive is supposed to replace.
    conn.execute(
        "UPDATE work SET volume_hand = 4.5, volume = 4.5 WHERE id = ?1",
        [work_id],
    )
    .expect("a person hand-sets the volume");

    derive::derive(&conn).expect("second derive, over the same unchanged files");

    let volume_after: f64 = conn
        .query_row("SELECT volume FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("volume");
    assert_eq!(
        volume_after, 4.5,
        "the hand-set volume must survive a re-derive rather than reverting to what the \
         rules resolve"
    );
}

/// O53's arm. **Through the real `crate::hand::save`**, unlike the test above,
/// which sets `volume_hand` directly: `save` is what a real hand edit calls,
/// and it both writes `<content_key>.library.json` beside the root *and*
/// records the marker in the same operation. So by the time the second `derive`
/// below runs, the marker this test's own connection already holds is exactly
/// what a real edit would have left. This does not exercise `hand::load` being
/// consulted by a *fresh* database with no marker of its own (that is
/// `hand::tests::a_rescan_with_no_database_recovers_the_hand_set_title`, across
/// two separate connections); it pins the guard's already-armed case.
#[test]
fn a_hand_document_beside_the_library_survives_the_next_derive() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    // Migration 012 defaults `keeps_documents` off; this test's name and its
    // own doc comment both say the document lands *beside the root*, which an
    // off root would make false without ever failing an assertion — `save`
    // would still record the marker, and `volume` would still come back 4.5
    // through `COALESCE(volume_hand, …)` alone. So it opts in.
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.volume = Some(4.5);
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    crate::hand::save(&conn, work_id).expect("saving");
    assert!(
        crate::hand::path_for(&conn, work_id)
            .expect("addressing")
            .expect("an opted-in root has an address")
            .is_file(),
        "the name of this test is a claim about a file, so it checks one"
    );

    derive::derive(&conn).expect("second derive");

    let volume: Option<f64> = conn
        .query_row("SELECT volume FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("reading volume");
    assert_eq!(
        volume,
        Some(4.5),
        "`derive.rs`'s own comment: a hand-set `volume = 4.5` came back as \
         `1.0` after one derive before the I7 guard"
    );
}

/// The condition the test above cannot reach, because it calls `hand::save`
/// first — which arms the marker itself, so `!absorbed` is `false` and
/// `hand::load` is never called. Deleting the whole read-back block in
/// `write_work` leaves that test green; it pins the guard, not the read-back.
///
/// What this test pins is a marker cleared on a work the database already has,
/// which is what `migrate::work`'s own migration path can produce: the row,
/// `root_id` included, exists by the time `DELETE FROM migrated_document`
/// runs. The case of a work minted for the first time, in a database that has
/// never seen this root before, is
/// [`a_fresh_database_recovers_a_hand_set_title_on_its_first_derive`], across
/// two separate connections rather than one connection with a table cleared.
#[test]
fn a_derive_applies_a_hand_document_whose_marker_was_cleared_on_an_existing_work() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    // Migration 012 defaults `keeps_documents` off; this test exists to pin
    // the read-back reading a file off disk, and an off root leaves
    // `hand::save` below writing no file at all — `hand::load` would then
    // answer `Ok(None)` and the assertion below would pass for a reason that
    // has nothing to do with the read-back. So it opts in.
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.volume = Some(4.5);
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    crate::hand::save(&conn, work_id).expect("saving");

    // What a rebuilt database looks like: the file is still there, but this
    // database has no memory of ever having read it, and the row it left
    // behind is back to what the rules alone would derive.
    //
    // **`volume_hand` is cleared too, not just `volume`.** O80's `COALESCE
    // (volume_hand, <derived>)` means leaving `volume_hand = 4.5` in place
    // would carry the value across the second derive on its own, whether or
    // not the read-back below ever ran — exactly the vacuous pass this test
    // exists to refuse. Clearing it makes `volume` depend on the read-back
    // applying the document, the same as a database that never set the
    // provenance column in the first place.
    conn.execute("DELETE FROM migrated_document", [])
        .expect("clearing the markers");
    conn.execute(
        "UPDATE work SET volume = 1.0, volume_hand = NULL WHERE id = ?1",
        [work_id],
    )
    .expect("returning the row to its derived state");

    derive::derive(&conn).expect("second derive");

    let volume: Option<f64> = conn
        .query_row("SELECT volume FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("reading volume");
    assert_eq!(
        volume,
        Some(4.5),
        "a hand document this database has never seen must be applied by the \
         read-back; without it the guard is open and derivation writes over a \
         correction sitting beside the archives"
    );
}

/// **A work scanned for the first time by a brand-new database.** Losing the
/// database costs one rescan (store spec §4.4), not two. Such a work's
/// `member.root_id` is NULL until a root is written onto its members, and a
/// read-back that consulted `hand::load` before then would leave
/// `hand::path_for`'s `JOIN root ON root.id = member.root_id` matching
/// nothing, `path_for` answering `None`, `hand::load` answering `Ok(None)`,
/// and the correction sitting right beside the archives silently skipped. A
/// *second* derive against the same, now-populated database would recover
/// it, which is exactly the extra rescan this test exists to refuse.
///
/// **Two separate connections, not one connection with a table cleared.**
/// [`a_derive_applies_a_hand_document_whose_marker_was_cleared_on_an_existing_work`]
/// clears `migrated_document` on a connection that has already derived this
/// work once, so `work_id` and its `root_id` already exist by the time the
/// second `derive::derive` runs — the case `migrate::work`'s own migration
/// path produces. Here the second database has never seen this root at all:
/// `work_id` does not exist yet when its own `derive::derive` starts, so its
/// `member.root_id` genuinely starts NULL, which is the only way to meet the
/// guard the way a rebuilt database actually meets it.
#[test]
fn a_fresh_database_recovers_a_hand_set_title_on_its_first_derive() {
    let tree = fixture();

    // First database: scan, derive, and correct the volume 1 work's title by
    // hand — `PATCH /api/library/works/{slug}` in miniature, landing at
    // `<root>/.taiyaku/<content_key>.library.json` through the same
    // `librarydoc::apply` + `hand::save` pair the route calls.
    {
        let first = Library::open_in_memory().expect("open");
        let conn = first.conn();
        let root = scan::add_root(&conn, tree.path()).expect("add");
        // Migration 012 defaults `keeps_documents` off; this test is about
        // the document surviving the database being lost, so it opts in.
        conn.execute(
            "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
            [root.id],
        )
        .expect("the fixture keeps documents");
        scan::scan_root(&conn, &root).expect("scan");
        derive::derive(&conn).expect("first derive");

        let work_id: i64 = conn
            .query_row(
                "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
                 WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
                [],
                |r| r.get(0),
            )
            .expect("the volume 1 work");

        let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
        doc.title = Some("Go-Toubun no Hanayome, volume 1".to_string());
        crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
        let saved = crate::hand::save(&conn, work_id).expect("saving");
        assert!(
            saved.persisted,
            "the correction must actually reach disk, or losing the database \
             below proves nothing"
        );
    }

    // The database above is gone — genuinely, by never having existed past
    // this point, rather than simulated by clearing a table on the same
    // connection. A second, empty database is built from scratch and pointed
    // at the very same root: what a rebuilt database actually looks like.
    let second = Library::open_in_memory().expect("open");
    let conn = second.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect(
        "one derive, against a database that has never scanned or derived this root before",
    );

    let title: String = conn
        .query_row(
            "SELECT w.title FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    assert_eq!(
        title, "Go-Toubun no Hanayome, volume 1",
        "one derive against a database that has never seen this root before must \
         recover the hand-set title — losing the database must cost one rescan \
         (store spec §4.4), not two"
    );
}

/// The read-back's own inline comment states the rule — `!empty`, matching
/// `hand::save`'s identical rule, since a hand-emptied document has nothing
/// left to protect and arming the marker for it would freeze the cleared
/// state in permanently. This test pins it by handing the read-back a
/// document with nothing in it.
///
/// `crate::hand::load` parses the *file's* content directly
/// (`LibraryDoc::from_json`), independent of whatever the row currently
/// holds — so an empty document is written straight to the address rather
/// than through `librarydoc::apply`/`hand::save`, which would have left
/// nothing on disk to read back at all (`hand::save`'s own empty-document
/// branch removes the file rather than writing one).
#[test]
fn an_empty_hand_document_this_database_has_never_seen_leaves_the_guard_open() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    let empty_doc = crate::librarydoc::LibraryDoc {
        taiyaku_library: crate::librarydoc::VERSION,
        updated: "2026-08-29T00:00:00Z".to_string(),
        series: crate::librarydoc::SeriesInfo::default(),
        volume: None,
        title: None,
        editions: std::collections::BTreeMap::new(),
        members: Vec::new(),
        tags: Vec::new(),
        external: std::collections::BTreeMap::new(),
    };
    assert!(
        empty_doc.is_empty(),
        "this test's own fixture document must actually be empty, or it \
         proves nothing"
    );
    let path = crate::hand::path_for(&conn, work_id)
        .expect("resolving")
        .expect("a scanned work has an address");
    std::fs::create_dir_all(path.parent().expect("a directory")).expect("mkdir");
    std::fs::write(&path, empty_doc.to_json()).expect("writing the empty document");

    // What a rebuilt database looks like, exactly as the sibling test above —
    // no memory of ever having read this file, and the row moved somewhere
    // derivation alone would never have put it, so a second derive that
    // leaves it there (rather than correcting it) proves the guard armed
    // when the document gave it nothing to protect.
    conn.execute("DELETE FROM migrated_document", [])
        .expect("clearing the markers");
    conn.execute("UPDATE work SET volume = 99.0 WHERE id = ?1", [work_id])
        .expect("moving the row away from what derivation would produce");

    derive::derive(&conn).expect("second derive");

    let volume: Option<f64> = conn
        .query_row("SELECT volume FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("reading volume");
    assert_eq!(
        volume,
        Some(1.0),
        "an empty hand document has nothing to protect, so the read-back must \
         leave the guard open and let derivation resume — arming it here \
         would freeze the wrong value in permanently, with no route able to \
         clear a field back out (I2)"
    );
}

/// A user's file cannot abort a derive. This test and the next one reach
/// `write_work`'s two `report.unreadable_hand.push(why)` arms.
///
/// **`fixture()`'s own two volumes**, so "the scan went on" is a claim about
/// the second work rather than about a counter that never saw one — a count
/// that only ever sees one work cannot distinguish "the scan continued" from
/// "the scan stopped after the one work it had".
#[test]
fn a_hand_document_that_will_not_parse_is_reported_and_the_scan_goes_on() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    let first = derive::derive(&conn).expect("first derive");
    assert_eq!(
        first.works, 3,
        "fixture() carries two volumes, each its own work, and a chapter in its \
         series' entry — the shape this test needs to tell a continued scan from a \
         stopped one"
    );

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    // A hand document at the first work's own address, holding text that is
    // not a library document at all.
    let path = crate::hand::path_for(&conn, work_id)
        .expect("resolving")
        .expect("a scanned work has an address");
    std::fs::create_dir_all(path.parent().expect("a directory")).expect("mkdir");
    std::fs::write(&path, b"{ not a document").expect("writing the bad file");

    conn.execute("DELETE FROM migrated_document", [])
        .expect("clearing the markers");

    let report = derive::derive(&conn).expect(
        "one unparseable file must not fail the derive — write_work is called with `?` \
         inside the group loop, so raising here would leave every later work underived",
    );

    assert_eq!(report.unreadable_hand.len(), 1);
    assert!(
        report.unreadable_hand[0].contains(&path.display().to_string()),
        "the message must name the file to fix: {:?}",
        report.unreadable_hand
    );
    assert_eq!(
        report.works, 3,
        "the other two works must still have been derived"
    );
}

/// A hand document from a newer taiyaku is reported as unreadable and not
/// absorbed: absorbing it would let this build's `hand::save` later rewrite
/// it from rows without the fields it has no column for (O264).
#[test]
fn a_hand_document_from_a_newer_taiyaku_is_reported_and_its_title_not_absorbed() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");
    let title = |conn: &Connection| -> String {
        conn.query_row("SELECT title FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("reading the title")
    };
    let derived = title(&conn);
    assert_ne!(
        derived, "Hand title",
        "the document's title must differ from the derived one, or absorbing it would not show"
    );

    let newer = crate::librarydoc::VERSION + 1;
    let path = crate::hand::path_for(&conn, work_id)
        .expect("resolving")
        .expect("a scanned work has an address");
    std::fs::create_dir_all(path.parent().expect("a directory")).expect("mkdir");
    std::fs::write(
        &path,
        format!(
            r#"{{"taiyaku_library": {newer}, "updated": "2026-11-10T09:00:00Z", "title": "Hand title"}}"#
        ),
    )
    .expect("writing the newer document");

    conn.execute("DELETE FROM migrated_document", [])
        .expect("clearing the markers");

    let report = derive::derive(&conn).expect("a newer document must not fail the derive");

    assert_eq!(
        report.unreadable_hand.len(),
        1,
        "{:?}",
        report.unreadable_hand
    );
    assert!(
        report.unreadable_hand[0].contains(&path.display().to_string()),
        "the message must name the file: {:?}",
        report.unreadable_hand
    );
    assert!(
        report.unreadable_hand[0]
            .contains(&format!("declares taiyaku_library format version {newer}")),
        "the message must say the document is newer: {:?}",
        report.unreadable_hand
    );
    assert_eq!(
        title(&conn),
        derived,
        "the newer document's title must not have been absorbed"
    );
}

/// A hand edit over a newer document leaves the marker as the read-back left
/// it, so the next derive still reports the document (O264). The edit gives
/// the rows a hand title, so `save` projects content and reaches its guard:
/// an empty projection would record an unset marker anyway.
#[test]
fn a_hand_edit_over_a_newer_document_leaves_it_reported_at_the_next_derive() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    // `save` returns early, recording the marker, for a root that keeps no
    // documents; the guard is on the other path.
    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("the root keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");
    let newer = crate::librarydoc::VERSION + 1;
    let path = crate::hand::path_for(&conn, work_id)
        .expect("resolving")
        .expect("a scanned work has an address");
    std::fs::create_dir_all(path.parent().expect("a directory")).expect("mkdir");
    std::fs::write(
        &path,
        format!(r#"{{"taiyaku_library": {newer}, "updated": "2026-11-10T09:00:00Z"}}"#),
    )
    .expect("writing the newer document");
    conn.execute("DELETE FROM migrated_document", [])
        .expect("clearing the markers");
    let refused = derive::derive(&conn).expect("a newer document must not fail the derive");
    assert_eq!(
        refused.unreadable_hand.len(),
        1,
        "the read-back must refuse the document first: {:?}",
        refused.unreadable_hand
    );

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand title".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying the hand title");
    let saved = crate::hand::save(&conn, work_id).expect("saving");
    assert!(!saved.persisted, "the guard must have refused the write");

    let report = derive::derive(&conn).expect("the next derive");

    assert_eq!(
        report.unreadable_hand.len(),
        1,
        "the document is still reported: {:?}",
        report.unreadable_hand
    );
    assert!(
        report.unreadable_hand[0].contains(&path.display().to_string()),
        "{:?}",
        report.unreadable_hand
    );
    let title: String = conn
        .query_row("SELECT title FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("reading the title");
    assert_eq!(
        title, "Hand title",
        "the edit stands in the rows although its document was left alone"
    );
}

/// The apply-failure arm. `librarydoc::apply`'s own errors name a `work_id`
/// and a `series_id`, never a file — unlike the parse failure above, this is
/// the case whose message needed the path prepended by the read-back rather
/// than inherited from the error, since there is nothing to inherit.
#[test]
fn a_hand_document_naming_an_edition_the_work_does_not_have_is_reported_and_the_scan_goes_on() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    // A document that parses fine but names an edition this work does not
    // have. `apply_editions` refuses it by name, and the refusal it builds
    // names a `work_id`, never a path.
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.editions.insert(
        "nonexistent-edition".to_string(),
        crate::librarydoc::EditionMeta::default(),
    );
    let path = crate::hand::path_for(&conn, work_id)
        .expect("resolving")
        .expect("a scanned work has an address");
    std::fs::create_dir_all(path.parent().expect("a directory")).expect("mkdir");
    std::fs::write(&path, doc.to_json()).expect("writing the bad document");

    conn.execute("DELETE FROM migrated_document", [])
        .expect("clearing the markers");

    let report = derive::derive(&conn).expect("an apply failure must not fail the derive either");

    assert_eq!(report.unreadable_hand.len(), 1);
    assert!(
        report.unreadable_hand[0].contains(&path.display().to_string()),
        "the path must be prepended by the read-back, since `librarydoc::apply`'s own \
         message never names one: {:?}",
        report.unreadable_hand
    );
    assert!(
        report.unreadable_hand[0].contains("nonexistent-edition"),
        "apply_editions's own message names the edition it refused: {:?}",
        report.unreadable_hand
    );
    assert_eq!(
        report.works, 3,
        "the other two works must still have been derived"
    );
}

/// A plain re-derive, with no hand document ever applied, still writes
/// `volume`/`series_id` every time.
#[test]
fn a_re_derive_still_writes_the_volume_for_a_work_no_hand_document_has_touched() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    // Simulate a stray value in `volume` with no `volume_hand` behind it, so
    // this test would fail loudly if the write read anything weaker than
    // `volume_hand` (a non-NULL `volume`, say).
    conn.execute("UPDATE work SET volume = 99.0", [])
        .expect("simulate a value nothing actually applied");

    derive::derive(&conn).expect("second derive");

    let volumes: Vec<Option<f64>> = conn
        .prepare("SELECT volume FROM work ORDER BY volume")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        volumes,
        vec![None, Some(1.0), Some(2.0)],
        "with no migrated library document, the rules' own answer must win, not the \
         stray value, the chapter entry's none among them: {volumes:?}"
    );
}

thread_local! {
    static WAL_COMMITS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// The commits `conn` writes to its WAL while `pass` runs — the ones that wait
/// for the disk. SQLite's commit hook would also count a write statement that
/// changed nothing, which writes no frame and costs no sync; the WAL hook
/// fires only for a commit that wrote frames. It takes a plain `fn`, hence
/// the thread-local: SQLite calls it on the thread running the statement.
///
/// Setting a WAL hook replaces the automatic checkpoint, which is SQLite's own
/// WAL hook, so this sets the default back afterwards.
fn wal_commits_during<T>(
    conn: &mut rusqlite::Connection,
    pass: impl FnOnce(&rusqlite::Connection) -> T,
) -> (usize, T) {
    fn count(_: &mut rusqlite::hooks::Wal, _: std::os::raw::c_int) -> rusqlite::Result<()> {
        WAL_COMMITS.with(|n| n.set(n.get() + 1));
        Ok(())
    }
    WAL_COMMITS.with(|n| n.set(0));
    conn.wal_hook(Some(count)).expect("hooks");
    let out = pass(conn);
    conn.wal_hook(
        None::<fn(&mut rusqlite::hooks::Wal, std::os::raw::c_int) -> rusqlite::Result<()>>,
    )
    .expect("unhooks");
    conn.pragma_update(None, "wal_autocheckpoint", 1000)
        .expect("restoring the automatic checkpoint");
    (WAL_COMMITS.with(std::cell::Cell::get), out)
}

/// The write transactions `conn` commits while `pass` runs, counted by the
/// commit hook, so one whose statements changed nothing counts too: it still
/// held the write lock a save waits for (O272).
pub(crate) fn commits_during<T>(
    conn: &mut Connection,
    pass: impl FnOnce(&Connection) -> T,
) -> (usize, T) {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let commits = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&commits);
    conn.commit_hook(Some(move || {
        counted.fetch_add(1, Ordering::SeqCst);
        false
    }))
    .expect("hooks");
    let out = pass(conn);
    conn.commit_hook(None::<fn() -> bool>).expect("unhooks");
    (commits.load(Ordering::SeqCst), out)
}

/// **O210: a derive commits each work it writes once.** Every commit waits
/// for the disk.
///
/// Counted on a second derive that has something to write on every work and
/// no rekey: each edition's language is changed behind its back. On disk,
/// because an in-memory store has no WAL.
#[test]
fn a_derive_commits_each_work_it_writes_once() {
    let tree = fixture();
    let store = crate::tests::tempdir("derive-commits");
    let library = Library::open(&store.path().join("library.db")).expect("open");
    let mut conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    conn.execute("UPDATE edition SET language = 'stale'", [])
        .expect("a value the next derive writes back");

    let (commits, report) = wal_commits_during(&mut conn, derive::derive);
    let report = report.expect("second derive");

    assert_eq!(
        report.works, 3,
        "the fixture's two volumes and its chapter entry: {report:?}"
    );
    assert_eq!(commits, 3, "one commit per work: {report:?}");
    assert!(
        edition_metadata(&conn)
            .iter()
            .all(|(_, _, language)| language.is_none()),
        "the fixture: the derive wrote each work back: {:?}",
        edition_metadata(&conn)
    );
}

/// O272: a derive over a store it already derived, with nothing changed,
/// takes no write transaction and changes no row, so a quiet scan's derive
/// never holds the write lock a page turn's save waits for.
///
/// The fixture reaches every write a derive makes on a held work: chapters
/// from names, a member under two directories, an edition no longer named, a
/// refused kind (counted every pass), an open proposal (raised every pass)
/// and hand values the derive would not reach. Its report must equal a pass
/// that writes every work.
#[test]
fn a_derive_over_unchanged_files_writes_nothing() {
    let tree = fixture();
    let chapters = chaptered();
    let (first, second) = crate::tests::a_copy_of_one_volume();
    let store = crate::tests::tempdir("derive-quiet");
    let db = store.path().join("library.db");
    let library = Library::open(&db).expect("open");
    let mut conn = library.conn();
    for dir in [tree.path(), chapters.path(), first.path(), second.path()] {
        let root = scan::add_root(&conn, dir).expect("add");
        scan::scan_root(&conn, &root).expect("scan");
    }
    let chapters_root = scan::roots(&conn)
        .expect("lists")
        .into_iter()
        .find(|r| r.path == chapters.path().canonicalize().expect("canonical"))
        .expect("the chapters' directory");
    let _volume = beside_their_volume(&conn, &chapters_root);
    a_rule_setting(&conn, Some("bonus"), Some("Japanese"));
    derive::derive(&conn).expect("first derive");
    record_known_title(
        &conn,
        "Go-Toubun no Hanayome",
        "Kaguya-sama - Alt Translated",
    );
    a_kept_edition(&conn, chapters.path());
    // Hand and column set together, as the product's writers set them, so a
    // check that compared the column with the derived value would rewrite it.
    let edition =
        "(SELECT edition_id FROM member WHERE path LIKE '%Go-Toubun no Hanayome - v01 (2019)')";
    let work = format!("(SELECT work_id FROM edition WHERE id = {edition})");
    conn.execute_batch(&format!(
        "UPDATE work SET series_id_hand = {series}, series_id = {series},
                         volume_hand = 7, volume = 7
          WHERE id = {work};
         UPDATE edition SET label_hand = 'by hand', label = 'by hand',
                            kind_hand = 'official', kind = 'official',
                            language_hand = 'en', language = 'en'
          WHERE id = {edition}",
        series = another_series(&work),
    ))
    .expect("a work edited by hand");
    conn.execute("UPDATE edition SET language = 'stale'", [])
        .expect("a value the next derive writes back");
    let writing = derive::derive(&conn).expect("a derive that writes every work");

    assert!(
        writing.unrecognised_kinds > 0 && writing.kept_editions > 0,
        "the fixture: a refused kind and a kept edition: {writing:?}"
    );
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT count(*) FROM edition e JOIN work w ON w.id = e.work_id
                  WHERE e.id = {edition} AND w.series_id = w.series_id_hand
                    AND w.volume = 7 AND e.label = 'by hand' AND e.kind = 'official'
                    AND e.language = 'en'"
            )
        ),
        1,
        "the fixture: a work written from its hand values"
    );
    assert!(
        scalar(
            &conn,
            "SELECT count(*) FROM proposal WHERE kind = 'same-series' AND state = 'open'"
        ) > 0,
        "the fixture: an open proposal about a known title"
    );
    assert!(
        scalar(
            &conn,
            "SELECT count(*) FROM member WHERE chapter_source = 'filename'"
        ) > 0,
        "the fixture: a chapter from a name"
    );
    assert!(
        scalar(
            &conn,
            "SELECT count(*) FROM (SELECT member_id FROM member_root
               GROUP BY member_id HAVING count(*) > 1)"
        ) > 0,
        "the fixture: a member under two directories"
    );

    let watcher = Connection::open(&db).expect("a second connection");
    let data_version = |c: &Connection| -> i64 {
        c.query_row("PRAGMA data_version", [], |r| r.get(0))
            .expect("data_version")
    };
    let seen = data_version(&watcher);
    let changes = conn.total_changes();
    let counter = crate::structure::version(&conn).expect("reads");

    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    let quiet = quiet.expect("a derive over nothing changed");

    assert_eq!(quiet, writing, "counted as a pass that writes");
    assert_eq!(commits, 0, "no write transaction committed");
    assert_eq!(conn.total_changes(), changes, "no row changed");
    assert_eq!(
        crate::structure::version(&conn).expect("reads"),
        counter,
        "the structure counter stays"
    );
    assert_eq!(
        data_version(&watcher),
        seen,
        "another connection sees no commit"
    );
}

/// O272: a dismissed proposal is never rescored, so a derive raising it at
/// another score takes no write transaction for it.
#[test]
fn a_derive_takes_no_write_for_a_dismissed_proposal_whose_score_moved() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    record_known_title(
        &conn,
        "Go-Toubun no Hanayome",
        "Kaguya-sama - Alt Translated",
    );
    derive::derive(&conn).expect("raises the known title proposal");
    let dismissed = "SELECT count(*) FROM proposal
                     WHERE kind = 'same-series' AND state = 'dismissed' AND score = 0.5";
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM proposal WHERE score = 0.5"),
        0,
        "the fixture: a score the derive does not give"
    );
    conn.execute(
        "UPDATE proposal SET state = 'dismissed', score = 0.5 WHERE kind = 'same-series'",
        [],
    )
    .expect("dismissed at that score");
    assert_eq!(scalar(&conn, dismissed), 1, "the fixture: one proposal");

    let (commits, report) = commits_during(&mut conn, derive::derive);
    report.expect("derives");

    assert_eq!(
        commits, 0,
        "no write transaction for the dismissed proposal"
    );
    assert_eq!(scalar(&conn, dismissed), 1, "left as it was dismissed");
}

fn record_known_title(conn: &Connection, series: &str, title: &str) {
    let inserted = conn
        .execute(
            "INSERT INTO series_title (series_id, title)
             SELECT id, ?2 FROM series WHERE sort_title = ?1",
            rusqlite::params![series, title],
        )
        .expect("records a known title");
    assert_eq!(inserted, 1, "one established series named {series}");
}

/// The lowest series id other than the one `work` (a subquery) is in.
fn another_series(work: &str) -> String {
    format!(
        "(SELECT min(id) FROM series WHERE id <> (SELECT series_id FROM work WHERE id = {work}))"
    )
}

/// Labels each edition `key` by hand, so a key change leaves it standing.
fn label_by_hand(conn: &Connection, key: &str) {
    let labelled = conn
        .execute(
            "UPDATE edition SET label_hand = 'Kept', label = 'Kept' WHERE key = ?1",
            [key],
        )
        .expect("labels the edition by hand");
    assert!(labelled > 0, "the fixture: an edition `{key}`");
}

/// Names the editions of `dir`'s directory `scan` and derives, so each work
/// there keeps its `raw` edition, labelled by hand first, beside the new one
/// ([`derive::DeriveReport::kept_editions`]).
fn a_kept_edition(conn: &Connection, dir: &std::path::Path) {
    let root = scan::roots(conn)
        .expect("lists")
        .into_iter()
        .find(|r| r.path == dir.canonicalize().expect("canonical"))
        .expect("the directory");
    let labelled = conn
        .execute(
            "UPDATE edition SET label_hand = 'Kept', label = 'Kept'
              WHERE id IN (SELECT edition_id FROM member WHERE root_id = ?1)",
            [root.id],
        )
        .expect("labels the old editions by hand");
    assert!(labelled > 0, "the fixture: an edition to keep");
    scan::update_root(
        conn,
        root.id,
        &scan::RootPatch {
            edition_key: Some(Some("scan".to_string())),
            ..Default::default()
        },
    )
    .expect("renames the directory's edition");
    let report = derive::derive(conn).expect("derives the new edition");
    assert!(report.kept_editions > 0, "the fixture: {report:?}");
}

/// Every row of the structure a derive writes, without row ids.
fn work_rows(conn: &Connection) -> String {
    let rows = |sql: &str| -> Vec<String> {
        let mut stmt = conn.prepare(sql).expect(sql);
        let n = stmt.column_count();
        stmt.query_map([], |r| {
            (0..n)
                .map(|i| {
                    r.get::<_, rusqlite::types::Value>(i)
                        .map(|v| format!("{v:?}"))
                })
                .collect::<Result<Vec<_>, _>>()
                .map(|v| v.join("|"))
        })
        .expect(sql)
        .collect::<Result<_, _>>()
        .expect(sql)
    };
    format!(
        "works {:?}\neditions {:?}\nmembers {:?}\ndirectories {:?}",
        rows("SELECT content_key, series_id, volume FROM work ORDER BY content_key"),
        rows(
            "SELECT w.content_key, e.key, e.label, e.label_hand, e.label_derived, e.kind,
                    e.language
               FROM edition e JOIN work w ON w.id = e.work_id ORDER BY 1, 2"
        ),
        rows(
            "SELECT w.content_key, e.key, m.ordinal, m.path, m.sha256, m.pages,
                    m.chapter_declared, m.chapter_source, m.root_id
               FROM member m JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id ORDER BY 1, 2, 3"
        ),
        rows(
            "SELECT e.key, m.path, mr.root_id FROM member_root mr
               JOIN member m ON m.id = mr.member_id
               JOIN edition e ON e.id = m.edition_id ORDER BY 1, 2, 3"
        ),
    )
}

/// O272: a held work is skipped only where the derive would write nothing to
/// it. Each change moves one thing a derive writes on a work whose files have
/// not changed, and the next derive puts it back.
#[test]
fn a_derive_writes_back_what_a_held_work_no_longer_holds() {
    let tree = fixture();
    let chapters = chaptered();
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    for dir in [tree.path(), chapters.path()] {
        let root = scan::add_root(&conn, dir).expect("add");
        scan::scan_root(&conn, &root).expect("scan");
    }
    let chapters_root = scan::roots(&conn)
        .expect("lists")
        .into_iter()
        .find(|r| r.path == chapters.path().canonicalize().expect("canonical"))
        .expect("the chapters' directory");
    let _volume = beside_their_volume(&conn, &chapters_root);
    derive::derive(&conn).expect("first derive");
    a_kept_edition(&conn, chapters.path());
    let held = work_rows(&conn);

    let kept = "(SELECT id FROM edition WHERE key = 'raw'
                  AND work_id IN (SELECT work_id FROM edition WHERE key = 'scan'))";
    let named = format!("(SELECT id FROM edition WHERE id NOT IN {kept})");
    let edition = format!("(SELECT min(id) FROM edition WHERE id IN {named})");
    let member = format!("(SELECT min(id) FROM member WHERE edition_id IN {named})");
    let chaptered = format!(
        "(SELECT min(id) FROM member WHERE edition_id IN {named} AND chapter_source = 'filename'
           AND path LIKE '%/Chaptered/%')"
    );
    let changes = [
        ("the series", "UPDATE work SET series_id = NULL".to_string()),
        ("the volume", "UPDATE work SET volume = 99".to_string()),
        (
            "the derived label",
            format!("UPDATE edition SET label_derived = NULL WHERE id = {edition}"),
        ),
        (
            "the label",
            format!("UPDATE edition SET label = 'elsewhere' WHERE id = {edition}"),
        ),
        (
            "the kind",
            format!("UPDATE edition SET kind = 'fan' WHERE id = {edition}"),
        ),
        (
            "the language",
            format!("UPDATE edition SET language = 'xx' WHERE id = {edition}"),
        ),
        (
            "an edition",
            "DELETE FROM edition WHERE id = (SELECT max(id) FROM edition)".to_string(),
        ),
        (
            "a member",
            format!(
                "DELETE FROM member WHERE id = (SELECT max(id) FROM member WHERE edition_id = (SELECT edition_id FROM member WHERE id = {chaptered}))"
            ),
        ),
        (
            "an ordinal",
            format!("UPDATE member SET ordinal = ordinal + 5 WHERE id = {member}"),
        ),
        (
            "a path",
            format!("UPDATE member SET path = path || '.moved' WHERE id = {member}"),
        ),
        (
            "a digest",
            format!("UPDATE member SET sha256 = 'beef' WHERE id = {member}"),
        ),
        (
            "a page count",
            format!("UPDATE member SET pages = pages + 1 WHERE id = {member}"),
        ),
        (
            "a directory",
            format!("UPDATE member SET root_id = NULL WHERE id = {member}"),
        ),
        (
            "a directory column alone",
            format!(
                "UPDATE member SET root_id = NULL WHERE id = {member};
                 INSERT INTO member_root (member_id, root_id)
                 SELECT {member}, min(id) FROM root"
            ),
        ),
        (
            "a directory row",
            format!("DELETE FROM member_root WHERE member_id = {member}"),
        ),
        (
            "a chapter",
            format!("UPDATE member SET chapter_declared = 99 WHERE id = {chaptered}"),
        ),
        (
            "a kept edition's chapter",
            format!(
                "UPDATE member SET chapter_declared = 3, chapter_source = 'filename' WHERE id = (SELECT min(id) FROM member WHERE edition_id IN {kept})"
            ),
        ),
    ];
    for (what, sql) in changes {
        conn.execute_batch(&sql).expect(&sql);
        assert_ne!(work_rows(&conn), held, "the fixture: {what} moved");
        derive::derive(&conn).expect("derives");
        assert_eq!(work_rows(&conn), held, "{what} is written back");
    }

    // A hand value set without its column, which no writer of the product
    // leaves, so only a check that reads the hand value sees the change.
    let edition =
        "(SELECT edition_id FROM member WHERE path LIKE '%Go-Toubun no Hanayome - v01 (2019)')";
    let work = format!("(SELECT work_id FROM edition WHERE id = {edition})");
    let series = another_series(&work);
    for (table, row, column, value) in [
        ("work", work.as_str(), "series_id", series.as_str()),
        ("work", work.as_str(), "volume", "7"),
        ("edition", edition, "label", "'by hand'"),
        ("edition", edition, "kind", "'official'"),
        ("edition", edition, "language", "'en'"),
    ] {
        let set =
            |value: &str| format!("UPDATE {table} SET {column}_hand = {value} WHERE id = {row}");
        let follows = format!("SELECT {column} IS {column}_hand FROM {table} WHERE id = {row}");
        conn.execute_batch(&set(value)).expect(column);
        assert_eq!(
            scalar(&conn, &follows),
            0,
            "the fixture: {column}_hand moved"
        );
        derive::derive(&conn).expect("derives");
        assert_eq!(
            scalar(&conn, &follows),
            1,
            "{column}_hand is written to {column}"
        );
        conn.execute_batch(&set("NULL")).expect(column);
        derive::derive(&conn).expect("derives");
        assert_eq!(
            work_rows(&conn),
            held,
            "{column} is derived again once its hand value is cleared"
        );
    }

    // Twins share a digest, and which one's chapter the restore keeps is open
    // (`import::held_member_meta`), so this pins only that the check agrees
    // with the write: the work is written once and then left alone.
    conn.execute_batch(&format!(
        "UPDATE member SET chapter_source = 'hand' WHERE id = {chaptered}"
    ))
    .expect("a hand chapter on a member whose kept twin has none");
    assert_ne!(
        work_rows(&conn),
        held,
        "the fixture: a chapter source moved"
    );
    let (written, _) = commits_during(&mut conn, |conn| derive::derive(conn).expect("derives"));
    let after = work_rows(&conn);
    let (again, _) = commits_during(&mut conn, |conn| derive::derive(conn).expect("derives"));
    assert_eq!(written, 1, "the restore's chapter is written");
    assert_eq!(again, 0, "and the next pass leaves it");
    assert_eq!(work_rows(&conn), after, "as the pass before left it");
}

/// O272: where a hand-set volume puts one work at another's address, the
/// derive counts a rekey on every pass (`write_work` reads the address first),
/// and a pass that could skip the other work counts it as a writing pass does.
#[test]
fn a_rekey_at_an_address_another_work_holds_is_counted_on_every_pass() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    conn.execute(
        "UPDATE work SET volume_hand = 2, volume = 2 WHERE volume = 1",
        [],
    )
    .expect("volume 1 set to 2 by hand");

    let first = derive::derive(&conn).expect("derives");
    let second = derive::derive(&conn).expect("derives again");

    assert_eq!(first.rekeyed, 1, "the fixture: {first:?}");
    assert_eq!(second, first, "counted as the pass before");
}

/// Every edition's `(key, kind, language)`, in a fixed order — the shape an
/// assertion about the two columns `derive::write_edition_metadata` writes
/// needs, since `SELECT … LIMIT 1` would pass on a library where only one of
/// two editions was written.
fn edition_metadata(conn: &rusqlite::Connection) -> Vec<(String, Option<String>, Option<String>)> {
    conn.prepare("SELECT key, kind, language FROM edition ORDER BY key, id")
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect")
}

/// `(kind, language)` as owned strings, so an assertion reads as the two
/// values rather than as a tower of `Some("…".to_string())`.
fn metadata(kind: Option<&str>, language: Option<&str>) -> (Option<String>, Option<String>) {
    (kind.map(str::to_string), language.map(str::to_string))
}

/// A rule that names an edition kind and a language over the fixture's own
/// series — the two columns the accept form offers as controls, written the
/// way `proposals::accept_with` writes them.
fn a_rule_setting(conn: &rusqlite::Connection, kind: Option<&str>, language: Option<&str>) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_kind, set_language)
         VALUES (99, 'prefix', 'Go-Toubun no Hanayome/', 'path', ?1, ?2)",
        rusqlite::params![kind, language],
    )
    .expect("the rule an accept would have written");
}

#[test]
fn a_rules_edition_kind_and_language_reach_the_edition_row() {
    // Accepting an `edition-of` proposal writes a rule holding
    // `set_kind = 'official'`, and the next scan derives the edition that rule
    // names; that edition's `kind` has to come out `official`.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    a_rule_setting(&conn, Some("official"), Some("Japanese"));

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.unrecognised_kinds, 0);
    let held = edition_metadata(&conn);
    assert_eq!(
        held.iter()
            .map(|(_, kind, language)| (kind.clone(), language.clone()))
            .collect::<Vec<_>>(),
        vec![
            metadata(Some("official"), Some("Japanese")),
            metadata(Some("official"), Some("Japanese")),
            metadata(None, None),
        ],
        "both of Go-Toubun's editions are under the rule's prefix, and the chapter \
         entry's, outside it, takes neither: {held:?}",
    );
}

#[test]
fn a_rule_that_stops_naming_a_kind_clears_the_one_the_last_derive_wrote() {
    // The half that makes the control usable more than once. Filling only a
    // NULL would have been the safer-looking rule and would have frozen the
    // first answer a person ever gave: `import::replace_editions` restores
    // these two columns across its own delete-and-reinsert, so nothing else
    // would ever remove the stale value.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    a_rule_setting(&conn, Some("official"), Some("Japanese"));
    derive::derive(&conn).expect("first derive");

    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("the person edits the rule back");
    derive::derive(&conn).expect("second derive");

    let held = edition_metadata(&conn);
    assert!(
        held.iter()
            .all(|(_, kind, language)| kind.is_none() && language.is_none()),
        "a rule that resolves nothing leaves nothing standing: {held:?}",
    );
}

#[test]
fn an_edition_kind_the_closed_set_does_not_hold_is_refused_and_counted() {
    // `edition.kind` is `raw | official | fan` and `rule.set_kind` is a bare
    // `TEXT` column, so a rule can carry a word the column cannot. Storing it
    // would cost more than the typo: `librarydoc::of` refuses an unrecognised
    // stored kind, so the work would stop describing and stop exporting —
    // which is what the last assertion here pins.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    a_rule_setting(&conn, Some("bonus"), Some("Japanese"));

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        report.unrecognised_kinds, 2,
        "one per edition the rule reached, so a person is told rather than left \
         wondering why the kind never moved",
    );
    let held = edition_metadata(&conn);
    assert!(
        held.iter().all(|(_, kind, _)| kind.is_none()),
        "the word the column cannot hold is not stored: {held:?}",
    );
    assert_eq!(
        held.iter()
            .map(|(_, _, language)| language.as_deref())
            .collect::<Vec<_>>(),
        [Some("Japanese"), Some("Japanese"), None],
        "and the field that was fine is still written on both editions the rule \
         reached, the chapter entry's outside it holding none: {held:?}",
    );
    let work_id: i64 = conn
        .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |r| r.get(0))
        .expect("a work");
    assert!(
        crate::librarydoc::of(&conn, work_id).is_ok(),
        "the work still describes, which is the whole reason the value is dropped",
    );
}

#[test]
fn a_hand_applied_library_documents_edition_kind_outlives_a_re_derive() {
    // `librarydoc::apply` is the only other production writer of a value into
    // `edition.kind` and `edition.language`, and it sets `kind_hand` and
    // `language_hand` with them, which a re-derive's `COALESCE` keeps over the
    // rules' answer — as `work.volume` and `work.series_id` keep theirs two
    // lines away.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let hand: i64 = conn
        .query_row("SELECT id FROM work ORDER BY volume LIMIT 1", [], |r| {
            r.get(0)
        })
        .expect("the volume 1 work");
    crate::migrate::record_absorbed(&conn, hand, crate::migrate::LIBRARY, true)
        .expect("marks this work's library metadata as this library's own");
    conn.execute(
        // The provenance columns, for the reason the volume test above
        // gives (O80, migration 011).
        "UPDATE edition
            SET kind_hand = 'fan', kind = 'fan',
                language_hand = 'English', language = 'English'
          WHERE work_id = ?1",
        [hand],
    )
    .expect("what the document said");
    a_rule_setting(&conn, Some("official"), Some("Japanese"));

    derive::derive(&conn).expect("second derive, over the same unchanged files");

    let (kind, language): (Option<String>, Option<String>) = conn
        .query_row(
            "SELECT kind, language FROM edition WHERE work_id = ?1",
            [hand],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the absorbed work's edition");
    assert_eq!(
        (kind, language),
        metadata(Some("fan"), Some("English")),
        "the document owns this work's edition metadata, so the rule does not reach it",
    );
    // And the hand columns do not quiet the whole library: the other work,
    // which no document has touched, follows the rule.
    let (kind, language): (Option<String>, Option<String>) = conn
        .query_row(
            "SELECT kind, language FROM edition WHERE work_id != ?1",
            [hand],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the untouched work's edition");
    assert_eq!(
        (kind, language),
        metadata(Some("official"), Some("Japanese"))
    );
}

#[test]
fn an_edition_takes_the_kind_of_the_first_member_that_resolved_one() {
    // One edition can gather entries the rules answered differently — this
    // fixture's volume arrives as two part directories, and only the
    // second in page order is under the rule's prefix. Reading the kind off
    // the first member alone would answer NULL here and would throw away a
    // root's `default_kind` the moment a file from another root sorted first.
    let tree = in_parts();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_kind)
         VALUES (99, 'prefix', 'Split/Split - v03 - part10', 'path', 'fan')",
        [],
    )
    .expect("a rule reaching only the later part");

    derive::derive(&conn).expect("derive");

    // `part9` sorts before `part10` in page order — that is what `in_parts()`
    // is built to make true — so this is the second member's answer, reached
    // past the first member's silence.
    assert_eq!(
        edition_metadata(&conn),
        vec![("raw".to_string(), Some("fan".to_string()), None)],
    );
}

#[test]
fn a_member_directly_under_the_root_keeps_its_whole_name_as_the_title() {
    // `work.title` is what a reader sees, what `work_fts` indexes and, for a
    // book with no series or volume, what the slug is built from (O282). A
    // member with no directory above it has no `/`
    // in its `rel_path`, and taking "the part after the last slash" of a
    // string with no slash is one off-by-one away from `lone - v01`.
    let tree = flat();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    let (title, slug): (String, String) = conn
        .query_row("SELECT title, slug FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("work");
    assert_eq!(title, "Alone - v01");
    assert_eq!(slug, "alone-v01");
}

#[test]
fn a_volume_less_work_still_matches_itself_on_the_next_derive() {
    // `volume` is nullable and `NULL = NULL` is NULL in SQL, so the hub
    // lookup uses `IS`. With `=` a one-shot never matches the row it already
    // minted: the hub is chosen fresh, an arriving edition whose key sorts
    // first takes it, `content_key` moves with it, and `import` inserts a
    // second work — leaving the reader's progress and notes on the first.
    //
    // Both roots are placed in one series so their volume-less editions share
    // a series-scoped `Alone::Path` key across roots.
    let first = oneshot("derive-oneshot-a", 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (50, 'prefix', 'Oneshot/', 'path', 'Oneshot')",
        [],
    )
    .expect("series rule for the volume-less work");
    let root =
        scan::add_root_in(&conn, first.path(), scan::InLibrary::Named("Manga")).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");

    let (id, volume): (i64, Option<f64>) = conn
        .query_row("SELECT id, volume FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("work");
    assert_eq!(volume, None, "nothing in the name says which volume it is");

    let second = oneshot("derive-oneshot-b", 5);
    let other =
        scan::add_root_in(&conn, second.path(), scan::InLibrary::Named("Manga")).expect("add");
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_edition_key)
         VALUES (99, ?1, 'prefix', '', 'path', 'colour')",
        [other.id],
    )
    .expect("a rule scoped to the second root");
    scan::scan_root(&conn, &other).expect("scan");
    let report = derive::derive(&conn).expect("second");

    assert_eq!(report.works, 1);
    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 1, "the same one-shot, not a second one");
    let (still, hub): (i64, String) = conn
        .query_row("SELECT id, hub FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("work");
    assert_eq!(still, id);
    assert_eq!(hub, "raw", "the hub was fixed when the work was created");
}

#[test]
fn an_entrys_own_key_takes_its_volume_else_its_captured_title_else_its_path() {
    // A volume is what groups, whatever title a rule also captured: keyed by
    // the title too, two editions of volume 2 titled differently would be two
    // works.
    assert_eq!(
        derive::own_key(
            Some("Alpha"),
            Some(2.0),
            None,
            Some("Ignored"),
            None,
            1,
            "a/x.cbz"
        ),
        (
            Some("Alpha".to_string()),
            Some(2.0f64.to_bits()),
            None,
            None
        ),
    );
    // With no volume, the captured title comes before the path, so two
    // translations a rule titles alike are one work.
    assert_eq!(
        derive::own_key(Some("Alpha"), None, None, Some("Book"), None, 1, "a/y.cbz"),
        (
            Some("Alpha".to_string()),
            None,
            None,
            Some(derive::Alone::Titled("Book".to_string())),
        ),
    );
    assert_eq!(
        derive::own_key(Some("Alpha"), None, None, None, None, 1, "a/z.cbz"),
        (
            Some("Alpha".to_string()),
            None,
            None,
            Some(derive::Alone::Path("a/z.cbz".to_string())),
        ),
    );
    // In no series, untitled entries include their root so equal relative
    // paths in unrelated roots stay apart, while an explicit title capture
    // under the same parent scope still groups across roots.
    assert_eq!(
        derive::own_key(None, None, None, None, None, 1, "raw-mono"),
        (
            None,
            None,
            None,
            Some(derive::Alone::InRoot {
                root_id: 1,
                rel_path: "raw-mono".to_string(),
            }),
        ),
    );
    assert_eq!(
        derive::own_key(None, None, None, None, None, 2, "raw-mono"),
        (
            None,
            None,
            None,
            Some(derive::Alone::InRoot {
                root_id: 2,
                rel_path: "raw-mono".to_string(),
            }),
        ),
    );
    assert_eq!(
        derive::own_key(None, None, None, None, None, 1, ""),
        (
            None,
            None,
            None,
            Some(derive::Alone::InRoot {
                root_id: 1,
                rel_path: String::new(),
            }),
        ),
    );
    assert_ne!(
        derive::own_key(None, None, None, None, None, 1, ""),
        derive::own_key(None, None, None, None, None, 2, ""),
    );
    assert_eq!(
        derive::own_key(
            None,
            None,
            None,
            Some("Stone"),
            None,
            1,
            "Author/Stone [en]/a.cbz"
        ),
        derive::own_key(
            None,
            None,
            None,
            Some("Stone"),
            None,
            2,
            "Author/Stone [ko]/b.cbz"
        ),
    );

    // A loose chapter files under its series' entry, whatever title a rule
    // captured or path it has; in no series its path is scoped to its root.
    assert_eq!(
        derive::own_key(
            Some("Alpha"),
            None,
            None,
            Some("Book"),
            Some(&[1]),
            1,
            "a/c001.cbz"
        ),
        (
            Some("Alpha".to_string()),
            None,
            None,
            Some(derive::Alone::Chapters { libraries: vec![1] }),
        ),
    );
    assert_eq!(
        derive::own_key(None, None, None, None, Some(&[1]), 1, "c001.cbz"),
        (
            None,
            None,
            None,
            Some(derive::Alone::InRoot {
                root_id: 1,
                rel_path: "c001.cbz".to_string(),
            }),
        ),
    );
}

#[test]
fn own_keys_sort_volume_less_first_then_by_volume_and_keep_half_volumes_apart() {
    // Whatever walks groups in key order meets a series' volumes as a reader
    // numbers them, not as their names sort (`v10` before `v2`). Sorted
    // stably by key alone, so two volumes keyed alike keep their input order
    // and show as out of place.
    let volumes = [None, Some(10.0), Some(2.0), Some(1.5), Some(1.0)];
    let mut keyed: Vec<_> = volumes
        .iter()
        .map(|&volume| {
            (
                derive::own_key(Some("Alpha"), volume, None, None, None, 1, "a/x.cbz"),
                volume,
            )
        })
        .collect();
    keyed.sort_by(|a, b| a.0.cmp(&b.0));
    let order: Vec<Option<f64>> = keyed.into_iter().map(|(_, volume)| volume).collect();
    assert_eq!(order, [None, Some(1.0), Some(1.5), Some(2.0), Some(10.0)]);
    // A half-volume is a volume of its own ("omnibus and half-volumes exist"),
    // not more pages of the whole one below it.
    assert_ne!(
        derive::own_key(Some("Alpha"), Some(1.0), None, None, None, 1, "a/x.cbz"),
        derive::own_key(Some("Alpha"), Some(1.5), None, None, None, 1, "a/x.cbz"),
    );
}

/// The own key an early pass holds a group back by is the key `place` files
/// the entry under (O314 design §7), so a waiting file holds back the group it
/// will join. Over a range beside the volume it starts, two copies of that
/// volume, a volume-less file and standalone entries at one relative path in
/// two roots, every candidate `place` files sits under its own key. A copy or
/// spare by bytes goes to its primary's group instead, so the fixture holds none.
#[test]
fn every_candidate_place_files_sits_under_its_own_key() {
    let tree = crate::tests::tempdir("own-key-place");
    let first_dir = tree.path().join("first");
    let second_dir = tree.path().join("second");
    let files = [
        ("Alpha/Alpha Extras.cbz", 1),
        ("Alpha/Alpha v01-03.cbz", 2),
        ("Alpha/Alpha v01.cbz", 3),
        ("Alpha/Alpha v01b.cbz", 4),
    ];
    for (rel_path, pages) in files {
        write_archive(&first_dir.join(rel_path), pages);
    }
    write_pages(&first_dir.join("raw-mono"), 2);
    write_pages(&second_dir.join("raw-mono"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let first = scanned_root(&conn, &first_dir, None);
    let second = scanned_root(&conn, &second_dir, None);
    let (engine, _) = crate::rules::Engine::load(&conn).expect("rules");
    let roots = scan::roots(&conn).expect("lists");
    let frozen = std::collections::HashSet::new();
    let setup = derive::setup(&conn, &[]).expect("reads the setup");
    let mut report = derive::DeriveReport::default();
    let watch = &crate::progress::Unwatched;
    let Outcome::Done((input, _)) =
        derive::read_input(&conn, &engine, &roots, &frozen, watch, &mut report, false)
            .expect("reads")
    else {
        panic!("nothing cancels the read");
    };
    let (matched, reaching) = (&setup.matched, &setup.reaching);
    let own: BTreeMap<(i64, String), derive::GroupKey> = input
        .iter()
        .flat_map(|(root, kept)| {
            kept.iter().map(move |(seen, _)| {
                (
                    (root.id, seen.entry.rel_path.clone()),
                    derive::own_key_of(seen, root, matched, reaching),
                )
            })
        })
        .collect();
    let Outcome::Done(grouped) =
        derive::grouped(&conn, &setup, watch, derive::Mode::Full, &mut report).expect("groups")
    else {
        panic!("nothing cancels the grouping");
    };

    let mut filed: Vec<((i64, String), bool)> = grouped
        .groups
        .iter()
        .flat_map(|(key, group)| {
            group.editions.values().flatten().map(|candidate| {
                let id = (candidate.root_id, candidate.rel_path.clone());
                let matched = own.get(&id) == Some(key);
                (id, matched)
            })
        })
        .collect();
    filed.sort();

    let mut expected: Vec<((i64, String), bool)> = files
        .into_iter()
        .map(|(rel_path, _)| ((first.id, rel_path.to_string()), true))
        .chain([
            ((first.id, "raw-mono".to_string()), true),
            ((second.id, "raw-mono".to_string()), true),
        ])
        .collect();
    expected.sort();
    assert_eq!(filed, expected, "each file under its own key");
    assert_eq!(
        grouped.groups.len(),
        5,
        "the fixture: range, volume 1, volume-less in series, and two standalone entries are five groups"
    );
}

/// A watch asked to stop from the start.
struct Stopped;

impl crate::progress::Watch for Stopped {
    fn at(&self, _step: Step, _done: u64, _of: Option<u64>) {}

    fn cancelled(&self) -> bool {
        true
    }
}

/// The input an early pass reads: it hashes nothing, so it sizes nothing,
/// and reads no cancel flag, since the only step a cancel here interrupts is
/// sizing. The controls show the fixture sized and cancelled when asked.
#[test]
fn the_input_read_without_sizes_sizes_no_folder_and_reads_no_cancel() {
    let tree = crate::tests::tempdir("derive-input-unsized");
    write_archive(&tree.path().join("Alpha").join("Alpha v01.cbz"), 2);
    write_pages(&tree.path().join("Beta").join("Beta v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    let (engine, _) = crate::rules::Engine::load(&conn).expect("rules");
    let roots = scan::roots(&conn).expect("lists");
    let read = |watch: &dyn crate::progress::Watch, size: bool| {
        let mut report = derive::DeriveReport::default();
        match derive::read_input(
            &conn,
            &engine,
            &roots,
            &std::collections::HashSet::new(),
            watch,
            &mut report,
            size,
        )
        .expect("reads")
        {
            Outcome::Done((input, _)) => Some(
                input
                    .iter()
                    .flat_map(|(_, kept)| kept)
                    .filter(|(seen, _)| derive::hashes(seen))
                    .map(|(seen, bytes)| (seen.entry.rel_path.clone(), bytes.is_some()))
                    .collect::<Vec<_>>(),
            ),
            Outcome::Cancelled(_) => None,
        }
    };

    let without_sizes = read(&Stopped, false);

    assert_eq!(
        without_sizes,
        Some(vec![
            ("Alpha/Alpha v01.cbz".to_string(), false),
            ("Beta/Beta v01".to_string(), false),
        ]),
        "read whole, with no bytes for either"
    );
    assert_eq!(
        read(&crate::progress::Unwatched, true),
        Some(vec![
            ("Alpha/Alpha v01.cbz".to_string(), true),
            ("Beta/Beta v01".to_string(), true),
        ]),
        "the control: sized when asked"
    );
    assert_eq!(
        read(&Stopped, true),
        None,
        "the control: the folder's sizing reads the flag"
    );
}

#[test]
fn a_container_that_would_not_open_is_counted_rather_than_written_with_no_pages() {
    // The walk swallowed `member_pages`' refusal so one truncated download
    // would not leave a whole library unscanned, and recorded the row with
    // its format and a NULL count. `member.pages` is NOT NULL, so there is
    // nothing honest for derivation to write — and the volume it names must
    // not become a work with a page count invented for it.
    let tree = fixture();
    std::fs::write(
        tree.path()
            .join("Go-Toubun no Hanayome")
            .join("Go-Toubun no Hanayome - v03.cbz"),
        b"PK\x03\x04",
    )
    .expect("four bytes of zip signature and nothing behind them");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("a bad archive is not a failed derive");

    assert_eq!(
        report.works, 3,
        "v01, v02 and the chapter entry, and not the truncated v03"
    );
    assert_eq!(
        report.unreadable,
        derive::Unreadable {
            by_format: formats(&[("7z", 1)]),
            uncounted: vec![under(
                &root,
                "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v03.cbz"
            )],
            ..derive::Unreadable::default()
        },
        "the 7-Zip file, and the archive that would not open, named"
    );
    let volumes: i64 = conn
        .query_row("SELECT count(*) FROM work WHERE volume = 3.0", [], |r| {
            r.get(0)
        })
        .expect("count");
    assert_eq!(volumes, 0);
}

#[test]
fn a_rule_that_captures_a_title_decides_the_works_own() {
    // The `title` capture is the one field of `Resolved` that reaches
    // `work.title` — what a reader sees, what `work_fts` indexes and, for a
    // book with no series or volume, what the slug is built from (O282).
    // Without it the name on disk is the only answer, and
    // `- v01 (2019)` is a scene tag rather than a title.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^(?<title>.+) \\(\\d{4}\\)$', 'name')",
        [],
    )
    .expect("a rule that strips the year");

    derive::derive(&conn).expect("derive");

    let titles: Vec<String> = conn
        .prepare("SELECT title FROM work ORDER BY volume")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        titles,
        vec![
            "Chapter 1".to_string(),
            "Go-Toubun no Hanayome - v01".to_string(),
            "Go-Toubun no Hanayome - v02".to_string(),
        ],
        "the volumes take the captured title, and the chapter entry is titled from \
         what it holds"
    );
}

/// A root holding a three-page archive at each of `rel_paths`.
fn archives(label: &str, rel_paths: &[&str]) -> crate::tests::TempDir {
    let dir = crate::tests::tempdir(label);
    for rel in rel_paths {
        write_archive(&dir.path().join(rel), 3);
    }
    dir
}

/// Every work's `(volume, slug, title, title_derived)`, by id.
fn minted(conn: &Connection) -> Vec<(Option<f64>, String, String, String)> {
    conn.prepare("SELECT volume, slug, title, title_derived FROM work ORDER BY id")
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect")
}

fn minted_row(
    volume: Option<f64>,
    slug: &str,
    title: &str,
) -> (Option<f64>, String, String, String) {
    (volume, slug.into(), title.into(), title.into())
}

#[test]
fn a_scanned_volume_is_minted_its_series_and_volume_and_titled_without_its_extension() {
    // O282 and O284. v02's provisional title slug is already `berserk-v02`,
    // so the mint must not count the row's own slug as another's.
    let tree = archives(
        "derive-minted",
        &[
            "Berserk/Berserk - v01 (2003).cbz",
            "Berserk/Berserk v02.cbz",
        ],
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    derive::derive(&conn).expect("derive");

    let mut works = minted(&conn);
    works.sort_by(|a, b| a.0.partial_cmp(&b.0).expect("volumes compare"));
    assert_eq!(
        works,
        vec![
            minted_row(Some(1.0), "berserk-v01", "Berserk - v01 (2003)"),
            minted_row(Some(2.0), "berserk-v02", "Berserk v02"),
        ]
    );
}

#[test]
fn a_book_renumbered_by_hand_keeps_its_slug() {
    // The slug is an address, minted once (O282). The rule changes the
    // edition's kind, so the second derive rewrites the held row and runs
    // `write_work`'s tail, where an inserted row's slug is minted.
    let tree = archives("derive-renumbered", &["Berserk/Berserk - v01 (2003).cbz"]);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    conn.execute("UPDATE work SET volume_hand = 2, volume = 2", [])
        .expect("a person renumbers it");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_kind)
         VALUES (99, 'prefix', '', 'path', 'official')",
        [],
    )
    .expect("a rule that changes the edition");

    derive::derive(&conn).expect("second derive");

    let rows: Vec<(String, f64, Option<String>)> = conn
        .prepare("SELECT w.slug, w.volume, e.kind FROM work w JOIN edition e ON e.work_id = w.id")
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        rows,
        vec![("berserk-v01".to_string(), 2.0, Some("official".to_string()))],
        "the slug it was minted with, the hand volume, and the rule's kind — \
         proof the second derive wrote the row rather than leaving it"
    );
}

/// The range and volume 1 of one series under one key: before ranges, both
/// read volume 1 and were stitched into one edition.
const RANGE_AND_FIRST: [&str; 2] = ["Oshinoko/Oshinoko v01.cbz", "Oshinoko/Oshinoko v01-03.cbz"];

/// A fresh library over a root holding a three-page archive at each of
/// `rel_paths`, scanned.
fn ranged_library(label: &str, rel_paths: &[&str]) -> (crate::tests::TempDir, Library, scan::Root) {
    let tree = archives(label, rel_paths);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scan::add_root(&conn, tree.path()).expect("add");
        scan::scan_root(&conn, &root).expect("scan");
        root
    };
    (tree, library, root)
}

/// A rule after the built-in volume rule that reads `v01-03` as volume 1 and
/// so clears the range: the store every derive before ranges wrote. Two files
/// it reads as one volume under one key are copies now, one shown and the
/// other its spare, so [`stitch_as_before_copies`] makes them the one edition
/// of two members that store held.
fn read_ranges_as_their_first_volume(conn: &Connection) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^Oshinoko v(?<volume>\\d+)-\\d+', 'name')",
        [],
    )
    .expect("a rule that reads a range as its first volume");
}

/// That rule gone, so the next derive reads ranges.
fn read_ranges_again(conn: &Connection) {
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("drops the rule");
}

/// Each work's slug, volume and range end, by slug.
fn volumes_and_ends(conn: &Connection) -> Vec<(String, Option<f64>, Option<f64>)> {
    conn.prepare("SELECT slug, volume, volume_end FROM work ORDER BY slug")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the works")
}

/// **The derive owed since the upgrade to copies is paid by the first derive
/// to reach its end**, once every work holds its range end again, in a
/// commit of its own beside the range book's; a cancelled derive leaves it
/// owed, and a second derive commits nothing. The store as the upgrade left
/// it: the range book's end NULL and the row standing (`034_copies.sql`).
#[test]
fn the_first_derive_after_the_copies_upgrade_pays_the_derive_owed_and_a_second_writes_nothing() {
    let (_tree, library, _root) = ranged_library("derive-owed", &RANGE_AND_FIRST);
    let mut conn = library.conn();
    derive::derive(&conn).expect("derives");
    let derived = volumes_and_ends(&conn);
    assert_eq!(
        derived,
        [
            ("oshinoko-v01".to_owned(), Some(1.0), None),
            ("oshinoko-v01-03".to_owned(), Some(1.0), Some(3.0)),
        ],
        "the fixture: volume 1 and the range book"
    );
    conn.execute_batch(
        "UPDATE work SET volume_end = NULL; INSERT INTO derive_owed (id) VALUES (1);",
    )
    .expect("leaves the store as the upgrade does");
    let owed = |conn: &Connection| crate::matches::awaiting_a_derive(conn).expect("reads it");

    let cancelled = derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &Stopped)
        .expect("a cancelled derive");
    assert!(
        matches!(cancelled, Outcome::Cancelled(_)),
        "the fixture: the derive stopped"
    );
    assert!(owed(&conn), "a cancelled derive leaves the derive owed");

    let (commits, report) = commits_during(&mut conn, derive::derive);
    report.expect("derives");
    assert_eq!(
        volumes_and_ends(&conn),
        derived,
        "each work holds its end again"
    );
    assert!(!owed(&conn), "and the derive is paid");
    assert_eq!(
        commits, 2,
        "one commit for the range book's work and one for the derive owed"
    );

    let before = conn.total_changes();
    let (commits, report) = commits_during(&mut conn, derive::derive);
    report.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes() - before),
        (0, 0),
        "a second derive writes nothing"
    );
}

/// Work `work`'s spares stitched back into their edition after its shown
/// copy, keyed as a store before copies hashed it, as
/// `a_stitched_store_upgrades_onto_its_works` builds that store. Left keyed
/// by its shown copy alone, the work would be found by the content of a group
/// holding only that file, which no store before copies could hold.
fn stitch_as_before_copies(conn: &Connection, work: i64) {
    conn.execute_batch(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1 + ordinal, path, sha256, pages, root_id FROM spare;
         DELETE FROM spare;
         UPDATE edition SET shown_by = NULL;",
    )
    .expect("stitches the spares back in");
    let stitched = crate::project::sidecar(conn, work).expect("projects the stitched work");
    conn.execute(
        "UPDATE work SET content_key = ?1 WHERE id = ?2",
        rusqlite::params![
            crate::identity::content_key(&stitched).expect("hashes it"),
            work
        ],
    )
    .expect("the key a stitched store hashed");
}

/// The one work holding a member named `file`.
fn holder(conn: &Connection, file: &str) -> i64 {
    match holders_of(conn, file)[..] {
        [id] => id,
        ref held => panic!("{file} is held by {held:?}, not by one work"),
    }
}

type BookRow = ((Option<f64>, Option<f64>, String, String), Vec<String>);

/// Work `id`'s `(volume, volume_end, slug, title)`, and its members' file
/// names in edition and page order.
fn book(conn: &Connection, id: i64) -> BookRow {
    let row = conn
        .query_row(
            "SELECT volume, volume_end, slug, title FROM work WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap_or_else(|e| panic!("work {id}: {e}"));
    let paths: Vec<String> = conn
        .prepare(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
        )
        .expect("prepare")
        .query_map([id], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    let files = paths
        .iter()
        .map(|path| path.rsplit('/').next().unwrap_or_default().to_string())
        .collect();
    (row, files)
}

fn book_row(volume: f64, end: Option<f64>, slug: &str, title: &str, files: &[&str]) -> BookRow {
    (
        (Some(volume), end, slug.into(), title.into()),
        files.iter().map(|file| (*file).to_string()).collect(),
    )
}

/// The range is a book of its own beside volume 1, titled and slugged by its
/// range and counted; volume 1 holds its own file and nothing else. A second
/// derive commits nothing, so the end reads back as it was written.
#[test]
fn a_ranged_file_is_its_own_book() {
    let (_tree, library, _root) = ranged_library("derive-ranged", &RANGE_AND_FIRST);
    let mut conn = library.conn();

    let report = derive::derive(&conn).expect("derive");

    let (first, range) = (
        holder(&conn, "Oshinoko v01.cbz"),
        holder(&conn, "Oshinoko v01-03.cbz"),
    );
    assert_ne!(first, range, "two works");
    assert_eq!(
        book(&conn, first),
        book_row(
            1.0,
            None,
            "oshinoko-v01",
            "Oshinoko v01",
            &["Oshinoko v01.cbz"]
        ),
        "volume 1 as before, holding its own file only"
    );
    assert_eq!(
        book(&conn, range),
        book_row(
            1.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 1–3",
            &["Oshinoko v01-03.cbz"]
        ),
        "the range, titled and slugged by its range"
    );
    assert_eq!((report.works, report.ranged), (2, 1), "{report:?}");

    let (commits, again) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (commits, again.expect("derives again").ranged),
        (0, 1),
        "a second derive commits nothing and counts the range again"
    );
}

/// The range repacked under its name: its bytes change, so its work is found
/// by its address, which is the range's and not volume 1's, though volume
/// 1's work was written first and sits at the same volume.
#[test]
fn a_range_keeps_its_work_on_a_rescan() {
    let (tree, library, root) = ranged_library("derive-range-rescanned", &RANGE_AND_FIRST);
    let conn = library.conn();
    derive::derive(&conn).expect("first derive");
    let (first, range) = (
        holder(&conn, "Oshinoko v01.cbz"),
        holder(&conn, "Oshinoko v01-03.cbz"),
    );
    assert!(first < range, "the fixture: volume 1's work written first");
    write_archive(&tree.path().join("Oshinoko/Oshinoko v01-03.cbz"), 4);
    scan::scan_root(&conn, &root).expect("rescans");

    let report = derive::derive(&conn).expect("derives the repacked range");

    assert_eq!(
        (
            holder(&conn, "Oshinoko v01.cbz"),
            holder(&conn, "Oshinoko v01-03.cbz")
        ),
        (first, range),
        "each file on the work it had"
    );
    assert_eq!(
        book(&conn, range),
        book_row(
            1.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 1–3",
            &["Oshinoko v01-03.cbz"]
        ),
        "the range's work, holding the repacked range"
    );
    assert_eq!(
        report.rekeyed, 1,
        "the range's work followed its bytes: {report:?}"
    );
}

/// A store written before ranges, the range stitched into volume 1's
/// edition and naming it (`v01-03` sorts first): volume 1's work, where a
/// reader's place on volume 1 is, keeps volume 1 and is titled by it again,
/// and the range takes a work of its own rather than that one. A derive
/// after that commits nothing.
#[test]
fn a_range_never_takes_its_first_volumes_work() {
    let (_tree, library, _root) = ranged_library("derive-range-stitched", &RANGE_AND_FIRST);
    let mut conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    stitch_as_before_copies(&conn, holder(&conn, "Oshinoko v01-03.cbz"));
    let stitched = holder(&conn, "Oshinoko v01.cbz");
    assert_eq!(
        (
            holder(&conn, "Oshinoko v01-03.cbz"),
            book(&conn, stitched).1.len(),
            book(&conn, stitched).0.3
        ),
        (stitched, 2, "Oshinoko v01-03".to_string()),
        "the fixture: the range stitched into volume 1's edition, naming it"
    );
    read_ranges_again(&conn);

    derive::derive(&conn).expect("derives with ranges");

    let range = holder(&conn, "Oshinoko v01-03.cbz");
    assert_eq!(
        holder(&conn, "Oshinoko v01.cbz"),
        stitched,
        "volume 1 keeps its work"
    );
    assert_ne!(range, stitched, "the range takes a work of its own");
    assert_eq!(
        book(&conn, stitched),
        book_row(
            1.0,
            None,
            "oshinoko-v01",
            "Oshinoko v01",
            &["Oshinoko v01.cbz"]
        ),
        "volume 1's work: volume 1, no end, its slug, titled by its own file"
    );
    assert_eq!(
        book(&conn, range),
        book_row(
            1.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 1–3",
            &["Oshinoko v01-03.cbz"]
        ),
        "the range's own work"
    );
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(commits, 0, "a derive after the upgrade commits nothing");
}

/// The same store with a title a person set on volume 1's work: the range
/// leaves it as before, and the hand title stays as written, over a derived
/// title naming volume 1's file, which it falls back to when cleared.
#[test]
fn a_hand_title_on_volume_1_outlives_its_range_leaving() {
    let (_tree, library, _root) = ranged_library("derive-range-hand-title", &RANGE_AND_FIRST);
    let conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    stitch_as_before_copies(&conn, holder(&conn, "Oshinoko v01-03.cbz"));
    let stitched = holder(&conn, "Oshinoko v01.cbz");
    conn.execute(
        "UPDATE work SET title_hand = 'Oshi no Ko 1', title = 'Oshi no Ko 1' WHERE id = ?1",
        [stitched],
    )
    .expect("a person titles volume 1");
    read_ranges_again(&conn);

    derive::derive(&conn).expect("derives with ranges");

    let titles: (String, Option<String>, Option<String>) = conn
        .query_row(
            "SELECT title, title_hand, title_derived FROM work WHERE id = ?1",
            [stitched],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("volume 1's titles");
    assert_eq!(
        (
            holders_of(&conn, "Oshinoko v01.cbz"),
            holders_of(&conn, "Oshinoko v01-03.cbz").contains(&stitched),
            titles
        ),
        (
            vec![stitched],
            false,
            (
                "Oshi no Ko 1".to_string(),
                Some("Oshi no Ko 1".to_string()),
                Some("Oshinoko v01".to_string())
            )
        ),
        "the range left volume 1's work, whose hand title stands over volume 1's own"
    );
}

/// Volume 1's file deleted and the range repacked in one rescan: volume 1's
/// work is no group's now, so nothing this derive writes claims its row,
/// which sits at the range's first volume. Only the range's end in its
/// address keeps the range off that row, where volume 1's readers are.
#[test]
fn a_range_never_takes_the_work_of_its_first_volume_gone_from_disk() {
    let (tree, library, root) = ranged_library("derive-range-first-gone", &RANGE_AND_FIRST);
    let conn = library.conn();
    derive::derive(&conn).expect("first derive");
    let (first, range) = (
        holder(&conn, "Oshinoko v01.cbz"),
        holder(&conn, "Oshinoko v01-03.cbz"),
    );
    assert!(first < range, "the fixture: volume 1's work written first");
    std::fs::remove_file(tree.path().join("Oshinoko/Oshinoko v01.cbz")).expect("deletes volume 1");
    write_archive(&tree.path().join("Oshinoko/Oshinoko v01-03.cbz"), 4);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives without volume 1");

    assert_eq!(
        (
            holders_of(&conn, "Oshinoko v01.cbz"),
            holders_of(&conn, "Oshinoko v01-03.cbz")
        ),
        (vec![first], vec![range]),
        "volume 1's work keeps its file; the range stays on its own work"
    );
}

/// A file renamed under its work keeps the work's derived title: a scan
/// leaves the title a work was minted with, as `import::update_work` leaves
/// a scanned work's, and only a range leaving retitles one.
#[test]
fn a_renamed_file_keeps_its_works_derived_title() {
    let tree = archives("derive-renamed-keeps-title", &["Foo/Foo v01.cbz"]);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    let title = |conn: &Connection| -> (String, Option<String>) {
        conn.query_row(
            "SELECT title, title_derived FROM work WHERE id = ?1",
            [work],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("reads the title")
    };
    assert_eq!(
        title(&conn),
        ("Foo v01".to_owned(), Some("Foo v01".to_owned())),
        "the fixture: titled by its file"
    );
    std::fs::rename(
        tree.path().join("Foo/Foo v01.cbz"),
        tree.path().join("Foo/Foo v01 (fixed).cbz"),
    )
    .expect("renames v01");
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives the rename");

    assert_eq!(
        holders_of(&conn, "Foo v01 (fixed).cbz"),
        [work],
        "the same work holds the renamed file"
    );
    assert_eq!(
        title(&conn),
        ("Foo v01".to_owned(), Some("Foo v01".to_owned())),
        "its title as it was"
    );
}

/// A range a derive before ranges wrote alone, as volume 1 with no end and
/// titled by its file: its bytes have not changed, so only the end tells the
/// work it is a range, and the work gains it, titled by its range as a range
/// written new is (copies spec §2). The slug stays, as a scan leaves it. A
/// second derive writes nothing.
#[test]
fn a_range_written_before_ranges_gains_its_end() {
    let (_tree, library, _root) =
        ranged_library("derive-range-upgraded", &["Oshinoko/Oshinoko v01-03.cbz"]);
    let mut conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    let range = holder(&conn, "Oshinoko v01-03.cbz");
    assert_eq!(
        (book(&conn, range), titles(&conn, range)),
        (
            book_row(
                1.0,
                None,
                "oshinoko-v01",
                "Oshinoko v01-03",
                &["Oshinoko v01-03.cbz"]
            ),
            (None, Some("Oshinoko v01-03".to_string()))
        ),
        "the fixture: volume 1, no end, titled by its file"
    );
    read_ranges_again(&conn);

    derive::derive(&conn).expect("derives with ranges");

    assert_eq!(holder(&conn, "Oshinoko v01-03.cbz"), range, "the same work");
    assert_eq!(
        (book(&conn, range), titles(&conn, range)),
        (
            book_row(
                1.0,
                Some(3.0),
                "oshinoko-v01",
                "Volumes 1–3",
                &["Oshinoko v01-03.cbz"]
            ),
            (None, Some("Volumes 1–3".to_string()))
        ),
        "its end written and its title and derived title the range's; its slug as it was"
    );
    let changes = conn.total_changes();
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (commits, conn.total_changes() - changes),
        (0, 0),
        "a second derive commits and changes nothing"
    );
}

/// A volume set by hand is the book's whole number, as a later rule's volume
/// is, so the range's end goes with it; a derive after that writes nothing.
#[test]
fn a_hand_volume_clears_a_ranges_end() {
    let (_tree, library, _root) =
        ranged_library("derive-range-renumbered", &["Oshinoko/Oshinoko v01-03.cbz"]);
    let mut conn = library.conn();
    derive::derive(&conn).expect("first derive");
    let range = holder(&conn, "Oshinoko v01-03.cbz");
    conn.execute(
        "UPDATE work SET volume_hand = 4, volume = 4 WHERE id = ?1",
        [range],
    )
    .expect("a person renumbers it");

    derive::derive(&conn).expect("derives the renumbered range");

    let ((volume, end, _, _), _) = book(&conn, range);
    assert_eq!((volume, end), (Some(4.0), None), "volume 4, no end");
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(commits, 0, "a second derive commits nothing");
}

/// The range is the only file of its edition in a work with a volume, so it
/// takes part in matching, as volume 1 does; stitched into one edition,
/// neither did.
#[test]
fn a_range_takes_part_in_matching() {
    let (_tree, library, _root) = ranged_library("derive-range-matching", &RANGE_AND_FIRST);
    let conn = library.conn();
    derive::derive(&conn).expect("derive");
    let digest = |file: &str| -> String {
        conn.query_row(
            "SELECT sha256 FROM member WHERE path LIKE ?1",
            [format!("%/{file}")],
            |r| r.get(0),
        )
        .unwrap_or_else(|e| panic!("{file}'s digest: {e}"))
    };
    for file in ["Oshinoko v01.cbz", "Oshinoko v01-03.cbz"] {
        conn.execute(
            "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
             VALUES (?1, 1, 'whole', 3, x'00')",
            [digest(file)],
        )
        .unwrap_or_else(|e| panic!("reads {file} whole: {e}"));
    }

    let taking_part = crate::matches::participants(&conn, 1).expect("lists the participants");

    for file in ["Oshinoko v01.cbz", "Oshinoko v01-03.cbz"] {
        let sha256 = digest(file);
        assert_eq!(
            taking_part
                .iter()
                .find(|p| p.sha256 == sha256)
                .map(|p| (p.work_id, p.volume)),
            Some((holder(&conn, file), 1.0)),
            "{file} takes part, on its own work"
        );
    }
}

#[test]
fn a_volume_minted_onto_a_slug_another_work_holds_takes_the_next_suffix() {
    // `work.slug` is UNIQUE, and a document-backed work keeps its title slug.
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let imported = crate::import::sidecar(
        &conn,
        &taiyaku_core::Sidecar::from_json(
            r#"{"taiyaku":1,"work":{"title":"Berserk v01","reading":"rtl"},
                "editions":{"raw":{"label":"raw","members":[
                  {"path":"raw/imported.cbz","sha256":"aa","pages":2}]}},
                "hub":"raw","alignments":[]}"#,
        )
        .expect("parses"),
        std::path::Path::new("/x/taiyaku.json"),
    )
    .expect("imports a work no directory holds");
    let tree = archives("derive-minted-taken", &["Berserk/Berserk - v01 (2003).cbz"]);
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    derive::derive(&conn).expect("derive");

    let slugs: Vec<(i64, String)> = conn
        .prepare("SELECT id, slug FROM work ORDER BY id")
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        slugs,
        vec![
            (imported, "berserk-v01".to_string()),
            (imported + 1, "berserk-v01-2".to_string()),
        ]
    );
}

#[test]
fn a_volume_less_book_is_minted_from_its_title() {
    // A series and no volume: the title rule, never a volume of 0. A second
    // book makes the directory a series; one alone would stand alone.
    let tree = archives(
        "derive-volume-less",
        &[
            "Look Back/Look Back (2022).cbz",
            "Look Back/Look Back (2023).cbz",
        ],
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    derive::derive(&conn).expect("derive");

    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM work WHERE series_id IS NOT NULL"
        ),
        2,
        "the fixture: a series, from the directory"
    );
    assert_eq!(
        minted(&conn),
        vec![
            minted_row(None, "look-back-2022", "Look Back (2022)"),
            minted_row(None, "look-back-2023", "Look Back (2023)"),
        ]
    );
}

#[test]
fn a_title_a_rule_captures_keeps_its_extension() {
    // A capture is a person's choice of title and shows as written (O284);
    // the slug is still the series and the volume.
    let tree = archives("derive-captured", &["Berserk/Berserk - v01 (2003).cbz"]);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^(?<title>.+\\.cbz)$', 'name')",
        [],
    )
    .expect("a rule that captures the whole file name");

    derive::derive(&conn).expect("derive");

    assert_eq!(
        minted(&conn),
        vec![minted_row(
            Some(1.0),
            "berserk-v01",
            "Berserk - v01 (2003).cbz"
        )]
    );
}

#[test]
fn volume_less_books_a_rule_titles_alike_are_one_work_an_edition_each() {
    // Two translations of one book, neither numbered, each in its own
    // directory: the title one rule captures from both is what makes them
    // one work, and a key apiece what keeps them two editions.
    let tree = archives(
        "derive-translations",
        &[
            "Homer/The Odyssey (Fagles)/The Odyssey (Fagles).cbz",
            "Homer/The Odyssey of Homer (Lattimore)/The Odyssey of Homer (Lattimore).cbz",
            "Homer/The Iliad (Fagles)/The Iliad (Fagles).cbz",
        ],
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute_batch(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (97, 'prefix', 'Homer/The Odyssey (Fagles)/', 'path', 'fagles'),
                (98, 'prefix', 'Homer/The Odyssey of Homer (Lattimore)/', 'path', 'lattimore');",
    )
    .expect("a key for each translation");
    derive::derive(&conn).expect("derive");
    let live = |conn: &Connection| -> Vec<(String, String)> {
        conn.prepare(
            "SELECT w.title, group_concat(e.key, ',') FROM work w
             JOIN (SELECT * FROM edition ORDER BY key) e ON e.work_id = w.id
             WHERE w.missing_since IS NULL GROUP BY w.id ORDER BY w.title",
        )
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect")
    };
    assert_eq!(
        live(&conn).len(),
        3,
        "untitled, each volume-less book is its own work: {:?}",
        live(&conn)
    );

    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^Homer/(?<title>The Odyssey)\\b', 'path')",
        [],
    )
    .expect("one title for both translations");
    derive::derive(&conn).expect("derive again");

    // A scan names a work once, so the Odyssey keeps the title it was first
    // given; which editions share a work is what the capture decides.
    let mut editions: Vec<String> = live(&conn).into_iter().map(|(_, keys)| keys).collect();
    editions.sort();
    assert_eq!(editions, ["fagles,lattimore", "raw"]);
}

#[test]
fn a_book_a_rule_titles_apart_leaves_the_work_to_the_part_holding_its_hub() {
    // One work of two translations; then a rule gives one its own title. The
    // part holding the hub's file keeps the row, and the other is a new work,
    // rather than both writing over one row in turn.
    let tree = archives(
        "derive-split",
        &[
            "Tolstoy/Anna (Bartlett)/Anna (Bartlett).cbz",
            "Tolstoy/Anna (Schwartz)/Anna (Schwartz).cbz",
        ],
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute_batch(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (97, 'prefix', 'Tolstoy/Anna (Bartlett)/', 'path', 'bartlett'),
                (98, 'prefix', 'Tolstoy/Anna (Schwartz)/', 'path', 'schwartz');
         INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^Tolstoy/(?<title>Anna) \\(', 'path');",
    )
    .expect("one title for both");
    derive::derive(&conn).expect("derive");
    let (first, hub): (i64, String) = conn
        .query_row("SELECT id, hub FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("one work");
    assert_eq!(hub, "bartlett", "the key that sorts first");

    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (100, 'regex', '^Tolstoy/(?<title>Anna \\(Bartlett\\))/', 'path')",
        [],
    )
    .expect("Bartlett titled apart");
    derive::derive(&conn).expect("derive again");

    // Every work holding a file: a scan keeps an edition a rule change
    // orphaned (`DeriveReport::kept_editions`), so the old row may hold one too.
    let holders = |file: &str| -> Vec<i64> {
        conn.prepare(
            "SELECT edition.work_id FROM member JOIN edition ON edition.id = member.edition_id
              WHERE member.path LIKE ?1 ORDER BY edition.work_id",
        )
        .expect("prepare")
        .query_map([format!("%{file}")], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect")
    };
    assert_eq!(
        holders("Anna (Bartlett).cbz"),
        [first],
        "the hub's part keeps the row"
    );
    assert!(
        holders("Anna (Schwartz).cbz").iter().any(|&w| w != first),
        "the other is a work of its own: {:?}",
        holders("Anna (Schwartz).cbz")
    );
}

/// Every work holding a member named `file`, in any edition, by id: a scan
/// keeps an edition no group names any more (`DeriveReport::kept_editions`),
/// so a file can sit on the work a group left as well as the one it is on.
fn holders_of(conn: &Connection, file: &str) -> Vec<i64> {
    conn.prepare(
        "SELECT edition.work_id FROM member JOIN edition ON edition.id = member.edition_id
          WHERE member.path LIKE ?1 ORDER BY edition.work_id",
    )
    .expect("prepare")
    .query_map([format!("%/{file}")], |r| r.get(0))
    .expect("query")
    .collect::<Result<_, _>>()
    .expect("collect")
}

/// A root of one unnumbered book in `keys` translations, `Austen/Stone
/// [key]/Stone [key].cbz`, scanned under a rule that titles them all `Stone`
/// and keys each by its bracket, and derived into one work.
pub(super) fn translations(
    label: &str,
    keys: &[&str],
) -> (crate::tests::TempDir, Library, scan::Root) {
    let rel_paths: Vec<String> = keys
        .iter()
        .map(|key| format!("Austen/Stone [{key}]/Stone [{key}].cbz"))
        .collect();
    translated(label, &rel_paths, |_| {})
}

/// [`translations`] over `rel_paths`, each `<author>/Stone [key]/Stone
/// [key].cbz`, with `rules` run on the store before the derive.
fn translated(
    label: &str,
    rel_paths: &[String],
    rules: impl FnOnce(&Connection),
) -> (crate::tests::TempDir, Library, scan::Root) {
    let rel_paths: Vec<&str> = rel_paths.iter().map(String::as_str).collect();
    let tree = archives(label, &rel_paths);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scan::add_root(&conn, tree.path()).expect("add");
        scan::scan_root(&conn, &root).expect("scan");
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on)
             VALUES (99, 'regex', '^[^/]+/(?<title>Stone) \\[(?<edition>[a-z]+)\\]/', 'path')",
            [],
        )
        .expect("one title for every translation, a key for each");
        rules(&conn);
        derive::derive(&conn).expect("derive");
        root
    };
    (tree, library, root)
}

/// Migration 38 over a store [`with_the_old_seeds`] holds, as an upgrade
/// runs it: the column it adds is dropped first so the file runs whole.
pub(crate) fn upgraded(conn: &Connection) {
    conn.execute_batch("ALTER TABLE rule DROP COLUMN kept_seed;")
        .expect("the store as it was before migration 38");
    conn.execute_batch(include_str!("../schema/038_directory_series_rule.sql"))
        .expect("migration 38 over the old seeds");
}

/// Seeded rule 1 back in the directory rule's place, as a store holds its
/// rules before migration 38; [`upgraded`] takes it on from there.
pub(crate) fn with_the_old_seeds(conn: &Connection) {
    conn.execute_batch(
        "DELETE FROM rule WHERE kind = 'builtin-series';
         INSERT INTO rule (id, ordinal, kind, pattern, match_on, note)
         VALUES (1, 1, 'regex', '^(?<series>[^/]+)/', 'path',
                 'series from the first directory under the root');",
    )
    .expect("seeded rule 1 back");
}

/// A reflowable EPUB at `rel` under `tree`, declaring `title` where one is
/// given; its one paragraph is `rel`, so no two books share their bytes.
pub(crate) fn a_book(tree: &std::path::Path, rel: &str, title: Option<&str>) {
    let path = tree.join(rel);
    let dir = path.parent().expect("a directory holds it");
    std::fs::create_dir_all(dir).expect("mkdir");
    let name = path.file_name().expect("a name").to_string_lossy();
    let dc = title.map_or_else(String::new, |title| format!("<dc:title>{title}</dc:title>"));
    let _ = taiyaku_read::test_support::epub_with(dir, &name, &dc, &[rel]);
}

fn rewrite_book(tree: &std::path::Path, rel: &str, title: Option<&str>) {
    let path = tree.join(rel);
    let later = path.metadata().unwrap().modified().unwrap() + std::time::Duration::from_secs(10);
    a_book(tree, rel, title);
    std::fs::File::open(path)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(later))
        .expect("advance the modified time");
}

fn book_titles(conn: &Connection) -> (String, String) {
    conn.query_row("SELECT title_derived, title FROM work", [], |r| {
        Ok((r.get(0)?, r.get(1)?))
    })
    .expect("the book's derived and displayed titles")
}

fn assert_book_titles(conn: &Connection, derived: &str, shown: &str) {
    let (actual_derived, actual_shown) = book_titles(conn);
    assert_eq!(
        (actual_derived.as_str(), actual_shown.as_str()),
        (derived, shown)
    );
}

#[test]
fn epub_title_refresh_repairs_an_already_scanned_book() {
    let tree = crate::tests::tempdir("derive-epub-stale-title");
    a_book(tree.path(), "Poe.epub", Some("Essays and Reviews"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    conn.execute("UPDATE work SET title_derived = 'test', title = 'test'", [])
        .expect("a stale catalog title");
    let scanned: String = conn
        .query_row(
            "SELECT title FROM scan_entry WHERE rel_path = 'Poe.epub'",
            [],
            |r| r.get(0),
        )
        .expect("the title already recorded by the scan");
    assert_eq!(scanned, "Essays and Reviews");

    derive::derive(&conn).expect("derive without a rescan");
    assert_book_titles(&conn, "Essays and Reviews", "Essays and Reviews");

    let changes = conn.total_changes();
    derive::derive(&conn).expect("derive again");
    assert_eq!(conn.total_changes(), changes, "no rows written");
}

#[test]
fn epub_title_refresh_follows_a_changed_book() {
    let tree = crate::tests::tempdir("derive-epub-changed-title");
    a_book(tree.path(), "Melville.epub", Some("test"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let identity = || {
        conn.query_row("SELECT id, slug FROM work", [], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
        })
        .expect("the work and slug")
    };
    let before = identity();
    read_on(&conn, before.0);
    assert_book_titles(&conn, "test", "test");

    rewrite_book(tree.path(), "Melville.epub", Some("The Confidence-Man"));
    scan::scan_root(&conn, &root).expect("rescan");
    let scanned: String = conn
        .query_row(
            "SELECT title FROM scan_entry WHERE rel_path = 'Melville.epub'",
            [],
            |r| r.get(0),
        )
        .expect("the new title recorded by the scan");
    assert_eq!(scanned, "The Confidence-Man");
    derive::derive(&conn).expect("derive again");

    assert_book_titles(&conn, "The Confidence-Man", "The Confidence-Man");
    assert_eq!(every_work(&conn), [before.0]);
    assert_eq!(identity(), before);
    assert_eq!(read_rows(&conn), all_on(before.0));
    assert_eq!(scalar(&conn, "SELECT slot FROM progress"), 2);
}

#[test]
fn epub_title_refresh_keeps_a_renumbered_volume() {
    epub_title_refresh_keeps_a_hand_number("Series/1 - Book.epub", Some(1.0));
}

#[test]
fn epub_title_refresh_keeps_a_hand_number_on_a_standalone_book() {
    epub_title_refresh_keeps_a_hand_number("Book.epub", None);
}

#[test]
fn epub_title_refresh_leaves_a_claimed_hand_number_to_the_later_volume() {
    epub_title_refresh_leaves_a_claimed_hand_number(1, 2);
}

#[test]
fn epub_title_refresh_leaves_a_claimed_hand_number_to_the_earlier_volume() {
    epub_title_refresh_leaves_a_claimed_hand_number(2, 1);
}

fn epub_title_refresh_leaves_a_claimed_hand_number(original_number: u32, other_number: u32) {
    let tree = crate::tests::tempdir("derive-epub-title-volume-contest");
    let original = format!("Series/{original_number} - Original.epub");
    let other = format!("Series/{other_number} - Other.epub");
    a_book(tree.path(), &original, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let existing = scalar(&conn, "SELECT id FROM work");
    let mut doc = crate::librarydoc::of(&conn, existing).expect("project the hand document");
    doc.volume = Some(f64::from(other_number));
    crate::librarydoc::apply(&conn, existing, &doc).expect("renumber the original");

    rewrite_book(tree.path(), &original, Some("Corrected original"));
    a_book(tree.path(), &other, Some("Other"));
    scan::scan_root(&conn, &root).expect("rescan");

    let active = |rel_path: &str| -> Vec<i64> {
        conn.prepare(
            "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
               JOIN scan_entry s ON s.root_id = m.root_id AND s.sha256 = m.sha256
              WHERE s.rel_path = ?1 AND m.path = ?2",
        )
        .and_then(|mut q| {
            q.query_map(
                [rel_path, &tree.path().join(rel_path).to_string_lossy()],
                |r| r.get(0),
            )?
            .collect()
        })
        .expect("current work at this path")
    };
    for pass in 1..=2 {
        derive::derive(&conn).expect("derive the competing volumes");
        let original_owners = active(&original);
        assert_eq!(
            original_owners.len(),
            1,
            "the original is active on pass {pass}"
        );
        assert_eq!(
            active(&other),
            [existing],
            "the ordinary address match on pass {pass}"
        );
        assert_ne!(
            original_owners,
            [existing],
            "two distinct works on pass {pass}"
        );
    }
}

fn epub_title_refresh_keeps_a_hand_number(file: &str, volume: Option<f64>) {
    let tree = crate::tests::tempdir("derive-epub-title-renumbered");
    a_book(tree.path(), file, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let address = |work| {
        conn.query_row("SELECT slug, volume FROM work WHERE id = ?1", [work], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, Option<f64>>(1)?))
        })
        .expect("read the work's address")
    };
    let work = scalar(&conn, "SELECT id FROM work");
    let (slug, before_volume) = address(work);
    assert_eq!(before_volume, volume, "the file-derived volume");
    read_on(&conn, work);
    let old_key = key_of(&conn, work);
    let mut doc = crate::librarydoc::of(&conn, work).expect("project the hand document");
    doc.volume = Some(8.0);
    doc.title = Some("By hand".to_owned());
    crate::librarydoc::apply(&conn, work, &doc).expect("renumber and retitle by hand");

    rewrite_book(tree.path(), file, Some("Corrected"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");

    assert_eq!(every_work(&conn), [work], "the same row owns the file");
    assert_ne!(key_of(&conn, work), old_key, "the hub was rekeyed");
    assert_eq!(address(work), (slug, Some(8.0)));
    assert_book_titles(&conn, "Corrected", "By hand");
    assert_eq!(read_rows(&conn), all_on(work));
    assert_eq!(scalar(&conn, "SELECT slot FROM progress"), 2);
}

#[test]
fn epub_title_refresh_does_not_take_a_row_claimed_by_the_old_bytes() {
    let tree = crate::tests::tempdir("derive-epub-title-claimed");
    let file = "Series/1 - Book.epub";
    let moved = "Series/2 - Old book.epub";
    a_book(tree.path(), file, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let work = scalar(&conn, "SELECT id FROM work");
    let old_key = key_of(&conn, work);
    let mut doc = crate::librarydoc::of(&conn, work).expect("project the hand document");
    doc.volume = Some(8.0);
    crate::librarydoc::apply(&conn, work, &doc).expect("renumber by hand");
    read_on(&conn, work);

    std::fs::copy(tree.path().join(file), tree.path().join(moved)).expect("keep the old bytes");
    rewrite_book(tree.path(), file, Some("Replacement"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");

    assert_eq!(every_work(&conn).len(), 2);
    assert_eq!(holder(&conn, "2 - Old book.epub"), work);
    assert_ne!(holder(&conn, "1 - Book.epub"), work);
    assert_eq!(key_of(&conn, work), old_key);
    assert_eq!(read_rows(&conn), all_on(work));
}

#[test]
fn epub_title_refresh_leaves_competing_editions_to_content_matching() {
    let tree = crate::tests::tempdir("derive-epub-title-competing-editions");
    let original = "Series/1 - Original.epub";
    let translation = "Series/2 - Translation.epub";
    let moved = "Series/1 - Translation.epub";
    a_book(tree.path(), original, Some("Original"));
    a_book(tree.path(), translation, Some("Translation"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'regex', '^[12] - Translation\\.epub$', 'name', 'en')",
        [],
    )
    .expect("the translation's edition stays the same");
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let original_work = holder(&conn, "1 - Original.epub");
    let translation_work = holder(&conn, "2 - Translation.epub");
    assert_ne!(original_work, translation_work);
    let hub: String = conn
        .query_row(
            "SELECT hub FROM work WHERE id = ?1",
            [translation_work],
            |r| r.get(0),
        )
        .expect("the translation's hub");
    assert_eq!(hub, "en");
    let mut doc = crate::librarydoc::of(&conn, original_work).expect("project the hand document");
    doc.volume = Some(8.0);
    crate::librarydoc::apply(&conn, original_work, &doc).expect("renumber the original");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'en', 0)",
        [translation_work],
    )
    .expect("a reader's position in the translation");

    std::fs::rename(tree.path().join(translation), tree.path().join(moved))
        .expect("move the translation unchanged");
    rewrite_book(tree.path(), original, Some("Corrected original"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");

    let active: Vec<(i64, String)> = conn
        .prepare(
            "SELECT e.work_id, e.key FROM edition e JOIN member m ON m.edition_id = e.id
               JOIN scan_entry s ON s.root_id = m.root_id AND s.sha256 = m.sha256
              WHERE (s.rel_path = ?1 AND m.path = ?2)
                 OR (s.rel_path = ?3 AND m.path = ?4)
              ORDER BY e.key, e.work_id",
        )
        .and_then(|mut q| {
            q.query_map(
                rusqlite::params![
                    original,
                    tree.path().join(original).to_string_lossy(),
                    moved,
                    tree.path().join(moved).to_string_lossy(),
                ],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?
            .collect()
        })
        .expect("works holding the current scan readings");
    assert_eq!(
        active,
        [
            (translation_work, "en".to_owned()),
            (translation_work, "raw".to_owned()),
        ]
    );
    let progress = crate::state::progress(&conn, active[0].0, 1).expect("read progress");
    assert_eq!(progress.len(), 1);
    assert_eq!((progress[0].edition.as_str(), progress[0].slot), ("en", 0));
}

#[test]
fn epub_title_refresh_updates_the_fallback_under_a_hand_title() {
    let tree = crate::tests::tempdir("derive-epub-hand-title");
    a_book(tree.path(), "Book.epub", Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let work = scalar(&conn, "SELECT id FROM work");
    let mut doc = crate::librarydoc::of(&conn, work).expect("project the hand document");
    doc.title = Some("By hand".to_owned());
    crate::librarydoc::apply(&conn, work, &doc).expect("set a hand title");

    rewrite_book(tree.path(), "Book.epub", Some("Corrected"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");
    assert_book_titles(&conn, "Corrected", "By hand");

    doc.title = None;
    crate::librarydoc::apply(&conn, work, &doc).expect("clear the hand title");
    assert_book_titles(&conn, "Corrected", "Corrected");
}

#[test]
fn epub_title_refresh_uses_the_hub_edition() {
    let tree = crate::tests::tempdir("derive-epub-title-editions");
    let hub = "Series/1 - Original.epub";
    let other = "Series/1 - Translation.epub";
    a_book(tree.path(), hub, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive the original edition");
    a_book(tree.path(), other, Some("Translation"));
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'prefix', '1 - Translation', 'name', 'en')",
        [],
    )
    .expect("set the translation's edition");
    scan::scan_root(&conn, &root).expect("scan the translation");
    derive::derive(&conn).expect("derive");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            Some("Series".to_owned()),
            Some(1.0),
            vec![edition("en", &[other]), edition("raw", &[hub]),]
        )]
    );

    rewrite_book(tree.path(), other, Some("New translation title"));
    scan::scan_root(&conn, &root).expect("rescan the translation");
    derive::derive(&conn).expect("derive the translation");
    assert_book_titles(&conn, "Original", "Original");

    rewrite_book(tree.path(), hub, Some("New hub title"));
    scan::scan_root(&conn, &root).expect("rescan the hub");
    derive::derive(&conn).expect("derive the hub");
    assert_book_titles(&conn, "New hub title", "New hub title");

    std::fs::remove_file(tree.path().join(hub)).expect("the hub file goes");
    scan::scan_root(&conn, &root).expect("rescan without the hub");
    derive::derive(&conn).expect("derive without the hub");
    assert_book_titles(&conn, "New hub title", "New hub title");
}

#[test]
fn epub_title_refresh_preserves_a_rules_title() {
    let tree = crate::tests::tempdir("derive-epub-title-rule");
    let file = "Series/1 - New Rule title.epub";
    a_book(tree.path(), file, Some("Metadata"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^1 - New (?<title>Rule title)\\.epub$', 'name')",
        [],
    )
    .expect("set a title capture");
    derive::derive(&conn).expect("derive");
    assert_book_titles(&conn, "Rule title", "Rule title");

    conn.execute(
        "UPDATE rule SET pattern = '^1 - (?<title>New Rule title)\\.epub$' WHERE ordinal = 99",
        [],
    )
    .expect("change the rule capture");
    rewrite_book(tree.path(), file, Some("Corrected metadata"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");
    assert_book_titles(&conn, "Rule title", "Rule title");

    let work = scalar(&conn, "SELECT id FROM work");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("remove the title capture");
    derive::derive(&conn).expect("derive without a rescan");
    assert_book_titles(&conn, "Corrected metadata", "Corrected metadata");
    assert_eq!(every_work(&conn), [work]);
}

#[test]
fn epub_title_refresh_keeps_the_title_when_metadata_is_missing() {
    let tree = crate::tests::tempdir("derive-epub-title-missing");
    a_book(tree.path(), "Book.epub", Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");

    rewrite_book(tree.path(), "Book.epub", None);
    scan::scan_root(&conn, &root).expect("rescan");
    let scanned: Option<String> = conn
        .query_row(
            "SELECT title FROM scan_entry WHERE rel_path = 'Book.epub'",
            [],
            |r| r.get(0),
        )
        .expect("the scan entry");
    assert_eq!(scanned, None);
    derive::derive(&conn).expect("derive again");
    assert_book_titles(&conn, "Original", "Original");
}

#[test]
fn epub_title_refresh_preserves_an_imported_sidecar_title() {
    let tree = crate::tests::tempdir("derive-epub-title-imported");
    a_book(tree.path(), "Book.epub", Some("Metadata"));
    let digest =
        taiyaku_read::member_digest(&tree.path().join("Book.epub")).expect("hashes the book");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let doc = taiyaku_core::Sidecar::from_json(&format!(
        r#"{{"taiyaku":1,"work":{{"title":"Imported","reading":"rtl"}},
            "editions":{{"raw":{{"label":"raw","members":[
              {{"path":"Book.epub","sha256":"{digest}","pages":1}}]}}}},
            "hub":"raw","alignments":[]}}"#
    ))
    .expect("parses the sidecar");
    let imported = crate::import::sidecar(&conn, &doc, &tree.path().join("taiyaku.json"))
        .expect("import the sidecar");
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derive");
    assert_eq!(every_work(&conn), [imported]);
    assert_book_titles(&conn, "Imported", "Imported");
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derive again");
    assert_eq!(conn.total_changes(), changes, "no rows written");
}

#[test]
fn epub_title_refresh_preserves_a_volume_range_title() {
    let tree = crate::tests::tempdir("derive-epub-title-range");
    let file = "Series/Series v01-03.epub";
    a_book(tree.path(), file, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    assert_book_titles(&conn, "Volumes 1–3", "Volumes 1–3");

    rewrite_book(tree.path(), file, Some("Corrected"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");
    assert_book_titles(&conn, "Volumes 1–3", "Volumes 1–3");
}

#[test]
fn epub_title_refresh_ignores_a_chapter_entry() {
    let tree = crate::tests::tempdir("derive-epub-title-chapter-entry");
    let file = "Series/Series - c001.epub";
    a_book(tree.path(), file, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let _root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let (is_entry, before_derived): (bool, String) = conn
        .query_row("SELECT chapter_entry, title_derived FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("read entry");
    assert!(is_entry);
    assert_ne!(before_derived, "Original");

    let changes = conn.total_changes();
    derive::derive(&conn).expect("derive again");
    assert_eq!(
        conn.total_changes(),
        changes,
        "chapter entry EPUB title must not trigger a rewrite"
    );
    let after_derived: String = conn
        .query_row("SELECT title_derived FROM work", [], |r| r.get(0))
        .expect("read entry after");
    assert_eq!(after_derived, before_derived);
}

#[test]
fn renumbered_epub_ignores_a_volume_range() {
    let tree = crate::tests::tempdir("derive-epub-renumbered-range");
    let file = "Series/Series v01-03.epub";
    a_book(tree.path(), file, Some("Original"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let work = scalar(&conn, "SELECT id FROM work");
    let mut doc = crate::librarydoc::of(&conn, work).expect("project");
    doc.volume = Some(8.0);
    doc.title = Some("By hand".to_owned());
    crate::librarydoc::apply(&conn, work, &doc).expect("renumber range by hand");
    derive::derive(&conn).expect("derive clears volume_end under volume_hand");

    rewrite_book(tree.path(), file, Some("Corrected"));
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");

    assert_ne!(
        every_work(&conn),
        [work],
        "volume range must not be matched by the single-volume renumbered_epub shortcut"
    );
}

/// One work as [`works_under`] lists it: its series, its volume, and each
/// edition's key with its members' paths under the tree, in member order.
type Shelf = (Option<String>, Option<f64>, Vec<(String, Vec<String>)>);

/// Every work, as [`Shelf`], sorted.
fn works_under(conn: &Connection, tree: &std::path::Path) -> Vec<Shelf> {
    let prefix = format!("{}/", tree.display());
    let works: Vec<(i64, Option<String>, Option<f64>)> = conn
        .prepare(
            "SELECT w.id, s.sort_title, w.volume FROM work w
               LEFT JOIN series s ON s.id = w.series_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the works");
    let mut shelves: Vec<Shelf> = works
        .into_iter()
        .map(|(id, series, volume)| {
            let files: Vec<(String, String)> = conn
                .prepare(
                    "SELECT e.key, m.path FROM edition e JOIN member m ON m.edition_id = e.id
                      WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
                )
                .and_then(|mut stmt| {
                    stmt.query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?
                        .collect()
                })
                .expect("reads the members");
            let mut editions: Vec<(String, Vec<String>)> = Vec::new();
            for (key, path) in files {
                let path = path
                    .strip_prefix(&prefix)
                    .map_or_else(|| path.clone(), str::to_owned);
                match editions.last_mut() {
                    Some((at, paths)) if *at == key => paths.push(path),
                    _ => editions.push((key, vec![path])),
                }
            }
            (series, volume, editions)
        })
        .collect();
    shelves.sort_by(|a, b| a.partial_cmp(b).expect("no volume is NaN"));
    shelves
}

/// An edition as [`Shelf`] lists it.
fn edition(key: &str, paths: &[&str]) -> (String, Vec<String>) {
    (
        key.to_owned(),
        paths.iter().map(|&path| path.to_owned()).collect(),
    )
}

#[test]
fn a_book_alone_in_its_directory_is_a_work_in_no_series() {
    let tree = crate::tests::tempdir("derive-alone");
    a_book(tree.path(), "Author/Book (Pub)/Book (Pub).epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            None,
            None,
            vec![edition("raw", &["Author/Book (Pub)/Book (Pub).epub"])]
        )]
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work WHERE series_id IS NULL"),
        1,
        "its series_id is NULL"
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM series WHERE sort_title = 'Author'"
        ),
        0,
        "the directory above its own names no series"
    );
}

#[test]
fn a_book_loose_at_the_top_of_a_root_makes_a_work() {
    let tree = crate::tests::tempdir("derive-loose");
    a_book(tree.path(), "Book.epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, None, vec![edition("raw", &["Book.epub"])])]
    );
}

#[test]
fn standalone_books_of_one_declared_title_in_two_directories_are_two_works() {
    // The title a file declares groups nothing: two books of one name are
    // not one book.
    let tree = crate::tests::tempdir("derive-declared-title");
    a_book(tree.path(), "A/Poems/Poems.epub", Some("Poems"));
    a_book(tree.path(), "B/Poems/Poems.epub", Some("Poems"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (None, None, vec![edition("raw", &["A/Poems/Poems.epub"])]),
            (None, None, vec![edition("raw", &["B/Poems/Poems.epub"])]),
        ]
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work WHERE title = 'Poems'"),
        2,
        "the fixture: each is named by the title it declares"
    );
}

#[test]
fn a_title_rule_groups_standalone_translations_under_one_directory() {
    let (tree, library, _root) = translated(
        "derive-standalone-translations",
        &[
            "Austen/Stone [en]/Stone [en].cbz".to_owned(),
            "Austen/Stone [ko]/Stone [ko].cbz".to_owned(),
        ],
        |_| {},
    );

    assert_eq!(
        works_under(&library.conn(), tree.path()),
        [(
            None,
            None,
            vec![
                edition("en", &["Austen/Stone [en]/Stone [en].cbz"]),
                edition("ko", &["Austen/Stone [ko]/Stone [ko].cbz"]),
            ]
        )]
    );
}

#[test]
fn a_title_rule_does_not_group_standalone_books_under_two_directories() {
    let (tree, library, _root) = translated(
        "derive-standalone-apart",
        &[
            "Austen/Stone [en]/Stone [en].cbz".to_owned(),
            "Tolkien/Stone [ko]/Stone [ko].cbz".to_owned(),
        ],
        |_| {},
    );

    assert_eq!(
        works_under(&library.conn(), tree.path()),
        [
            (
                None,
                None,
                vec![edition("en", &["Austen/Stone [en]/Stone [en].cbz"])]
            ),
            (
                None,
                None,
                vec![edition("ko", &["Tolkien/Stone [ko]/Stone [ko].cbz"])]
            ),
        ]
    );
}

#[test]
fn a_numbered_translation_parts_from_a_standalone_one_of_its_title() {
    // A book with a series and a volume keys by them, so the title a rule
    // gives both Infernos does not make them one work.
    let tree = crate::tests::tempdir("derive-inferno");
    a_book(tree.path(), "Dante/Comedy (H)/1 - Inferno (H).epub", None);
    a_book(
        tree.path(),
        "Dante/Comedy (H)/2 - Purgatorio (H).epub",
        None,
    );
    a_book(tree.path(), "Dante/Inferno (M)/Inferno (M).epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^(?:[0-9]+ - )?(?<title>Inferno) \\(', 'name')",
        [],
    )
    .expect("one title for both Infernos");
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (
                None,
                None,
                vec![edition("raw", &["Dante/Inferno (M)/Inferno (M).epub"])]
            ),
            (
                Some("Comedy (H)".to_owned()),
                Some(1.0),
                vec![edition("raw", &["Dante/Comedy (H)/1 - Inferno (H).epub"])]
            ),
            (
                Some("Comedy (H)".to_owned()),
                Some(2.0),
                vec![edition(
                    "raw",
                    &["Dante/Comedy (H)/2 - Purgatorio (H).epub"]
                )]
            ),
        ]
    );
}

#[test]
fn two_series_less_books_with_a_volume_are_two_works() {
    // A series-less volume stays on its work but out of its key, so two
    // `1 - …` books never share one.
    let tree = crate::tests::tempdir("derive-loose-volumes");
    a_book(tree.path(), "a/1 - A.epub", None);
    a_book(tree.path(), "b/1 - B.epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, &tree.path().join("a"), None);
    scanned_root(&conn, &tree.path().join("b"), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (None, Some(1.0), vec![edition("raw", &["a/1 - A.epub"])]),
            (None, Some(1.0), vec![edition("raw", &["b/1 - B.epub"])]),
        ]
    );
}

#[test]
fn the_directories_above_standalone_books_are_counted_nowhere() {
    let tree = crate::tests::tempdir("derive-authors");
    let books = [
        "Austen/Emma/Emma.epub",
        "Austen/Persuasion/Persuasion.epub",
        "Le Guin/Earthsea/Earthsea.epub",
        "Le Guin/Lathe/Lathe.epub",
    ];
    for book in books {
        a_book(tree.path(), book, None);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (report.suppressed, report.unreadable.no_pages),
        (0, 0),
        "suppressed, no_pages: {report:?}"
    );
    assert_eq!(
        works_under(&conn, tree.path()),
        books
            .iter()
            .map(|&book| (None, None, vec![edition("raw", &[book])]))
            .collect::<Vec<Shelf>>()
    );
}

#[test]
fn a_root_that_is_one_directory_of_images_is_one_work() {
    let tree = crate::tests::tempdir("derive-root-of-pages");
    write_pages(tree.path(), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, None, vec![edition("raw", &[""])])],
        "the root's own entry is the one member"
    );
}

#[test]
fn two_roots_each_one_directory_of_images_are_two_works() {
    // A root's own entry is `""` in every root: keyed by it, the second root
    // would be a copy of the first.
    let tree = crate::tests::tempdir("derive-roots-of-pages");
    write_pages(&tree.path().join("One"), 3);
    write_pages(&tree.path().join("Two"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, &tree.path().join("One"), None);
    scanned_root(&conn, &tree.path().join("Two"), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (None, None, vec![edition("raw", &["One/"])]),
            (None, None, vec![edition("raw", &["Two/"])]),
        ]
    );
}

#[test]
fn two_roots_each_one_directory_of_images_with_one_name_are_two_works() {
    // Two roots sharing a directory name share both `""` and their last path
    // component, so keying by either merges unrelated image roots into one
    // work.
    let tree = crate::tests::tempdir("derive-roots-same-name");
    write_pages(&tree.path().join("a").join("Pages"), 3);
    write_pages(&tree.path().join("b").join("Pages"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, &tree.path().join("a").join("Pages"), None);
    scanned_root(&conn, &tree.path().join("b").join("Pages"), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (None, None, vec![edition("raw", &["a/Pages/"])]),
            (None, None, vec![edition("raw", &["b/Pages/"])]),
        ]
    );
}

#[test]
fn standalone_books_at_one_relative_path_in_two_roots_are_two_works() {
    // Standalone books have no series to namespace their relative path, so
    // equal relative paths in different roots must stay separate works, while
    // editions of a numbered work in a series still group across those roots.
    let tree = crate::tests::tempdir("derive-standalone-same-relpath");
    write_pages(&tree.path().join("first").join("raw-mono"), 3);
    write_pages(&tree.path().join("second").join("raw-mono"), 4);
    a_book(tree.path(), "first/Poems/Poems.epub", None);
    a_book(tree.path(), "second/Poems/Poems.epub", None);
    write_archive(&tree.path().join("first/Alpha/Alpha - v01.cbz"), 2);
    write_archive(&tree.path().join("second/Alpha/Alpha - v01.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, &tree.path().join("first"), None);
    let second = scanned_root(&conn, &tree.path().join("second"), None);
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_edition_key)
         VALUES (99, ?1, 'prefix', '', 'path', 'colour')",
        [second.id],
    )
    .expect("edition rule for the second root");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (
                None,
                None,
                vec![edition("colour", &["second/Poems/Poems.epub"])],
            ),
            (None, None, vec![edition("colour", &["second/raw-mono"])]),
            (
                None,
                None,
                vec![edition("raw", &["first/Poems/Poems.epub"])]
            ),
            (None, None, vec![edition("raw", &["first/raw-mono"])]),
            (
                Some("Alpha".to_owned()),
                Some(1.0),
                vec![
                    edition("colour", &["second/Alpha/Alpha - v01.cbz"]),
                    edition("raw", &["first/Alpha/Alpha - v01.cbz"]),
                ],
            ),
        ]
    );
}

#[test]
fn a_byte_identical_standalone_copy_across_roots_is_still_one_work() {
    // Byte-identical files collapse before `own_key`, so root-scoping
    // standalone keys keeps distinct books apart while one copy held under two
    // roots stays a single work with both `member_root` rows.
    let tree = crate::tests::tempdir("derive-standalone-copy-roots");
    write_archive(&tree.path().join("first/Shared/Shared.cbz"), 3);
    std::fs::create_dir_all(tree.path().join("second/Shared")).expect("mkdir");
    std::fs::copy(
        tree.path().join("first/Shared/Shared.cbz"),
        tree.path().join("second/Shared/Shared.cbz"),
    )
    .expect("copy");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let first = scanned_root(&conn, &tree.path().join("first"), None);
    let second = scanned_root(&conn, &tree.path().join("second"), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            None,
            None,
            vec![edition("raw", &["first/Shared/Shared.cbz"])]
        )]
    );
    let roots: Vec<i64> = conn
        .prepare("SELECT root_id FROM member_root ORDER BY root_id")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads member_root");
    assert_eq!(roots, [first.id, second.id]);
}

#[test]
fn a_standalone_titled_work_keeps_its_hub_when_another_roots_edition_arrives() {
    // An explicit title-capture rule still groups standalone translations
    // across two roots under the same parent scope, and `held_work` preserves
    // the original row and hub when an earlier-sorting edition arrives later.
    let tree = crate::tests::tempdir("derive-standalone-titled-hub");
    let fagles = "Homer/The Odyssey (Fagles)/The Odyssey (Fagles).cbz";
    let lattimore = "Homer/The Odyssey (Lattimore)/The Odyssey (Lattimore).cbz";
    write_archive(&tree.path().join("first").join(fagles), 3);
    write_archive(&tree.path().join("second").join(lattimore), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^Homer/(?<title>The Odyssey)\\b', 'path')",
        [],
    )
    .expect("title rule");
    scanned_root(&conn, &tree.path().join("first"), None);
    derive::derive(&conn).expect("first derive");

    let (id, series_id, hub): (i64, Option<i64>, String) = conn
        .query_row("SELECT id, series_id, hub FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .expect("work");
    assert_eq!((series_id, hub.as_str()), (None, "raw"));

    let second = scanned_root(&conn, &tree.path().join("second"), None);
    conn.execute(
        "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_edition_key)
         VALUES (98, ?1, 'prefix', '', 'path', 'colour')",
        [second.id],
    )
    .expect("edition rule for the second root");
    let report = derive::derive(&conn).expect("second derive");

    assert_eq!(report.works, 1);
    let (still, still_series, still_hub): (i64, Option<i64>, String) = conn
        .query_row("SELECT id, series_id, hub FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .expect("work");
    assert_eq!((still, still_series, still_hub.as_str()), (id, None, "raw"));
    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            None,
            None,
            vec![
                edition("colour", &[&format!("second/{lattimore}")]),
                edition("raw", &[&format!("first/{fagles}")]),
            ],
        )]
    );
}

/// `m/<nest>/S/S - v01`, a directory of images, walked by Manga at `m`;
/// then Kids, added at `m/<nest>`, takes those rows over and walks them, and
/// the store is derived, under seeded rule 1 where `old_seeds` is set.
/// Manga's rows above Kids keep the page count of the walk before Kids, and
/// nothing of Manga's is beneath them. Answers Manga.
fn a_volume_in_a_nested_root(
    label: &str,
    nest: &str,
    old_seeds: bool,
) -> (crate::tests::TempDir, Library, scan::Root) {
    let top = crate::tests::tempdir(label);
    let m = top.path().join("m");
    write_pages(&m.join(nest).join("S").join("S - v01"), 2);
    let library = Library::open_in_memory().expect("open");
    let manga = {
        let conn = library.conn();
        if old_seeds {
            with_the_old_seeds(&conn);
        }
        let manga = scan::add_root_checked_in(&conn, &m, scan::InLibrary::Named("Manga"))
            .expect("adds Manga")
            .root;
        scan::scan_root(&conn, &manga).expect("walks m");
        let kids = scan::add_root_checked_in(&conn, &m.join(nest), scan::InLibrary::Named("Kids"))
            .expect("adds Kids")
            .root;
        scan::scan_root(&conn, &kids).expect("Kids takes its rows over");
        derive::derive(&conn).expect("derives");
        manga
    };
    (top, library, manga)
}

#[test]
fn a_roots_own_entry_holding_a_nested_root_is_no_work() {
    let (top, library, manga) = a_volume_in_a_nested_root("derive-stale-root-entry", "kids", false);
    let conn = library.conn();
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT pages FROM scan_entry WHERE root_id = {} AND rel_path = ''",
                manga.id
            )
        ),
        2,
        "the fixture: Manga's own row keeps the count of its walk before Kids"
    );

    assert_eq!(
        works_under(&conn, top.path()),
        [(
            Some("S".to_owned()),
            Some(1.0),
            vec![edition("raw", &["m/kids/S/S - v01"])]
        )],
        "the volume is Kids' member, and Manga's own entry no work"
    );
}

#[test]
fn a_directory_above_a_nested_root_is_no_work() {
    // Seeded rule 1, as a person kept it, gives `x/a` the series `x`, so this
    // takes no series-less path: the directory holds Kids' directory, so it is
    // no member.
    let (top, library, manga) =
        a_volume_in_a_nested_root("derive-stale-dir-entry", "x/a/kids", true);
    let conn = library.conn();
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT pages FROM scan_entry WHERE root_id = {} AND rel_path = 'x/a'",
                manga.id
            )
        ),
        2,
        "the fixture: Manga's row above Kids keeps the count of its walk before Kids"
    );

    assert_eq!(
        works_under(&conn, top.path()),
        [(
            Some("S".to_owned()),
            Some(1.0),
            vec![edition("raw", &["m/x/a/kids/S/S - v01"])]
        )],
        "the volume is Kids' member, and the directory above it no work"
    );
}

#[test]
fn a_book_whose_hub_file_goes_keeps_its_work_and_what_was_read_on_it() {
    // The hub's file is the one the row's `content_key` hashes, so once it is
    // gone no group holds a file of the row's hub edition. The translation
    // left is still that book, and the reader's position, notes and pins
    // are on its row: a second row for it would strand them on the first.
    let (tree, library, root) = translations("derive-hub-gone", &["en", "ko"]);
    let conn = library.conn();
    let (work, hub): (i64, String) = conn
        .query_row("SELECT id, hub FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("one work of two editions");
    assert_eq!(hub, "en", "the key that sorts first");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'en', 2)",
        [work],
    )
    .expect("someone is reading the English");
    seed_notes(&conn, work, 1, "ko", &["n1"]);
    crate::book_pins::pin(
        &conn,
        work,
        &crate::book_pins::Pin {
            edition: "ko".to_string(),
            hub_block: 0,
            block: 0,
        },
    )
    .expect("a pin");

    std::fs::remove_dir_all(tree.path().join("Austen/Stone [en]")).expect("the hub's file goes");
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive again");

    assert_eq!(
        holders_of(&conn, "Stone [ko].cbz"),
        [work],
        "the translation left is derived onto the book's row, and no second row holds it"
    );
    assert_eq!(scalar(&conn, "SELECT count(*) FROM work"), 1);
    for (what, table) in [
        ("the position", "progress"),
        ("the note", "note"),
        ("the pin", "book_pin"),
    ] {
        assert_eq!(
            scalar(
                &conn,
                &format!("SELECT count(*) FROM {table} WHERE work_id = {work}")
            ),
            1,
            "{what} is on the book's row"
        );
    }
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [work], |r| r.get(0))
        .expect("the work");
    assert_eq!(
        hub, "en",
        "a scan rewrites the row's key and not its hub, so the hub's file coming back restores both"
    );
}

#[test]
fn translations_a_rule_parts_once_the_hub_file_goes_each_keep_a_work_of_their_own() {
    // Two groups each hold a file of the book's row and neither holds its
    // hub's. Neither may take the row: one of them would be a guess, and both
    // would write over one row in turn on every derive. With the hub's file
    // gone and the parts on two works, the row keeps no edition, so no file
    // is a member of two works.
    let (tree, library, root) = translations("derive-hub-gone-parted", &["en", "ja", "ko"]);
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("one work of three editions");

    std::fs::remove_dir_all(tree.path().join("Austen/Stone [en]")).expect("the hub's file goes");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (100, 'regex', '^Austen/(?<title>Stone \\[ko\\])/', 'path')",
        [],
    )
    .expect("the Korean titled apart");
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive");

    let parted = (
        holders_of(&conn, "Stone [ja].cbz"),
        holders_of(&conn, "Stone [ko].cbz"),
    );
    let (ja, ko) = &parted;
    assert!(
        ja.len() == 1 && ko.len() == 1 && ja[0] != work && ko[0] != work && ja[0] != ko[0],
        "each part a member of a work of its own and of no other: {parted:?}"
    );
    assert_eq!(
        (
            scalar(
                &conn,
                &format!("SELECT count(*) FROM work WHERE id = {work}")
            ),
            scalar(
                &conn,
                &format!("SELECT count(*) FROM edition WHERE work_id = {work}")
            ),
        ),
        (1, 0),
        "the book's row stands with no edition"
    );

    let changes = conn.total_changes();
    let again = derive::derive(&conn).expect("derive again");
    assert_eq!(
        (
            holders_of(&conn, "Stone [ja].cbz"),
            holders_of(&conn, "Stone [ko].cbz"),
        ),
        parted,
        "the next derive leaves each part where it is"
    );
    assert_eq!(
        (again.rekeyed, conn.total_changes() - changes),
        (0, 0),
        "and rewrites no work's key, writing nothing"
    );
}

#[test]
fn a_translation_left_with_the_bytes_of_another_works_hub_leaves_no_key_to_rewrite() {
    // The Korean's bytes again under Strays are the Korean's spare, never a
    // work of their own, so when the book's hub file goes the Korean is the
    // book's alone, and no row's key is left behind for every derive to
    // rewrite again.
    let (tree, library, root) = translations("derive-hub-gone-copy", &["en", "ko"]);
    let conn = library.conn();
    let korean = tree.path().join("Austen/Stone [ko]/Stone [ko].cbz");
    write_archive_labelled(
        &tree.path().join("Strays/Stone.cbz"),
        3,
        "jpg",
        &korean.to_string_lossy(),
    );
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive the copy");
    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM work"),
            scalar(
                &conn,
                "SELECT count(*) FROM member WHERE path LIKE '%Strays%'"
            ),
        ),
        (1, 0),
        "the copy is a spare, not a work or a member"
    );

    std::fs::remove_dir_all(tree.path().join("Austen/Stone [en]")).expect("the hub's file goes");
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("derive");
    let again = derive::derive(&conn).expect("derive again");

    assert_eq!(
        again.rekeyed, 0,
        "a derive with nothing changed rewrites no key"
    );
}

#[test]
fn several_chapter_directories_under_one_parent_count_as_separate_chapters() {
    let tree = chapters();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        report.chapters_in_entries, 3,
        "three chapters, even under one directory"
    );
    assert_eq!(report.works, 1, "the series' chapter entry");
    assert_eq!(report.members, 3, "holding the three chapters");
    let hashed: i64 = conn
        .query_row(
            "SELECT count(*) FROM scan_entry WHERE sha256 IS NOT NULL",
            [],
            |r| r.get(0),
        )
        .expect("count");
    assert_eq!(hashed, 3, "each hashed as the member it is");
}

#[test]
fn a_volume_split_into_chapter_subdirectories_is_one_member() {
    // `sidecar.md` records corpus archives doing this. Without the ancestor
    // test the container and all three children become members, the volume's
    // pages are counted twice, and three chapters become editions of nothing.
    let tree = crate::tests::tempdir("derive-nested");
    let volume = tree.path().join("Series").join("Series - v01");
    for chapter in ["c001", "c002", "c003"] {
        crate::scan::tests::write_pages(&volume.join(chapter), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(report.members, 1, "the volume, not its three chapters");
    let pages: i64 = conn
        .query_row("SELECT pages FROM member", [], |r| r.get(0))
        .expect("member");
    assert_eq!(pages, 6, "counted once");
}

#[test]
fn the_chapters_inside_a_volume_do_not_count_as_chapter_placements() {
    // The three chapter directories resolve a chapter and no volume, so
    // without the ancestor test they would make a chapter entry from pages
    // their volume already holds.
    let tree = crate::tests::tempdir("derive-nested-attached");
    let volume = tree.path().join("Series").join("Series - v01");
    for chapter in ["c001", "c002", "c003"] {
        write_pages(&volume.join(chapter), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        (report.chapters_in_entries, report.chapters_by_name),
        (0, 0),
        "the volume's pages have no chapter placement of their own"
    );
}

#[test]
fn a_chapter_file_naming_its_own_volume_does_not_become_a_second_member() {
    // The shape that actually double-counts. `Series - v01 - c001` carries a
    // volume marker as well as a chapter one, so the rules give it BOTH — it
    // resolves to the same `(series, volume)` as the directory containing it
    // and joins that work as a member beside its own parent. Six pages become
    // twelve and one volume becomes four members, three of which are pieces
    // of the first. `Kaguya-sama v03/Kaguya-sama v03 c015` is that layout.
    let tree = crate::tests::tempdir("derive-nested-marked");
    let volume = tree.path().join("Series").join("Series - v01");
    for chapter in ["c001", "c002", "c003"] {
        write_pages(&volume.join(format!("Series - v01 - {chapter}")), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(
        report.members, 1,
        "the volume, not the volume and its pieces"
    );
    let (path, pages): (String, i64) = conn
        .query_row("SELECT path, pages FROM member", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("member");
    assert!(path.ends_with("Series - v01"), "{path}");
    assert_eq!(pages, 6, "counted once");
}

#[test]
fn a_chapter_directory_inside_another_one_has_no_placement_of_its_own() {
    // The ancestor rule also applies without a volume: `c001` holds the
    // pages of the half-chapter directory inside it.
    let tree = crate::tests::tempdir("derive-nested-chapters");
    let series = tree.path().join("Chaptered");
    write_pages(
        &series.join("Chaptered - c001").join("Chaptered - c001.5"),
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    // Only the leaf contributes to directory shape, so name the series for
    // the outer chapter explicitly.
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Chaptered/', 'path', 'Chaptered')",
        [],
    )
    .expect("names the series");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.chapters_in_entries, 1, "only the outer chapter");
    assert_eq!(
        (report.works, report.members),
        (1, 1),
        "the chapter entry, holding `c001` as one member and not the directory inside it"
    );
}

/// O77's five directories, a file of Chaptered's volume 3 beside its chapter,
/// and a chapter directory inside a volume directory: `c001` resolves a chapter
/// and no volume, and `S - v01` claims it. Under a library matching by content
/// or not, so each side of each half of [`derive::is_loose`] is in it.
fn o77_directories(label: &str, matching: bool) -> (crate::tests::TempDir, Library, scan::Root) {
    let tree = crate::tests::tempdir(label);
    // A chapter and no volume, twice.
    write_pages(
        &tree.path().join("Kaguya-sama").join("Kaguya-sama - c001"),
        1,
    );
    write_pages(&tree.path().join("Dandadan").join("Dandadan - c012"), 2);
    // A volume and a chapter, beside a file of that volume's own: a chapter
    // in Chaptered's entry where matching applies, else joined to v03 by name.
    write_pages(
        &tree.path().join("Chaptered").join("Chaptered - v03 - c9"),
        3,
    );
    write_pages(&tree.path().join("Chaptered").join("Chaptered - v03"), 6);
    // A volume and no chapter.
    write_pages(&tree.path().join("Series").join("Series - v01"), 4);
    // Neither: `bare_numbered`'s shape, a series and nothing else.
    write_pages(&tree.path().join("ONE PIECE").join("001"), 5);
    // A chapter inside the volume that claims it.
    write_pages(&tree.path().join("S").join("S - v01").join("c001"), 2);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        crate::libraries::set_match_by_content(&conn, root.libraries[0], matching)
            .expect("switches matching");
        root
    };
    (tree, library, root)
}

#[test]
fn loose_chapters_are_the_chapters_no_claim_holds() {
    // O77's directories: the answer is the chapters no claim holds that the
    // rules give no volume, or a volume only a hint where matching applies,
    // each with its series and the digest the derive took as it wrote the
    // chapter into its entry.
    for matching in [true, false] {
        let (_tree, library, root) = o77_directories("derive-loose-chapters", matching);
        let conn = library.conn();
        let report = derive::derive(&conn).expect("derive");
        assert_eq!(
            (
                report.works,
                report.chapters_in_entries,
                report.chapters_by_name,
            ),
            if matching { (7, 3, 0) } else { (6, 2, 1) },
            "matching {matching}: works, chapters in entries, and chapters joined by name"
        );

        let loose = derive::loose_chapters(&conn).expect("lists the loose chapters");

        let chapter = |rel_path: &str, series: &str| derive::Loose {
            root_id: root.id,
            rel_path: rel_path.to_string(),
            series: Some(series.to_string()),
            sha256: Some(
                conn.query_row(
                    "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
                    rusqlite::params![root.id, rel_path],
                    |r| r.get(0),
                )
                .unwrap_or_else(|e| panic!("{rel_path}'s digest: {e}")),
            ),
        };
        let mut expected = vec![
            chapter("Dandadan/Dandadan - c012", "Dandadan"),
            chapter("Kaguya-sama/Kaguya-sama - c001", "Kaguya-sama"),
        ];
        if matching {
            expected.insert(0, chapter("Chaptered/Chaptered - v03 - c9", "Chaptered"));
        }
        assert_eq!(loose, expected, "matching {matching}");
    }
}

#[test]
fn a_chapter_two_levels_below_a_volume_is_still_inside_it() {
    // Every ancestor is tested, not just the immediate parent. A volume whose
    // chapters sit in a `Chapters/` subdirectory puts one directory the rules
    // give neither a volume nor a chapter between the two, so a check that
    // looked only one level up would let all three chapter directories back
    // in as members of the very work their grandparent forms.
    let tree = crate::tests::tempdir("derive-nested-deep");
    let inside = tree
        .path()
        .join("Series")
        .join("Series - v01")
        .join("Chapters");
    write_pages(&inside.join("Series - v01 - c001"), 2);
    write_pages(&inside.join("Series - v01 - c002"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(report.members, 1, "the volume, two levels above them");
    assert_eq!(
        report.suppressed, 3,
        "the two chapter directories and the `Chapters` directory holding them — \
         that directory is no candidate, but it would have become a volume-less \
         work of its own, so leaving it out would under-report the drop"
    );
    let (path, pages): (String, i64) = conn
        .query_row("SELECT path, pages FROM member", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("member");
    assert!(path.ends_with("Series - v01"), "{path}");
    assert_eq!(pages, 4, "counted once");
}

#[test]
fn a_volume_less_container_does_not_become_a_member_beside_what_is_inside_it() {
    // **Ten pages for five.** A volume-less container beside what is inside it
    // would make one work with two members — `Series/Extras` at 5 pages and
    // `Series/Extras/Art Book` at 5 pages, the same five images counted twice.
    let tree = crate::tests::tempdir("derive-extras");
    write_pages(
        &tree.path().join("Series").join("Extras").join("Art Book"),
        5,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // Seeded rule 1, as a person kept it, files a container and what it holds
    // under one series; the directory rule never does.
    with_the_old_seeds(&conn);
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(
        report.members, 1,
        "the thing that holds the pages, not it and the directory above it"
    );
    assert_eq!(
        report.suppressed, 1,
        "and the entry that stopped being a member is counted, not dropped"
    );
    let (path, pages): (String, i64) = conn
        .query_row("SELECT path, pages FROM member", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("member");
    // **The inner one.** Taking the container instead satisfies the page count
    // just as well. A volume-less container is a name in a path; what is
    // inside it is the material.
    assert!(path.ends_with("Series/Extras/Art Book"), "{path}");
    assert_eq!(pages, 5, "five pages, counted once");
}

#[test]
fn three_levels_of_volume_less_containers_are_one_member() {
    // The same rule at depth, which is what makes it a rule rather than a
    // special case: were every level of a volume-less chain a member of its
    // own, three levels would produce three members and the same pages three
    // times over.
    let tree = crate::tests::tempdir("derive-extras-deep");
    write_pages(
        &tree
            .path()
            .join("Series")
            .join("Extras")
            .join("Art Books")
            .join("Volume 1 Insert"),
        5,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // As in `a_volume_less_container_does_not_become_a_member_beside_what_is_inside_it`.
    with_the_old_seeds(&conn);
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.members, 1);
    assert_eq!(report.suppressed, 2, "the two levels beneath the member");
}

#[test]
fn a_broad_rule_that_reaches_the_root_does_not_swallow_the_library() {
    // A `prefix` rule with a `set_series` — which is exactly what
    // `proposals::accept` writes — resolves a series for the root's own entry
    // and for every container between it and a volume. Each of those
    // containers defers to what is inside it, and the volume is what is left.
    // Counted rather than merely skipped, so a rule that really does say
    // "every path is one series" is visible as a number rather than as a
    // library that quietly holds less than it did.
    let tree = crate::tests::tempdir("derive-root-defers");
    write_pages(&tree.path().join("Series").join("Series - v01"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', '', 'path', 'Everything')",
        [],
    )
    .expect("a rule that gives every path one series");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(report.members, 1);
    assert_eq!(
        report.suppressed, 2,
        "the root and the series directory, each deferring to what is inside it"
    );
    let (path, title): (String, String) = conn
        .query_row(
            "SELECT member.path, work.title FROM member
             JOIN edition ON edition.id = member.edition_id
             JOIN work ON work.id = edition.work_id",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("member");
    assert!(path.ends_with("Series/Series - v01"), "{path}");
    assert_eq!(title, "Series - v01");
}

#[test]
fn a_root_that_is_itself_the_material_is_named_after_its_own_directory() {
    // The remaining route to the root becoming a member, and the reason
    // `title_of` needs an arm for `rel_path == ""`: a root holding page
    // images directly, with a `set_series` rule broad enough to admit it.
    // There is nothing inside it to defer to, so the root is the member — and
    // without that arm `title_of` would take "the part after the last slash"
    // of the empty string and answer with it, producing a work with no title
    // at all and the slug `work`, which is `slugify`'s fallback for a name
    // holding nothing alphanumeric.
    let tree = crate::tests::tempdir("derive-root-material");
    write_pages(tree.path(), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', '', 'path', 'Everything')",
        [],
    )
    .expect("a rule that gives every path one series");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(report.members, 1);
    assert_eq!(report.suppressed, 0, "there is nothing under it");
    let (title, slug, pages): (String, String, i64) = conn
        .query_row(
            "SELECT work.title, work.slug, member.pages FROM work
             JOIN edition ON edition.work_id = work.id
             JOIN member ON member.edition_id = edition.id",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("work");
    let named = tree
        .path()
        .file_name()
        .expect("the temp directory has a name")
        .to_string_lossy()
        .into_owned();
    assert_eq!(
        title, named,
        "the root's own directory name, since its `rel_path` is the empty string"
    );
    assert_ne!(
        slug, "work",
        "which is the slug an empty title falls back to"
    );
    assert_eq!(pages, 3);
}

#[test]
fn every_volume_less_entry_in_a_series_is_its_own_work() {
    // **Eighteen pages in one sequence.** Were volume-less entries keyed by
    // `(series, volume)` alone, every entry the rules gave no volume to would
    // share one key — and member order is page order, which `in_page_order`'s
    // doc calls out: every alignment offset after the first member is computed
    // from it. Four separate works with `volume = NULL` is an answer a person
    // can correct; one work with four unrelated volumes concatenated is not.
    let tree = bare_numbered();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 4);
    assert_eq!(report.members, 4);
    assert_eq!(report.merged, 0, "nothing joined anything");
    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 4, "four rows, not one report of four members");
    let per_work: Vec<(String, i64, i64)> = conn
        .prepare(
            "SELECT work.title, count(member.id), sum(member.pages) FROM work
             JOIN edition ON edition.work_id = work.id
             JOIN member ON member.edition_id = edition.id
             GROUP BY work.id ORDER BY work.title",
        )
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        per_work,
        vec![
            ("001".to_string(), 1, 3),
            ("002".to_string(), 1, 4),
            ("003".to_string(), 1, 5),
            ("004".to_string(), 1, 6),
        ],
        "one member each, and each work's own pages"
    );
}

#[test]
fn two_differently_named_volume_less_directories_in_one_series_do_not_merge() {
    // The same hazard at the scale it turns up in this corpus: `Series/Omake`
    // and `Series/Bonus` are different material, and neither carries a volume
    // marker, so they must not share a group key and one page sequence.
    let tree = crate::tests::tempdir("derive-omake");
    let series = tree.path().join("Series");
    write_pages(&series.join("Omake"), 2);
    write_pages(&series.join("Bonus"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 2);
    assert_eq!(report.members, 2);
    let titles: Vec<String> = conn
        .prepare("SELECT title FROM work ORDER BY title")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(titles, vec!["Bonus".to_string(), "Omake".to_string()]);
}

#[test]
fn a_second_volume_less_work_arriving_later_does_not_take_the_first_ones_row() {
    // **What keying volume-less entries individually costs, paid rather than
    // discovered.** `(series_id, volume)` is the address `write_work` probes
    // after `content_key` misses, and with several volume-less works in one
    // series it is not an address at all: `volume IS NULL` matches all of
    // them and `ORDER BY id LIMIT 1` hands every one of them the first row. A
    // work arriving later would take the row of the work that got there
    // first, with the reader's position on it.
    //
    // So a volume-less group is probed by the files it is made of, which is
    // the same thing that keys it. Removing that probe puts Bonus's content
    // on Omake's row.
    let tree = crate::tests::tempdir("derive-omake-later");
    let series = tree.path().join("Series");
    write_pages(&series.join("Omake"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");

    let omake: i64 = conn
        .query_row("SELECT id FROM work WHERE title = 'Omake'", [], |r| {
            r.get(0)
        })
        .expect("work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 4)",
        [omake],
    )
    .expect("someone is four slots into the omake");

    write_pages(&series.join("Bonus"), 2);
    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("second");

    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 2, "the arriving work is a second row");
    let path: String = conn
        .query_row(
            "SELECT member.path FROM member
             JOIN edition ON edition.id = member.edition_id
             WHERE edition.work_id = ?1",
            [omake],
            |r| r.get(0),
        )
        .expect("member");
    assert!(
        path.ends_with("Series/Omake"),
        "the first work still holds its own files: {path}"
    );
    let slot: i64 = conn
        .query_row(
            "SELECT slot FROM progress WHERE work_id = ?1",
            [omake],
            |r| r.get(0),
        )
        .expect("progress");
    assert_eq!(slot, 4, "and the position that was on it");
}

#[test]
fn two_entries_joining_one_edition_are_counted_as_a_merge() {
    // The merge that remains: `Split - v03 - part9` and `part10` both resolve
    // volume 3, so they are two members of one page sequence — a volume in
    // parts, working as designed. It is still a merge, and the counter
    // principle does not have an exemption for merges that are meant: a
    // number nobody prints is a decision nobody can see.
    let tree = in_parts();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1);
    assert_eq!(report.members, 2);
    assert_eq!(
        report.merged, 1,
        "one entry joined an edition another had already opened"
    );
}

#[test]
fn a_suppressed_entry_is_counted_rather_than_vanishing() {
    let tree = crate::tests::tempdir("derive-suppressed-count");
    let volume = tree.path().join("Series").join("Series - v01");
    for chapter in ["c001", "c002", "c003"] {
        crate::scan::tests::write_pages(&volume.join(chapter), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.members, 1);
    assert_eq!(report.suppressed, 3, "the three chapter directories");
}

#[test]
fn an_archive_inside_a_volume_directory_is_the_member_rather_than_the_directory() {
    // **Three steps, none of which a fixture of loose images can reach.** The
    // walk gives a directory holding only archives `pages = Some(0)`;
    // `builtin-volume` reads `v01` from that directory's own name, so it would
    // be a member candidate and would suppress the archive inside it; and
    // `member_digest` over a page-less directory is the digest of nothing —
    // the *same* hash for every such directory — so both groups'
    // `content_key`s would collide and one row would swallow the other.
    let tree = archived_volumes();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 2);
    assert_eq!(report.members, 2);
    assert_eq!(
        report.suppressed, 0,
        "a directory with no pages of its own suppresses nothing"
    );
    // **The row count as well as the report count**, because the report counts
    // groups written, so it could say two while the database held one row.
    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 2, "two rows, not one group counted twice");
    let members: Vec<(String, i64)> = conn
        .prepare("SELECT path, pages FROM member ORDER BY path")
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(members.len(), 2, "{members:?}");
    assert!(members[0].0.ends_with("Series v01.cbz"), "{members:?}");
    assert_eq!(members[0].1, 3, "the archive's pages, not the directory's");
    assert!(members[1].0.ends_with("Series v02.cbz"), "{members:?}");
    assert_eq!(members[1].1, 4, "{members:?}");
}

#[test]
fn a_container_holding_no_pages_of_its_own_is_counted_rather_than_silently_dropped() {
    // The other half of the case above, and the half the member paths cannot
    // see. `Series/v01` resolves a series and a volume and is admitted, so
    // something has to become of it — and what becomes of it is a count.
    // Without one, "the container stopped being a member" and "the container
    // was never looked at" read identically from the report, which is the
    // failure `DeriveReport` exists to prevent.
    let tree = archived_volumes();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        report.unreadable,
        derive::Unreadable {
            no_pages: 2,
            ..derive::Unreadable::default()
        },
        "the two volume directories, which hold archives rather than pages, \
         and nothing else"
    );
}

/// `formats(&[("rar", 2)])` — an `Unreadable::by_format` to compare against.
fn formats(pairs: &[(&str, usize)]) -> BTreeMap<String, usize> {
    pairs
        .iter()
        .map(|(format, n)| ((*format).to_string(), *n))
        .collect()
}

/// `rel_path` under `root`, spelled the way `Unreadable` names a file.
fn under(root: &scan::Root, rel_path: &str) -> String {
    root.path.join(rel_path).display().to_string()
}

/// O90's own case. A RAR archive named `.cbz` is sniffed as `rar` from its
/// bytes and refused for them, not for what its name claims: by format in a
/// build without a RAR backend, counted under the token its bytes gave, and in
/// a build with one, where a header and no archive behind it has no count, as
/// a file named uncounted.
#[test]
fn a_rar_header_named_cbz_is_refused_by_its_bytes() {
    let tree = crate::tests::tempdir("derive-rar-named-cbz");
    let series = tree.path().join("Vagabond");
    write_pages(&series.join("Vagabond - v01"), 2);
    std::fs::write(
        series.join("Vagabond - v02.cbz"),
        b"Rar!\x1a\x07\x01\x00 and no decoder behind it",
    )
    .expect("a RAR header in a file named .cbz");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1, "v01, and not the RAR");
    let rar = "Vagabond/Vagabond - v02.cbz";
    assert_eq!(
        report.unreadable,
        if taiyaku_read::Format::Rar.is_readable() {
            derive::Unreadable {
                uncounted: vec![under(&root, rar)],
                ..derive::Unreadable::default()
            }
        } else {
            derive::Unreadable {
                by_format: formats(&[("rar", 1)]),
                ..derive::Unreadable::default()
            }
        },
    );
}

/// `by_format` counts per token, so a library holding two refused formats
/// says how many of each. Two RAR headers, one 7-Zip and a file no signature
/// matched, which has no token and is counted as `unknown`, the spelling
/// `taiyaku-serve`'s `stamp` already gives a format nothing recognised. A
/// build with a RAR backend admits RAR, so it names the two headers, which have
/// no count, as uncounted instead.
#[test]
fn each_refused_format_is_counted_under_its_own_token() {
    let tree = crate::tests::tempdir("derive-refused-formats");
    let series = tree.path().join("Series");
    std::fs::create_dir_all(&series).expect("mkdir");
    std::fs::write(series.join("Series - v01.cbz"), b"Rar!\x1a\x07\x00 one").expect("write");
    std::fs::write(series.join("Series - v02.cbr"), b"Rar!\x1a\x07\x00 two").expect("write");
    std::fs::write(
        series.join("Series - v03.cb7"),
        b"7z\xbc\xaf\x27\x1c and nothing else",
    )
    .expect("write");
    std::fs::write(series.join("Series - v04.txt"), b"no signature at all").expect("write");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    let mut unreadable = report.unreadable;
    unreadable.uncounted.sort();
    assert_eq!(
        unreadable,
        if taiyaku_read::Format::Rar.is_readable() {
            derive::Unreadable {
                by_format: formats(&[("7z", 1), ("unknown", 1)]),
                uncounted: vec![
                    under(&root, "Series/Series - v01.cbz"),
                    under(&root, "Series/Series - v02.cbr"),
                ],
                ..derive::Unreadable::default()
            }
        } else {
            derive::Unreadable {
                by_format: formats(&[("7z", 1), ("rar", 2), ("unknown", 1)]),
                ..derive::Unreadable::default()
            }
        },
    );
}

/// A zip of JPEG XL pages is a member with its pages counted, beside a JPEG
/// volume: it is a work of its own, not an archive named as uncounted.
#[test]
fn an_archive_of_jpeg_xl_pages_is_a_member_with_its_pages_counted() {
    let tree = crate::tests::tempdir("derive-jxl-counted");
    let series = tree.path().join("Bisque Doll");
    write_archive_of(&series.join("Bisque Doll - v01.cbz"), 3, "jxl");
    write_archive(&series.join("Bisque Doll - v02.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 2, "the JPEG XL volume and the JPEG one");
    assert_eq!(report.unreadable, derive::Unreadable::default());
    let pages: i64 = conn
        .query_row(
            "SELECT pages FROM member WHERE path LIKE '%v01%'",
            [],
            |r| r.get(0),
        )
        .expect("the JPEG XL member");
    assert_eq!(pages, 3, "its pages counted");
}

/// Spec row 1: a scanned PDF is a member of the pages its helper counted, a
/// work of one edition, in a build that reads PDFs. A build without a PDF
/// backend refuses it by its format and makes nothing of it.
#[test]
fn a_scanned_pdf_derives_a_work_of_its_pages() {
    let tree = crate::tests::tempdir("derive-pdf-work");
    let _ = taiyaku_read::test_support::copy_pdf_fixture(
        "colours.pdf",
        &tree.path().join("Series/Series v01.pdf"),
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        taiyaku_read::Format::Pdf.is_readable(),
        taiyaku_read::reader_signature("pdf").is_some(),
        "a build admits PDFs exactly where it reads them"
    );
    let (works, editions, pages): (i64, i64, Vec<i64>) = (
        conn.query_row("SELECT COUNT(*) FROM work", [], |r| r.get(0))
            .expect("counts works"),
        conn.query_row("SELECT COUNT(*) FROM edition", [], |r| r.get(0))
            .expect("counts editions"),
        conn.prepare("SELECT pages FROM member")
            .expect("prepares")
            .query_map([], |r| r.get(0))
            .expect("reads members")
            .collect::<Result<_, _>>()
            .expect("each member's pages"),
    );
    if taiyaku_read::Format::Pdf.is_readable() {
        assert_eq!(report.unreadable, derive::Unreadable::default());
        assert_eq!((works, editions, pages), (1, 1, vec![5]));
    } else {
        assert_eq!(
            report.unreadable,
            derive::Unreadable {
                by_format: formats(&[("pdf", 1)]),
                ..derive::Unreadable::default()
            }
        );
        assert_eq!((works, editions, pages), (0, 0, Vec::new()));
    }
}

/// O897: a PDF's leading number is its volume as an EPUB's is, so a PDF of
/// Livy's Books 1-5 is volume 1 of the series an EPUB of his Books 6-10 is
/// volume 2 of. A build without a PDF backend refuses the PDF by its format,
/// and the numbered EPUB alone still makes its directory a series.
#[test]
fn a_numbered_pdf_beside_a_numbered_epub_is_the_volume_it_names() {
    let tree = crate::tests::tempdir("derive-pdf-leading-number");
    let _ = taiyaku_read::test_support::copy_pdf_fixture(
        "colours.pdf",
        &tree.path().join("Livy/1 - The Rise of Rome.pdf"),
    );
    a_book(tree.path(), "Livy/2 - Italian Wars.epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    let report = derive::derive(&conn).expect("derives");

    let livy = |volume: f64, path: &str| -> Shelf {
        (
            Some("Livy".to_owned()),
            Some(volume),
            vec![edition("raw", &[path])],
        )
    };
    if taiyaku_read::Format::Pdf.is_readable() {
        assert_eq!(report.unreadable, derive::Unreadable::default());
        assert_eq!(
            works_under(&conn, tree.path()),
            [
                livy(1.0, "Livy/1 - The Rise of Rome.pdf"),
                livy(2.0, "Livy/2 - Italian Wars.epub"),
            ]
        );
    } else {
        assert_eq!(
            report.unreadable,
            derive::Unreadable {
                by_format: formats(&[("pdf", 1)]),
                ..derive::Unreadable::default()
            }
        );
        assert_eq!(
            works_under(&conn, tree.path()),
            [livy(2.0, "Livy/2 - Italian Wars.epub")]
        );
    }
}

/// O897: an EPUB and a PDF of one leading number in one directory are one
/// volume, so they are copies of its one edition. The EPUB's eight blocks
/// outnumber `colours.pdf`'s five pages, as a novel's paragraphs outnumber
/// its pages, so the EPUB is the member. A build without a PDF backend
/// refuses the PDF by its format, and the EPUB alone is volume 1.
#[test]
fn a_pdf_and_an_epub_with_one_leading_number_are_one_volume() {
    let tree = crate::tests::tempdir("derive-pdf-epub-one-volume");
    let pdf = "Carl/1 - First (Dandy House).pdf";
    let _ = taiyaku_read::test_support::copy_pdf_fixture("colours.pdf", &tree.path().join(pdf));
    let paragraphs: Vec<String> = (1..=8).map(|n| format!("Paragraph {n}")).collect();
    let paragraphs: Vec<&str> = paragraphs.iter().map(String::as_str).collect();
    let _ = taiyaku_read::test_support::epub_with(
        &tree.path().join("Carl"),
        "1 - First.epub",
        "",
        &paragraphs,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            Some("Carl".to_owned()),
            Some(1.0),
            vec![edition("raw", &["Carl/1 - First.epub"])]
        )]
    );
    assert_eq!(
        scalar(&conn, "SELECT pages FROM member"),
        8,
        "the EPUB's blocks"
    );
    if taiyaku_read::Format::Pdf.is_readable() {
        assert_eq!(report.unreadable, derive::Unreadable::default());
        // The pick weighs blocks against pages, so the PDF is hidden (O901).
        assert_eq!(
            spare_rows_of(&conn, the_work(&conn)),
            [named_spare(&conn, &root, pdf, 0, 5)]
        );
    } else {
        assert_eq!(
            report.unreadable,
            derive::Unreadable {
                by_format: formats(&[("pdf", 1)]),
                ..derive::Unreadable::default()
            }
        );
        assert_eq!(spare_paths(&conn), Vec::<String>::new());
    }
}

/// The direction of the work a member at `path` is on and how many editions
/// that work holds, or `None` where no member is at `path`.
fn work_at(conn: &Connection, path: &std::path::Path) -> Option<(String, i64)> {
    use rusqlite::OptionalExtension as _;
    conn.query_row(
        "SELECT w.reading, (SELECT count(*) FROM edition WHERE work_id = w.id)
           FROM work w JOIN edition e ON e.work_id = w.id
           JOIN member m ON m.edition_id = e.id
          WHERE m.path = ?1",
        [path.to_string_lossy().into_owned()],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .optional()
    .expect("reads the work")
}

/// The spread flags on the edition whose member is at `path`, in page order.
fn spreads_at(conn: &Connection, path: &std::path::Path) -> Vec<i64> {
    conn.prepare(
        "SELECT f.page FROM page_flag f JOIN member m ON m.edition_id = f.edition_id
          WHERE m.path = ?1 AND f.kind = 'spread'
          ORDER BY f.page",
    )
    .and_then(|mut stmt| {
        stmt.query_map([path.to_string_lossy().into_owned()], |r| r.get(0))?
            .collect()
    })
    .expect("reads the spread flags")
}

/// Spec row 9 (§8, D7): a new work of PDFs alone reads left to right unless
/// each declares `/Direction /R2L`, as `r2l.pdf` does and `colours.pdf` and
/// `l2r.pdf` do not; a CBZ's work keeps the right-to-left default. A build
/// without a PDF backend makes no work of a PDF.
#[test]
fn a_pdf_work_reads_left_to_right_unless_its_pdfs_declare_right_to_left() {
    use taiyaku_read::test_support::copy_pdf_fixture;
    let tree = crate::tests::tempdir("derive-pdf-direction");
    let files = [
        copy_pdf_fixture("colours.pdf", &tree.path().join("A/A v01.pdf")),
        copy_pdf_fixture("r2l.pdf", &tree.path().join("B/B v01.pdf")),
        copy_pdf_fixture("l2r.pdf", &tree.path().join("C/C v01.pdf")),
        tree.path().join("D/D v01.cbz"),
    ];
    write_archive(&files[3], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derive");

    let pdf = |reading: &str| {
        taiyaku_read::Format::Pdf
            .is_readable()
            .then(|| (reading.to_string(), 1))
    };
    assert_eq!(
        files.map(|file| work_at(&conn, &file)),
        [
            pdf("ltr"),
            pdf("rtl"),
            pdf("ltr"),
            Some(("rtl".to_string(), 1))
        ]
    );
}

/// `X/X v01.pdf`, a copy of `first`, under one directory, and under a
/// second keyed `two` `X/X v01.pdf`, a copy of `second`, or with none a CBZ
/// `X/X v01.cbz`, derived: [`work_at`] each of the two files.
fn x_in_two_directories(
    label: &str,
    first: &str,
    second: Option<&str>,
) -> [Option<(String, i64)>; 2] {
    use taiyaku_read::test_support::copy_pdf_fixture;
    let one = crate::tests::tempdir(&format!("{label}-one"));
    let two = crate::tests::tempdir(&format!("{label}-two"));
    let first = copy_pdf_fixture(first, &one.path().join("X/X v01.pdf"));
    let second = if let Some(fixture) = second {
        copy_pdf_fixture(fixture, &two.path().join("X/X v01.pdf"))
    } else {
        let cbz = two.path().join("X/X v01.cbz");
        write_archive(&cbz, 3);
        cbz
    };
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, one.path(), None);
    scanned_root(&conn, two.path(), Some("two"));

    derive::derive(&conn).expect("derive");

    [work_at(&conn, &first), work_at(&conn, &second)]
}

/// Review Focus 2 (spec §8): a new work's direction is read over every member
/// of every edition. A PDF edition declaring nothing beside a CBZ edition
/// keeps the right-to-left default, and one declaring `/R2L` beside one
/// declaring nothing reads left to right. A build without a PDF backend makes
/// the CBZ alone a work, and no work of the two PDFs.
#[test]
fn a_work_of_a_pdf_and_a_cbz_edition_reads_right_to_left() {
    let beside_a_cbz = x_in_two_directories("derive-pdf-beside-cbz", "colours.pdf", None);
    let two_pdfs = x_in_two_directories("derive-pdf-beside-pdf", "r2l.pdf", Some("colours.pdf"));

    let work = |reading: &str, editions: i64| Some((reading.to_string(), editions));
    if taiyaku_read::Format::Pdf.is_readable() {
        assert_eq!(
            [beside_a_cbz, two_pdfs],
            [
                [work("rtl", 2), work("rtl", 2)],
                [work("ltr", 2), work("ltr", 2)]
            ]
        );
    } else {
        assert_eq!(
            [beside_a_cbz, two_pdfs],
            [[None, work("rtl", 1)], [None, None]]
        );
    }
}

/// Spec row 10 (§8, D6): the scan that admits a PDF edition flags its
/// landscape pages spreads, `spreads.pdf`'s third and sixth from 0, and a
/// CBZ edition beside it gets none. A build without a PDF backend makes no
/// edition of the PDF.
#[test]
fn a_pdf_editions_landscape_pages_are_spreads_on_the_scan_that_admits_it() {
    use taiyaku_read::test_support::copy_pdf_fixture;
    let tree = crate::tests::tempdir("derive-pdf-spreads");
    let pdf = copy_pdf_fixture("spreads.pdf", &tree.path().join("S/S v01.pdf"));
    let cbz = tree.path().join("S/S v02.cbz");
    write_archive(&cbz, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derive");

    let readable = taiyaku_read::Format::Pdf.is_readable();
    assert_eq!(
        [&pdf, &cbz].map(|file| (work_at(&conn, file).is_some(), spreads_at(&conn, file))),
        [
            (readable, if readable { vec![2, 5] } else { Vec::new() }),
            (true, Vec::new())
        ]
    );
}

/// Review Focus 3 (§8): in an edition of several members, a PDF's spreads move
/// by the pages of the members before it, a CBZ's three among them, and the
/// CBZ flags none: `spreads.pdf`'s 2 and 5 after a part of three pages are 5
/// and 8. A build without a PDF backend makes the CBZ alone the edition.
#[test]
fn a_pdf_parts_spreads_move_by_the_pages_of_the_parts_before_it() {
    use taiyaku_read::test_support::copy_pdf_fixture;
    let tree = crate::tests::tempdir("derive-pdf-part-spreads");
    let cbz = tree.path().join("S/S - v01 - part1.cbz");
    write_archive(&cbz, 3);
    let pdf = copy_pdf_fixture("spreads.pdf", &tree.path().join("S/S - v01 - part2.pdf"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derive");

    let readable = taiyaku_read::Format::Pdf.is_readable();
    assert_eq!(
        (work_at(&conn, &pdf).is_some(), spreads_at(&conn, &cbz)),
        (readable, if readable { vec![5, 8] } else { Vec::new() })
    );
}

/// Spec §8: a scan leaves a held work's direction as it stands. A person sets
/// `rtl` on the work of `colours.pdf`, derived left to right; the file then
/// becomes `l2r.pdf`'s three pages, so the work is written again, and the
/// import writes no direction under a scan. A build without a PDF backend
/// makes no work of a PDF.
#[test]
fn a_scan_leaves_a_pdf_works_direction_as_it_stands() {
    use taiyaku_read::test_support::copy_pdf_fixture;
    if !taiyaku_read::Format::Pdf.is_readable() {
        return;
    }
    let tree = crate::tests::tempdir("derive-pdf-direction-stands");
    let pdf = copy_pdf_fixture("colours.pdf", &tree.path().join("P/P v01.pdf"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let derived = work_at(&conn, &pdf);
    conn.execute("UPDATE work SET reading = 'rtl'", [])
        .expect("a person sets the direction");
    let _ = copy_pdf_fixture("l2r.pdf", &pdf);
    scan::scan_root(&conn, &root).expect("scans the change");

    derive::derive(&conn).expect("derive again");

    let pages: Vec<i64> = conn
        .prepare("SELECT pages FROM member")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the members");
    assert_eq!(
        (derived, work_at(&conn, &pdf), pages),
        (
            Some(("ltr".to_string(), 1)),
            Some(("rtl".to_string(), 1)),
            vec![3]
        )
    );
}

/// O320: a paused directory's PDF, changed since its work was written, is
/// read by the layout that work was written from, as by its digest and pages.
/// `colours.pdf`, five pages and no spread, becomes `spreads.pdf`, and a CBZ
/// edition from a second directory has the work written again: the PDF's
/// edition, holding no spread flag, would take `spreads.pdf`'s 2 and 5 by
/// the new layout, pages of a file it does not show. A build without a PDF
/// backend makes no work of a PDF.
#[test]
fn a_paused_directorys_changed_pdf_keeps_the_layout_its_work_was_written_from() {
    use taiyaku_read::test_support::copy_pdf_fixture;
    if !taiyaku_read::Format::Pdf.is_readable() {
        return;
    }
    let one = crate::tests::tempdir("derive-pdf-held-layout-one");
    let two = crate::tests::tempdir("derive-pdf-held-layout-two");
    let pdf = copy_pdf_fixture("colours.pdf", &one.path().join("X/X v01.pdf"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, one.path(), None);
    derive::derive(&conn).expect("derive");
    let _ = copy_pdf_fixture("spreads.pdf", &pdf);
    scan::scan_root(&conn, &r).expect("scans the change");
    pause(&conn, &r);
    write_archive(&two.path().join("X/X v01.cbz"), 3);
    scanned_root(&conn, two.path(), Some("two"));

    derive::derive(&conn).expect("derive again");

    let pages: i64 = conn
        .query_row(
            "SELECT pages FROM member WHERE path = ?1",
            [pdf.to_string_lossy().into_owned()],
            |r| r.get(0),
        )
        .expect("the PDF's member");
    assert_eq!(
        (work_at(&conn, &pdf), pages, spreads_at(&conn, &pdf)),
        (Some(("ltr".to_string(), 2)), 5, Vec::new())
    );
}

// --- Spreads of archives ----------------------------------------------------

/// The scan that admits a CBZ flags its wide pages spreads, as it does a
/// PDF's. Its work keeps the right-to-left default, as an archive declares no
/// direction.
#[test]
fn an_archives_wide_pages_are_spreads_on_the_scan_that_admits_it() {
    let tree = crate::tests::tempdir("derive-cbz-spreads");
    let cbz = tree.path().join("S/S v01.cbz");
    write_sized(
        &cbz,
        &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE, DOUBLE, SINGLE],
        0,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derive");

    assert_eq!(
        (work_at(&conn, &cbz), spreads_at(&conn, &cbz)),
        (Some(("rtl".to_string(), 1)), vec![2, 5])
    );
}

/// A store as builds before archive spreads leave it: the zip counted under
/// the signature without the size reading, no layout, no flag, and a place
/// saved on page 5. The next scan counts the file again and its derive flags
/// page 2, under which the place, then on slot 5, still opens page 5. The
/// derive after has nothing to write.
#[test]
fn a_work_scanned_before_archive_spreads_takes_them_once() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-upgrade");
    let cbz = tree.path().join("S/S v01.cbz");
    write_sized(
        &cbz,
        &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE, SINGLE],
        0,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    let signature = taiyaku_read::reader_signature("zip").expect("a zip is counted");
    let before = signature
        .strip_suffix(":sizes1")
        .expect("the size reading ends the signature");
    assert_eq!(
        conn.execute(
            "UPDATE scan_entry SET layout = NULL, counted_by = ?1 WHERE format = 'zip'",
            [before],
        ),
        Ok(1),
        "the fixture: the row such a build's scan wrote"
    );
    conn.execute("DELETE FROM page_flag", [])
        .expect("and the edition its derive wrote, with no flag");
    let work = the_work(&conn);
    crate::state::put_progress(
        &conn,
        work,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 5,
        },
    )
    .expect("a place on page 5");

    scan::scan_root(&conn, &root).expect("the first scan after the upgrade");
    derive::derive(&conn).expect("and its derive");

    let place = crate::state::progress(&conn, work, 1).expect("reads the place")[0].slot;
    let (edition, reading) = crate::project::layout(&conn, work, "raw")
        .expect("reads raw")
        .expect("raw stands");
    assert_eq!(
        (
            spreads_at(&conn, &cbz),
            place,
            edition.member_page(place, reading).map(|at| at.page)
        ),
        (vec![2], 6, Some(5))
    );
    let changes = conn.total_changes();
    derive::derive(&conn).expect("a second derive");
    assert_eq!(conn.total_changes() - changes, 0, "no row changed");
}

/// A file holding a spread flag keeps the ones it holds, `taiyaku
/// align`'s or a document's, over what the scan reads: page 4 here, where the
/// scan has page 2. The work is left as it stands.
#[test]
fn an_edition_holding_spreads_keeps_them() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-held");
    let cbz = tree.path().join("S/S v01.cbz");
    write_sized(&cbz, &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derive");
    assert_eq!(
        conn.execute("UPDATE page_flag SET page = 4 WHERE page = 2", []),
        Ok(1),
        "the fixture: the scan flagged page 2, and another measurement page 4"
    );

    let changes = conn.total_changes();
    derive::derive(&conn).expect("derive again");

    assert_eq!(
        (spreads_at(&conn, &cbz), conn.total_changes() - changes),
        (vec![4], 0)
    );
}

/// A spread flag belongs to the file it was measured on. An edition of one
/// part, flagged on page 1 where the scan reads page 2, gains a part before
/// it and one after it: each new part takes the scan's flags, and the held
/// flag moves with its file and is not joined by the scan's. With the first
/// part gone the rest move back.
#[test]
fn an_edition_that_gains_a_file_flags_it_and_moves_the_rest() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-grown");
    let part = |n: u32| tree.path().join(format!("S/S - v01 - part{n}.cbz"));
    write_sized(&part(2), &[SINGLE, SINGLE, DOUBLE, SINGLE], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives the one part");
    assert_eq!(
        conn.execute("UPDATE page_flag SET page = 1 WHERE page = 2", []),
        Ok(1),
        "the fixture: part 2 flagged by hand on page 1"
    );
    write_sized(&part(1), &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE], 10);
    write_sized(&part(3), &[DOUBLE, SINGLE, SINGLE, SINGLE], 20);
    scan::scan_root(&conn, &root).expect("walks the new parts");

    derive::derive(&conn).expect("derives three parts");
    let grown = spreads_at(&conn, &part(2));
    std::fs::remove_file(part(1)).expect("part 1 goes");
    scan::scan_root(&conn, &root).expect("walks without part 1");
    derive::derive(&conn).expect("derives two parts");

    assert_eq!(
        [grown, spreads_at(&conn, &part(2))],
        [vec![3, 6, 9], vec![1, 4]]
    );
}

/// O871: of two parts, `pt 1` (5 pages) and `pt 2` (3), each with a spread
/// flag no scan read, `pt 1` becomes `pt 3`. Only the order changes, so no copy
/// does, and each flag moves with its file: `pt 2`'s page 2 from 7 to 2, and
/// `pt 1`'s page 1 from 1 to 4.
#[test]
fn a_reorder_of_an_editions_files_moves_their_spreads() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-reordered");
    let part = |n: u32| tree.path().join(format!("S/S v01 pt {n}.cbz"));
    write_archive(&part(1), 5);
    write_archive(&part(2), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 7 FROM edition;",
    )
    .expect("flags pt 1's page 1 and pt 2's page 2");
    std::fs::rename(part(1), part(3)).expect("renames pt 1");
    scan::scan_root(&conn, &root).expect("walks the rename");

    let report = derive::derive(&conn).expect("derives the new order");

    assert_eq!(
        (
            member_paths(&conn),
            spreads_at(&conn, &part(2)),
            report.dropped_page_flags
        ),
        (
            [part(2), part(3)]
                .map(|path| path.to_string_lossy().into_owned())
                .to_vec(),
            vec![2, 4],
            0
        )
    );
}

/// One archive standing twice in an edition, as a store from before copies
/// holds it, has its spreads apart, each copy named by its place among them:
/// page 1 of the first and page 2 of the second stay theirs after ten pages
/// arrive before both, and the copy left alone is the first.
#[test]
fn an_archive_that_stands_twice_keeps_each_copys_spreads() {
    let document = |files: &[(&str, u32)], spreads: &[u32]| taiyaku_core::Sidecar {
        taiyaku: taiyaku_core::VERSION,
        work: taiyaku_core::Work {
            title: "S".into(),
            reading: taiyaku_core::Direction::RightToLeft,
        },
        editions: BTreeMap::from([(
            "raw".to_string(),
            taiyaku_core::Edition {
                label: "raw".into(),
                members: files
                    .iter()
                    .map(|&(sha256, pages)| taiyaku_core::Member {
                        path: format!("{sha256}.cbz"),
                        sha256: sha256.into(),
                        pages,
                    })
                    .collect(),
                spreads: spreads.to_vec(),
                credits: Vec::new(),
            },
        )]),
        hub: "raw".into(),
        alignments: Vec::new(),
    };
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let work = crate::import::scanned(&conn, &document(&[("aa", 4), ("aa", 4)], &[1, 6]), None)
        .expect("imports one archive twice");
    let spreads = |files: &[(&str, u32)]| -> Vec<u32> {
        derive::spreads::wanted(&conn, work, &document(files, &[]))
            .expect("reads the flags")
            .remove("raw")
            .expect("raw is named")
            .into_iter()
            .collect()
    };

    assert_eq!(
        [
            spreads(&[("bb", 10), ("aa", 4), ("aa", 4)]),
            spreads(&[("aa", 4)])
        ],
        [vec![11, 16], vec![1]]
    );
}

/// A file counted again at fewer pages keeps its flags on the pages it still
/// has: one past its end would stand on the next file's page, whose own flag
/// moves with it.
#[test]
fn a_held_spread_past_its_files_pages_is_dropped() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-shorter");
    let part = |n: u32| tree.path().join(format!("S/S v01 pt {n}.cbz"));
    write_archive(&part(1), 5);
    write_archive(&part(2), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 4 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 7 FROM edition;
         UPDATE scan_entry SET pages = 4 WHERE pages = 5 AND kind = 'file';",
    )
    .expect("flags pages 1 and 4 of pt 1 and 2 of pt 2, and pt 1 counted at 4");

    derive::derive(&conn).expect("derives the count");

    assert_eq!(spreads_at(&conn, &part(1)), [1, 6]);
}

/// Sizes the system failed to read on the scan before a derive leave a file
/// with no spread, whether the edition is new with it or held a flag before it
/// came. The next scan reads them, and the file takes them then, beside the
/// flag `pt 1` holds; the derive after has nothing to write.
#[test]
fn a_file_whose_sizes_are_read_late_takes_its_spreads_then() {
    for added in [false, true] {
        let tree = crate::tests::tempdir("derive-cbz-spreads-late");
        let part = |n: u32| tree.path().join(format!("S/S v01 pt {n}.cbz"));
        write_sized(&part(1), &[SINGLE, DOUBLE, SINGLE, SINGLE], 0);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        if added {
            derive::derive(&conn).expect("derives pt 1 alone");
        }
        write_sized(&part(2), &[SINGLE, SINGLE, DOUBLE, SINGLE], 10);
        scan::scan_root(&conn, &root).expect("walks pt 2");
        assert_eq!(
            conn.execute(
                "UPDATE scan_entry SET layout = NULL, counted_by = NULL
                  WHERE rel_path = 'S/S v01 pt 2.cbz'",
                [],
            ),
            Ok(1),
            "the fixture: the row a scan leaves where the sizes did not read"
        );
        derive::derive(&conn).expect("derives with pt 2 unread");
        let unread = spreads_at(&conn, &part(2));
        scan::scan_root(&conn, &root).expect("reads pt 2's sizes");

        derive::derive(&conn).expect("derives with pt 2 read");

        let read = spreads_at(&conn, &part(2));
        let changes = conn.total_changes();
        derive::derive(&conn).expect("derives again");
        assert_eq!(
            (unread, read, conn.total_changes() - changes),
            (vec![1], vec![1, 6], 0),
            "added: {added}"
        );
    }
}

/// A file that holds no spread and whose scan read none is due nothing, so its
/// edition, flagged on another file, is left as it stands.
#[test]
fn a_file_with_no_spread_to_take_leaves_its_edition_as_it_stands() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-none");
    let part = |n: u32| tree.path().join(format!("S/S v01 pt {n}.cbz"));
    write_sized(&part(1), &[SINGLE, DOUBLE, SINGLE, SINGLE], 0);
    write_sized(&part(2), &[SINGLE; 4], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");

    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        (spreads_at(&conn, &part(2)), conn.total_changes() - changes),
        (vec![1], 0)
    );
}

/// A better copy that takes an edition over is a file new to it: the old
/// copy's flag goes, counted, and the new one shows with the spreads its own
/// scan read.
#[test]
fn a_copy_that_takes_an_edition_over_shows_its_own_spreads() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-copy");
    let foo = tree.path().join("Foo");
    write_sized(&foo.join("Foo v01.cbz"), &[SINGLE, DOUBLE, SINGLE], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    let alone = spreads_at(&conn, &foo.join("Foo v01.cbz"));
    let better = foo.join("Foo v01b.cbz");
    write_sized(&better, &[SINGLE, SINGLE, SINGLE, SINGLE, DOUBLE], 10);
    scan::scan_root(&conn, &root).expect("walks v01b");

    let report = derive::derive(&conn).expect("derives v01b");

    assert_eq!(
        member_paths(&conn),
        [better.to_string_lossy().into_owned()],
        "the fixture: v01b shows"
    );
    assert_eq!(
        (alone, spreads_at(&conn, &better), report.dropped_page_flags),
        (vec![1], vec![4], 1)
    );
}

/// A part re-keyed out of an edition changes the copy it shows. The parts left
/// keep the flags they hold, each moved with its file: `pt 3`'s page 1 from 8
/// to 5, though `pt 1`, before the gap, is flagged too. So does `pt 3` repacked
/// before the same derive, as it is still the same file.
#[test]
fn a_file_that_leaves_for_another_key_moves_the_spreads_after_it() {
    for repacked in [false, true] {
        let tree = crate::tests::tempdir("derive-cbz-spreads-rekeyed");
        let part = |n: u32| tree.path().join(format!("S/S v01 pt {n}.cbz"));
        write_archive(&part(1), 4);
        write_archive(&part(2), 3);
        write_archive(&part(3), 5);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        derive::derive(&conn).expect("derives");
        conn.execute_batch(
            "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 2 FROM edition;
             INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 8 FROM edition;
             INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
             VALUES (99, 'regex', 'pt 2', 'path', 'other');",
        )
        .expect("flags pt 1's page 2 and pt 3's page 1, and a rule keying pt 2 apart");
        if repacked {
            write_archive_labelled(&part(3), 5, "jpg", "repacked");
            scan::scan_root(&conn, &root).expect("walks the repacked pt 3");
        }

        let report = derive::derive(&conn).expect("derives pt 2 apart");

        assert_eq!(
            files_by_key(&conn, the_work(&conn)),
            [
                ("other".to_owned(), "S v01 pt 2.cbz".to_owned()),
                ("raw".to_owned(), "S v01 pt 1.cbz".to_owned()),
                ("raw".to_owned(), "S v01 pt 3.cbz".to_owned()),
            ],
            "the fixture: one work of two editions"
        );
        assert_eq!(
            (spreads_at(&conn, &part(3)), report.dropped_page_flags),
            (vec![2, 5], 0),
            "repacked: {repacked}"
        );
    }
}

/// A file whose bytes change where it stands, at the same page count, is still
/// the same file: it keeps the spread it holds, page 1, over the one the scan
/// reads of the new bytes, page 3, and the derive after has nothing to write.
#[test]
fn a_repacked_file_keeps_the_spreads_it_held() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-repacked");
    let cbz = tree.path().join("S/S v01.cbz");
    write_sized(&cbz, &[SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let before = (
        spreads_at(&conn, &cbz),
        digest_at(&conn, root.id, "S/S v01.cbz"),
    );
    write_sized(&cbz, &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE], 10);
    scan::scan_root(&conn, &root).expect("walks the repack");

    let report = derive::derive(&conn).expect("derives the repack");

    let kept = spreads_at(&conn, &cbz);
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        (
            before.0,
            before.1 == digest_at(&conn, root.id, "S/S v01.cbz"),
            scan::tests::layouts_at(&conn, root.id, "S/S v01.cbz")
                .0
                .as_deref()
        ),
        (vec![1], false, Some(r#"{"rtl":false,"spreads":[3]}"#)),
        "the fixture: other bytes, whose spread the scan reads on page 3"
    );
    assert_eq!(
        (
            kept,
            report.dropped_page_flags,
            conn.total_changes() - changes
        ),
        (vec![1], 0, 0)
    );
}

/// A file of another page count in a held one's place is a new file: it takes
/// the spread its own scan read, which stands in for the one the old file
/// held, so none is counted as dropped.
#[test]
fn a_file_replaced_at_another_page_count_takes_its_own_spreads() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-recounted");
    let cbz = tree.path().join("S/S v01.cbz");
    write_sized(&cbz, &[SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let before = spreads_at(&conn, &cbz);
    write_sized(&cbz, &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE], 10);
    scan::scan_root(&conn, &root).expect("walks the replaced file");

    let report = derive::derive(&conn).expect("derives the replaced file");

    assert_eq!(
        (before, spreads_at(&conn, &cbz), report.dropped_page_flags),
        (vec![1], vec![3], 0)
    );
}

/// A directory of images that gains a page is a new list of pages no scan
/// measures, so the spread it held is lost, and counted once. The archive
/// after it keeps its own, moved by the page gained.
#[test]
fn a_directory_that_gains_a_page_loses_its_spreads_and_counts_them() {
    let tree = crate::tests::tempdir("derive-dir-spreads-grown");
    let images = tree.path().join("S/S v01 pt 1");
    let cbz = tree.path().join("S/S v01 pt 2.cbz");
    write_pages(&images, 4);
    write_archive(&cbz, 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 5 FROM edition;",
    )
    .expect("flags page 1 of each part");
    std::fs::write(images.join("004.jpg"), b"a fifth page").expect("adds a page");
    scan::scan_root(&conn, &root).expect("walks the new page");

    let reports = [(); 2].map(|()| derive::derive(&conn).expect("derives").dropped_page_flags);

    assert_eq!(
        member_paths(&conn),
        [&images, &cbz].map(|path| path.to_string_lossy().into_owned()),
        "the fixture: one edition of both parts"
    );
    assert_eq!((spreads_at(&conn, &images), reports), (vec![6], [1, 0]));
}

/// A spare moved to the path of the copy it stood behind is that other copy,
/// whatever its page count: the old copy's spread goes, counted, and the one
/// its own scan read shows.
#[test]
fn a_spare_moved_to_the_shown_copys_path_shows_its_own_spreads() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-swapped");
    let foo = tree.path().join("Foo");
    let (shown, spare) = (foo.join("Foo v01.cbz"), foo.join("Foo v01b.cbz"));
    write_sized(&shown, &[SINGLE, DOUBLE, SINGLE], 0);
    write_sized(&spare, &[SINGLE, SINGLE, DOUBLE], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives both");
    let before = (
        spreads_at(&conn, &shown),
        spare_paths(&conn) == [spare.to_string_lossy()],
    );
    std::fs::rename(&spare, &shown).expect("v01b takes v01's place");
    scan::scan_root(&conn, &root).expect("walks the move");

    let report = derive::derive(&conn).expect("derives v01b alone");

    assert_eq!(before, (vec![1], true), "the fixture: v01b is v01's spare");
    assert_eq!(
        (spreads_at(&conn, &shown), report.dropped_page_flags),
        (vec![2], 1)
    );
}

/// O320 for an archive: a paused directory's CBZ, changed since its work was
/// written, is read by the layout that work was written from. Five single
/// pages become seven with two spreads, and a second directory's edition has
/// the work written again: the first edition still shows the five, and takes
/// no spread of the new bytes.
#[test]
fn a_paused_directorys_changed_archive_keeps_the_layout_its_work_was_written_from() {
    let one = crate::tests::tempdir("derive-cbz-held-layout-one");
    let two = crate::tests::tempdir("derive-cbz-held-layout-two");
    let cbz = one.path().join("X/X v01.cbz");
    write_sized(&cbz, &[SINGLE; 5], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, one.path(), None);
    derive::derive(&conn).expect("derive");
    write_sized(
        &cbz,
        &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE, DOUBLE, SINGLE],
        10,
    );
    scan::scan_root(&conn, &root).expect("scans the change");
    pause(&conn, &root);
    let other = two.path().join("X/X v01.cbz");
    write_sized(&other, &[SINGLE, DOUBLE, SINGLE], 20);
    scanned_root(&conn, two.path(), Some("two"));

    derive::derive(&conn).expect("derive again");

    let pages: i64 = conn
        .query_row(
            "SELECT pages FROM member WHERE path = ?1",
            [cbz.to_string_lossy().into_owned()],
            |r| r.get(0),
        )
        .expect("the CBZ's member");
    assert_eq!(
        (
            work_at(&conn, &cbz),
            pages,
            spreads_at(&conn, &cbz),
            spreads_at(&conn, &other)
        ),
        (Some(("rtl".to_string(), 2)), 5, Vec::new(), vec![1])
    );
}

/// Puts `from` in `to`'s place, under a stamp no walk has read, as two files
/// written in one second can be of one size.
fn takes_the_place_of(from: &std::path::Path, to: &std::path::Path, later: u64) {
    std::fs::rename(from, to).expect("renames it");
    let stamp = std::time::SystemTime::now() + std::time::Duration::from_secs(later);
    std::fs::File::open(to)
        .and_then(|file| file.set_times(std::fs::FileTimes::new().set_modified(stamp)))
        .expect("stamps it");
}

/// Two editions of one work swap files of one page count. Each file's bytes
/// were the other edition's, so neither is a repack of the file whose path it
/// takes: each edition takes the spreads the scan read of the file it now
/// shows, or where it read none counts the one it held as dropped. The derive
/// after has nothing to write.
#[test]
fn two_editions_that_swap_files_take_each_files_own_spreads() {
    for measured in [true, false] {
        let one = crate::tests::tempdir("derive-cbz-spreads-swap-one");
        let two = crate::tests::tempdir("derive-cbz-spreads-swap-two");
        let (first, second) = (
            one.path().join("X/X v01.cbz"),
            two.path().join("X/X v01.cbz"),
        );
        if measured {
            write_sized(&first, &[SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE], 0);
            write_sized(&second, &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE], 10);
        } else {
            write_archive(&first, 5);
            write_archive(&second, 5);
        }
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let roots = [
            scanned_root(&conn, one.path(), None),
            scanned_root(&conn, two.path(), Some("two")),
        ];
        derive::derive(&conn).expect("derives");
        if !measured {
            conn.execute_batch(
                "INSERT INTO page_flag (edition_id, kind, page)
                 SELECT id, 'spread', CASE key WHEN 'two' THEN 3 ELSE 1 END FROM edition",
            )
            .expect("flags no scan read");
        }
        let spreads = || [&first, &second].map(|file| spreads_at(&conn, file));
        let before = (work_at(&conn, &first), spreads());
        let aside = one.path().join("aside");
        std::fs::rename(&first, &aside).expect("sets the first aside");
        takes_the_place_of(&second, &first, 10);
        takes_the_place_of(&aside, &second, 20);
        for root in &roots {
            scan::scan_root(&conn, root).expect("walks the swap");
        }

        let report = derive::derive(&conn).expect("derives the swap");

        let after = spreads();
        let changes = conn.total_changes();
        derive::derive(&conn).expect("derives again");
        assert_eq!(
            before,
            (Some(("rtl".to_string(), 2)), [vec![1], vec![3]]),
            "the fixture: one work of two editions, each flagged"
        );
        assert_eq!(
            (
                after,
                report.dropped_page_flags,
                conn.total_changes() - changes
            ),
            if measured {
                ([vec![3], vec![1]], 0, 0)
            } else {
                ([Vec::new(), Vec::new()], 2, 0)
            },
            "measured: {measured}"
        );
    }
}

/// Two works swap the files of an edition neither has as its hub, so each work
/// stays at its volume and only the edition's files change places. Neither work
/// held the other's bytes, but the old bytes of each still stand in the library,
/// so neither file is a repack: each edition takes the spreads of the file it
/// now shows. One pass holds both a work written before the other and one
/// written after it, and each file takes both seats.
#[test]
fn two_works_that_swap_files_take_each_files_own_spreads() {
    const ON_1: [(u32, u32); 5] = [SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE];
    const ON_3: [(u32, u32); 5] = [SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE];
    for (sizes, before, after) in [
        ([ON_1, ON_3], [vec![1], vec![3]], [vec![3], vec![1]]),
        ([ON_3, ON_1], [vec![3], vec![1]], [vec![1], vec![3]]),
    ] {
        let one = crate::tests::tempdir("derive-cbz-spreads-works-one");
        let two = crate::tests::tempdir("derive-cbz-spreads-works-two");
        let volumes = ["X/X v01.cbz", "X/X v02.cbz"];
        for (volume, seed) in volumes.iter().zip([0, 10]) {
            write_sized(&one.path().join(volume), &[SINGLE; 6], seed);
        }
        let [first, second] = volumes.map(|volume| two.path().join(volume));
        write_sized(&first, &sizes[0], 20);
        write_sized(&second, &sizes[1], 30);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        scanned_root(&conn, one.path(), None);
        let root = scanned_root(&conn, two.path(), Some("two"));
        derive::derive(&conn).expect("derives");
        let spreads = || [&first, &second].map(|file| spreads_at(&conn, file));
        let works = || [&first, &second].map(|file| work_at(&conn, file));
        assert_eq!(
            (spreads(), works()),
            (before, [(); 2].map(|()| Some(("rtl".to_string(), 2)))),
            "the fixture: two works of two editions, each `two` flagged by its scan"
        );
        let aside = two.path().join("aside");
        std::fs::rename(&first, &aside).expect("sets the first aside");
        takes_the_place_of(&second, &first, 10);
        takes_the_place_of(&aside, &second, 20);
        scan::scan_root(&conn, &root).expect("walks the swap");

        let report = derive::derive(&conn).expect("derives the swap");

        let swapped = spreads();
        let changes = conn.total_changes();
        derive::derive(&conn).expect("derives again");
        assert_eq!(
            (
                swapped,
                report.dropped_page_flags,
                conn.total_changes() - changes
            ),
            (after, 0, 0)
        );
    }
}

/// A file is written anew at its path while the one it was made from is kept as
/// another volume. The old bytes still stand, so the new file is not the old one
/// repacked where it stood: it takes the spread its own scan read, and the file
/// kept takes its own with it.
#[test]
fn a_repack_whose_original_is_kept_takes_its_own_spreads() {
    let one = crate::tests::tempdir("derive-cbz-spreads-kept-one");
    let two = crate::tests::tempdir("derive-cbz-spreads-kept-two");
    write_sized(&one.path().join("X/X v01.cbz"), &[SINGLE; 6], 0);
    let file = two.path().join("X/X v01.cbz");
    write_sized(&file, &[SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, one.path(), None);
    let root = scanned_root(&conn, two.path(), Some("two"));
    derive::derive(&conn).expect("derives");
    let before = spreads_at(&conn, &file);
    let kept = two.path().join("Y/Y v01.cbz");
    std::fs::create_dir_all(two.path().join("Y")).expect("mkdir");
    std::fs::rename(&file, &kept).expect("keeps the original");
    let new = two.path().join("new");
    write_sized(&new, &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE], 20);
    takes_the_place_of(&new, &file, 10);
    scan::scan_root(&conn, &root).expect("walks both");

    let report = derive::derive(&conn).expect("derives both");

    let after = [&file, &kept].map(|file| spreads_at(&conn, file));
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        (
            before,
            after,
            report.dropped_page_flags,
            conn.total_changes() - changes
        ),
        (vec![1], [vec![3], vec![1]], 0, 0)
    );
}

/// One edition's file takes the place of another's in the same work, and the
/// file that stood there is gone. Nothing of the old bytes is left to say the
/// file moved, but the work held the new ones as its other edition's, so the
/// file shows its own spread there.
#[test]
fn a_file_moved_from_another_edition_shows_its_own_spreads() {
    let one = crate::tests::tempdir("derive-cbz-spreads-moved-one");
    let two = crate::tests::tempdir("derive-cbz-spreads-moved-two");
    let (first, second) = (
        one.path().join("X/X v01.cbz"),
        two.path().join("X/X v01.cbz"),
    );
    write_sized(&first, &[SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE], 0);
    write_sized(&second, &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = [
        scanned_root(&conn, one.path(), None),
        scanned_root(&conn, two.path(), Some("two")),
    ];
    derive::derive(&conn).expect("derives");
    let before = (work_at(&conn, &first), spreads_at(&conn, &first));
    takes_the_place_of(&second, &first, 10);
    for root in &roots {
        scan::scan_root(&conn, root).expect("walks the move");
    }

    derive::derive(&conn).expect("derives the move");

    let after = spreads_at(&conn, &first);
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        (before, after, conn.total_changes() - changes),
        ((Some(("rtl".to_string(), 2)), vec![1]), vec![3], 0)
    );
}

/// A spare of one part's page count takes that part's path. Its bytes were
/// another copy's, so the part's spread goes, counted, the spare shows its own
/// in its place, and the other part keeps the one it holds.
#[test]
fn a_spare_that_takes_a_parts_path_shows_its_own_spreads() {
    let tree = crate::tests::tempdir("derive-cbz-spreads-spare-part");
    let part = |n: u32| tree.path().join(format!("S/S v01 pt {n}.cbz"));
    let spare = tree.path().join("S/S v01.cbz");
    write_sized(&part(1), &[SINGLE, DOUBLE, SINGLE], 0);
    write_sized(&part(2), &[SINGLE, SINGLE, DOUBLE], 10);
    write_sized(&spare, &[SINGLE, SINGLE, DOUBLE], 20);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let before = (
        spreads_at(&conn, &part(2)),
        spare_paths(&conn) == [spare.to_string_lossy()],
    );
    takes_the_place_of(&spare, &part(1), 10);
    scan::scan_root(&conn, &root).expect("walks the move");

    let report = derive::derive(&conn).expect("derives the move");

    let after = spreads_at(&conn, &part(2));
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        before,
        (vec![1, 5], true),
        "the fixture: two parts and a spare"
    );
    assert_eq!(
        (
            after,
            report.dropped_page_flags,
            conn.total_changes() - changes
        ),
        (vec![2, 5], 1, 0)
    );
}

/// An alignment from edition `from` to `to` of the runs given as a document
/// spells them, `None` pairing its pages with none.
fn aligned(
    from: &str,
    to: &str,
    by: taiyaku_core::Source,
    runs: &[(&str, Option<&str>)],
) -> taiyaku_core::Alignment {
    let span = |text: &str| taiyaku_core::SlotSpan::parse(text).expect("a span");
    taiyaku_core::Alignment {
        from: from.into(),
        to: to.into(),
        by,
        solver: None,
        quality: None,
        runs: runs
            .iter()
            .map(|&(a, b)| taiyaku_core::RunEntry {
                a: span(a),
                b: b.map(span),
                margin: None,
                by: None,
                note: None,
            })
            .collect(),
    }
}

/// Stores `alignments` as all that `work` holds.
fn align(conn: &Connection, work: i64, alignments: &[taiyaku_core::Alignment]) {
    let mut doc = crate::project::sidecar(conn, work).expect("projects");
    doc.alignments = alignments.to_vec();
    crate::state::put_alignments(conn, work, &doc).expect("stores the alignments");
}

/// One work of a CBZ edition per entry of `editions`, its key and its pages'
/// sizes, each in a directory of its own, holding no spread flag: how the scan
/// that first reads the sizes leaves a library, for the next derive to flag.
/// Answers the directories, the work and each edition's file.
fn unflagged(
    conn: &Connection,
    editions: &[(&str, &[(u32, u32)])],
) -> (Vec<crate::tests::TempDir>, i64, Vec<std::path::PathBuf>) {
    let mut trees = Vec::new();
    let mut files = Vec::new();
    for (seed, (key, sizes)) in (0..).step_by(50).zip(editions) {
        let tree = crate::tests::tempdir(&format!("derive-unflagged-{key}"));
        let file = tree.path().join("X/X v01.cbz");
        write_sized(&file, sizes, seed);
        scanned_root(conn, tree.path(), Some(key));
        trees.push(tree);
        files.push(file);
    }
    derive::derive(conn).expect("derives the work");
    conn.execute("DELETE FROM page_flag", [])
        .expect("clears the flags");
    (trees, the_work(conn), files)
}

/// A hand-made alignment that would not read under the flags the scan has for
/// its two editions keeps them off both, and stands as it was. The work's third
/// edition takes its own.
#[test]
fn flags_that_would_break_a_hand_alignment_are_withheld() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_trees, work, files) = unflagged(
        &conn,
        &[
            ("en", &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE]),
            ("ja", &[SINGLE, SINGLE, DOUBLE, DOUBLE, SINGLE]),
            ("fan", &[SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE]),
        ],
    );
    let hand = [aligned(
        "en",
        "ja",
        taiyaku_core::Source::Hand,
        &[("0-4", Some("0-4"))],
    )];
    align(&conn, work, &hand);

    derive::derive(&conn).expect("derives the flags");

    let doc = crate::project::sidecar(&conn, work).expect("projects");
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        (
            [0, 1, 2].map(|at: usize| spreads_at(&conn, &files[at])),
            conn.total_changes() - changes
        ),
        ([vec![], vec![], vec![1]], 0)
    );
    assert_eq!(doc.alignments, hand);
    assert!(doc.runs_of(&hand[0]).is_ok());
}

/// A pair whose flags are withheld takes no write on the next derive, and takes
/// its flags on the one after its hand-made alignment is deleted.
#[test]
fn a_withheld_pair_takes_its_flags_once_its_hand_alignment_is_gone() {
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let (_trees, work, files) = unflagged(
        &conn,
        &[
            ("en", &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE]),
            ("ja", &[SINGLE, DOUBLE, SINGLE, DOUBLE, SINGLE]),
        ],
    );
    let spreads = |conn: &Connection| [0, 1].map(|at: usize| spreads_at(conn, &files[at]));
    let hand = aligned(
        "en",
        "ja",
        taiyaku_core::Source::Hand,
        &[("0-4", Some("0-4"))],
    );
    align(&conn, work, &[hand]);
    derive::derive(&conn).expect("derives with the alignment");
    let withheld = spreads(&conn);

    let (commits, settled) = commits_during(&mut conn, derive::derive);
    settled.expect("derives again");
    align(&conn, work, &[]);
    derive::derive(&conn).expect("derives without the alignment");

    assert_eq!(
        (withheld, commits, spreads(&conn)),
        ([vec![], vec![]], 0, [vec![2], vec![1, 3]])
    );
}

/// A document's alignment by the solver, which no join wants, is cut where the
/// scan flags a page of one side alone. That pair is unpaired and the rest of
/// its run stays, without the margin measured over the whole of it; another run
/// keeps its own, and the figures are counted again.
#[test]
fn a_documents_solver_alignment_is_cut_and_not_lost() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (trees, work, files) = unflagged(
        &conn,
        &[
            (
                "en",
                &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE, SINGLE],
            ),
            ("ja", &[SINGLE; 6]),
        ],
    );
    let mut doc = crate::project::sidecar(&conn, work).expect("projects");
    let solver = Some(taiyaku_core::SolverInfo {
        hash: "dhash-16".into(),
        floor: 0.75,
    });
    let mut solved = aligned(
        "en",
        "ja",
        taiyaku_core::Source::Solver,
        &[("0-3", Some("0-3")), ("4", None), ("5-6", Some("4-5"))],
    );
    solved.solver.clone_from(&solver);
    solved.runs[0].margin = Some(0.25);
    solved.runs[2].margin = Some(0.5);
    doc.alignments = vec![solved];
    assert_eq!(
        crate::import::sidecar(&conn, &doc, &trees[0].path().join("taiyaku.json")),
        Ok(work),
        "the fixture: the document is the scanned work's"
    );

    derive::derive(&conn).expect("derives the flags");

    let mut cut = aligned(
        "en",
        "ja",
        taiyaku_core::Source::Solver,
        &[
            ("0-1", Some("0-1")),
            ("2", None),
            ("3", Some("3")),
            ("4", None),
            ("5-6", Some("4-5")),
        ],
    );
    cut.solver = solver;
    cut.runs[4].margin = Some(0.5);
    cut.quality = Some(taiyaku_core::Quality {
        verdict: taiyaku_core::Verdict::Fragmented,
        slots: 8,
        paired: 5,
        avg_run: 1.66667,
    });
    let doc = crate::project::sidecar(&conn, work).expect("projects");
    assert_eq!(
        (spreads_at(&conn, &files[0]), &doc.alignments),
        (vec![2], &vec![cut])
    );
    assert!(doc.runs_of(&doc.alignments[0]).is_ok());
    assert_eq!(doc.quality_of("en", "ja"), doc.alignments[0].quality);
}

/// The page of `ja` each of `en`'s first `pages` pages pairs with in `doc`.
fn partners(doc: &taiyaku_core::Sidecar, pages: u32) -> Vec<Option<u32>> {
    (0..pages)
        .map(|page| taiyaku_core::resolve(doc, "en", "ja", page).map(|slot| slot.page))
        .collect()
}

/// Eight pages of each edition, of which the scan reads page 1 of `en` and page
/// 5 of `ja` as spreads: a run over them all still covers nine slots on each
/// side, and pairs `en`'s pages 2 to 4 with `ja`'s 3 to 5.
const EVENED: [(&str, &[(u32, u32)]); 2] = [
    (
        "en",
        &[
            SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE, SINGLE, SINGLE, SINGLE,
        ],
    ),
    (
        "ja",
        &[
            SINGLE, SINGLE, SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE,
        ],
    ),
];

/// A hand-made alignment that would read under the scan's flags, but pair other
/// pages, keeps them off both its editions as one that would not read does, and
/// the next derive writes nothing.
#[test]
fn flags_that_would_shift_a_hand_alignment_are_withheld() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_trees, work, files) = unflagged(&conn, &EVENED);
    let through = [("0-7", Some("0-7"))];
    let hand = [aligned("en", "ja", taiyaku_core::Source::Hand, &through)];
    align(&conn, work, &hand);

    derive::derive(&conn).expect("derives the flags");

    let doc = crate::project::sidecar(&conn, work).expect("projects");
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        (
            [0, 1].map(|at: usize| spreads_at(&conn, &files[at])),
            partners(&doc, 8),
            conn.total_changes() - changes
        ),
        (
            [vec![], vec![]],
            (0..8).map(Some).collect::<Vec<Option<u32>>>(),
            0
        )
    );
    assert_eq!(doc.alignments, hand);
}

/// A document's solver alignment, which no join wants, is cut where the scan's
/// flags would leave it reading but pair other pages: both flags are written,
/// their two pages are unpaired, every other page pairs as it did, and the next
/// derive writes nothing.
#[test]
fn a_documents_solver_alignment_the_flags_would_shift_is_cut() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (trees, work, files) = unflagged(&conn, &EVENED);
    let mut doc = crate::project::sidecar(&conn, work).expect("projects");
    let through = [("0-7", Some("0-7"))];
    doc.alignments = vec![aligned("en", "ja", taiyaku_core::Source::Solver, &through)];
    assert_eq!(
        crate::import::sidecar(&conn, &doc, &trees[0].path().join("taiyaku.json")),
        Ok(work),
        "the fixture: the document is the scanned work's"
    );

    derive::derive(&conn).expect("derives the flags");

    let doc = crate::project::sidecar(&conn, work).expect("projects");
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(
        (
            [0, 1].map(|at: usize| spreads_at(&conn, &files[at])),
            partners(&doc, 8),
            conn.total_changes() - changes
        ),
        (
            [vec![1], vec![5]],
            vec![
                Some(0),
                None,
                Some(2),
                Some(3),
                Some(4),
                None,
                Some(6),
                Some(7)
            ],
            0
        )
    );
    assert_eq!(doc.quality_of("en", "ja"), doc.alignments[0].quality);
}

/// An alignment that did not read before the flags is left as it is, as they
/// are not what stopped it: sides of unequal page counts, a page past the end,
/// and an edition the work does not hold.
#[test]
fn an_alignment_no_flag_stopped_is_left_as_it_is() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_trees, work, files) = unflagged(
        &conn,
        &[
            ("en", &[SINGLE, SINGLE, DOUBLE, SINGLE, SINGLE]),
            ("ja", &[SINGLE; 5]),
        ],
    );
    let unread = [
        ("ja", &[("0-4", Some("0-3"))][..]),
        ("ja", &[("0-4", Some("0-4")), ("5-6", None)]),
        ("gone", &[("0-4", Some("0-4"))]),
    ]
    .map(|(to, runs)| aligned("en", to, taiyaku_core::Source::Solver, runs));
    align(&conn, work, &unread);

    derive::derive(&conn).expect("derives the flags");

    let doc = crate::project::sidecar(&conn, work).expect("projects");
    assert_eq!(
        (spreads_at(&conn, &files[0]), doc.alignments),
        (vec![2], unread.to_vec())
    );
}

/// What picking another copy of `ja` leaves ([`picked_beside`]).
struct Picked {
    /// `ja`'s spreads, and the work's alignments, after the pick's derive.
    spreads: Vec<i64>,
    alignments: Vec<taiyaku_core::Alignment>,
    /// How many alignments that derive dropped.
    dropped: usize,
    /// How many transactions the derive after it committed.
    commits: usize,
}

/// `en`, four pages with a spread on page 1, and `ja`, which shows a copy of
/// five single pages, with `alignment` between them. A person picks `ja`'s other
/// copy, of five pages with a spread on page 3, and two derives follow.
fn picked_beside(alignment: &taiyaku_core::Alignment) -> Picked {
    let trees = ["en", "ja"].map(|key| crate::tests::tempdir(&format!("derive-picked-{key}")));
    let shown = trees[1].path().join("X/X v01.cbz");
    let picked = trees[1].path().join("X/X v01b.cbz");
    write_sized(
        &trees[0].path().join("X/X v01.cbz"),
        &[SINGLE, DOUBLE, SINGLE, SINGLE],
        0,
    );
    write_sized(&shown, &[SINGLE; 5], 50);
    write_sized(&picked, &[SINGLE, SINGLE, SINGLE, DOUBLE, SINGLE], 100);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    scanned_root(&conn, trees[0].path(), Some("en"));
    let root = scanned_root(&conn, trees[1].path(), Some("ja"));
    derive::derive(&conn).expect("derives the work");
    let work = the_work(&conn);
    assert_eq!(
        spare_paths(&conn),
        [picked.to_string_lossy()],
        "the fixture: the other copy is the spare"
    );
    align(&conn, work, std::slice::from_ref(alignment));
    let digest = digest_at(&conn, root.id, "X/X v01b.cbz").expect("hashed");
    crate::copies::put_pick(&conn, &digest, Some(1), &[]).expect("picks the other copy");

    let report = derive::derive(&conn).expect("derives the pick");

    let spreads = spreads_at(&conn, &picked);
    let doc = crate::project::sidecar(&conn, work).expect("projects");
    assert_eq!(
        spare_paths(&conn),
        [shown.to_string_lossy()],
        "the fixture: the picked copy shows"
    );
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    Picked {
        spreads,
        alignments: doc.alignments,
        dropped: report.dropped_alignments,
        commits,
    }
}

/// A solver's alignment of a copy its edition no longer shows is dropped by the
/// derive that shows the other, so it keeps no flag off that copy: the copy has
/// its spread after that derive, and the next commits nothing.
#[test]
fn a_picked_copy_takes_its_flags_over_the_old_copys_solver_alignment() {
    let solver = taiyaku_core::Source::Solver;

    let picked = picked_beside(&aligned("en", "ja", solver, &[("0-3", Some("0-4"))]));

    assert_eq!(
        (
            picked.spreads,
            picked.alignments,
            picked.dropped,
            picked.commits
        ),
        (vec![3], vec![], 1, 0)
    );
}

/// No derive drops an alignment a person made, or a solver's holding a run they
/// corrected, when its edition shows another copy, so it still keeps that copy's
/// flags off, stands as it was, and the next derive commits nothing.
#[test]
fn a_picked_copys_flags_are_withheld_for_an_alignment_a_person_answers_for() {
    use taiyaku_core::Source::{Hand, Solver};
    let through = [("0-3", Some("0-4"))];
    let mut corrected = aligned("en", "ja", Solver, &through);
    corrected.runs[0].by = Some(Hand);
    for alignment in [aligned("en", "ja", Hand, &through), corrected] {
        let picked = picked_beside(&alignment);

        assert_eq!(
            (
                picked.spreads,
                picked.alignments,
                picked.dropped,
                picked.commits
            ),
            (vec![], vec![alignment], 0, 0)
        );
    }
}

/// An edition of [`paged`]: its key, its files as digest and page count, and its
/// spread pages.
type Paged<'a> = (&'a str, &'a [(&'a str, u32)], &'a [u32]);

/// A document of `editions` and no alignment.
fn paged(editions: &[Paged<'_>]) -> taiyaku_core::Sidecar {
    taiyaku_core::Sidecar {
        taiyaku: taiyaku_core::VERSION,
        work: taiyaku_core::Work {
            title: "S".into(),
            reading: taiyaku_core::Direction::RightToLeft,
        },
        editions: editions
            .iter()
            .map(|&(key, files, spreads)| {
                let members = files
                    .iter()
                    .map(|&(sha256, pages)| taiyaku_core::Member {
                        path: format!("{sha256}.cbz"),
                        sha256: sha256.into(),
                        pages,
                    })
                    .collect();
                let edition = taiyaku_core::Edition {
                    label: key.into(),
                    members,
                    spreads: spreads.to_vec(),
                    credits: Vec::new(),
                };
                (key.to_string(), edition)
            })
            .collect(),
        hub: "en".into(),
        alignments: Vec::new(),
    }
}

/// The spreads [`derive::spreads::wanted`] answers for edition `key` of `doc`.
fn wanted_at(conn: &Connection, work: i64, doc: &taiyaku_core::Sidecar, key: &str) -> Vec<u32> {
    derive::spreads::wanted(conn, work, doc)
        .expect("reads the flags")
        .remove(key)
        .expect("the document names the edition")
        .into_iter()
        .collect()
}

/// `en` holds a spread on page 1, in its first file, and the scan reads one on
/// page 6, in its second. An alignment whose pairs that page changes keeps the
/// flag off where a person made it or corrected a run, and where the cut could
/// not give its pairs back: one naming half a page, one whose run has more pages
/// on one side, and one whose slots pair other pages than its ends do. `en` takes
/// the flag where the cut can, where the alignment pairs as it did, and where it
/// did not read before.
#[test]
fn flags_are_withheld_only_where_the_cut_cannot_keep_an_alignment() {
    use taiyaku_core::Source::{Hand, Solver};
    let mut corrected = aligned("en", "ja", Solver, &[("0-7", Some("0-7"))]);
    corrected.runs[0].by = Some(Hand);
    let through = &[("0-7", Some("0-7"))][..];
    // The pages `ja` has, its spread where it holds one, the alignment, and
    // whether `en` takes page 6.
    let cases = [
        (8, Some(1), aligned("en", "ja", Solver, through), true),
        (
            8,
            None,
            aligned(
                "en",
                "ja",
                Solver,
                &[("0-1", Some("0-1")), ("2-7", Some("2-7"))],
            ),
            true,
        ),
        (8, Some(1), aligned("en", "ja", Hand, through), false),
        (8, Some(1), corrected, false),
        (
            9,
            None,
            aligned(
                "en",
                "ja",
                Solver,
                &[("0-1R", Some("0-1")), ("1L-7", Some("2-8"))],
            ),
            false,
        ),
        (
            8,
            Some(1),
            aligned(
                "en",
                "ja",
                Solver,
                &[("0-1L", Some("0-1L")), ("2-7", Some("2-7"))],
            ),
            true,
        ),
        (
            8,
            Some(1),
            aligned(
                "en",
                "ja",
                Solver,
                &[("0-1R", Some("0-1R")), ("1L-7", Some("1L-7"))],
            ),
            false,
        ),
        (
            8,
            Some(1),
            aligned(
                "en",
                "ja",
                Solver,
                &[("1R-1R", Some("1R-1R")), ("2-7", Some("2-7"))],
            ),
            false,
        ),
        (
            8,
            Some(1),
            aligned(
                "en",
                "ja",
                Solver,
                &[("1L-1L", Some("1L-1L")), ("2-7", Some("2-7"))],
            ),
            false,
        ),
        (
            9,
            None,
            aligned(
                "en",
                "ja",
                Solver,
                &[
                    ("0-0", Some("0-0")),
                    ("1R-1L", Some("1-2")),
                    ("2-7", Some("3-8")),
                ],
            ),
            false,
        ),
        (
            9,
            None,
            aligned("en", "ja", Solver, &[("0-7", Some("0-8"))]),
            false,
        ),
        (8, Some(3), aligned("en", "ja", Solver, through), false),
        (
            8,
            Some(1),
            aligned("en", "ja", Hand, &[("0-5", Some("0-5"))]),
            true,
        ),
        (8, None, aligned("en", "ja", Hand, through), true),
    ];
    for (pages, held, alignment, takes) in cases {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let en = [("e1", 4), ("e2", 4)];
        let ja = [("j1", pages)];
        let held: Vec<u32> = held.into_iter().collect();
        let work = crate::import::scanned(
            &conn,
            &paged(&[("en", &en, &[1]), ("ja", &ja, &held)]),
            None,
        )
        .expect("imports the work");
        align(&conn, work, std::slice::from_ref(&alignment));

        let scanned = paged(&[("en", &en, &[6]), ("ja", &ja, &[])]);

        assert_eq!(
            wanted_at(&conn, work, &scanned, "en"),
            if takes { vec![1, 6] } else { vec![1] },
            "{pages} pages of ja, {held:?} a spread: {alignment:?}"
        );
    }
}

/// A solver alignment produced by `joins::solved` can end a paired run on a
/// shared spread (`end.half = Some(last)`). When a later derive delivers a new
/// spread on another run, that spread is written and the alignment is recut
/// cleanly, while a genuine half-page alignment still withholds the new spread.
#[test]
fn a_solver_alignment_ending_on_a_shared_spread_is_recut_when_a_later_spread_arrives() {
    use taiyaku_core::{Direction, Half, PageRange, Source};

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let en_tree = crate::tests::tempdir("derive-shared-spread-recut-en");
    let ja_tree = crate::tests::tempdir("derive-shared-spread-recut-ja");
    let e1 = en_tree.path().join("S/S v01 part 1.cbz");
    let e2 = en_tree.path().join("S/S v01 part 2.cbz");
    let j1 = ja_tree.path().join("S/S v01.cbz");
    write_sized(&e1, &[SINGLE, DOUBLE, SINGLE, SINGLE], 0);
    write_sized(&e2, &[SINGLE, SINGLE, DOUBLE, SINGLE], 10);
    write_sized(
        &j1,
        &[
            SINGLE, DOUBLE, SINGLE, SINGLE, SINGLE, SINGLE, SINGLE, SINGLE,
        ],
        20,
    );
    let en_root = scanned_root(&conn, en_tree.path(), Some("en"));
    scanned_root(&conn, ja_tree.path(), Some("ja"));
    let late_layout: String = conn
        .query_row(
            "SELECT layout FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
            rusqlite::params![en_root.id, "S/S v01 part 2.cbz"],
            |r| r.get(0),
        )
        .expect("e2 layout scanned");
    conn.execute(
        "UPDATE scan_entry SET layout = NULL WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![en_root.id, "S/S v01 part 2.cbz"],
    )
    .expect("clears e2 layout before first derive");
    derive::derive(&conn).expect("initial derive");

    let work = the_work(&conn);
    let doc = crate::project::sidecar(&conn, work).expect("projects");
    assert_eq!(doc.editions["en"].spreads, vec![1]);
    assert_eq!(doc.editions["ja"].spreads, vec![1]);

    let solved = derive::joins::solved(
        &[
            (PageRange::new(0, 1), PageRange::new(0, 1)),
            (PageRange::new(2, 7), PageRange::new(2, 7)),
        ],
        ("en", &doc.editions["en"]),
        ("ja", &doc.editions["ja"]),
        Direction::RightToLeft,
        None,
    );
    assert_eq!(
        solved.runs[0].a.end.half,
        Some(Half::Left),
        "fixture: joins::solved names the last half on the shared spread"
    );
    align(&conn, work, &[solved]);

    conn.execute(
        "UPDATE scan_entry SET layout = ?1 WHERE root_id = ?2 AND rel_path = ?3",
        rusqlite::params![late_layout, en_root.id, "S/S v01 part 2.cbz"],
    )
    .expect("restores e2 layout");
    derive::derive(&conn).expect("derives late spread");

    let after = crate::project::sidecar(&conn, work).expect("projects after recut");
    let changes = conn.total_changes();
    derive::derive(&conn).expect("derives again");
    assert_eq!(after.editions["en"].spreads, vec![1, 6]);
    assert_eq!(after.editions["ja"].spreads, vec![1]);
    assert_eq!(after.alignments.len(), 1);
    assert!(
        after.runs_of(&after.alignments[0]).is_ok(),
        "recut alignment reads: {:?}",
        after.runs_of(&after.alignments[0])
    );
    assert_eq!(
        partners(&after, 8),
        vec![
            Some(0),
            Some(1),
            Some(2),
            Some(3),
            Some(4),
            Some(5),
            None,
            Some(7),
        ]
    );
    assert_eq!(after.quality_of("en", "ja"), after.alignments[0].quality);
    assert_eq!(conn.total_changes() - changes, 0, "second derive is quiet");

    // Control: a genuine half-page solver alignment still withholds the new spread.
    let half_lib = Library::open_in_memory().expect("open");
    let half_conn = half_lib.conn();
    let en = [("e1", 4), ("e2", 4)];
    let ja = [("j1", 9)];
    let half_work = crate::import::scanned(
        &half_conn,
        &paged(&[("en", &en, &[1]), ("ja", &ja, &[])]),
        None,
    )
    .expect("imports");
    let half_aligned = aligned(
        "en",
        "ja",
        Source::Solver,
        &[("0-1R", Some("0-1")), ("1L-7", Some("2-8"))],
    );
    align(&half_conn, half_work, &[half_aligned]);
    let scanned = paged(&[("en", &en, &[6]), ("ja", &ja, &[])]);
    assert_eq!(wanted_at(&half_conn, half_work, &scanned, "en"), vec![1]);
}

/// An alignment that did not read holds no flag off: `en` holds a spread on page
/// 1, and the one the scan reads on `ja`'s lets a hand-made alignment of the two
/// read.
#[test]
fn flags_that_let_an_alignment_read_are_written() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let editions = |ja: &[u32]| paged(&[("en", &[("e", 5)], &[1]), ("ja", &[("j", 5)], ja)]);
    let work = crate::import::scanned(&conn, &editions(&[]), None).expect("imports the work");
    let through = [("0-4", Some("0-4"))];
    let hand = aligned("en", "ja", taiyaku_core::Source::Hand, &through);
    align(&conn, work, &[hand]);

    assert_eq!(wanted_at(&conn, work, &editions(&[1]), "ja"), [1]);
}

/// A work is asked for its alignments only where the scan adds a flag to it, so
/// a derive over a library holding all of its own reads none.
#[test]
fn a_work_due_no_flag_is_not_asked_for_its_alignments() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};

    use rusqlite::hooks::{AuthAction, AuthContext, Authorization};
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let held = paged(&[("en", &[("e", 5)], &[2]), ("ja", &[("j", 5)], &[])]);
    let work = crate::import::scanned(&conn, &held, None).expect("imports the work");
    let due = paged(&[("en", &[("e", 5)], &[2]), ("ja", &[("j", 5)], &[3])]);
    let asked = Arc::new(AtomicBool::new(false));
    let seen = Arc::clone(&asked);
    conn.authorizer(Some(move |context: AuthContext<'_>| {
        if let AuthAction::Read {
            table_name: "alignment",
            ..
        } = context.action
        {
            seen.store(true, Ordering::SeqCst);
        }
        Authorization::Allow
    }))
    .expect("hooks");

    let read = [&held, &due].map(|doc| {
        asked.store(false, Ordering::SeqCst);
        derive::spreads::wanted(&conn, work, doc).expect("reads the flags");
        asked.load(Ordering::SeqCst)
    });

    conn.authorizer(None::<fn(AuthContext<'_>) -> Authorization>)
        .expect("unhooks");
    assert_eq!(read, [false, true]);
}

/// A solver's alignment the scan's flags leave for the cut is not cut where one
/// of its editions shows another copy: the derive solves it again or drops it,
/// so a cut would be written for nothing.
#[test]
fn an_alignment_of_a_copy_no_longer_shown_is_not_cut() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let en = ("en", &[("e", 4)][..], &[][..]);
    let held = paged(&[en, ("ja", &[("j", 4)], &[])]);
    let work = crate::import::scanned(&conn, &held, None).expect("imports the work");
    let through = [("0-3", Some("0-3"))];
    align(
        &conn,
        work,
        &[aligned("en", "ja", taiyaku_core::Source::Solver, &through)],
    );

    let cuts = [&[][..], &["en".to_string()], &["ja".to_string()]].map(|changed| {
        let mut scanned = paged(&[en, ("ja", &[("other", 4)], &[2])]);
        let (_, cut) =
            derive::spreads::settle(&conn, work, &mut scanned, changed).expect("settles the flags");
        cut.len()
    });

    assert_eq!(cuts, [1, 0, 0]);
}

/// `en` and `ja` both join page 2, so the alignment between them reads with
/// both flags and not with one. `fan` does not, and its alignment with `en`
/// withholds `en`'s: `ja`'s is withheld with it.
#[test]
fn flags_withheld_for_one_alignment_are_withheld_for_the_next_it_breaks() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let editions = |two: &[u32]| {
        paged(&[
            ("en", &[("e", 5)], two),
            ("fan", &[("f", 5)], &[]),
            ("ja", &[("j", 5)], two),
            ("raw", &[("r", 5)], two),
        ])
    };
    let work = crate::import::scanned(&conn, &editions(&[]), None).expect("imports the work");
    let hand = |from: &str, to: &str| {
        aligned(
            from,
            to,
            taiyaku_core::Source::Hand,
            &[("0-4", Some("0-4"))],
        )
    };
    align(&conn, work, &[hand("en", "ja"), hand("en", "fan")]);

    let wanted = derive::spreads::wanted(&conn, work, &editions(&[2])).expect("reads the flags");

    let flagged: Vec<&str> = wanted
        .iter()
        .filter(|(_, pages)| !pages.is_empty())
        .map(|(key, _)| key.as_str())
        .collect();
    assert_eq!(flagged, ["raw"], "{wanted:?}");
}

/// An alignment is read as the store holds its work: with `ja`, an edition the
/// scan does not name and the work keeps, and in the work's own direction, left
/// to right where the scan's document says right to left. It names the half read
/// last there, and would read neither way in the other.
#[test]
fn an_alignment_with_an_edition_the_scan_does_not_name_withholds_the_flags() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let en = [("e1", 4), ("e2", 4)];
    let held = paged(&[("en", &en, &[1]), ("ja", &[("j", 9)], &[])]);
    let work = crate::import::scanned(&conn, &held, None).expect("imports the work");
    conn.execute("UPDATE work SET reading = 'ltr'", [])
        .expect("sets the direction");
    let hand = aligned(
        "en",
        "ja",
        taiyaku_core::Source::Hand,
        &[("0-1L", Some("0-1")), ("1R-7", Some("2-8"))],
    );
    align(&conn, work, &[hand]);

    let scanned = paged(&[("en", &en, &[6])]);

    assert_eq!(wanted_at(&conn, work, &scanned, "en"), [1]);
}

/// A hand-made alignment waits on the key of an edition its work has lost. The
/// edition comes back with a spread the alignment does not read with, and is
/// written with none, which the next derive finds as it wants it.
#[test]
fn an_edition_that_comes_back_to_a_hand_alignment_is_written_without_its_flags() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let en = ("en", &[("e", 5)][..], &[][..]);
    let work = crate::import::scanned(&conn, &paged(&[en]), None).expect("imports the work");
    let hand = aligned(
        "en",
        "ja",
        taiyaku_core::Source::Hand,
        &[("0-4", Some("0-4"))],
    );
    align(&conn, work, &[hand]);
    let scanned = paged(&[en, ("ja", &[("j", 5)], &[2])]);

    let mut settled = scanned.clone();
    let (dropped, cut) =
        derive::spreads::settle(&conn, work, &mut settled, &[]).expect("settles the flags");
    crate::import::scanned(&conn, &settled, None).expect("imports both");

    let wanted = derive::spreads::wanted(&conn, work, &scanned).expect("reads the flags");
    let doc = crate::project::sidecar(&conn, work).expect("projects");
    assert_eq!(
        (
            dropped,
            cut,
            &doc.editions["ja"].spreads,
            derive::spreads::differ(&conn, work, &wanted)
        ),
        (0, vec![], &Vec::new(), Ok(false))
    );
    assert!(doc.runs_of(&doc.alignments[0]).is_ok());
}

/// A file replaced at another page count takes its spread with it, and the one
/// the scan read of the new file stands in for it. Withheld for a hand-made
/// alignment, none does, and the old one is counted as lost.
#[test]
fn a_replaced_files_spread_is_counted_where_the_new_ones_is_withheld() {
    for withheld in [false, true] {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let ja = ("ja", &[("j", 5)][..], &[][..]);
        let held = paged(&[("en", &[("old", 4)], &[1]), ja]);
        let work = crate::import::scanned(&conn, &held, None).expect("imports the work");
        if withheld {
            let hand = aligned(
                "en",
                "ja",
                taiyaku_core::Source::Hand,
                &[("2-4", Some("2-4"))],
            );
            align(&conn, work, &[hand]);
        }
        let mut scanned = paged(&[("en", &[("new", 5)], &[3]), ja]);
        scanned.editions.get_mut("en").expect("en is named").members[0].path = "old.cbz".into();

        assert_eq!(
            derive::spreads::settle(&conn, work, &mut scanned, &[]),
            Ok((usize::from(withheld), vec![])),
            "withheld: {withheld}"
        );
    }
}

/// Review Focus 5: two copies of one PDF volume whose bytes differ, one in
/// each of two directories, are both measured through helpers as a CBZ's
/// copies are: each digest has a height, and neither is left unmeasured. A
/// build without a PDF backend admits neither.
#[test]
fn two_copies_of_a_pdf_volume_are_both_measured() {
    use taiyaku_read::test_support::copy_pdf_fixture;
    let one = crate::tests::tempdir("derive-pdf-copies-one");
    let two = crate::tests::tempdir("derive-pdf-copies-two");
    let _ = copy_pdf_fixture("colours.pdf", &one.path().join("P/P v01.pdf"));
    let _ = copy_pdf_fixture("spreads.pdf", &two.path().join("P/P v01.pdf"));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = [
        scanned_root(&conn, one.path(), None),
        scanned_root(&conn, two.path(), None),
    ];

    let report = derive::derive(&conn).expect("derive");

    let heights = crate::copies::heights(&conn).expect("reads the heights");
    let measured = roots.map(|root| {
        digest_at(&conn, root.id, "P/P v01.pdf")
            .and_then(|digest| heights.get(&digest).copied())
            .is_some_and(|height| height.is_some())
    });
    let readable = taiyaku_read::Format::Pdf.is_readable();
    assert_eq!(
        (measured, report.unreadable.unmeasured, heights.len()),
        (
            [readable, readable],
            Vec::<String>::new(),
            if readable { 2 } else { 0 }
        )
    );
}

/// Every directory walked again with `patterns` as its exclude patterns.
fn excluding(conn: &Connection, patterns: &str) {
    conn.execute("UPDATE root SET exclude_globs = ?1", [patterns])
        .expect("sets the patterns");
    for root in scan::roots(conn).expect("lists") {
        scan::scan_root(conn, &root).expect("walks it by them");
    }
}

/// A digest hashed by patterns another process has since replaced in the row is
/// not written beside theirs, where every later scan would find it settled: the
/// directory is hashed again by the ones there now.
#[test]
fn a_directory_walked_again_as_it_is_hashed_is_hashed_again() {
    let tree = crate::tests::tempdir("derive-digest-guard");
    let book = tree.path().join("P/P v01");
    crate::scan::tests::write_pages(&book, 1);
    let own = taiyaku_read::member_digest(&book).expect("hashes its own page");
    crate::scan::tests::write_pages(&book.join("omake"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    let entry = derive::Entry {
        rel_path: "P/P v01".to_string(),
        format: Some("dir".to_string()),
        pages: None,
        sha256: None,
        title: None,
        size: 0,
        layout: None,
    };
    let mut hashed = Vec::new();

    let kept = derive::hash_and_keep(&conn, &root, &entry, |member| {
        let digest = taiyaku_read::member_digest(member).expect("hashes it");
        if hashed.is_empty() {
            excluding(&conn, "omake/");
        }
        hashed.push(digest.clone());
        Some(digest)
    });

    assert_eq!(kept, Ok(Some(own.clone())));
    assert_eq!(hashed.len(), 2, "whole first, then by the edit");
    assert_eq!(digest_at(&conn, root.id, &entry.rel_path), Some(own));

    conn.execute("DELETE FROM scan_entry", [])
        .expect("forgets it");
    let gone = derive::hash_and_keep(&conn, &root, &entry, |_| Some("a digest".to_string()));
    assert_eq!(gone, Ok(Some("a digest".to_string())), "no row");
}

/// A directory copy is as high as its own pages, not as the taller and more
/// numerous ones an exclude pattern keeps out of it (O987).
#[test]
fn a_directory_copys_height_leaves_out_its_excluded_pages() {
    use taiyaku_read::test_support::print_page;
    let one = crate::tests::tempdir("derive-height-excluded-one");
    let two = crate::tests::tempdir("derive-height-excluded-two");
    let book = one.path().join("P/P v01");
    std::fs::create_dir_all(book.join("omake")).expect("mkdir");
    for (at, height) in [160, 160, 240, 240, 240].into_iter().enumerate() {
        let within = if height == 240 { "omake/" } else { "" };
        let page = print_page(96, height, [0; 4], u32::try_from(at).expect("small"));
        std::fs::write(book.join(format!("{within}{at}.png")), page).expect("writes a page");
    }
    std::fs::create_dir_all(two.path().join("P")).expect("mkdir");
    write_archive(&two.path().join("P/P v01.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, one.path(), None);
    scanned_root(&conn, two.path(), None);
    excluding(&conn, "omake/");

    derive::derive(&conn).expect("derives");

    let digest = digest_at(&conn, root.id, "P/P v01").expect("the directory's digest");
    let heights = crate::copies::heights(&conn).expect("reads the heights");
    assert_eq!(heights.get(&digest), Some(&Some(160)));
}

/// The RAR fixtures, each copied into `series` as a volume of it named `.cbz`,
/// as most RARs are, in the fixtures' order: `(fixture, rel_path)`.
fn rar_volumes(
    fixtures: Vec<taiyaku_read::test_support::RarFixture>,
    series: &std::path::Path,
) -> Vec<(taiyaku_read::test_support::RarFixture, String)> {
    std::fs::create_dir_all(series).expect("mkdir");
    let name = series
        .file_name()
        .expect("a series directory")
        .to_string_lossy()
        .into_owned();
    (1..)
        .zip(fixtures)
        .map(|(volume, fixture)| {
            let file = format!("{name} - v{volume:02}.cbz");
            std::fs::copy(&fixture.path, series.join(&file)).expect("copies the fixture");
            (fixture, format!("{name}/{file}"))
        })
        .collect()
}

/// Each RAR fixture that reads whole is a member with the pages its manifest
/// lists counted, a volume and a work of its own, in a build with a RAR
/// backend. A build without one refuses each by its format, as O90 did.
#[test]
fn a_rar_archive_is_a_member_with_its_pages_counted_in_a_build_that_reads_rar() {
    let tree = crate::tests::tempdir("derive-rar-counted");
    let readable = rar_volumes(
        taiyaku_read::test_support::rar_fixtures()
            .into_iter()
            .filter(|fixture| fixture.refused.is_none() && !fixture.pages.is_empty())
            .collect(),
        &tree.path().join("Rar"),
    );
    assert!(readable.len() > 1, "the fixture: RARs that read whole");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    if !taiyaku_read::Format::Rar.is_readable() {
        assert_eq!(report.works, 0, "{report:?}");
        assert_eq!(
            report.unreadable,
            derive::Unreadable {
                by_format: formats(&[("rar", readable.len())]),
                ..derive::Unreadable::default()
            },
        );
        return;
    }
    assert_eq!(report.works, readable.len(), "one work a volume");
    assert_eq!(report.unreadable, derive::Unreadable::default());
    for (fixture, rel_path) in &readable {
        let pages: i64 = conn
            .query_row(
                "SELECT pages FROM member WHERE path = ?1",
                [under(&root, rel_path)],
                |r| r.get(0),
            )
            .unwrap_or_else(|e| panic!("{}: a member: {e}", fixture.file));
        assert_eq!(
            usize::try_from(pages).ok(),
            Some(fixture.pages.len()),
            "{}",
            fixture.file
        );
    }
}

/// Each RAR fixture refused at the count, and the one that holds no page, is
/// named as uncounted in a build with a RAR backend: the derive admits RAR
/// there, and the scan had no count to give it. A build without one refuses
/// each by its format.
#[test]
fn a_rar_archive_refused_at_the_count_is_named_as_uncounted_in_a_build_that_reads_rar() {
    let tree = crate::tests::tempdir("derive-rar-uncounted");
    let refused = rar_volumes(
        taiyaku_read::test_support::rar_fixtures()
            .into_iter()
            .filter(|fixture| fixture.refused.is_some() || fixture.pages.is_empty())
            .collect(),
        &tree.path().join("Rar"),
    );
    assert!(
        refused.iter().any(|(fixture, _)| fixture.refused.is_none()),
        "the fixture: a RAR holding no page"
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 0, "{report:?}");
    let mut unreadable = report.unreadable;
    unreadable.uncounted.sort();
    let mut uncounted: Vec<String> = refused
        .iter()
        .map(|(_, rel_path)| under(&root, rel_path))
        .collect();
    uncounted.sort();
    assert_eq!(
        unreadable,
        if taiyaku_read::Format::Rar.is_readable() {
            derive::Unreadable {
                uncounted,
                ..derive::Unreadable::default()
            }
        } else {
            derive::Unreadable {
                by_format: formats(&[("rar", refused.len())]),
                ..derive::Unreadable::default()
            }
        },
    );
}

/// A zip that opens cleanly and holds only HEIC pages, which `taiyaku-read`
/// does not read. The walk cannot count its pages, so derivation names it with
/// the archives that would not open. It is not a vanished member.
#[test]
fn an_archive_of_pages_taiyaku_does_not_read_is_named_as_uncounted() {
    let tree = crate::tests::tempdir("derive-heic-archive");
    let series = tree.path().join("Undecoded");
    write_archive_of(&series.join("Undecoded - v01.cbz"), 3, "heic");
    write_archive(&series.join("Undecoded - v02.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(report.works, 1, "v02, and not the HEIC archive");
    assert_eq!(
        report.unreadable,
        derive::Unreadable {
            uncounted: vec![under(&root, "Undecoded/Undecoded - v01.cbz")],
            ..derive::Unreadable::default()
        },
    );
}

/// `refused_format` and `total` over a report whose causes all differ, so a
/// sum that drops any one term, or counts one twice, gives another number.
#[test]
fn the_unreadable_sums_count_every_cause_once() {
    let named = |n: usize| (0..n).map(|i| format!("/library/{i}")).collect::<Vec<_>>();
    let unreadable = derive::Unreadable {
        by_format: formats(&[("7z", 3), ("rar", 2)]),
        uncounted: named(7),
        no_pages: 11,
        vanished: named(13),
        unmeasured: named(17),
    };

    assert_eq!(unreadable.refused_format(), 5);
    assert_eq!(unreadable.total(), 5 + 7 + 11 + 13 + 17);
    assert_eq!(derive::Unreadable::default().total(), 0);
}

#[test]
fn a_volume_whose_files_change_stays_the_same_work_and_keeps_its_progress() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");

    let (id, key_before): (i64, String) = conn
        .query_row(
            "SELECT id, content_key FROM work WHERE volume = 1.0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 7)",
        [id],
    )
    .expect("progress");

    std::fs::write(
        tree.path()
            .join("Go-Toubun no Hanayome")
            .join("Go-Toubun no Hanayome - v01 (2019)")
            .join("003.jpg"),
        b"one more page",
    )
    .expect("write");
    // The member is the *directory*, and a directory's `mtime` moves when an
    // entry is added or removed — not when the bytes inside an existing one
    // change. So without this stamp `scan::due` skips the re-hash and the
    // digest stays what it was, which is the same second-resolution flake as
    // `a_volume_replaced_by_a_copy_of_another_does_not_fail_the_derive`.
    let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
    std::fs::File::open(
        tree.path()
            .join("Go-Toubun no Hanayome")
            .join("Go-Toubun no Hanayome - v01 (2019)"),
    )
    .expect("open the member directory")
    .set_times(std::fs::FileTimes::new().set_modified(later))
    .expect("stamp it as changed");
    scan::scan_root(&conn, &root).expect("rescan");
    let report = derive::derive(&conn).expect("second");

    let at_volume_one: i64 = conn
        .query_row("SELECT count(*) FROM work WHERE volume = 1.0", [], |r| {
            r.get(0)
        })
        .expect("count");
    assert_eq!(at_volume_one, 1, "one work, not two");

    let (still, key_after): (i64, String) = conn
        .query_row(
            "SELECT id, content_key FROM work WHERE volume = 1.0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("work");
    assert_eq!(still, id, "the same row followed its files");
    assert_ne!(key_after, key_before, "and took the new key with it");
    assert_eq!(report.rekeyed, 1, "reported rather than silent");

    let slot: i64 = conn
        .query_row("SELECT slot FROM progress WHERE work_id = ?1", [id], |r| {
            r.get(0)
        })
        .expect("progress survived");
    assert_eq!(slot, 7);
}

/// `Series - v01` renamed `Series - v02`, a reader's position on it, while a
/// new `Series - v01` takes its old number. The work at volume 1 is the
/// renamed files' by content, so it moves to volume 2 with them and the
/// position, and the new volume 1 takes a work of its own; each file is on
/// one work, and the next derive commits nothing.
#[test]
fn a_volume_renumbered_by_its_name_keeps_its_work_from_the_volume_taking_its_number() {
    let dir = crate::tests::tempdir("derive-renumbered");
    let series = dir.path().join("Series");
    write_pages(&series.join("Series - v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let renamed = work_under(&conn, &root).0;
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [renamed],
    )
    .expect("a position");
    std::fs::rename(series.join("Series - v01"), series.join("Series - v02"))
        .expect("renames volume 1 to volume 2");
    write_pages(&series.join("Series - v01"), 2);
    // A directory's mtime has a second's resolution, and `scan::due` reads
    // an unchanged one as unchanged bytes.
    std::fs::File::open(series.join("Series - v01"))
        .expect("opens the new volume 1")
        .set_times(
            std::fs::FileTimes::new()
                .set_modified(std::time::SystemTime::now() + std::time::Duration::from_secs(10)),
        )
        .expect("stamps it as changed");
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("re-derives");

    let arrived = holders_of(&conn, "Series - v01");
    assert_eq!(
        (holders_of(&conn, "Series - v02"), arrived.len()),
        (vec![renamed], 1),
        "each file is on one work, the renamed one on the work it had"
    );
    assert_ne!(
        arrived[0], renamed,
        "the new volume 1 is on a work of its own"
    );
    let volume = |work: i64| {
        scalar(
            &conn,
            &format!("SELECT CAST(volume AS INTEGER) FROM work WHERE id = {work}"),
        )
    };
    assert_eq!(
        (volume(renamed), volume(arrived[0])),
        (2, 1),
        "the renamed files' work is volume 2"
    );
    assert_eq!(
        scalar(&conn, "SELECT work_id FROM progress WHERE slot = 2"),
        renamed,
        "the position stays with the renamed files"
    );
    let (commits, _) = commits_during(&mut conn, |conn| derive::derive(conn).expect("derives"));
    assert_eq!(commits, 0, "the next derive commits nothing");
}

#[test]
fn a_volume_replaced_by_a_copy_of_another_does_not_fail_the_derive() {
    // Content decides before the known address, which is the order `sidecar`
    // has always used for `sidecar_path` and the order that keeps this from
    // being a hard error. Alpha's volume moved over Beta's: Beta's group then
    // hashes to the `content_key` Alpha's row holds, and probing the address
    // first would write that key onto Beta's row and hit
    // `UNIQUE constraint failed: work.content_key`, failing the derive of an
    // entire library over one moved file. A copy left beside its original is
    // the original's spare, no group of its own (`place`), so it is the move
    // that reaches this; what is pinned is that the scan survives it.
    let tree = crate::tests::tempdir("derive-duplicate");
    write_pages(&tree.path().join("Alpha").join("Alpha - v01"), 3);
    let beta = tree.path().join("Beta").join("Beta - v01");
    write_pages(&beta, 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");

    // Beta's volume is replaced with a byte-for-byte copy of Alpha's — copied
    // explicitly rather than written by a second `write_pages` call, because
    // `write_pages` bakes its own directory into every page's bytes precisely
    // so two calls can never collide by accident. Deliberate duplication
    // belongs at the call site that wants it. Alpha's own then goes.
    let alpha = tree.path().join("Alpha").join("Alpha - v01");
    let alpha_work: i64 = conn
        .query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE '%Alpha - v01'",
            [],
            |r| r.get(0),
        )
        .expect("Alpha's work");
    let alpha_sha: String = conn
        .query_row(
            "SELECT sha256 FROM scan_entry WHERE rel_path = 'Alpha/Alpha - v01'",
            [],
            |r| r.get(0),
        )
        .expect("alpha digest");
    std::fs::remove_dir_all(&beta).expect("remove");
    std::fs::create_dir_all(&beta).expect("mkdir");
    for page in 0..3 {
        std::fs::copy(
            alpha.join(format!("{page:03}.jpg")),
            beta.join(format!("{page:03}.jpg")),
        )
        .expect("copy");
    }
    std::fs::remove_dir_all(&alpha).expect("Alpha's volume goes");
    // **The rescan has to be able to see the change.** `scan::due` compares
    // `(size, mtime)`, a directory's size is its block size whether it holds
    // three entries or five, and `mtime` has second resolution — so a rebuild
    // that lands in the same second as the first scan is skipped and Beta
    // keeps the digest of its *old* five pages. The assertion below then
    // compares Alpha's hash against a stale one and fails.
    //
    // Stamped rather than slept: a `sleep(1)` would make this the slowest test
    // in the crate to fix a determinism problem, and would still be a race on a
    // filesystem with coarser stamps. This models what a real replacement is —
    // one that happens later — without waiting for it.
    let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
    std::fs::File::open(&beta)
        .expect("open the rebuilt directory")
        .set_times(std::fs::FileTimes::new().set_modified(later))
        .expect("stamp it as changed");
    scan::scan_root(&conn, &root).expect("rescan");

    derive::derive(&conn).expect("a moved file is not a failed derive");

    // **Pins the collision itself, not only that the derive survived it.**
    // Without this, a derive that took some unrelated path — Beta simply
    // re-keyed at its own address, never touching Alpha's row at all — would
    // pass every assertion below just as well, proving nothing about the
    // `UNIQUE constraint failed: work.content_key` case this test exists for.
    let beta_sha: String = conn
        .query_row(
            "SELECT sha256 FROM scan_entry WHERE rel_path = 'Beta/Beta - v01'",
            [],
            |r| r.get(0),
        )
        .expect("beta digest");
    assert_eq!(
        beta_sha, alpha_sha,
        "the copy must actually collide with Alpha's content, or nothing below tests the \
         scenario this function exists for"
    );
    let at_betas_address: Vec<i64> = conn
        .prepare(
            "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
              WHERE s.sort_title = 'Beta' AND w.volume = 1 ORDER BY w.id",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads Beta's address");
    assert_eq!(
        (
            at_betas_address.len(),
            at_betas_address.contains(&alpha_work)
        ),
        (2, true),
        "Alpha's row, found by content, sits at Beta's address beside Beta's own"
    );

    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 2, "and no third row was minted over it");

    // A third derive, because the state left behind is the one that puts two
    // works at a single `(series_id, volume)`: Beta's group landed on Alpha's
    // row by content and stamped Beta's address onto it, while the old Beta
    // row kept that address too. This is the only route to the hub lookup's
    // multi-row branch, so it is exercised rather than merely reasoned about.
    derive::derive(&conn).expect("and again over the state that leaves");

    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 2, "still two, not one more per derive");
}

/// The derive's `is_readable` gives `taiyaku_read::Format::is_readable`'s
/// answer for every format's token. It reads the token back through
/// `Format::from_token`, and a token read back as no format would be silent:
/// a member the derive believes unreadable, counted as a fault, and never
/// offered to a reader that could have opened it.
#[test]
fn the_token_side_readability_test_agrees_with_the_enums_own() {
    use taiyaku_read::Format;

    for format in [
        Format::Dir,
        Format::Zip,
        Format::EpubFixed,
        Format::EpubReflow,
        Format::Pdf,
        Format::Rar,
        Format::SevenZip,
        Format::Tar,
        Format::Unknown,
    ] {
        assert_eq!(
            super::is_readable(format.token()),
            format.is_readable(),
            "{format:?}: the token-side answer and the enum's own must not drift"
        );
    }

    // A `format` column this scan never wrote — a row from before the column
    // existed, say — is not readable either, and takes the same arm
    // `Format::Unknown` does without needing one of its own.
    assert!(!super::is_readable(None));
}

/// Two roots each holding a part of one volume produce **one work**, and
/// each member carries the root it actually came from.
///
/// This is the shape `work.root_id` could not have represented, and the
/// reason spec C1 §5.1 put the column on `member` instead. If this test ever
/// reads one root id for both members, the grouping has changed and the
/// filter is filtering something else.
#[test]
fn a_work_spanning_two_roots_gives_each_member_its_own_root() {
    let english = crate::tests::tempdir("derive-root-en");
    write_pages(
        &english.path().join("Series").join("Series - v01 - part1"),
        2,
    );
    let raw = crate::tests::tempdir("derive-root-raw");
    write_pages(&raw.path().join("Series").join("Series - v01 - part2"), 2);

    let library = Library::open_in_memory().expect("in-memory library");
    let conn = library.conn();
    let en_root = scan::add_root_in(&conn, english.path(), scan::InLibrary::Named("Manga"))
        .expect("adds the English root");
    let raw_root = scan::add_root_in(&conn, raw.path(), scan::InLibrary::Named("Manga"))
        .expect("adds the raw root");
    scan::scan_root(&conn, &en_root).expect("scans English");
    scan::scan_root(&conn, &raw_root).expect("scans raw");
    derive::derive(&conn).expect("derives");

    let mut stmt = conn
        .prepare(
            "SELECT DISTINCT m.root_id FROM member m
               JOIN edition e ON e.id = m.edition_id
              ORDER BY m.root_id",
        )
        .expect("preparing the root read");
    let roots: Vec<Option<i64>> = stmt
        .query_map([], |row| row.get(0))
        .expect("reading roots")
        .collect::<rusqlite::Result<_>>()
        .expect("reading roots");

    assert_eq!(
        roots,
        vec![Some(en_root.id), Some(raw_root.id)],
        "each member carries the root its entry was walked from"
    );
}

/// A re-derive that no longer resolves a member must not leave the previous
/// derive's root id standing, for the same reason `write_chapters` clears
/// before it writes.
#[test]
fn a_rederive_rewrites_the_root_rather_than_leaving_the_old_one() {
    let dir = crate::tests::tempdir("derive-root-rewrite");
    write_pages(&dir.path().join("Series").join("Series - v01"), 2);

    // A second, real root to scribble with: `member.root_id` REFERENCES
    // `root(id)`, so a made-up id is refused by the constraint rather than
    // stored. Scribbling a root that genuinely exists is also the stronger
    // assertion, since it proves the re-derive writes the *right* root and not
    // merely a different one.
    let other = crate::tests::tempdir("derive-root-rewrite-other");
    write_pages(&other.path().join("Other").join("Other - v01"), 1);

    let library = Library::open_in_memory().expect("in-memory library");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adds the root");
    let wrong_root = scan::add_root(&conn, other.path()).expect("adds the other root");
    scan::scan_root(&conn, &root).expect("scans");
    derive::derive(&conn).expect("derives");

    conn.execute("UPDATE member SET root_id = ?1", [wrong_root.id])
        .expect("scribbles the wrong root over every member");
    derive::derive(&conn).expect("re-derives");

    let wrong: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM member WHERE root_id <> ?1",
            [root.id],
            |row| row.get(0),
        )
        .expect("counting");
    assert_eq!(wrong, 0, "a re-derive rewrites every member's root");
}

#[test]
fn one_pass_answers_for_every_series_it_was_asked_about() {
    // `rel_paths_by_series` exists so `proposals::evidence` can ask about
    // both ends of a proposal — and about the rule beside them — without
    // paying for three passes over every `scan_entry` row in the library. The
    // property that makes the plural form substitutable for the singular one
    // is this: each title gets exactly what a separate call would have
    // given it, and a title nothing resolves to is present and empty rather
    // than missing.
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("derive");

    let asked = std::collections::BTreeSet::from([
        "Go-Toubun no Hanayome",
        "Kaguya-sama - Alt Translated",
        "A Series Nothing Here Is",
    ]);
    let together = derive::rel_paths_by_series(&conn, &asked).expect("one pass");
    let answered = |title: &str| &together[title];

    assert_eq!(
        together.keys().map(String::as_str).collect::<Vec<_>>(),
        asked.iter().copied().collect::<Vec<_>>(),
        "every title asked about is answered, including the one with nothing under it",
    );
    for title in &asked {
        assert_eq!(
            *answered(title),
            derive::rel_paths_for_series(&conn, title).expect("one at a time"),
            "`{title}` is answered the same either way",
        );
    }
    assert!(
        !answered("Go-Toubun no Hanayome").is_empty()
            && !answered("Kaguya-sama - Alt Translated").is_empty(),
        "and two of the three genuinely have entries, or this compares empty against empty: \
         {together:?}",
    );
    assert!(answered("A Series Nothing Here Is").is_empty());
}

/// One `work` row, one `edition` and one `member` per `(edition key, path,
/// sha256)` triple, every member's `root_id` pointing at root 1 — the shape a
/// scan leaves behind. `seed_work_without_root` is the same shape with
/// `root_id` left NULL, which is what an imported work (no root at all) and a
/// work whose root was later removed (`ON DELETE SET NULL`) both look like.
///
/// **`path` is given explicitly, not derived from `name`/`key`.** `superseded`
/// matches a candidate's members against a target's by `path` as well as by
/// `sha256`, so a fixture meaning "this file moved from one work's edition to
/// another's" has to give the two members the identical path a real fold
/// leaves behind — the file never moves on disk, only the classification of
/// who owns it does — while a fixture meaning "coincidence, not a fold" has to
/// give them different ones.
///
/// `content_key` and `slug` are both `name`, which is fine: they are unique
/// on different columns, and every caller in this module uses a distinct
/// `name` per work.
fn seed_work(conn: &Connection, work_id: i64, name: &str, editions: &[(&str, &str, &str)]) {
    seed_work_at(conn, work_id, name, editions, Some(1));
}

/// As [`seed_work`], but with no root at all — see its doc.
fn seed_work_without_root(
    conn: &Connection,
    work_id: i64,
    name: &str,
    editions: &[(&str, &str, &str)],
) {
    seed_work_at(conn, work_id, name, editions, None);
}

fn seed_work_at(
    conn: &Connection,
    work_id: i64,
    name: &str,
    editions: &[(&str, &str, &str)],
    root_id: Option<i64>,
) {
    let hub = editions.first().map_or("raw", |(key, _, _)| *key);
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (?1, ?2, ?2, ?2, 'rtl', ?3)",
        rusqlite::params![work_id, name, hub],
    )
    .expect("seeding a work");
    for (key, path, sha256) in editions {
        conn.execute(
            "INSERT INTO edition (work_id, key, label) VALUES (?1, ?2, ?2)",
            rusqlite::params![work_id, key],
        )
        .expect("seeding an edition");
        let edition_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
             VALUES (?1, 0, ?2, ?3, 1, ?4)",
            rusqlite::params![edition_id, path, sha256, root_id],
        )
        .expect("seeding a member");
    }
}

/// A work whose every member is held by a work this derive derived.
///
/// **Not "a work with zero editions", which never occurs.** Under
/// `Scope::Scan`, `import::replace_editions` deletes only the editions the
/// incoming document names, and the superseded work is not in `groups` at all
/// — so nothing empties it.
///
/// **The covering member shares work 2's exact path.** That is what a fold
/// actually leaves behind — see `superseded`'s own doc — and it is deliberate
/// here rather than incidental:
/// `a_byte_identical_file_at_a_different_path_is_not_superseded` is the
/// fixture that isolates what happens when it does not.
#[test]
fn a_work_whose_material_all_moved_is_superseded() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");

    // Work 1 keeps its own `raw` and gains `full-color` over the same archive
    // work 2 holds — same path *and* digest; work 2 is the one the fold
    // supersedes.
    seed_work(
        &conn,
        1,
        "target",
        &[
            ("raw", "target/raw", "aaa"),
            ("full-color", "archive/v01", "bbb"),
        ],
    );
    seed_work(&conn, 2, "superseded", &[("raw", "archive/v01", "bbb")]);

    let written = BTreeSet::from([1_i64]);
    let written_editions = BTreeSet::from([(1_i64, "full-color".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert_eq!(found, vec![(2, 1)], "work 2's material is all under work 1");
}

/// Half a work's material moving is not supersession.
#[test]
fn a_work_that_kept_some_of_its_material_is_not_superseded() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(&conn, 1, "target", &[("full-color", "archive/v01", "bbb")]);
    seed_work(
        &conn,
        2,
        "kept",
        &[("raw", "archive/v01", "bbb"), ("raw2", "kept/raw2", "ccc")],
    );

    let written = BTreeSet::from([1_i64]);
    let written_editions = BTreeSet::from([(1_i64, "full-color".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert!(
        found.is_empty(),
        "ccc is held by nothing else, got {found:?}"
    );
}

/// An imported work is never superseded by a scan.
#[test]
fn a_work_with_no_root_is_left_alone() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(&conn, 1, "target", &[("full-color", "archive/v01", "bbb")]);
    seed_work_without_root(&conn, 2, "imported", &[("raw", "archive/v01", "bbb")]);

    let written = BTreeSet::from([1_i64]);
    let written_editions = BTreeSet::from([(1_i64, "full-color".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert!(
        found.is_empty(),
        "an imported work has no root, got {found:?}"
    );
}

/// The same absolute file reachable under two registered roots is not
/// evidence of a fold by a member, even though it satisfies every other
/// condition; a copy this derive read under the other root is, by that
/// root's id, and none is passed here ([`super::superseded`]'s condition 2).
///
/// Registering `/r` and then `/r/extras` walks everything under `extras`
/// twice, as two rows with different `rel_path`s but the identical absolute
/// `path` and `sha256`, which a store from before copies can hold as two
/// works. Nothing here moved: both `root` rows still exist, so condition 4
/// excludes neither side, and `path`/`sha256` alone match as a real fold's
/// do. Only the members' `root_id`s tell them apart: work 1's covering member
/// sits under root 2, work 2's own under root 1.
#[test]
fn nested_roots_covering_the_same_path_are_not_superseded_by_a_member() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/r'), (2, '/r/extras')",
        [],
    )
    .expect("roots");

    // Same absolute path, same digest — what nested registration leaves
    // behind — but each member sits under a different root.
    seed_work_at(
        &conn,
        1,
        "target",
        &[("full-color", "/r/extras/v01", "bbb")],
        Some(2),
    );
    seed_work_at(
        &conn,
        2,
        "unrelated-duplicate",
        &[("raw", "/r/extras/v01", "bbb")],
        Some(1),
    );

    let written = BTreeSet::from([1_i64]);
    let written_editions = BTreeSet::from([(1_i64, "full-color".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert!(
        found.is_empty(),
        "same path and digest under two different roots is not a fold, got {found:?}"
    );
}

/// A byte-identical file at a different path is not evidence of a fold.
///
/// Without the `path` half of the match this is indistinguishable from
/// `a_work_whose_material_all_moved_is_superseded`: same `sha256`, held by a
/// written work, root intact. The difference is that nothing here actually
/// moved — `live-duplicate`'s file sits where it always has — and that is
/// exactly the case `superseded`'s own doc lists three ordinary routes into:
/// an unreadable subtree, a rule edit that suppresses entries, or a failed
/// re-hash can each hand a fully live work this same "written work holds an
/// identical digest" shape. A false positive here is `DELETE FROM work` on a
/// live row.
#[test]
fn a_byte_identical_file_at_a_different_path_is_not_superseded() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(&conn, 1, "target", &[("raw", "archive/target", "dup")]);
    // Not written, root intact: a fully live work that happens to hold the
    // same bytes at a path of its own.
    seed_work(
        &conn,
        2,
        "live-duplicate",
        &[("raw", "elsewhere/live", "dup")],
    );

    let written = BTreeSet::from([1_i64]);
    let written_editions = BTreeSet::from([(1_i64, "raw".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert!(
        found.is_empty(),
        "same bytes, different path — nothing moved, got {found:?}"
    );
}

/// A stale edition on a written work is not evidence of a fold.
///
/// Work 1 is written this pass, but only its `full-color` edition is: `raw`
/// is exactly `DeriveReport::kept_editions`'s shape, a row a rule edit
/// orphaned that this derive left standing rather than deleting. Work 2's
/// only member matches `raw`'s path and digest, not `full-color`'s, so it
/// must not read as covered.
#[test]
fn a_stale_edition_on_a_written_work_is_not_evidence() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(
        &conn,
        1,
        "target",
        &[
            ("raw", "archive/v01", "bbb"),
            ("full-color", "target/full-color", "aaa"),
        ],
    );
    seed_work(&conn, 2, "superseded", &[("raw", "archive/v01", "bbb")]);

    let written = BTreeSet::from([1_i64]);
    // Only `full-color` was actually written this pass — `raw` is standing
    // from an earlier one, exactly as `kept_editions` describes.
    let written_editions = BTreeSet::from([(1_i64, "full-color".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert!(
        found.is_empty(),
        "the only covering member sits on an edition this derive did not write, got {found:?}"
    );
}

/// The single target is found by intersecting per-member holder sets, not by
/// a first-write-wins map from digest to one "owner".
///
/// Work 1 and work 5 are both written. Work 1 holds only `A`; work 5 holds
/// both `A` and `B`, its `A` at the identical path and digest work 1's copy
/// carries. A map that assigns each digest to a single owner resolves
/// `A → 1` and `B → 5`; those disagree, so it refuses work 2 even though
/// work 5 alone covers everything work 2 holds. Intersecting the holder sets
/// `{1, 5}` (of `A`) and `{5}` (of `B`) finds it: `{5}`.
#[test]
fn a_target_found_by_intersection_a_single_owner_map_would_miss() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(&conn, 1, "narrow", &[("raw", "shared/a", "aaa")]);
    seed_work(
        &conn,
        5,
        "wide",
        &[("raw", "shared/a", "aaa"), ("full-color", "wide/b", "bbb")],
    );
    seed_work(
        &conn,
        2,
        "superseded",
        &[("raw", "shared/a", "aaa"), ("full-color", "wide/b", "bbb")],
    );

    let written = BTreeSet::from([1_i64, 5_i64]);
    let written_editions = BTreeSet::from([
        (1_i64, "raw".to_string()),
        (5_i64, "raw".to_string()),
        (5_i64, "full-color".to_string()),
    ]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert_eq!(
        found,
        vec![(2, 5)],
        "work 5 alone covers both of work 2's members"
    );
}

/// Two written works covering a candidate's one member identically leave the
/// candidate standing — condition 5, and the only fixture that gives it
/// anything to check.
///
/// Every other fixture in this module produces an intersection of size 0 or
/// 1, so `candidates.filter(|c| c.len() == 1)` and a hypothetical
/// `candidates.filter(|c| !c.is_empty())` agree on every one of them — the
/// latter would additionally take the lowest work id as an arbitrary target.
/// Here work 1 and work 3 both hold `shared/a`/`aaa` under root 1, so the
/// intersection across the candidate's single member is `{1, 3}`: no exact
/// answer, so nothing is reported.
#[test]
fn two_works_covering_the_same_material_leave_the_candidate_standing() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(&conn, 1, "alpha", &[("raw", "shared/a", "aaa")]);
    seed_work(&conn, 3, "beta", &[("raw", "shared/a", "aaa")]);
    seed_work(&conn, 2, "candidate", &[("raw", "shared/a", "aaa")]);

    let written = BTreeSet::from([1_i64, 3_i64]);
    let written_editions = BTreeSet::from([(1_i64, "raw".to_string()), (3_i64, "raw".to_string())]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert!(
        found.is_empty(),
        "work 1 and work 3 both cover the candidate — no single target, got {found:?}"
    );
}

/// A written work that is *not* the target sits in the written set here.
///
/// This does not isolate condition 1 on its own: removing the
/// `written.contains(&work_id)` exclusion would make work 1 join `found` as
/// `(1, 1)` too, through the same degenerate self-supersession every other
/// fixture already fails through once that exclusion is gone. What this
/// fixture actually adds is narrower and is not covered elsewhere — work 5's
/// own written material sits in `digest_holders` alongside work 1's, and
/// proving that a candidate with nothing to do with work 5 is still found
/// (and found as `(2, 1)`, not refused or misdirected) shows that unrelated
/// written material does not perturb the intersection.
#[test]
fn a_written_work_holding_unrelated_material_is_never_a_candidate() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("root");
    seed_work(&conn, 1, "target", &[("full-color", "archive/v01", "bbb")]);
    seed_work(&conn, 5, "unrelated", &[("raw", "unrelated/v01", "zzz")]);
    seed_work(&conn, 2, "superseded", &[("raw", "archive/v01", "bbb")]);

    let written = BTreeSet::from([1_i64, 5_i64]);
    let written_editions = BTreeSet::from([
        (1_i64, "full-color".to_string()),
        (5_i64, "raw".to_string()),
    ]);
    let found =
        super::superseded(&conn, &written, &written_editions, &BTreeMap::new()).expect("detecting");
    assert_eq!(
        found,
        vec![(2, 1)],
        "work 5's own material must not make it a candidate, got {found:?}"
    );
}

/// One truth page per number in `pages`, each carrying one box, plus the
/// digest the labelling was drawn against — written through
/// `state::put_truth` so the rows are the shape the labelling client
/// produces rather than a hand-built approximation.
fn seed_truth_pages(conn: &Connection, work_id: i64, edition: &str, pages: std::ops::Range<u32>) {
    let mut doc = taiyaku_core::TruthDoc::new();
    doc.editions.insert(
        edition.to_string(),
        taiyaku_core::TruthEdition {
            members: vec![taiyaku_core::RegionMember {
                sha256: "0".repeat(64),
            }],
            pages: pages
                .map(|page| {
                    (
                        page,
                        vec![taiyaku_core::TruthRegion {
                            x: 0.1,
                            y: 0.2,
                            w: 0.3,
                            h: 0.4,
                            axis: None,
                            kind: taiyaku_core::Kind::Dialogue,
                            ignore: false,
                            text: None,
                        }],
                    )
                })
                .collect(),
        },
    );
    crate::state::put_truth(conn, work_id, &doc).expect("the labelling");
}

/// A reader's note on `edition`, one per id given.
fn seed_notes(conn: &Connection, work_id: i64, user_id: i64, edition: &str, ids: &[&str]) {
    crate::state::put_notes(
        conn,
        work_id,
        user_id,
        &crate::Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "ignored".to_string(),
            notes: ids
                .iter()
                .map(|id| crate::Note {
                    text: None,
                    id: (*id).to_string(),
                    edition: edition.to_string(),
                    slot: 2,
                    region: None,
                    color: None,
                    body: format!("the sign, note {id}"),
                    created: "2026-08-27T09:00:00Z".to_string(),
                    updated: "2026-08-27T09:00:00Z".to_string(),
                    stale: false,
                    at: None,
                })
                .collect(),
        },
    )
    .expect("the reader's notes");
}

/// The two directories the tests below start from: a base series and a Full
/// Color one, scanned and derived into two separate works, with the id of the
/// colour work returned.
fn two_works_before_the_fold(tree: &crate::tests::TempDir, conn: &Connection) -> i64 {
    write_pages(&tree.path().join("Series").join("Series - v01"), 12);
    write_pages(
        &tree
            .path()
            .join("Series - Full Color")
            .join("Series - Full Color - v01"),
        12,
    );
    let root = scan::add_root(conn, tree.path()).expect("add");
    // Migration 012 defaults `keeps_documents` off; the tests built on this
    // fixture that hand-edit the colour work need its document to actually
    // reach disk, so this opts in — harmless for the others, which never
    // call `hand::save`.
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(conn, &root).expect("scan");

    let first = derive::derive(conn).expect("first derive");
    assert_eq!(first.works, 2, "two directories, two series, two works");
    assert_eq!(
        first.emptied_works, 0,
        "nothing has folded yet — both works were just written"
    );

    conn.query_row(
        "SELECT edition.work_id FROM member
           JOIN edition ON edition.id = member.edition_id
          WHERE member.path LIKE '%Full Color%'",
        [],
        |r| r.get(0),
    )
    .expect("the colour work")
}

/// The rule `proposals::accept` writes for exactly this shape: fold the Full
/// Color directory into the base series as a `full-color` edition.
fn write_the_fold_rule(conn: &Connection) {
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series, set_edition_key)
         VALUES (99, 'prefix', 'Series - Full Color/', 'path', 'Series', 'full-color')",
        [],
    )
    .expect("the fold rule");
}

/// `derive`'s own wiring from `write_work`'s returned id through
/// `written`/`written_editions` to `superseded`, and on into `fold::absorb`.
///
/// The `superseded` tests above all call the function directly with a
/// hand-built `written` set and `fold`'s own tests seed their two works by
/// `INSERT`, so none of them would notice `write_work` returning the wrong
/// id, or `derive` never populating `written` or `written_editions` at all,
/// or the fold never being called. This test goes through `derive()` itself,
/// over real scanned directories: two directories start as two separate series
/// and two separate works, and a `set_series` + `set_edition_key` rule — the
/// same shape `proposals::accept` writes, and the one the "O73's cascade,
/// measured" reproduction uses against real archives — folds the second into
/// the first as a new edition on the next derive.
///
/// **The reader is planted before the fold and read back after it**, through
/// `state`'s own writers rather than by `INSERT`, because the whole claim is
/// that their place survives a rescan they never asked for.
///
/// **Every counter gets its own number, and that is the point of the fixture's
/// shape.** `derive` fans one `fold::Moved` out into eight report fields. Two
/// readers who move, three notes, four pages moved, five pages the target
/// already held, six discarded rows, seven readings destroyed, eight identical
/// note copies dropped and the nine alignments below make every one of the
/// eight pinned by the number in it rather than by luck, so swapping two
/// assignments, or deleting `report.discarded_rows += …`, fails it.
///
/// **`lost_positions` is pinned at seven, not at `0`.** `usize::default()` is
/// `0`, so asserting `0` would pass with `report.lost_positions +=
/// moved.lost_positions;` deleted from the fan-out: it would say "none was
/// lost" and pin "the counter was never reached" equally well — which is the
/// one thing a counter for a destroyed reading must not do. Seven readers
/// therefore arrive holding a *newer* place on the target's mapped edition
/// than the one they hold on the work about to be folded, which is exactly the
/// shape `fold::move_positions`' `WHERE excluded.updated > progress.updated`
/// makes a silent no-op, and `Moved::lost_positions` exists to see.
///
/// **`uncarried_alignments` (O76).** Nine alignments on the work about to be
/// folded name edition keys it does not hold, so no fold can carry them and
/// each is counted — nine, in no other field.
///
/// **`dropped_notes` (O78).** Reader 2 holds eight notes on both works in
/// identical copies, so the fold drops eight and moves none of them — a
/// number no other field here carries — and the target's own eight rows are
/// read back by `rowid`, because a dropped copy and a dropped original leave
/// the same columns behind.
#[test]
fn deriving_after_a_fold_moves_the_reader_onto_the_target_and_deletes_the_work() {
    let tree = crate::tests::tempdir("derive-fold-emptied");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);
    let base: i64 = conn
        .query_row("SELECT id FROM work WHERE id <> ?1", [colour], |r| r.get(0))
        .expect("the base work");

    // Two readers whose places move, so `moved_positions` cannot be the same
    // number as anything else in the report: `progress` is keyed per user per
    // edition, so one reader can only ever contribute one row here, and
    // `move_positions` counts rows it actually wrote.
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
        [],
    )
    .expect("a second reader");
    for user in [1, 2] {
        crate::state::put_progress(
            &conn,
            colour,
            user,
            &crate::Progress {
                edition: "raw".into(),
                slot: 2,
            },
        )
        .expect("the reader's place");
    }
    // Seven more who lose one. Each holds a place on the work about to be
    // folded *and* a newer one on the target, under the very edition key the
    // fold maps onto — the grandfathered row `move_positions` documents,
    // legal because `progress.edition` has no foreign key to `edition(key)`.
    // Newer wins, so their place on the folded work is skipped by the upsert
    // and destroyed by the `DELETE`: seven readings that existed before this
    // derive and do not exist after it, and nothing but `lost_positions` says
    // so.
    for user in 3..=9 {
        conn.execute(
            "INSERT INTO user (id, name, password_hash, role)
             VALUES (?1, 'reader ' || ?1, '!', 'user')",
            [user],
        )
        .expect("a reader who is about to lose a place");
        crate::state::put_progress(
            &conn,
            colour,
            user,
            &crate::Progress {
                edition: "raw".into(),
                slot: 60,
            },
        )
        .expect("the place on the work about to be folded");
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot, updated)
             VALUES (?1, ?2, 'full-color', 90, '2099-01-01 00:00:00')",
            [user, base],
        )
        .expect("the newer place they already hold on the target");
    }
    seed_notes(
        &conn,
        colour,
        1,
        "raw",
        &[
            "01JEXAMPLE0000000000000001",
            "01JEXAMPLE0000000000000002",
            "01JEXAMPLE0000000000000003",
        ],
    );
    // Eight notes reader 2 holds on both works, identical copies of each
    // other: `seed_notes` writes one slot, no region, no colour, a body per id
    // and one pair of timestamps, and the target's copies sit under the key
    // the fold maps `raw` onto — grandfathered there the way the truth pages
    // below are. O78: the fold drops the eight on the folded work and keeps
    // the target's, and none of them is a note moved.
    let identical: Vec<String> = (1..=8)
        .map(|n| format!("01JIDENTICAL0000000000000{n}"))
        .collect();
    let identical: Vec<&str> = identical.iter().map(String::as_str).collect();
    seed_notes(&conn, colour, 2, "raw", &identical);
    seed_notes(&conn, base, 2, "full-color", &identical);
    let targets_copies: Vec<i64> = conn
        .prepare("SELECT rowid FROM note WHERE user_id = 2 AND work_id = ?1 ORDER BY id")
        .and_then(|mut s| {
            s.query_map([base], |r| r.get::<_, i64>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .expect("the target's copies");
    // Nine labelled pages on the work that is about to be folded away, and
    // five of the same nine already labelled on the target under the edition
    // the fold will map onto — so four move and five are left as the target's.
    // The target holds them under an edition key it does not yet carry, which
    // is legal (`truth_page.edition` has no foreign key) and is what the next
    // derive is about to create.
    seed_truth_pages(&conn, colour, "raw", 0..9);
    seed_truth_pages(&conn, base, "full-color", 0..5);
    // Six rows the fold counts and does not move — `fold::DISCARDED`'s first
    // predicate that is a plain `work_id`, six times over.
    for tag in 1..=6 {
        conn.execute(
            "INSERT INTO tag (id, name) VALUES (?1, 'tag ' || ?1)",
            [tag],
        )
        .expect("a tag");
        conn.execute(
            "INSERT INTO work_tag (work_id, tag_id) VALUES (?1, ?2)",
            [colour, tag],
        )
        .expect("a tag on the work about to be folded");
    }

    for gone in 1..=9 {
        conn.execute(
            "INSERT INTO alignment (work_id, from_key, to_key, by) VALUES (?1, 'raw', 'gone-' || ?2, 'solver')",
            [colour, gone],
        )
        .expect("an alignment naming an edition the work does not hold");
    }

    write_the_fold_rule(&conn);

    let second = derive::derive(&conn).expect("second derive");
    assert_eq!(
        second.works, 1,
        "one group now — both directories resolve series `Series`, volume 1.0"
    );
    assert_eq!(
        (
            second.emptied_works,
            second.unfolded_works,
            second.moved_positions,
            second.moved_notes,
            second.moved_truth_pages,
            second.moved_truth_collisions,
            second.discarded_rows,
            second.lost_positions,
            second.dropped_notes,
            second.uncarried_alignments,
        ),
        (1, 0, 2, 3, 4, 5, 6, 7, 8, 9),
        "the Full Color work folded away; two places and three notes moved, \
         four labelled pages moved and five stayed the target's, six rows \
         the fold does not move were counted before the delete took them, \
         seven readings the newer target place overrode stopped existing, \
         eight identical note copies were dropped rather than moved, and \
         nine alignments naming editions the work did not hold were left"
    );
    assert!(
        second.unfoldable.is_empty(),
        "nothing was refused, so nothing is named: {:?}",
        second.unfoldable
    );

    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 1, "the superseded work is gone");
    let survivor: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the one work left");
    assert_ne!(survivor, colour, "and it is the target, not the candidate");

    let held: Vec<(String, u32)> = crate::state::progress(&conn, survivor, 1)
        .expect("reading the position back")
        .into_iter()
        .map(|p| (p.edition, p.slot))
        .collect();
    assert_eq!(
        held,
        vec![("full-color".to_string(), 2)],
        "the reader's place is on the target, under the edition holding the \
         archive they were actually reading"
    );
    let notes: Vec<(i64, String)> = conn
        .prepare("SELECT work_id, edition FROM note WHERE user_id = 1 ORDER BY id")
        .and_then(|mut s| {
            s.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .expect("the notes");
    assert_eq!(
        notes,
        vec![(survivor, "full-color".to_string()); 3],
        "and so are all three of their notes, on the same edition"
    );
    let second_readers: Vec<(i64, i64)> = conn
        .prepare("SELECT rowid, work_id FROM note WHERE user_id = 2 ORDER BY id")
        .and_then(|mut s| {
            s.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()
        })
        .expect("reader 2's notes");
    assert_eq!(
        second_readers,
        targets_copies
            .iter()
            .map(|rowid| (*rowid, survivor))
            .collect::<Vec<_>>(),
        "reader 2 is left holding the target's own eight rows, under their own \
         rowids, and none of the copies from the folded work"
    );
}

/// The other end of the same wiring: a fold `absorb` refuses is counted,
/// named, and leaves everything standing — through `derive()` rather than
/// through `fold`'s own tests.
///
/// **The refusal here is the reader-row one**: a note on an edition key the work
/// no longer holds and the target does, whose files are not the ones the note is
/// on. `taiyaku-serve`'s `notes` module keeps such a note through later writes,
/// and `note.edition` is plain `TEXT` with no foreign key to `edition(key)`, so
/// without the guard the `DELETE FROM work` would take it.
///
/// The message travelling out in `DeriveReport::unfoldable` is the other half:
/// a count tells an operator that something was refused and not which work to
/// go and look at.
#[test]
fn deriving_leaves_a_work_standing_when_the_fold_is_refused_and_names_it() {
    let tree = crate::tests::tempdir("derive-fold-refused");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);

    // The note names a key this work had before, which `notes.rs` promises it
    // may, and which the fold rule gives the target's edition.
    seed_notes(
        &conn,
        colour,
        1,
        "full-color",
        &["01JEXAMPLE0000000000000001"],
    );

    write_the_fold_rule(&conn);

    let second = derive::derive(&conn).expect("second derive");
    assert_eq!(
        (second.emptied_works, second.unfolded_works),
        (0, 1),
        "the fold was refused, so nothing was folded away"
    );
    assert_eq!(second.unfoldable.len(), 1, "{:?}", second.unfoldable);
    let why = &second.unfoldable[0];
    assert!(
        why.contains(&format!("work {colour} carries 1 reader row"))
            && why.contains("`full-color` (1 note)"),
        "the refusal must name the work to look at and the key stranded on it: {why}"
    );

    let works: i64 = conn
        .query_row("SELECT count(*) FROM work", [], |r| r.get(0))
        .expect("count");
    assert_eq!(works, 2, "both works still stand, visibly duplicated");
    let (note_work, note_edition): (i64, String) = conn
        .query_row("SELECT work_id, edition FROM note", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("the note");
    assert_eq!(
        (note_work, note_edition.as_str()),
        (colour, "full-color"),
        "and the note nobody could map is exactly where the reader left it"
    );
}

/// **O80: a title-only edit must not claim the volume and series derivation
/// computed.**
///
/// `librarydoc::of` projects `title_hand` — migration 010 gave title a
/// provenance column for exactly this reason. Projecting plain `volume` and
/// `series_id` instead, whatever the last derive wrote, would make the document
/// every save writes claim a *derived* volume as though a person had chosen it.
///
/// `MetadataEditor.tsx` sends `{ title }` unconditionally on Save, and title
/// is the only field the shipped UI edits — so pressing Save, even with no
/// change at all, would be enough, and the state would have no way back: no
/// route can clear a field, because `#[serde(default)] Option<T>` makes an
/// absent key and an explicit `null` identical on the wire.
///
/// This asserts the root cause rather than the symptom: a document describing
/// a work nobody has edited must claim no volume and no series.
#[test]
fn a_title_only_edit_claims_no_volume_and_no_series() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row(
            "SELECT w.id FROM work w JOIN series s ON w.series_id = s.id \
             WHERE s.sort_title = 'Go-Toubun no Hanayome' AND w.volume = 1.0",
            [],
            |r| r.get(0),
        )
        .expect("the volume 1 work");

    let fresh = crate::librarydoc::of(&conn, work_id).expect("projecting");
    assert_eq!(
        fresh.volume, None,
        "a work nobody has edited must project no hand volume — this claimed \
         derivation's own answer, which is what froze it"
    );
    assert!(
        fresh.series.titles.is_empty(),
        "and no hand series: {:?}",
        fresh.series
    );
    assert!(
        fresh.is_empty(),
        "so the whole document is empty, and `hand::save` arms no marker for it"
    );

    // The edit the shipped UI actually performs.
    let mut doc = fresh;
    doc.title = Some("Corrected Title".into());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    crate::hand::save(&conn, work_id).expect("saving");

    let after = crate::librarydoc::of(&conn, work_id).expect("re-projecting");
    assert_eq!(
        after.title.as_deref(),
        Some("Corrected Title"),
        "the title edit is recorded"
    );
    assert_eq!(
        after.volume, None,
        "and it still claims no volume — a title correction withdraws nothing"
    );
}

/// **Where the sweep runs, and the ordering that makes it work.** `derive`
/// already walks every work and already calls `hand::load` per work; the
/// reconciliation runs at the end of the same pass, after `write_roots`.
/// Before that point `member.root_id` is still NULL on a freshly minted work,
/// `path_for`'s `JOIN root` matches nothing, and every work in a new library
/// would report as having no address at all.
///
/// **How this test reaches a rekey.** It reaches the identical rekey
/// `a_repacked_volume_takes_its_document_with_it` exercises through a real
/// archive rewrite, but by corrupting the digest a layer lower instead — see
/// the comment at the `UPDATE scan_entry` below for why that is needed to get
/// past `import::scanned`'s own self-healing. `hand::rename_from` carries
/// the document to its new address before `reconcile` ever sees a gap. A
/// second technique reaching the same rekey is worth keeping alongside the
/// archive-rewrite test: a fix that works for one route to a changed digest
/// and not the other is exactly the shape a single fixture would hide.
#[test]
fn a_rekeyed_digest_takes_its_document_with_it() {
    let dir = archived_volumes();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("add");
    // Migration 012 defaults `keeps_documents` off; this test is about the
    // document surviving a rekey, so it opts in.
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");

    let work_id: i64 = conn
        .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |row| {
            row.get(0)
        })
        .expect("a work was derived");

    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    crate::hand::save(&conn, work_id).expect("saving");

    // The volume's bytes change under it: a repack. `digest` (in this same
    // module) trusts a non-NULL `scan_entry.sha256` unconditionally rather
    // than re-hashing the file — the laziness the module doc describes — so
    // corrupting `work.content_key` directly would just be undone by
    // `import::scanned`'s own address-based recovery on the very next
    // derive, which resolves this row by `(series_id, volume)` and writes
    // its freshly (and, since the file is untouched, identically) computed
    // key straight back — self-healing before `reconcile` ever runs.
    // Corrupting the digest a level lower reaches past that recovery: the
    // second derive computes a genuinely different `content_key` from it,
    // the row is rekeyed to that new value, and the document saved under the
    // old one is addressed by nothing.
    let member_path: String = conn
        .query_row(
            "SELECT member.path FROM member
               JOIN edition ON edition.id = member.edition_id
              WHERE edition.work_id = ?1",
            [work_id],
            |row| row.get(0),
        )
        .expect("the work's one member");
    let rel_path = member_path
        .strip_prefix(&format!("{}/", dir.path().to_string_lossy()))
        .expect("the member sits under the root")
        .to_string();
    conn.execute(
        "UPDATE scan_entry SET sha256 = 'moved' WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root.id, rel_path],
    )
    .expect("rekeying");

    let report = derive::derive(&conn).expect("second derive");

    assert_eq!(report.rekeyed, 1, "the work followed its files: {report:?}");
    assert_eq!(
        report.orphan_documents.len(),
        0,
        "rename_from carried the document to its new address, rather \
         than leaving it stranded under the old key: {report:?}"
    );

    let path = crate::hand::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    assert!(
        path.is_file(),
        "the document is at the new address: {}",
        path.display()
    );
}

/// Make the `UPDATE work` that `write_work` runs after the rename refuse,
/// for work `work_id` alone — a failure late in the work, past every write
/// the import and `write_roots` made.
fn refuse_the_series_update(conn: &Connection, work_id: i64) {
    conn.execute_batch(&format!(
        "CREATE TEMP TRIGGER refuse_the_series_update
           BEFORE UPDATE OF series_id, volume ON work WHEN OLD.id = {work_id}
         BEGIN SELECT RAISE(ABORT, 'refused by the test'); END;"
    ))
    .expect("installing the refusal");
}

/// **O210: a work that fails part-way leaves none of its rows behind.**
/// `write_work` commits once, at the end, so a refusal after `write_roots`
/// rolls back what `write_roots` wrote along with the rest.
#[test]
fn a_work_that_fails_part_way_leaves_none_of_its_rows_behind() {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    let work_id: i64 = conn
        .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |r| r.get(0))
        .expect("a work was derived");
    conn.execute(
        "UPDATE member SET root_id = NULL
          WHERE edition_id IN (SELECT id FROM edition WHERE work_id = ?1)",
        [work_id],
    )
    .expect("clearing the roots write_roots puts back");
    refuse_the_series_update(&conn, work_id);

    let refused = derive::derive(&conn).expect_err("the refusal fails the derive");

    assert!(refused.contains("refused by the test"), "{refused}");
    let roots: Vec<Option<i64>> = conn
        .prepare(
            "SELECT m.root_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1",
        )
        .expect("prepare")
        .query_map([work_id], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("collect");
    assert_eq!(
        roots,
        vec![None],
        "write_roots ran before the refusal, and its write went back with the work"
    );
}

/// **O210: a rekeyed work commits before its document moves.** The rename
/// must follow rows that are committed, so `write_work` commits a rekeyed
/// work's import and `write_roots` first, renames, and writes the rest in a
/// second scope. A refusal in that second scope then leaves the document at
/// the address the committed key gives it. Renamed inside the one scope, the
/// refusal would roll the key back and leave the document under a key the
/// database never kept — the strand `rename_from` exists to prevent.
#[test]
fn a_rekeyed_works_document_follows_only_a_committed_key() {
    let dir = archived_volumes();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("add");
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    let work_id: i64 = conn
        .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |r| r.get(0))
        .expect("a work was derived");
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    crate::hand::save(&conn, work_id).expect("saving");
    let key_before: String = conn
        .query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("the key the document was saved under");
    // The rekey `a_rekeyed_digest_takes_its_document_with_it` makes, by the
    // same route: a digest the next derive trusts without re-hashing.
    conn.execute(
        "UPDATE scan_entry SET sha256 = 'moved'
          WHERE rel_path = (SELECT substr(m.path, length(r.path) + 2)
                              FROM member m
                              JOIN edition e ON e.id = m.edition_id
                              JOIN root r ON r.id = m.root_id
                             WHERE e.work_id = ?1)",
        [work_id],
    )
    .expect("rekeying");
    refuse_the_series_update(&conn, work_id);

    derive::derive(&conn).expect_err("the refusal fails the derive");

    let path = crate::hand::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    assert!(
        path.is_file(),
        "the document is at the address the committed key gives: {}",
        path.display()
    );
    let key_after: String = conn
        .query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("the work is still there");
    assert_ne!(
        key_after, key_before,
        "the rekey was committed, so the document moved"
    );
}

/// **The reason the `hand::reconcile` loop sits last** — after the fold, not
/// merely after `write_roots`.
///
/// `migrated_document.work_id` is `ON DELETE CASCADE`, and `fold::absorb`'s own
/// `DELETE FROM work` takes that cascade. The moment `colour` below is folded
/// away, its `migrated_document` row goes with it — so `hand::reconcile`'s
/// `owed` query, which reads that table, stops naming `colour` at all. Its
/// `.library.json` file is untouched by the fold (nothing in `fold::absorb`
/// deletes a file), so it is still sitting on disk, and it is now a document
/// that nothing in the library addresses: exactly [`crate::hand::Orphan`].
///
/// **Reconciling before the fold would miss it.** Moved earlier, the loop
/// would run while `colour` still has its row, so its address is still in
/// `expected`, the file is still `present`, the two match, and nothing is
/// reported — the orphan surfaces only on some *later* pass, after something
/// else disturbs the work it was folded into.
#[test]
fn folding_a_work_away_orphans_its_hand_document_on_the_same_pass() {
    let tree = crate::tests::tempdir("derive-fold-orphans-hand-document");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);

    // A hand correction on the work about to be folded away — through
    // `librarydoc::apply` + `hand::save`, the real route, not a row inserted
    // by hand: `a_rekeyed_digest_takes_its_document_with_it`'s own choice,
    // for the same reason.
    let mut doc = crate::librarydoc::of(&conn, colour).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, colour, &doc).expect("applying");
    let saved = crate::hand::save(&conn, colour).expect("saving");
    assert!(
        saved.persisted,
        "the document has to actually be on disk for the fold to strand it: {saved:?}"
    );

    write_the_fold_rule(&conn);

    let second = derive::derive(&conn).expect("second derive");
    assert_eq!(
        second.emptied_works, 1,
        "the fixture only means something if the colour work is actually \
         folded away on this pass: {second:?}"
    );
    assert_eq!(
        second.orphan_documents.len(),
        1,
        "the folded work's document must be reported orphaned on the very \
         pass that folded it, not a later one: {second:?}"
    );
    assert_eq!(
        second.orphan_documents[0].title.as_deref(),
        Some("Hand Set"),
        "naming the folded-away work's own document"
    );

    // Exactly one work survives the fold — `colour` is gone, and it was the
    // only other one the fixture ever had — so this is the same target
    // `fold::absorb` folded into, read back the same way a person would:
    // by querying the row rather than trusting a value threaded through the
    // test's own setup.
    let (target_slug, target_title): (String, String) = conn
        .query_row("SELECT slug, title FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("exactly one work remains once the fold has run");
    assert_eq!(
        target_title, "Hand Set",
        "the target carries the folded work's hand title"
    );
    let absorbed = second.orphan_documents[0].absorbed_into.as_ref().expect(
        "a document stranded by a fold must name the work that absorbed \
             it, not merely that it is now orphaned",
    );
    assert_eq!(
        (absorbed.slug.as_str(), absorbed.title.as_str()),
        (target_slug.as_str(), target_title.as_str()),
        "the orphan must point at the work the fold actually moved the \
         reader's material onto, not merely at *some* work"
    );
}

/// A hand title through `librarydoc::apply`, the route a person's edit takes.
fn set_hand_title(conn: &Connection, work_id: i64, title: Option<&str>) {
    let mut doc = crate::librarydoc::of(conn, work_id).expect("projecting");
    doc.title = title.map(str::to_string);
    crate::librarydoc::apply(conn, work_id, &doc).expect("applying");
}

/// **The derive's own fold carries a hand title, and is refused while the two
/// works hold different ones** — `fold::absorb`'s rule, reached through
/// `derive_with`'s `superseded` path over real directories.
///
/// The second derive writes the target's document after the carry, which is
/// what keeps the carried title through a rebuild from the files alone.
#[test]
fn a_derives_fold_carries_a_hand_title_and_is_refused_while_the_two_works_differ() {
    let tree = crate::tests::tempdir("derive-fold-carries-hand-title");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);
    let base: i64 = conn
        .query_row("SELECT id FROM work WHERE id <> ?1", [colour], |r| r.get(0))
        .expect("the base work");
    set_hand_title(&conn, colour, Some("Colour By Hand"));
    crate::hand::save(&conn, colour).expect("saving the colour work's document");
    set_hand_title(&conn, base, Some("Base By Hand"));
    write_the_fold_rule(&conn);

    let refused = derive::derive(&conn).expect("the refusing derive");
    assert_eq!(
        (refused.emptied_works, refused.unfolded_works),
        (0, 1),
        "{refused:?}"
    );
    assert!(
        refused.unfoldable.len() == 1
            && refused.unfoldable[0].contains("`Colour By Hand`")
            && refused.unfoldable[0].contains("`Base By Hand`"),
        "the refusal names both titles: {:?}",
        refused.unfoldable
    );
    let titles: Vec<(i64, String)> = conn
        .prepare("SELECT id, title FROM work ORDER BY id")
        .expect("preparing")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("reading the works")
        .collect::<rusqlite::Result<_>>()
        .expect("reading a work");
    let mut expected = vec![
        (base, "Base By Hand".to_string()),
        (colour, "Colour By Hand".to_string()),
    ];
    expected.sort();
    assert_eq!(
        titles, expected,
        "both works stand, each with its own title"
    );

    set_hand_title(&conn, base, None);
    let folded = derive::derive(&conn).expect("the folding derive");
    assert_eq!(
        (folded.emptied_works, folded.unfolded_works),
        (1, 0),
        "{folded:?}"
    );
    let (title_hand, title): (Option<String>, String) = conn
        .query_row(
            "SELECT title_hand, title FROM work WHERE id = ?1",
            [base],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the target");
    assert_eq!(
        (title_hand.as_deref(), title.as_str()),
        (Some("Colour By Hand"), "Colour By Hand"),
        "the target carries the folded work's title"
    );
    let path = crate::hand::path_for(&conn, base)
        .expect("addressing")
        .expect("a rooted work has an address");
    let written = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("the target's document at {}: {e}", path.display()));
    assert_eq!(
        crate::librarydoc::LibraryDoc::from_json(&written)
            .expect("parsing the target's document")
            .title
            .as_deref(),
        Some("Colour By Hand"),
        "the target's own document holds the carried title"
    );
}

/// The colour work holds a saved hand volume and the base work a saved hand
/// title, each in its own document, and the fold rule is written. Returns the
/// base work's id and its document's address.
///
/// **The volume is the folded work's, not the target's.** A hand volume on the
/// base would move it off the group's address, and the derive would then
/// reconcile the group onto the colour work and fold the base away instead.
fn a_volume_to_carry_onto_a_documented_target(
    tree: &crate::tests::TempDir,
    conn: &Connection,
) -> (i64, std::path::PathBuf) {
    let colour = two_works_before_the_fold(tree, conn);
    let base: i64 = conn
        .query_row("SELECT id FROM work WHERE id <> ?1", [colour], |r| r.get(0))
        .expect("the base work");
    let mut doc = crate::librarydoc::of(conn, colour).expect("projecting");
    doc.volume = Some(4.5);
    crate::librarydoc::apply(conn, colour, &doc).expect("applying");
    crate::hand::save(conn, colour).expect("saving the colour work's document");
    set_hand_title(conn, base, Some("Base By Hand"));
    let saved = crate::hand::save(conn, base).expect("saving the base work's document");
    assert!(
        saved.persisted,
        "the base work's own document is on disk: {saved:?}"
    );
    write_the_fold_rule(conn);
    let path = crate::hand::path_for(conn, base)
        .expect("addressing")
        .expect("a rooted work has an address");
    (base, path)
}

/// **A carried value reaches a target document that already held another
/// field.** `hand::reconcile` writes only a missing document and reports one
/// that disagrees with the rows as stale, so without the derive's own save the
/// file would lack the volume and a rebuild from the files would lose it.
#[test]
fn a_carry_onto_a_target_with_its_own_document_rewrites_that_document() {
    let tree = crate::tests::tempdir("derive-fold-carry-rewrites-document");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, path) = a_volume_to_carry_onto_a_documented_target(&tree, &conn);

    let report = derive::derive(&conn).expect("the folding derive");

    assert_eq!(
        (report.emptied_works, report.unfolded_works),
        (1, 0),
        "{report:?}"
    );
    let on_disk = crate::librarydoc::LibraryDoc::from_json(
        &std::fs::read_to_string(&path).expect("the target's document"),
    )
    .expect("parsing the target's document");
    assert_eq!(
        (on_disk.title.as_deref(), on_disk.volume),
        (Some("Base By Hand"), Some(4.5)),
        "the target's document holds its own title and the carried volume"
    );
    assert!(
        report.stale_documents.is_empty(),
        "nothing is stale: {:?}",
        report.stale_documents
    );
}

/// **Under `Documents::Skip` the carry writes no file.** The rows carry the
/// volume; every file under the root is byte-identical.
#[test]
fn a_carry_under_documents_skip_writes_no_document() {
    let tree = crate::tests::tempdir("derive-fold-carry-skip-writes-nothing");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (base, _) = a_volume_to_carry_onto_a_documented_target(&tree, &conn);
    let before = crate::tests::tree_snapshot(tree.path());

    let report = derive::derive_with(&conn, derive::Documents::Skip).expect("the folding derive");

    assert_eq!(
        (report.emptied_works, report.unfolded_works),
        (1, 0),
        "{report:?}"
    );
    let volume_hand: Option<f64> = conn
        .query_row("SELECT volume_hand FROM work WHERE id = ?1", [base], |r| {
            r.get(0)
        })
        .expect("the target");
    assert_eq!(volume_hand, Some(4.5), "the rows carry it");
    assert_eq!(
        crate::tests::tree_snapshot(tree.path()),
        before,
        "no file under the root changed"
    );
}

/// **A fold onto a target whose document this pass could not read or apply is
/// refused**, and the file stays as the person left it. The clash check reads
/// rows and cannot see what that document holds, and a fold that carries a
/// value would arm the target, so the fixed file would never be read back.
/// Left standing with its marker unrecorded, the target's fixed file is read
/// on the next scan, and that scan folds. Both of the read-back's failures: a
/// file that does not parse, and one that parses and names an edition the
/// target lacks.
#[test]
fn a_fold_onto_a_target_whose_document_did_not_read_waits_for_the_fixed_file() {
    use rusqlite::OptionalExtension as _;

    let unparseable = |_: &Connection, _: i64| "{ not a library document".to_string();
    let unappliable = |conn: &Connection, base: i64| {
        let mut doc = crate::librarydoc::of(conn, base).expect("projecting");
        doc.editions.insert(
            "nonexistent-edition".to_string(),
            crate::librarydoc::EditionMeta::default(),
        );
        doc.to_json()
    };
    type Document = fn(&Connection, i64) -> String;
    let cases: [(&str, Document); 2] = [
        ("does not parse", unparseable),
        ("does not apply", unappliable),
    ];
    for (case, document) in cases {
        let tree = crate::tests::tempdir("derive-fold-onto-unread-target");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let colour = two_works_before_the_fold(&tree, &conn);
        let base: i64 = conn
            .query_row("SELECT id FROM work WHERE id <> ?1", [colour], |r| r.get(0))
            .expect("the base work");
        set_hand_title(&conn, colour, Some("Colour By Hand"));
        crate::hand::save(&conn, colour).expect("saving the colour work's document");
        let path = crate::hand::path_for(&conn, base)
            .expect("addressing")
            .expect("a rooted work has an address");
        let text = document(&conn, base);
        std::fs::create_dir_all(path.parent().expect("an address has a directory"))
            .expect("the documents directory");
        std::fs::write(&path, &text).expect("the target's document");
        write_the_fold_rule(&conn);

        let refused = derive::derive(&conn).expect("the refusing derive");

        assert_eq!(
            (refused.emptied_works, refused.unfolded_works),
            (0, 1),
            "{case}: {refused:?}"
        );
        let shown = path.display().to_string();
        for named in [
            format!("work {colour}"),
            format!("work {base}"),
            shown.clone(),
            "nothing was moved and nothing was deleted".to_string(),
        ] {
            assert!(
                refused.unfoldable.len() == 1 && refused.unfoldable[0].contains(&named),
                "{case}: the refusal names {named:?}: {:?}",
                refused.unfoldable
            );
        }
        assert!(
            refused
                .unreadable_hand
                .iter()
                .any(|why| why.starts_with(&shown)),
            "{case}: the pass reports it unreadable: {:?}",
            refused.unreadable_hand
        );
        assert_eq!(
            std::fs::read_to_string(&path).expect("the target's document"),
            text,
            "{case}: the document is as the person left it"
        );
        let standing: i64 = conn
            .query_row(
                "SELECT count(*) FROM work WHERE id IN (?1, ?2)",
                [colour, base],
                |r| r.get(0),
            )
            .expect("counting the two works");
        assert_eq!(standing, 2, "{case}: both works stand");
        let marker: Option<i64> = conn
            .query_row(
                "SELECT absorbed FROM migrated_document WHERE work_id = ?1 AND document = 'library'",
                [base],
                |r| r.get(0),
            )
            .optional()
            .expect("reading the target's marker");
        assert_eq!(marker, None, "{case}: the target's marker is unrecorded");

        let mut fixed = crate::librarydoc::of(&conn, base).expect("projecting");
        fixed.tags = vec!["Fixed By Hand".to_string()];
        std::fs::write(&path, fixed.to_json()).expect("the fixed document");
        let folded = derive::derive(&conn).expect("the folding derive");

        assert_eq!(
            (folded.emptied_works, folded.unfolded_works),
            (1, 0),
            "{case}: {folded:?}"
        );
        let on_disk = crate::librarydoc::LibraryDoc::from_json(
            &std::fs::read_to_string(&path).expect("the target's document"),
        )
        .expect("parsing the target's document");
        assert_eq!(
            (on_disk.tags, on_disk.title.as_deref()),
            (vec!["Fixed By Hand".to_string()], Some("Colour By Hand")),
            "{case}: the fixed file was read, and the fold then carried the title"
        );
    }
}

/// **The save follows the carry, not the folded work's marker.** A hand title
/// set in the rows alone leaves the colour work unarmed, so `absorb` arms
/// nothing, and the target's document is still written.
#[test]
fn a_carry_from_an_unarmed_work_still_writes_the_targets_document() {
    let tree = crate::tests::tempdir("derive-fold-carry-from-unarmed");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);
    let base: i64 = conn
        .query_row("SELECT id FROM work WHERE id <> ?1", [colour], |r| r.get(0))
        .expect("the base work");
    set_hand_title(&conn, colour, Some("Colour By Hand"));
    write_the_fold_rule(&conn);

    let report = derive::derive(&conn).expect("the folding derive");

    assert_eq!(
        (report.emptied_works, report.unfolded_works),
        (1, 0),
        "{report:?}"
    );
    let path = crate::hand::path_for(&conn, base)
        .expect("addressing")
        .expect("a rooted work has an address");
    let on_disk = crate::librarydoc::LibraryDoc::from_json(
        &std::fs::read_to_string(&path).expect("the target's document"),
    )
    .expect("parsing the target's document");
    assert_eq!(on_disk.title.as_deref(), Some("Colour By Hand"));
}

/// **A fold that carries nothing writes nothing.** The target's own hand
/// title lives in the rows alone; making it durable is not this fold's to do,
/// so its address stays empty.
#[test]
fn a_fold_that_carries_nothing_writes_no_document_for_its_target() {
    let tree = crate::tests::tempdir("derive-fold-carries-nothing");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);
    let base: i64 = conn
        .query_row("SELECT id FROM work WHERE id <> ?1", [colour], |r| r.get(0))
        .expect("the base work");
    set_hand_title(&conn, base, Some("Base By Hand"));
    write_the_fold_rule(&conn);

    let report = derive::derive(&conn).expect("the folding derive");

    assert_eq!(
        (report.emptied_works, report.unfolded_works),
        (1, 0),
        "{report:?}"
    );
    let path = crate::hand::path_for(&conn, base)
        .expect("addressing")
        .expect("a rooted work has an address");
    assert!(!path.exists(), "no document at {}", path.display());
}

/// **`report.repaired_documents += found.repaired` accumulates once per root
/// inside the reconcile loop above.** `-=` starting from `0` would underflow,
/// and `*=` starting from `0` would pin the field at `0` forever, since zero
/// times anything is zero. Only a genuine `+=` gets right two roots each
/// needing their own document repaired on the same pass, which is what this
/// test builds.
///
/// **The gap is opened by deleting the settled `.library.json` file
/// directly, not by rekeying.** `a_rekeyed_digest_takes_its_document_with_it`'s
/// own comment records why a rekey does not open a gap through a real
/// derive at all: `rename_from` carries the document to its new
/// address in the same pass, before `reconcile` ever sees anything missing.
/// Deleting the file after it has settled — the same move
/// `preview::tests::a_preview_leaves_the_library_tree_byte_identical` uses,
/// credited there to `hand/tests.rs`'s `a_gap_is_written_on_the_next_pass` —
/// is what actually reopens the gap `reconcile`'s repair exists to close.
#[test]
fn repaired_documents_accumulates_across_every_root_that_needed_one() {
    let dir = crate::tests::tempdir("derive-repaired-documents-two-roots");
    let root_a_dir = dir.path().join("root-a");
    write_archive(&root_a_dir.join("Alpha").join("Alpha - v01.cbz"), 3);
    let root_b_dir = dir.path().join("root-b");
    write_archive(&root_b_dir.join("Beta").join("Beta - v01.cbz"), 3);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scan::add_root(&conn, &root_a_dir).expect("adding root a");
    scan::scan_root(&conn, &root_a).expect("scanning root a");
    let root_b = scan::add_root(&conn, &root_b_dir).expect("adding root b");
    scan::scan_root(&conn, &root_b).expect("scanning root b");
    conn.execute("UPDATE root SET keeps_documents = 1", [])
        .expect("opting both roots into hand documents");
    derive::derive(&conn).expect("the first derive");

    let work_ids: Vec<i64> = {
        let mut stmt = conn
            .prepare("SELECT id FROM work ORDER BY id")
            .expect("preparing the work id query");
        stmt.query_map([], |r| r.get(0))
            .expect("querying the work ids")
            .collect::<Result<_, _>>()
            .expect("reading the work ids")
    };
    assert_eq!(
        work_ids.len(),
        2,
        "one work per root — the fixture this test's own reasoning depends on"
    );

    let mut addresses = Vec::new();
    for &work_id in &work_ids {
        let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
        doc.title = Some(format!("Hand Set {work_id}"));
        crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
        crate::hand::save(&conn, work_id).expect("saving");
        addresses.push(
            crate::hand::path_for(&conn, work_id)
                .expect("addressing")
                .expect("a rooted work has an address"),
        );
    }
    // Settles both documents and arms `migrated_document`'s marker for each
    // — `crate::tests::library_with_a_kept_document`'s own second-derive
    // step, over two roots instead of one.
    derive::derive(&conn).expect("settling derive");

    for address in &addresses {
        assert!(
            address.is_file(),
            "the document must be on disk before the gap is opened: {address:?}"
        );
        std::fs::remove_file(address).expect("reopening the gap on purpose");
    }

    let report = derive::derive(&conn).expect("the gap-repair derive");
    assert_eq!(
        report.repaired_documents, 2,
        "both roots' own gaps must be counted, not just the first root's, and not left at 0 or \
         negative: {report:?}"
    );
}

/// **Two orphans in one pass, only one of which came from a fold.** With a
/// single orphan and a single `absorbed_into` entry, a correlation keyed on the
/// orphan's own path (`absorbed_into.get(&orphan.path)`) and one that just
/// grabs *an* entry (`absorbed_into.values().next().cloned()`) read
/// identically: there is only one path and only one value, so either
/// implementation hands the one orphan the one entry. This fixture forces them
/// apart by adding a second orphan that no fold ever touched — a document
/// planted directly under the root's `.taiyaku`, naming no work this library
/// has ever held, never reachable through `superseded` at all (a real rekey
/// does not do it: see `a_rekeyed_digest_takes_its_document_with_it`, where
/// `rename_from` carries the document to its new address before
/// `reconcile` ever sees a gap). Under the keyed lookup the planted orphan's
/// path is not in the map, so it reads `None`; under `.values().next()` it
/// would be handed colour's entry anyway, because a one-entry map hands out the
/// same value regardless of which orphan is asking.
#[test]
fn two_orphans_in_one_pass_only_one_from_a_fold() {
    let tree = crate::tests::tempdir("derive-two-orphans-one-fold");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);

    // colour's own hand document — the one the fold below is about to
    // strand.
    let mut doc = crate::librarydoc::of(&conn, colour).expect("projecting");
    doc.title = Some("Colour's Own Title".to_string());
    crate::librarydoc::apply(&conn, colour, &doc).expect("applying");
    let saved = crate::hand::save(&conn, colour).expect("saving");
    assert!(
        saved.persisted,
        "the document has to actually be on disk for the fold to strand it: {saved:?}"
    );

    // A second document, planted directly under the same root's `.taiyaku`,
    // addressing no work this library has ever derived — stranded from the
    // moment it is written, never through a fold or a rekey.
    let taiyaku_dir = tree.path().join(".taiyaku");
    std::fs::create_dir_all(&taiyaku_dir).expect("creating .taiyaku");
    std::fs::write(
        taiyaku_dir.join("never-addressed.library.json"),
        br#"{"taiyaku_library":1,"updated":"x","title":"Stranded From The Start"}"#,
    )
    .expect("planting an unaddressed document");

    write_the_fold_rule(&conn);

    let second = derive::derive(&conn).expect("second derive");
    assert_eq!(
        second.emptied_works, 1,
        "only colour folds away; the planted document names no work at all: {second:?}"
    );
    assert_eq!(
        second.orphan_documents.len(),
        2,
        "colour's document orphaned by the fold, and the planted one that \
         was never addressed to begin with: {second:?}"
    );

    let folded = second
        .orphan_documents
        .iter()
        .find(|o| o.title.as_deref() == Some("Colour's Own Title"))
        .expect("colour's own orphan");
    let planted = second
        .orphan_documents
        .iter()
        .find(|o| o.title.as_deref() == Some("Stranded From The Start"))
        .expect("the planted orphan");

    // Exactly one work survives the fold — `colour` is gone, and the fixture
    // never had a third work — so this is the same target `fold::absorb`
    // folded into, read back rather than trusted through the test's own
    // setup.
    let (target_slug, target_title): (String, String) = conn
        .query_row("SELECT slug, title FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("exactly one work remains once the fold has run");
    let absorbed = folded
        .absorbed_into
        .as_ref()
        .expect("a document stranded by a fold must name the work that absorbed it");
    assert_eq!(
        (absorbed.slug.as_str(), absorbed.title.as_str()),
        (target_slug.as_str(), target_title.as_str()),
        "the orphan must point at the actual fold target, not merely *some* work"
    );

    assert!(
        planted.absorbed_into.is_none(),
        "nothing ever folded the planted document's non-existent work into \
         anything — this must stay `None` rather than borrowing colour's \
         own entry out of `absorbed_into`: {planted:?}"
    );
}

/// **Store spec §4.4 stated as a test:** *losing the database costs a rescan,
/// not the organisational work.*
///
/// A second, empty database over the **same root** is what a lost database
/// actually means. Nothing here shares a connection with the first.
#[test]
fn a_correction_survives_losing_the_database() {
    let dir = archived_volumes();
    correct_the_first_work(&dir);

    // The database is gone. Only the root remains — which is what losing it
    // actually means.
    assert_eq!(
        title_after_rebuilding(&dir),
        "Hand Set",
        "one rescan restores the correction — the whole point of writing the \
         document into the library rather than only into the database"
    );
}

/// **O81, prevented.** Repacking an archive moves the work's `content_key`;
/// the document must follow, because after this pass commits the old key is
/// gone from the database and the file is unattributable except by a person
/// opening it.
#[test]
fn a_repacked_volume_takes_its_document_with_it() {
    let dir = archived_volumes();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("add");
    // Migration 012 defaults `keeps_documents` off; this test is about the
    // document following a repack, so it opts in.
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("deriving");

    let work_id: i64 = conn
        .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |row| {
            row.get(0)
        })
        .expect("a work was derived");
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    crate::hand::save(&conn, work_id).expect("saving");

    // **One page added.** `write_archive` is deterministic and each page's
    // bytes name the archive holding them, so rewriting v01 with four pages
    // instead of three changes the member digest, and with it the work's
    // `content_key`. v02 already holds four pages and does not collide,
    // because the label differs — `write_archive`'s own comment says why it
    // is built that way.
    write_archive(
        &dir.path().join("Series").join("v01").join("Series v01.cbz"),
        4,
    );

    scan::scan_root(&conn, &root).expect("rescanning");
    let report = derive::derive(&conn).expect("rederiving");

    assert_eq!(report.rekeyed, 1, "the work followed its files: {report:?}");
    assert_eq!(
        report.orphan_documents.len(),
        0,
        "and its document followed the work: {report:?}"
    );

    let path = crate::hand::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    assert!(
        path.is_file(),
        "the document is at the new address: {}",
        path.display()
    );
}

/// **A page gained while a database is watching**, which is the transition
/// `rename_from` exists to carry the document across. A baseline that
/// never moves the `content_key` does not reach it.
///
/// **The `orphan_documents` assertion inside the scope block is the one that
/// actually tests `rename_from`; the title assertion at the end does
/// not.** Delete the rename and this test would still pass at the end:
/// `hand::reconcile`'s gap repair re-projects the surviving `work` row and
/// writes a fresh document at the new address on the very next derive, so
/// the title comes back regardless. The final assertion is kept anyway
/// because it documents the end-to-end promise — store spec §4.4 — that
/// this whole feature exists to keep; `orphan_documents == 0` is what
/// actually goes red if the rename is removed.
#[test]
fn a_correction_survives_a_page_being_added_and_then_losing_the_database() {
    let dir = archived_volumes();
    let v01 = dir.path().join("Series").join("v01").join("Series v01.cbz");

    {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scan::add_root(&conn, dir.path()).expect("add");
        // Migration 012 defaults `keeps_documents` off; this test is about
        // the document surviving a rekey and then losing the database, so it
        // opts in.
        conn.execute(
            "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
            [root.id],
        )
        .expect("the fixture keeps documents");
        scan::scan_root(&conn, &root).expect("scan");
        derive::derive(&conn).expect("deriving");

        let work_id: i64 = conn
            .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |row| {
                row.get(0)
            })
            .expect("a work was derived");
        let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
        doc.title = Some("Hand Set".to_string());
        crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
        crate::hand::save(&conn, work_id).expect("saving");

        // **One page added, and a scan that sees it.** The document moves
        // between the old and new addresses on the `derive` call below —
        // from `derive::write_work`, after `write_roots`, per that call
        // site's own comment — or it never moves at all.
        write_archive(&v01, 4);
        scan::scan_root(&conn, &root).expect("rescanning");
        let report = derive::derive(&conn).expect("rederiving");
        assert_eq!(report.rekeyed, 1, "the work followed its files: {report:?}");
        assert_eq!(
            report.orphan_documents.len(),
            0,
            "and its document followed the work: {report:?}"
        );
    }

    // Only now is the database gone, and only the root remains.
    assert_eq!(
        title_after_rebuilding(&dir),
        "Hand Set",
        "the document was carried to the new address while a scan could still \
         see both, so one rescan restores the correction — store spec §4.4"
    );
}

/// Scan `dir` into a fresh database, hand-set the first work's title to
/// `Hand Set`, save the document beside the archives, and drop the database.
/// What is left on disk is a library and its documents, and nothing else.
fn correct_the_first_work(dir: &crate::tests::TempDir) {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("add");
    // Migration 012 defaults `keeps_documents` off; this fixture's whole
    // point is a document that survives losing the database, so it opts in.
    conn.execute(
        "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
        [root.id],
    )
    .expect("the fixture keeps documents");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("deriving");

    let work_id: i64 = conn
        .query_row("SELECT id FROM work ORDER BY id LIMIT 1", [], |row| {
            row.get(0)
        })
        .expect("a work was derived");
    let mut doc = crate::librarydoc::of(&conn, work_id).expect("projecting");
    doc.title = Some("Hand Set".to_string());
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applying");
    let saved = crate::hand::save(&conn, work_id).expect("saving");
    assert!(saved.persisted, "the document reached the disk: {saved:?}");
}

/// Build a second, empty database over the same root and answer what the
/// first work's title is once the scan and derive have run.
fn title_after_rebuilding(dir: &crate::tests::TempDir) -> String {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("add");
    scan::scan_root(&conn, &root).expect("rescanning");
    derive::derive(&conn).expect("rederiving");
    conn.query_row("SELECT title FROM work ORDER BY id LIMIT 1", [], |row| {
        row.get(0)
    })
    .expect("the work came back")
}

/// A preview derivation must not rename, write or delete anything under
/// `<root>/.taiyaku/`. A rekey's `hand::rename_from` runs whatever the root
/// keeps — a rekey stranding a document is the defect it exists to prevent —
/// so without a documents policy a rule preview would rename files in
/// someone's library and the database rollback would not undo it.
#[test]
fn skipping_documents_leaves_the_library_tree_byte_identical() {
    let fixture = crate::tests::library_with_a_kept_document();
    let conn = fixture.conn();

    // Move the work's content_key: repack the archive so a rekey is what the
    // next derivation sees. Taken after the repack and rescan, not before:
    // `before` pins what `derive_with` itself must not disturb, and the
    // repack — a setup step standing in for a scan that already ran — has
    // already changed the archive's bytes by this point on purpose.
    crate::tests::add_a_page(&fixture, "Series - v01.cbz");
    crate::scan::scan_root(&conn, &crate::scan::roots(&conn).unwrap()[0]).unwrap();
    let before = crate::tests::tree_snapshot(fixture.root_path());

    crate::derive::derive_with(&conn, crate::derive::Documents::Skip).unwrap();

    assert_eq!(
        crate::tests::tree_snapshot(fixture.root_path()),
        before,
        "a Skip derivation wrote, renamed or removed a file under the root"
    );
}

/// A plain `derive` reconciles documents, which is the default policy.
///
/// **Location on disk, not the report's own counters, is what has to pin the
/// delegation.** `report.rekeyed` increments before either policy's guard
/// runs, so it is identical whichever policy `derive` actually calls, and
/// `report.orphan_documents` is populated only inside the reconcile loop —
/// it reads empty both when `rename_from` genuinely carried the
/// document across *and* when a `Skip`-delegating `derive` never populated
/// it at all, because nothing else in this module writes to it. Neither
/// counter tells the two apart. The filesystem does: under a correct
/// `derive` the document ends up at the new `content_key` address and the
/// old one is gone; under a `Skip`-delegating `derive` neither the rename
/// nor the reconcile loop's gap repair runs, so the old-key file is still
/// standing and the new-key file was never written.
#[test]
fn reconciling_documents_is_what_plain_derive_does() {
    let fixture = crate::tests::library_with_a_kept_document();
    let conn = fixture.conn();
    crate::tests::add_a_page(&fixture, "Series - v01.cbz");
    crate::scan::scan_root(&conn, &crate::scan::roots(&conn).unwrap()[0]).unwrap();

    let work_id: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the one work the fixture derived");
    let old_path = crate::hand::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");

    let report = crate::derive::derive(&conn).unwrap();

    assert_eq!(
        report.rekeyed, 1,
        "the repack should have moved content_key"
    );
    assert!(
        report.orphan_documents.is_empty(),
        "rename_from should have carried the document across: {:?}",
        report.orphan_documents
    );

    let new_path = crate::hand::path_for(&conn, work_id)
        .expect("addressing")
        .expect("a rooted work has an address");
    assert_ne!(
        old_path, new_path,
        "the rekey must actually move the address, or the two checks below \
         prove nothing"
    );
    assert!(
        !old_path.is_file(),
        "the old-key document must be gone once a real derive has reconciled \
         it: {}",
        old_path.display()
    );
    assert!(
        new_path.is_file(),
        "the document must stand at the new address: {}",
        new_path.display()
    );
}

/// `write_roots` writes `member.root_id` from a [`super::Group`] built earlier
/// in the same derive pass — and `derive_with` holds no transaction of its
/// own, so under WAL a concurrent [`crate::scan::remove_root`] can commit a
/// root's deletion in the window between that group being built and this
/// write running. The `UPDATE` then names a `root_id` the `root` table no
/// longer holds, and the column's own foreign key refuses it, which
/// unhandled would fail the *whole* derive over a race nobody watching the
/// walk's own `report.error` could see coming.
///
/// **Reproduced deterministically here, not through real threads.** A
/// [`super::Group`] naming a `root_id` the `root` table has *already* lost by
/// the time `write_roots` runs is exactly what that race leaves behind at
/// that `UPDATE` — constructing it by hand after deleting the root pins the
/// recovery without a timing-dependent test that could pass or fail
/// depending on how two threads happen to interleave.
#[test]
fn write_roots_survives_a_root_deleted_after_its_own_group_was_built() {
    let dir = crate::tests::tempdir("derive-write-roots-vanished-root");
    write_pages(&dir.path().join("Series").join("Series - v01"), 2);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adding the root");
    scan::scan_root(&conn, &root).expect("scanning the root");
    derive::derive(&conn).expect("the first derive, which assigns member.root_id for real");

    let work_id: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the fixture's one work");
    let edition_key: String = conn
        .query_row(
            "SELECT key FROM edition WHERE work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("the fixture's one edition");
    let member_root_id: i64 = conn
        .query_row(
            "SELECT m.root_id FROM member m
               JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("the member the first derive assigned a real root to");
    assert_eq!(
        member_root_id, root.id,
        "sanity: the member must carry the root this test is about to delete"
    );

    // The race: `root` is gone — as a concurrent `remove_root` would leave
    // it — while `group`, below, still names its id, exactly as a `Group`
    // built moments before that commit would.
    conn.execute("DELETE FROM root WHERE id = ?1", [root.id])
        .expect("deleting the root out from under the in-flight group");
    let stranded: Option<i64> = conn
        .query_row(
            "SELECT root_id FROM member m JOIN edition e ON e.id = m.edition_id \
             WHERE e.work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("reading the member back");
    assert_eq!(
        stranded, None,
        "sanity: schema/006_member_root.sql's own ON DELETE SET NULL must already have cleared \
         this — the point of this test is what write_roots then does when it tries to write \
         the stale id straight back"
    );

    let mut group = super::Group {
        series: Some("Series".to_string()),
        volume: Some(1.0),
        through: None,
        issue: None,
        reading_place: None,
        no_volume: false,
        entry: false,
        between: None,
        entry_address: None,
        editions: std::collections::BTreeMap::new(),
        shown_by: BTreeMap::new(),
        copy_of: BTreeMap::new(),
        automatic: BTreeMap::new(),
        hub_hint: None,
    };
    group.editions.insert(
        edition_key,
        vec![super::Candidate {
            path: dir
                .path()
                .join("Series")
                .join("Series - v01")
                .join("000.png")
                .to_string_lossy()
                .into_owned(),
            rel_path: "Series/Series - v01/000.png".to_string(),
            root_id: root.id,
            sha256: "0".repeat(64),
            pages: 1,
            format: taiyaku_read::Format::Dir,
            chapter: None,
            place: None,
            layout: None,
            part: None,
            title: None,
            kind: None,
            language: None,
            copies: Vec::new(),
            spares: Vec::new(),
            frozen: false,
            held_by_rule: false,
            series_rule: None,
            volume_hint: None,
            joined_by: None,
            beside: false,
        }],
    );
    let mut report = derive::DeriveReport::default();

    super::write_roots(&conn, work_id, &group, &mut report)
        .expect("a vanished root must not fail write_roots outright");

    assert_eq!(
        report.root_removed_mid_derive, 1,
        "the race must be counted, not merely swallowed"
    );
    let after: Option<i64> = conn
        .query_row(
            "SELECT root_id FROM member m JOIN edition e ON e.id = m.edition_id \
             WHERE e.work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("reading the member back");
    assert_eq!(
        after, None,
        "the member must read no root at all — the same state an ordinary ON DELETE SET NULL \
         already gives every other member of a removed root, not stranded on an id nothing \
         holds"
    );
}

/// **`is_foreign_key_violation`'s narrowness is what makes the recovery
/// above safe, and nothing above tests the narrowness itself.** Widen the
/// guard to match any error at all — `replace match guard
/// is_foreign_key_violation(&e) with true`, or make the function itself
/// always answer `true` — and the test above still passes, because a
/// deleted root really does raise a foreign-key violation and either
/// mutation happens to agree with the real guard on that one case.
///
/// Reached with a `BEFORE UPDATE` trigger rather than another deleted root,
/// so the error `write_roots`'s first `UPDATE` receives is unambiguously
/// *not* a foreign-key violation: the trigger only fires while the root row
/// it names is still live, still referenced, still exactly what
/// `member.root_id`'s own foreign key is satisfied by. A locked database or
/// a malformed statement — the two examples `write_roots`'s own doc comment
/// gives for "propagates unchanged" — could not be staged deterministically, so
/// this stands in for them: some other, non-FK error on that exact statement.
#[test]
fn write_roots_propagates_a_non_foreign_key_error_rather_than_treating_it_as_a_vanished_root() {
    let dir = crate::tests::tempdir("derive-write-roots-non-fk-error");
    write_pages(&dir.path().join("Series").join("Series - v01"), 2);

    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adding the root");
    scan::scan_root(&conn, &root).expect("scanning the root");
    derive::derive(&conn).expect("the first derive, which assigns member.root_id for real");

    let work_id: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the fixture's one work");
    let edition_key: String = conn
        .query_row(
            "SELECT key FROM edition WHERE work_id = ?1",
            [work_id],
            |r| r.get(0),
        )
        .expect("the fixture's one edition");

    // The stand-in store fault: firing only on the exact write write_roots
    // is about to make (root_id set back to the still-live root this member
    // already carries), so there is no ambiguity about why it failed — the
    // root row it names is right there, unremoved.
    conn.execute_batch(&format!(
        "CREATE TRIGGER simulate_store_fault BEFORE UPDATE OF root_id ON member \
         WHEN NEW.root_id = {} \
         BEGIN SELECT RAISE(ABORT, 'not a foreign key violation'); END;",
        root.id
    ))
    .expect("installing the trigger");

    let mut group = super::Group {
        series: Some("Series".to_string()),
        volume: Some(1.0),
        through: None,
        issue: None,
        reading_place: None,
        no_volume: false,
        entry: false,
        between: None,
        entry_address: None,
        editions: std::collections::BTreeMap::new(),
        shown_by: BTreeMap::new(),
        copy_of: BTreeMap::new(),
        automatic: BTreeMap::new(),
        hub_hint: None,
    };
    group.editions.insert(
        edition_key,
        vec![super::Candidate {
            path: dir
                .path()
                .join("Series")
                .join("Series - v01")
                .join("000.png")
                .to_string_lossy()
                .into_owned(),
            rel_path: "Series/Series - v01/000.png".to_string(),
            root_id: root.id,
            sha256: "0".repeat(64),
            pages: 1,
            format: taiyaku_read::Format::Dir,
            chapter: None,
            place: None,
            layout: None,
            part: None,
            title: None,
            kind: None,
            language: None,
            copies: Vec::new(),
            spares: Vec::new(),
            frozen: false,
            held_by_rule: false,
            series_rule: None,
            volume_hint: None,
            joined_by: None,
            beside: false,
        }],
    );
    let mut report = derive::DeriveReport::default();

    let err = super::write_roots(&conn, work_id, &group, &mut report).expect_err(
        "a non-foreign-key error on the same statement must fail the derive, not be \
         swallowed as a vanished root",
    );
    assert!(
        err.contains("not a foreign key violation"),
        "the propagated error must be the store fault itself, not a generic message: {err}"
    );
    assert_eq!(
        report.root_removed_mid_derive, 0,
        "a store fault is not a vanished root and must not be counted as one"
    );
}

/// One `series_title` entry, as `PATCH /api/library/series/{id}` sends it.
fn corrected_title(
    title: &str,
    kind: crate::librarydoc::TitleKind,
    primary: bool,
) -> crate::librarydoc::SeriesTitle {
    crate::librarydoc::SeriesTitle {
        title: title.to_string(),
        kind,
        primary,
    }
}

/// `scan::tests::fixture()` scanned and derived, Go-Toubun's titles replaced
/// with `corrected` through `librarydoc::set_series_titles` — what
/// `PATCH /api/library/series/{id}` calls — and the root scanned and derived
/// again. Answers the library and Go-Toubun's series id from before the
/// correction.
fn rescanned_after_correcting_gotoubun(
    corrected: &[crate::librarydoc::SeriesTitle],
) -> (Library, i64) {
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let series_id = {
        let conn = library.conn();
        let root = scan::add_root(&conn, tree.path()).expect("add");
        scan::scan_root(&conn, &root).expect("scan");
        derive::derive(&conn).expect("first derive");
        let series_id: i64 = conn
            .query_row(
                "SELECT id FROM series WHERE sort_title = 'Go-Toubun no Hanayome'",
                [],
                |r| r.get(0),
            )
            .expect("the scanned series");
        crate::librarydoc::set_series_titles(&conn, series_id, corrected)
            .expect("corrects the titles");
        scan::scan_root(&conn, &root).expect("rescan");
        derive::derive(&conn).expect("second derive");
        series_id
    };
    (library, series_id)
}

/// What a rescan after a title correction must leave: the fixture's two
/// series and no third, both Go-Toubun volumes still on `series_id` and the
/// chapter entry on the chapters directory's series, and exactly `corrected`
/// as Go-Toubun's titles, in the order they were written.
fn assert_the_correction_survived(
    conn: &Connection,
    series_id: i64,
    corrected: &[crate::librarydoc::SeriesTitle],
) {
    let series: Vec<(i64, String)> = conn
        .prepare("SELECT id, sort_title FROM series ORDER BY id")
        .expect("prepare")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("rows");
    assert_eq!(
        series.len(),
        2,
        "Go-Toubun and the chapters directory, and no second Go-Toubun minted \
         under the scanned name: {series:?}"
    );
    let shelved: Vec<Option<i64>> = conn
        .prepare("SELECT series_id FROM work ORDER BY id")
        .expect("prepare")
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("rows");
    let chapters = series.iter().map(|(id, _)| *id).find(|id| *id != series_id);
    assert_eq!(
        shelved,
        vec![Some(series_id), Some(series_id), chapters],
        "both Go-Toubun volumes stay on series {series_id}, and the chapter entry on \
         its own: {series:?}"
    );
    assert_eq!(
        crate::librarydoc::series_titles(conn, series_id).expect("reads the titles"),
        corrected,
        "series {series_id} holds exactly the corrected titles — none dropped, \
         and the scanned text not written back beside them"
    );
}

/// **O114: a correction that replaces the scanned title.** `reconcile_series`
/// finds a series by `sort_title`, so a correction that moved
/// `series.sort_title` with it would leave the next scan finding nothing
/// under the scanned name, and it would mint a second series and move every
/// volume onto it.
#[test]
fn a_rescan_after_a_correction_replacing_the_scanned_title_keeps_the_series() {
    use crate::librarydoc::TitleKind;
    let corrected = [
        corrected_title("Go-Tōbun no Hanayome", TitleKind::Romaji, true),
        corrected_title("五等分の花嫁", TitleKind::Native, false),
    ];
    let (library, series_id) = rescanned_after_correcting_gotoubun(&corrected);
    assert_the_correction_survived(&library.conn(), series_id, &corrected);
}

/// **O114, the scanned text kept and no longer primary.** Adding a native
/// title and making it the primary one keeps the series just the same.
#[test]
fn a_rescan_after_a_correction_making_another_title_primary_keeps_the_series() {
    use crate::librarydoc::TitleKind;
    let corrected = [
        corrected_title("Go-Toubun no Hanayome", TitleKind::Romaji, false),
        corrected_title("五等分の花嫁", TitleKind::Native, true),
    ];
    let (library, series_id) = rescanned_after_correcting_gotoubun(&corrected);
    assert_the_correction_survived(&library.conn(), series_id, &corrected);
}

/// **O114, the scanned text kept as the primary title.** Pinned beside the
/// other two because the title that derivation writes on every pass must land
/// on the row already holding that text rather than beside it.
#[test]
fn a_rescan_after_a_correction_keeping_the_scanned_primary_keeps_the_series() {
    use crate::librarydoc::TitleKind;
    let corrected = [
        corrected_title("Go-Toubun no Hanayome", TitleKind::Romaji, true),
        corrected_title("The Quintessential Quintuplets", TitleKind::English, false),
    ];
    let (library, series_id) = rescanned_after_correcting_gotoubun(&corrected);
    assert_the_correction_survived(&library.conn(), series_id, &corrected);
}

/// **O114, the second writer.** `librarydoc::apply` resolves a document's
/// series by any title text the two share, and is reached by
/// `PATCH /api/library/works/{slug}` and by `derive` reading a hand document
/// back. Its matched branch must not write the document's primary title into
/// `sort_title`: a document naming the scanned text beside a native primary
/// must keep the series.
#[test]
fn a_rescan_after_a_document_names_another_primary_title_keeps_the_series() {
    use crate::librarydoc::TitleKind;
    let tree = fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first derive");
    let (series_id, work_id): (i64, i64) = conn
        .query_row(
            "SELECT s.id, MIN(w.id) FROM series s JOIN work w ON w.series_id = s.id
              WHERE s.sort_title = 'Go-Toubun no Hanayome'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the scanned series and its first work");
    let doc = crate::librarydoc::LibraryDoc::from_json(
        r#"{"taiyaku_library":1,"updated":"2026-09-15T00:00:00Z",
            "series":{"titles":[
              {"title":"Go-Toubun no Hanayome","kind":"romaji"},
              {"title":"五等分の花嫁","kind":"native","primary":true}]}}"#,
    )
    .expect("parses");
    crate::librarydoc::apply(&conn, work_id, &doc).expect("applies the document");

    scan::scan_root(&conn, &root).expect("rescan");
    derive::derive(&conn).expect("second derive");

    assert_the_correction_survived(
        &conn,
        series_id,
        &[
            corrected_title("Go-Toubun no Hanayome", TitleKind::Romaji, false),
            corrected_title("五等分の花嫁", TitleKind::Native, true),
        ],
    );
}

/// **A spread flag a fold writes onto its twin survives the next derive.** The
/// flag is what every slot on that edition is built from, so a rescan that
/// dropped it would move every place and note the fold had just placed.
/// `import::replace_editions` carries a held page flag across a scan by
/// edition key, and this is the fold's flag reaching it.
#[test]
fn a_spread_flag_a_fold_writes_survives_the_next_derive() {
    let tree = crate::tests::tempdir("derive-fold-spread");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 3 FROM edition WHERE work_id = ?1",
        [colour],
    )
    .expect("the colour edition's spread, as `taiyaku align` would have measured it");
    write_the_fold_rule(&conn);

    let spreads = |conn: &Connection| -> Vec<i64> {
        conn.prepare(
            "SELECT page_flag.page FROM page_flag
               JOIN edition ON edition.id = page_flag.edition_id
              WHERE edition.key = 'full-color' AND page_flag.kind = 'spread'",
        )
        .and_then(|mut s| {
            s.query_map([], |r| r.get(0))?
                .collect::<rusqlite::Result<Vec<i64>>>()
        })
        .expect("the full-color edition's spread flags")
    };
    let folding = derive::derive(&conn).expect("the derive that folds");
    assert_eq!(
        (folding.emptied_works, spreads(&conn)),
        (1, vec![3]),
        "folded, flag written"
    );
    derive::derive(&conn).expect("the next derive");
    assert_eq!(spreads(&conn), vec![3], "and still there after a rescan");
}

/// A work flagged by no scan, whose two files a rule gives to a volume that
/// holds another, folds into it with all that stood on it: the place and the
/// note on page 2 onto that page's spread, and the hand-made alignment, whose
/// two files hold the same spreads. The derive after has nothing to write.
#[test]
fn a_work_holding_no_flags_folds_onto_one_whose_files_have_spreads() {
    let trees = ["en", "ja", "fan"]
        .map(|key| crate::tests::tempdir(&format!("derive-fold-onto-spreads-{key}")));
    let files = [
        trees[0].path().join("X/X v01.cbz"),
        trees[1].path().join("X/X v01.cbz"),
        trees[2].path().join("Y/Y v01.cbz"),
    ];
    let wide = [SINGLE, DOUBLE, DOUBLE, SINGLE, SINGLE];
    write_sized(&files[0], &wide, 0);
    write_sized(&files[1], &wide, 50);
    write_sized(&files[2], &[SINGLE; 5], 100);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    for (tree, key) in trees.iter().zip(["en", "ja", "fan"]) {
        scanned_root(&conn, tree.path(), Some(key));
    }
    derive::derive(&conn).expect("derives the two works");
    conn.execute("DELETE FROM page_flag", [])
        .expect("as a build that flags no archive leaves them");
    let work_of = |conn: &Connection, file: &std::path::Path| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE m.path = ?1",
            [file.to_string_lossy().into_owned()],
            |r| r.get(0),
        )
        .expect("the file's work")
    };
    let (old, new) = (work_of(&conn, &files[0]), work_of(&conn, &files[2]));
    crate::state::put_progress(
        &conn,
        old,
        1,
        &crate::Progress {
            edition: "en".into(),
            slot: 2,
        },
    )
    .expect("a place on page 2");
    seed_notes(&conn, old, 1, "ja", &["01JEXAMPLE0000000000000001"]);
    let hand = aligned(
        "en",
        "ja",
        taiyaku_core::Source::Hand,
        &[("0-4", Some("0-4"))],
    );
    align(&conn, old, std::slice::from_ref(&hand));
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'X/', 'path', 'Y')",
        [],
    )
    .expect("the rule that files X under Y");

    let report = derive::derive(&conn).expect("derives the fold");

    assert_ne!(old, new, "the fixture: two works");
    assert_eq!(
        (
            report.emptied_works,
            report.uncarried_alignments,
            &report.unfoldable
        ),
        (1, 0, &Vec::new())
    );
    let place = crate::state::progress(&conn, new, 1).expect("reads the place")[0].slot;
    let note = &crate::state::notes(&conn, new, 1)
        .expect("reads the notes")
        .notes[0];
    let doc = crate::project::sidecar(&conn, new).expect("projects");
    let page = |key: &str, slot: u32| doc.editions[key].slots(doc.work.reading)[slot as usize];
    let first = taiyaku_core::Slot {
        page: 2,
        half: Some(taiyaku_core::Half::Right),
    };
    assert_eq!(
        [0, 1, 2].map(|at: usize| spreads_at(&conn, &files[at])),
        [vec![1, 2], vec![1, 2], vec![]]
    );
    assert_eq!(
        (page("en", place), page("ja", note.slot), note.stale),
        (first, first, false)
    );
    assert_eq!(doc.alignments, [hand]);
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!((commits, conn.total_changes() - changes), (0, 0));
}

/// O89 end to end: two releases of one volume, told apart only by their
/// directories, derive as two works of two series rather than one work of
/// two members.
#[test]
fn two_releases_told_apart_only_by_their_directories_are_two_works() {
    let tree = crate::tests::tempdir("derive-o89-two-releases");
    write_archive(
        &tree
            .path()
            .join("[Oshi no Ko]")
            .join("[Oshi no Ko] - v01.cbz"),
        3,
    );
    write_archive(
        &tree
            .path()
            .join("[Oshi no Ko] - Alt Translated")
            .join("[Oshi no Ko] - v01.cbz"),
        5,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");

    let report = derive::derive(&conn).expect("derive");

    assert_eq!(
        report.merged, 0,
        "neither release joined the other's page sequence"
    );
    assert_eq!(report.works, 2);
    assert_eq!(report.members, 2);

    let mut stmt = conn
        .prepare("SELECT sort_title FROM series ORDER BY sort_title")
        .expect("prepare");
    let titles: Vec<String> = stmt
        .query_map([], |r| r.get(0))
        .expect("query")
        .collect::<Result<_, _>>()
        .expect("rows");
    assert_eq!(titles, ["[Oshi no Ko]", "[Oshi no Ko] - Alt Translated"]);
}

// --- One derive across libraries (overlapping-libraries spec §3.2) ----------

/// The one integer `sql` answers with: a count, or an id where the fixture
/// holds one row.
pub(super) fn scalar(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(sql, [], |r| r.get(0)).expect(sql)
}

/// A directory of its own library for `dir`, with its edition key set to
/// `edition` where one is given, scanned.
pub(super) fn scanned_root(
    conn: &Connection,
    dir: &std::path::Path,
    edition: Option<&str>,
) -> scan::Root {
    let root = scan::add_root(conn, dir).expect("a library of its own");
    if let Some(edition) = edition {
        scan::update_root(
            conn,
            root.id,
            &scan::RootPatch {
                edition_key: Some(Some(edition.to_string())),
                ..Default::default()
            },
        )
        .expect("sets the directory's edition");
    }
    let root = scan::roots(conn)
        .expect("lists")
        .into_iter()
        .find(|r| r.id == root.id)
        .expect("the directory just added");
    scan::scan_root(conn, &root).expect("scans");
    root
}

/// Spec decision 4: a volume under one library's directory and its chapter
/// release under another's, each directory setting its own edition key, are
/// one work with an edition from each, in one series, where neither library
/// matches by content: the chapters join the volume by their names (design,
/// Delivery 3).
#[test]
fn a_volume_and_its_chapter_release_in_two_libraries_are_one_work_of_two_editions() {
    let volumes = crate::tests::tempdir("derive-across-volume");
    write_pages(&volumes.path().join("Series").join("Series - v01"), 3);
    let chapters = crate::tests::tempdir("derive-across-chapters");
    for chapter in ["c001", "c002"] {
        write_pages(
            &chapters
                .path()
                .join("Series")
                .join(format!("Series - v01 - {chapter}")),
            2,
        );
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = scanned_root(&conn, volumes.path(), None);
    let b = scanned_root(&conn, chapters.path(), Some("en"));
    assert_ne!(a.libraries[0], b.libraries[0], "the fixture: two libraries");
    for root in [&a, &b] {
        crate::libraries::set_match_by_content(&conn, root.libraries[0], false)
            .expect("switches matching off");
    }

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(report.works, 1, "written once, from one group");
    assert_eq!(scalar(&conn, "SELECT count(*) FROM work"), 1, "one work");
    assert_eq!(
        edition_keys(&conn),
        vec!["en", "raw"],
        "with an edition from each library's directory"
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM member m JOIN edition e ON e.id = m.edition_id WHERE e.key = 'en'"
        ),
        2,
        "the chapter release's two files in its edition"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM series"),
        1,
        "one series"
    );
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(
        (again.works, again.rekeyed, again.kept_editions),
        (1, 0, 0),
        "and a second pass finds the work as the first left it"
    );
}

/// The same title in two libraries is one series, and where each directory
/// sets its own edition key, one volume 1 with an edition from each.
#[test]
fn the_same_title_in_two_libraries_is_one_series_and_one_work() {
    let extras = crate::tests::tempdir("derive-lib-extras");
    write_pages(&extras.path().join("Series").join("Series - v01"), 2);
    let volumes = crate::tests::tempdir("derive-lib-volumes");
    write_pages(&volumes.path().join("Series").join("Series - v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, extras.path(), None);
    scanned_root(&conn, volumes.path(), Some("en"));

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(report.works, 1, "written once, from one group");

    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM series WHERE sort_title = 'Series'"
        ),
        1,
        "one series of that title"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        1,
        "one volume 1"
    );
    assert_eq!(edition_keys(&conn), vec!["en", "raw"]);
}

/// `Foo` in two libraries is one series, holding both libraries' volumes, and
/// nothing proposes it as the same series as itself.
#[test]
fn foo_in_two_libraries_is_one_series_and_raises_no_proposal() {
    let one = crate::tests::tempdir("derive-foo-one");
    write_pages(&one.path().join("Foo").join("Foo - v01"), 2);
    let two = crate::tests::tempdir("derive-foo-two");
    write_pages(&two.path().join("Foo").join("Foo - v02"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, one.path(), None);
    scanned_root(&conn, two.path(), None);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(report.series, 1);
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM series WHERE sort_title = 'Foo'"
        ),
        1,
        "one `Foo`"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(DISTINCT series_id) FROM work"),
        1,
        "holding both volumes"
    );
    assert_eq!(scalar(&conn, "SELECT count(*) FROM work"), 2);
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM proposal"),
        0,
        "and no proposal of any kind"
    );
}

/// Where two series already share a `sort_title`, the derive files both
/// libraries' volumes under the older and leaves the younger as it was.
#[test]
fn a_title_two_series_share_is_reconciled_onto_the_older() {
    let one = crate::tests::tempdir("derive-older-series-one");
    write_pages(&one.path().join("Foo").join("Foo - v01"), 2);
    let two = crate::tests::tempdir("derive-older-series-two");
    write_pages(&two.path().join("Foo").join("Foo - v02"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Foo'), (2, 'Foo');
         INSERT INTO series_title (series_id, title, is_primary)
         VALUES (1, 'Foo', 1), (2, 'Foo', 1);",
    )
    .expect("two series of one title");
    scanned_root(&conn, one.path(), None);
    scanned_root(&conn, two.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work WHERE series_id = 1"),
        2,
        "both volumes in the older series"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM series"),
        2,
        "nothing minted"
    );
}

#[test]
fn two_dirs_of_one_library_still_make_one_work_of_a_volume_and_its_other_release() {
    let volumes = crate::tests::tempdir("derive-lib-one-volumes");
    write_pages(&volumes.path().join("Series").join("Series - v01"), 2);
    let chapters = crate::tests::tempdir("derive-lib-one-chapters");
    write_pages(&chapters.path().join("Series").join("Series - v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let v =
        scan::add_root_in(&conn, volumes.path(), scan::InLibrary::Named("Manga")).expect("adds");
    let c =
        scan::add_root_in(&conn, chapters.path(), scan::InLibrary::Named("Manga")).expect("adds");
    scan::update_root(
        &conn,
        c.id,
        &scan::RootPatch {
            edition_key: Some(Some("en".to_string())),
            ..Default::default()
        },
    )
    .expect("the second directory is another edition");
    scan::scan_root(&conn, &v).expect("scans");
    scan::scan_root(&conn, &scan::roots(&conn).expect("lists")[1]).expect("scans");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        1,
        "one work across both directories"
    );
    assert_eq!(
        edition_keys(&conn),
        vec!["en", "raw"],
        "with each directory's edition"
    );
    assert_eq!(report.works, 1, "written once, from one group");
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(
        (again.rekeyed, again.kept_editions),
        (0, 0),
        "and a second pass finds the work as the first left it"
    );
}

/// Every row a relabel must leave alone, as text: each series, each work's
/// id, slug, series and key, each edition, and each position and note.
fn identities(conn: &Connection) -> Vec<String> {
    let rows = |sql: &str| -> Vec<String> {
        conn.prepare(sql)
            .expect(sql)
            .query_map([], |r| r.get::<_, String>(0))
            .expect(sql)
            .collect::<rusqlite::Result<_>>()
            .expect(sql)
    };
    [
        "SELECT 'series ' || id || ' ' || sort_title FROM series ORDER BY id",
        "SELECT 'work ' || id || ' ' || slug || ' ' || series_id || ' ' || content_key
           FROM work ORDER BY id",
        "SELECT 'edition ' || work_id || ' ' || key FROM edition ORDER BY work_id, key",
        "SELECT 'progress ' || work_id || ' ' || edition || ' ' || slot FROM progress
          ORDER BY work_id",
        "SELECT 'note ' || work_id || ' ' || id FROM note ORDER BY work_id",
    ]
    .iter()
    .flat_map(|sql| rows(sql))
    .collect()
}

/// Spec §3.5: Move relabels a directory's library, and the derive after it
/// changes no work, slug, series, edition or position. One directory moves out
/// of a library that keeps another, and one out of a library it was alone in,
/// which goes.
#[test]
fn relabelling_a_directorys_library_changes_no_work_series_edition_or_position() {
    let kept = crate::tests::tempdir("derive-relabel-kept");
    write_pages(&kept.path().join("Kept").join("Kept - v01"), 2);
    let moved = crate::tests::tempdir("derive-relabel-moved");
    write_pages(&moved.path().join("Moved").join("Moved - v01"), 3);
    let alone = crate::tests::tempdir("derive-relabel-alone");
    write_pages(&alone.path().join("Alone").join("Alone - v01"), 4);
    let elsewhere = crate::tests::tempdir("derive-relabel-elsewhere");
    write_pages(&elsewhere.path().join("Moved").join("Moved - v02"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let k = scan::add_root_in(&conn, kept.path(), scan::InLibrary::Named("A")).expect("adds");
    let m = scan::add_root_in(&conn, moved.path(), scan::InLibrary::Named("A")).expect("adds");
    let l = scan::add_root(&conn, alone.path()).expect("adds");
    let e = scan::add_root_in(&conn, elsewhere.path(), scan::InLibrary::Named("B")).expect("adds");
    for root in [&k, &m, &l, &e] {
        scan::scan_root(&conn, root).expect("scans");
    }
    derive::derive(&conn).expect("derives");
    for (title, slot) in [("Moved - v01", 2), ("Alone - v01", 3)] {
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot)
             SELECT 1, id, 'raw', ?2 FROM work WHERE title = ?1",
            rusqlite::params![title, slot],
        )
        .expect("a position on each directory about to move");
    }
    conn.execute(
        "INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated)
         SELECT 1, 'n', id, 'raw', 1, 'kept', 'now', 'now' FROM work WHERE title = 'Moved - v01'",
        [],
    )
    .expect("a note");
    let before = identities(&conn);
    assert_eq!(
        before.iter().filter(|r| r.starts_with("progress ")).count(),
        2,
        "the fixture: both positions written"
    );

    crate::relocate::move_root(
        &conn,
        m.id,
        m.libraries[0],
        crate::relocate::Target::Library(e.libraries[0]),
    )
    .expect("moves a directory out of a library that keeps another");
    let gone = crate::relocate::move_root(
        &conn,
        l.id,
        l.libraries[0],
        crate::relocate::Target::Library(e.libraries[0]),
    )
    .expect("moves a directory out of a library it was alone in");
    assert!(
        gone.library_removed.is_some(),
        "the fixture: that library went"
    );
    let report = derive::derive(&conn).expect("re-derives");

    assert_eq!(
        identities(&conn),
        before,
        "every series, work, slug, edition, position and note as it was"
    );
    assert_eq!(
        (report.rekeyed, report.emptied_works, report.kept_editions),
        (0, 0, 0),
        "nothing rekeyed, folded or left behind"
    );
}

/// Several series hold the title `Series`: the one the files named, and a
/// younger one a correction gave it as an alternative. A hand document naming
/// it finds the oldest in the store, whichever library its work is in.
#[test]
fn a_hand_document_finds_the_oldest_series_of_its_title_across_libraries() {
    let first = crate::tests::tempdir("derive-lib-doc-a");
    write_pages(&first.path().join("Series").join("Series - v01"), 2);
    let second = crate::tests::tempdir("derive-lib-doc-b");
    write_pages(&second.path().join("Series").join("Series - v02"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, first.path(), None);
    scanned_root(&conn, second.path(), None);
    derive::derive(&conn).expect("derives");
    let (work, oldest): (i64, i64) = conn
        .query_row(
            "SELECT id, series_id FROM work WHERE volume = 2.0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the second library's volume");
    conn.execute_batch(
        "INSERT INTO series (sort_title) VALUES ('Shirizu');
         INSERT INTO series_title (series_id, title, is_primary)
         VALUES (last_insert_rowid(), 'Series', 0);",
    )
    .expect("a younger series holding the title too");
    let doc = crate::librarydoc::LibraryDoc::from_json(
        r#"{"taiyaku_library":1,"updated":"2026-10-05T00:00:00Z",
            "series":{"chosen":true,"titles":[{"title":"Series","kind":"romaji","primary":true}]}}"#,
    )
    .expect("parses");

    crate::librarydoc::apply(&conn, work, &doc).expect("applies");

    assert_eq!(
        scalar(
            &conn,
            &format!("SELECT series_id FROM work WHERE id = {work}")
        ),
        oldest,
        "the oldest series of that title, which both libraries' volumes are in"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(DISTINCT series_id) FROM work"),
        1
    );
}

/// A series a hand document names for the first time is minted once, and a
/// document naming the same title on a work under another library's
/// directory, or on a work no directory holds, finds it.
#[test]
fn a_hand_document_naming_a_new_series_mints_one_the_next_document_finds() {
    let dir = crate::tests::tempdir("derive-lib-doc-mint");
    write_pages(&dir.path().join("Series").join("Series - v01"), 2);
    let elsewhere = crate::tests::tempdir("derive-lib-doc-mint-elsewhere");
    write_pages(&elsewhere.path().join("Other").join("Other - v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    let other = scanned_root(&conn, elsewhere.path(), None);
    assert_ne!(
        root.libraries[0], other.libraries[0],
        "the fixture: two libraries"
    );
    derive::derive(&conn).expect("derives");
    let scanned = work_under(&conn, &root).0;
    let in_other = work_under(&conn, &other).0;
    let imported = crate::import::sidecar(
        &conn,
        &taiyaku_core::Sidecar::from_json(
            r#"{"taiyaku":1,"work":{"title":"Imported","reading":"rtl"},
                "editions":{"raw":{"label":"raw","members":[
                  {"path":"raw/imported.cbz","sha256":"aa","pages":2}]}},
                "hub":"raw","alignments":[]}"#,
        )
        .expect("parses"),
        std::path::Path::new("/x/taiyaku.json"),
    )
    .expect("imports a work no directory holds");
    let doc = crate::librarydoc::LibraryDoc::from_json(
        r#"{"taiyaku_library":1,"updated":"2026-10-05T00:00:00Z",
            "series":{"chosen":true,
                      "titles":[{"title":"Named By Hand","kind":"romaji","primary":true}]}}"#,
    )
    .expect("parses");

    crate::librarydoc::apply(&conn, scanned, &doc).expect("applies");
    crate::librarydoc::apply(&conn, in_other, &doc).expect("applies");
    crate::librarydoc::apply(&conn, imported, &doc).expect("applies");

    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM series WHERE sort_title = 'Named By Hand'"
        ),
        1,
        "minted once"
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM work w JOIN series s ON s.id = w.series_id
              WHERE s.sort_title = 'Named By Hand'"
        ),
        3,
        "and all three works are in it"
    );
}

/// Three series of one title, made by hand: a hand document on any work,
/// whichever library holds it or none, finds the oldest and mints nothing.
#[test]
fn a_hand_document_resolves_one_title_to_the_oldest_series_in_the_store() {
    let dir = crate::tests::tempdir("derive-lib-doc-three");
    write_pages(&dir.path().join("Else").join("Else - v01"), 2);
    let elsewhere = crate::tests::tempdir("derive-lib-doc-three-elsewhere");
    write_pages(&elsewhere.path().join("Other").join("Other - v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title)
         VALUES (1, 'Series'), (2, 'Series Two'), (3, 'Series Three');
         INSERT INTO series_title (series_id, title, is_primary)
         VALUES (1, 'Series', 1), (2, 'Series', 0), (3, 'Series', 0);",
    )
    .expect("three series of one title");
    let root = scanned_root(&conn, dir.path(), None);
    let other = scanned_root(&conn, elsewhere.path(), None);
    assert_ne!(
        root.libraries[0], other.libraries[0],
        "the fixture: two libraries"
    );
    derive::derive(&conn).expect("derives");
    let scanned = work_under(&conn, &root).0;
    let in_other = work_under(&conn, &other).0;
    let imported = crate::import::scanned(
        &conn,
        &taiyaku_core::Sidecar::from_json(
            r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
                "editions":{"raw":{"label":"raw","members":[
                  {"path":"raw/v01.cbz","sha256":"bb","pages":2}]}},
                "hub":"raw","alignments":[]}"#,
        )
        .expect("parses"),
        None,
    )
    .expect("a work no directory holds");
    let doc = crate::librarydoc::LibraryDoc::from_json(
        r#"{"taiyaku_library":1,"updated":"2026-10-05T00:00:00Z",
            "series":{"chosen":true,"titles":[{"title":"Series","kind":"romaji","primary":true}]}}"#,
    )
    .expect("parses");

    crate::librarydoc::apply(&conn, scanned, &doc).expect("applies");
    crate::librarydoc::apply(&conn, in_other, &doc).expect("applies");
    crate::librarydoc::apply(&conn, imported, &doc).expect("applies");

    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT count(*) FROM work
                  WHERE id IN ({scanned}, {in_other}, {imported}) AND series_id = 1"
            )
        ),
        3,
        "all three find the oldest"
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM series WHERE sort_title LIKE 'Series%'"
        ),
        3,
        "and nothing was minted"
    );
}

/// A work no directory holds can sit at a scanned work's address: an
/// imported `taiyaku.json` a person placed in a scanned series, at a volume
/// the directory also holds. When the volume changes on disk, the scanned work
/// follows the files; the older imported work is not taken for it.
#[test]
fn a_work_follows_its_files_before_an_older_one_no_directory_holds_at_its_address() {
    a_held_work_follows_its_files("derive-held-first", "Series - v01", Some(1.0));
}

/// The same for a work with no volume, whose address is its files' own path:
/// the imported work names the path the directory's one-shot is at.
#[test]
fn a_volume_less_work_follows_its_files_before_an_older_one_no_directory_holds() {
    a_held_work_follows_its_files("derive-held-first-oneshot", "Some Oneshot", None);
}

/// One member, `Series/<name>`, beside a second book that makes `Series` a
/// series directory, scanned after another work was imported. The imported
/// work, whose members are under no directory, is placed at the scanned one's
/// address, `volume` and member path both. Then the member's files change.
fn a_held_work_follows_its_files(label: &str, name: &str, volume: Option<f64>) {
    let dir = crate::tests::tempdir(label);
    let volume_dir = dir.path().join("Series").join(name);
    write_pages(&volume_dir, 2);
    write_pages(&dir.path().join("Series").join("Side Story"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let imported_doc = taiyaku_core::Sidecar::from_json(
        r#"{"taiyaku":1,"work":{"title":"Imported","reading":"rtl"},
            "editions":{"raw":{"label":"raw","members":[
              {"path":"raw/imported.cbz","sha256":"aa","pages":2}]}},
            "hub":"raw","alignments":[]}"#,
    )
    .expect("parses");
    let imported = crate::import::sidecar(
        &conn,
        &imported_doc,
        std::path::Path::new("/x/taiyaku.json"),
    )
    .expect("imports, before anything is scanned, so it is the older row");
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let (scanned, series, key_before, derived_volume): (i64, i64, String, Option<f64>) = conn
        .query_row(
            "SELECT w.id, w.series_id, w.content_key, w.volume FROM work w
               JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
              WHERE m.path = ?1",
            [volume_dir.to_string_lossy()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .expect("the scanned work");
    assert!(
        imported < scanned,
        "the fixture: the imported work is older"
    );
    assert_eq!(
        derived_volume, volume,
        "the fixture: the scanned work is at the address this case is about"
    );
    conn.execute(
        "UPDATE work SET series_id = ?1, series_id_hand = ?1, volume = ?2, volume_hand = ?2
          WHERE id = ?3",
        rusqlite::params![series, volume, imported],
    )
    .expect("a person places the imported work at the scanned one's address");
    conn.execute(
        "UPDATE member
            SET path = (SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                         WHERE e.work_id = ?1)
          WHERE edition_id IN (SELECT id FROM edition WHERE work_id = ?2)",
        [scanned, imported],
    )
    .expect("and it names the scanned member's own path, which is a volume-less address");
    let imported_key = |conn: &Connection| -> String {
        conn.query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [imported],
            |r| r.get(0),
        )
        .expect("reads")
    };
    let imported_before = imported_key(&conn);

    std::fs::write(volume_dir.join("002.jpg"), b"one more page").expect("write");
    // A directory member is re-hashed only when its `mtime` moves; see
    // `a_volume_whose_files_change_stays_the_same_work_and_keeps_its_progress`.
    let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
    std::fs::File::open(&volume_dir)
        .expect("open the member directory")
        .set_times(std::fs::FileTimes::new().set_modified(later))
        .expect("stamp it as changed");
    scan::scan_root(&conn, &root).expect("rescans");
    let report = derive::derive(&conn).expect("re-derives");

    let key_after: String = conn
        .query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [scanned],
            |r| r.get(0),
        )
        .expect("the scanned work is still there");
    assert_ne!(key_after, key_before, "the scanned work followed its files");
    assert_eq!(report.rekeyed, 1);
    assert_eq!(
        imported_key(&conn),
        imported_before,
        "and the imported work is as it was"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        3,
        "the imported, the scanned and the book beside it"
    );
}

/// One work gathered editions from two directories of one library, and one
/// directory is then moved to another library. The work stays whole: the same
/// row with both editions, and the position on the moved directory's edition
/// stays on it.
#[test]
fn a_work_spanning_two_libraries_stays_whole() {
    let hub = crate::tests::tempdir("derive-lib-whole-hub");
    write_pages(&hub.path().join("Series").join("Series - v01"), 2);
    let other = crate::tests::tempdir("derive-lib-whole-other");
    write_pages(&other.path().join("Series").join("Series - v01"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let h = scan::add_root_in(&conn, hub.path(), scan::InLibrary::Named("Manga")).expect("adds");
    let o = scan::add_root_in(&conn, other.path(), scan::InLibrary::Named("Manga")).expect("adds");
    scan::update_root(
        &conn,
        h.id,
        &scan::RootPatch {
            edition_key: Some(Some("en".to_string())),
            ..Default::default()
        },
    )
    .expect("the hub directory's edition sorts first, so it is the hub");
    for root in scan::roots(&conn).expect("lists") {
        scan::scan_root(&conn, &root).expect("scans");
    }
    derive::derive(&conn).expect("derives");
    let whole = scalar(&conn, "SELECT id FROM work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [whole],
    )
    .expect("a position on the edition whose directory is about to move");

    crate::relocate::move_root(
        &conn,
        o.id,
        o.libraries[0],
        crate::relocate::Target::New("Other"),
    )
    .expect("moves the other directory to a library of its own");
    let report = derive::derive(&conn).expect("re-derives");

    let editions: Vec<(i64, String)> = conn
        .prepare("SELECT work_id, key FROM edition ORDER BY work_id, key")
        .expect("prepares")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads");
    assert_eq!(
        editions,
        vec![(whole, "en".to_string()), (whole, "raw".to_string())],
        "one work, holding both directories' editions"
    );
    assert_eq!(
        (report.works, report.kept_editions, report.rekeyed),
        (1, 0, 0),
        "written from one group, with nothing left behind or rekeyed"
    );
    assert_eq!(
        scalar(
            &conn,
            &format!("SELECT count(*) FROM progress WHERE work_id = {whole} AND edition = 'raw'")
        ),
        1,
        "and the position is still on it"
    );
}

/// The work holding a member under `root`, as `(id, slug, series_id,
/// content_key)`.
fn work_under(conn: &Connection, root: &scan::Root) -> (i64, String, Option<i64>, String) {
    conn.query_row(
        "SELECT w.id, w.slug, w.series_id, w.content_key FROM work w
           JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
          WHERE m.root_id = ?1",
        [root.id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .expect("the root's one work")
}

/// A work imported from a `taiyaku.json` has no member under any root, so
/// the derive whose files match its key takes it.
#[test]
fn an_imported_work_is_taken_by_the_derive_whose_files_match_it() {
    let dir = crate::tests::tempdir("derive-lib-imported");
    let volume = dir.path().join("Series").join("Series - v01");
    write_pages(&volume, 2);
    let digest = taiyaku_read::member_digest(&volume).expect("hashes the volume");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let doc = taiyaku_core::Sidecar::from_json(&format!(
        r#"{{"taiyaku":1,"work":{{"title":"Imported","reading":"rtl"}},
            "editions":{{"raw":{{"label":"raw","members":[
              {{"path":"Series - v01","sha256":"{digest}","pages":2}}]}}}},
            "hub":"raw","alignments":[]}}"#
    ))
    .expect("parses");
    let imported = crate::import::sidecar(&conn, &doc, std::path::Path::new("/x/taiyaku.json"))
        .expect("imports");
    let root = scanned_root(&conn, dir.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        work_under(&conn, &root).0,
        imported,
        "the same row, its member now under the directory"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        1,
        "and no second work"
    );
}

/// `Zeta/<held>` beside a second book in one library, so `Zeta` is a series
/// directory, and `Series/Series - v02` in another. The held work is placed
/// by hand in `Series` at `volume`, naming the path `Series/<gained>` will
/// have. Then `Series/<gained>` appears in the other library and everything
/// is derived.
///
/// The gained files are at the held work's address, and a row some directory
/// holds is that address's work: they land on it, as they would were both
/// directories in one library, and no second work is minted at the address.
fn a_work_placed_at_an_address_takes_the_files_that_appear_there(
    label: &str,
    held: &str,
    gained: &str,
    volume: Option<f64>,
) {
    let held_dir = crate::tests::tempdir(&format!("{label}-held"));
    write_pages(&held_dir.path().join("Zeta").join(held), 3);
    write_pages(&held_dir.path().join("Zeta").join("Zeta Side Story"), 4);
    let own = crate::tests::tempdir(&format!("{label}-own"));
    write_pages(&own.path().join("Series").join("Series - v02"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let h = scanned_root(&conn, held_dir.path(), None);
    let o = scanned_root(&conn, own.path(), None);
    derive::derive(&conn).expect("derives");
    let held_path = h
        .path
        .join("Zeta")
        .join(held)
        .to_string_lossy()
        .into_owned();
    let work_of_held = |conn: &Connection| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE m.path = ?1",
            [&held_path],
            |r| r.get(0),
        )
        .expect("the held directory's work")
    };
    let before = work_of_held(&conn);
    let own_series = work_under(&conn, &o)
        .2
        .expect("the fixture: the other library's work is in `Series`");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [before],
    )
    .expect("a position");
    let gained_path = o
        .path
        .join("Series")
        .join(gained)
        .to_string_lossy()
        .into_owned();
    conn.execute(
        "UPDATE work SET series_id = ?1, series_id_hand = ?1, volume = ?2, volume_hand = ?2
          WHERE id = ?3",
        rusqlite::params![own_series, volume, before],
    )
    .expect("a person places the held work in the other library's series");
    conn.execute(
        "UPDATE member SET path = ?1
          WHERE edition_id IN (SELECT id FROM edition WHERE work_id = ?2)",
        rusqlite::params![gained_path, before],
    )
    .expect("and it names the path the gained member will have");
    write_pages(&own.path().join("Series").join(gained), 2);
    scan::scan_root(&conn, &o).expect("rescans");

    let report = derive::derive(&conn).expect("re-derives");

    let gained_works: Vec<i64> = conn
        .prepare(
            "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE m.path = ?1 ORDER BY e.work_id",
        )
        .expect("prepares")
        .query_map([&gained_path], |r| r.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads");
    assert_eq!(
        gained_works,
        vec![before],
        "the gained member has one work: the one at that address"
    );
    assert_eq!(report.rekeyed, 1, "which was rekeyed to the gained files");
    assert_ne!(
        work_of_held(&conn),
        before,
        "and the held directory's own files mint a work of their own"
    );
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT count(*) FROM work WHERE series_id = {own_series} AND volume IS {}",
                volume.map_or("NULL".to_string(), |v| v.to_string())
            )
        ),
        1,
        "and no second work there"
    );
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT count(*) FROM progress WHERE work_id = {} AND slot = 2",
                before
            )
        ),
        1,
        "the position stays on the row, which now holds the gained files"
    );
}

#[test]
fn a_work_placed_at_an_address_takes_the_volume_that_appears_there() {
    a_work_placed_at_an_address_takes_the_files_that_appear_there(
        "derive-placed-address",
        "Zeta - v01",
        "Series - v01",
        Some(1.0),
    );
}

/// The same for a work with no volume, whose address is a member's path.
#[test]
fn a_volume_less_work_placed_at_a_path_takes_the_files_that_appear_there() {
    a_work_placed_at_an_address_takes_the_files_that_appear_there(
        "derive-placed-path",
        "Zeta Oneshot",
        "Some Oneshot",
        None,
    );
}

/// `Zeta/Zeta - v01` in one library and `Series/Series - v02` in another,
/// each directory its own edition. A person places Zeta's work in `Series`
/// by hand (`hand`), a position on it, and then `Series/Series - v01`
/// appears. The placed work names none of the files that appeared, and
/// Zeta's own files find it by content, so those files take a work of their
/// own beside it: each file is on one work in `Series` at volume 1, the
/// position stays with Zeta's, and the next derive commits nothing.
fn a_work_placed_from_another_series_leaves_the_files_that_appear_at_its_address(
    label: &str,
    hand: &str,
) {
    let held_dir = crate::tests::tempdir(&format!("{label}-held"));
    write_pages(&held_dir.path().join("Zeta").join("Zeta - v01"), 3);
    let own = crate::tests::tempdir(&format!("{label}-own"));
    write_pages(&own.path().join("Series").join("Series - v02"), 2);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let h = scanned_root(&conn, held_dir.path(), Some("ja"));
    let o = scanned_root(&conn, own.path(), Some("en"));
    derive::derive(&conn).expect("derives");
    let placed = work_under(&conn, &h).0;
    let series = work_under(&conn, &o)
        .2
        .expect("the fixture: the other library's work is in `Series`");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'ja', 2)",
        [placed],
    )
    .expect("a position");
    conn.execute(
        &format!("UPDATE work SET series_id = ?1, {hand} WHERE id = ?2"),
        [series, placed],
    )
    .expect("a person places Zeta's work in Series");
    derive::derive(&conn).expect("derives the placed work");
    write_pages(&own.path().join("Series").join("Series - v01"), 2);
    scan::scan_root(&conn, &o).expect("rescans");

    derive::derive(&conn).expect("re-derives");

    let appeared = holders_of(&conn, "Series - v01");
    assert_eq!(
        (holders_of(&conn, "Zeta - v01"), appeared.len()),
        (vec![placed], 1),
        "each file is on one work, Zeta's on the placed work"
    );
    assert_ne!(
        appeared[0], placed,
        "the files that appeared are on a work of their own"
    );
    let stands = |work: i64| -> i64 {
        scalar(
            &conn,
            &format!("SELECT series_id = {series} AND volume = 1 FROM work WHERE id = {work}"),
        )
    };
    assert_eq!(
        (stands(placed), stands(appeared[0])),
        (1, 1),
        "both stand in Series at volume 1"
    );
    assert_eq!(
        scalar(&conn, "SELECT work_id FROM progress WHERE slot = 2"),
        placed,
        "the position stays with Zeta's files"
    );
    let (commits, _) = commits_during(&mut conn, |conn| derive::derive(conn).expect("derives"));
    assert_eq!(commits, 0, "the next derive commits nothing");
}

/// Where the placed work names the files that appear, it takes them
/// (`a_work_placed_at_an_address_takes_the_volume_that_appears_there`).
#[test]
fn a_volume_appearing_where_a_work_was_placed_from_another_series_takes_a_work_of_its_own() {
    a_work_placed_from_another_series_leaves_the_files_that_appear_at_its_address(
        "derive-placed-series",
        "series_id_hand = ?1",
    );
}

/// The same with the placed work's volume set by hand too.
#[test]
fn a_volume_appearing_where_a_work_was_placed_with_its_volume_takes_a_work_of_its_own() {
    a_work_placed_from_another_series_leaves_the_files_that_appear_at_its_address(
        "derive-placed-series-volume",
        "series_id_hand = ?1, volume_hand = 1",
    );
}

/// Two works no directory holds can sit at one address: two imported
/// `taiyaku.json`s a person placed at one series and volume. When files
/// appear there, they go to the older and leave the other.
#[test]
fn the_older_of_two_works_at_one_address_takes_the_files() {
    the_older_of_two_works_at_one_address_is_taken(
        "derive-older-address",
        "Series - v01",
        Some(1.0),
    );
}

/// The same for works with no volume, whose address is a member's path.
#[test]
fn the_older_of_two_volume_less_works_at_one_path_takes_the_files() {
    the_older_of_two_works_at_one_address_is_taken("derive-older-path", "Some Oneshot", None);
}

/// `Series/Series - v02` in a library, and two imported works placed by hand
/// in `Series` at `volume`, each naming the path `Series/<gained>` will have.
/// Then `Series/<gained>` appears. Neither imported work holds its content,
/// so the group finds a row by its address alone.
fn the_older_of_two_works_at_one_address_is_taken(label: &str, gained: &str, volume: Option<f64>) {
    let dir = crate::tests::tempdir(label);
    write_pages(&dir.path().join("Series").join("Series - v02"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let series = scalar(&conn, "SELECT series_id FROM work");
    let gained_path = root
        .path
        .join("Series")
        .join(gained)
        .to_string_lossy()
        .into_owned();
    let place = |sha: &str, document: &str| -> i64 {
        let work = crate::import::sidecar(
            &conn,
            &taiyaku_core::Sidecar::from_json(&format!(
                r#"{{"taiyaku":1,"work":{{"title":"Imported","reading":"rtl"}},
                    "editions":{{"raw":{{"label":"raw","members":[
                      {{"path":"raw/imported.cbz","sha256":"{sha}","pages":2}}]}}}},
                    "hub":"raw","alignments":[]}}"#
            ))
            .expect("parses"),
            std::path::Path::new(document),
        )
        .expect("imports a work no directory holds");
        conn.execute(
            "UPDATE work SET series_id = ?1, series_id_hand = ?1, volume = ?2, volume_hand = ?2
              WHERE id = ?3",
            rusqlite::params![series, volume, work],
        )
        .expect("a person places it at the address");
        conn.execute(
            "UPDATE member SET path = ?1
              WHERE edition_id IN (SELECT id FROM edition WHERE work_id = ?2)",
            rusqlite::params![gained_path, work],
        )
        .expect("and it names the path the gained member will have");
        work
    };
    let older = place("aa", "/x/taiyaku.json");
    let younger = place("bb", "/y/taiyaku.json");
    assert!(older < younger, "the fixture");
    let key = |work: i64| -> String {
        conn.query_row("SELECT content_key FROM work WHERE id = ?1", [work], |r| {
            r.get(0)
        })
        .expect("reads")
    };
    let (older_before, younger_before) = (key(older), key(younger));

    write_pages(&dir.path().join("Series").join(gained), 3);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("re-derives");

    assert_ne!(
        key(older),
        older_before,
        "the older work was taken for the gained files"
    );
    assert_eq!(key(younger), younger_before, "and the younger is as it was");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        3,
        "nothing was minted"
    );
}

/// A directory holding only chapters makes no work, and still names a series:
/// the one of its title, which a volume directory in another library names
/// too.
#[test]
fn a_chapter_only_dir_names_the_series_of_its_title() {
    let volumes = crate::tests::tempdir("derive-lib-chapters-volumes");
    write_pages(&volumes.path().join("Series").join("Series - v01"), 2);
    let chapters = crate::tests::tempdir("derive-lib-chapters-chapters");
    write_pages(&chapters.path().join("Series").join("Series - c001"), 1);
    write_pages(&chapters.path().join("Series").join("Series - c002"), 1);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let v = scanned_root(&conn, volumes.path(), None);
    let c = scanned_root(&conn, chapters.path(), None);
    assert_ne!(v.libraries[0], c.libraries[0], "the fixture: two libraries");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(report.chapters_in_entries, 2);
    let series: Vec<String> = conn
        .prepare("SELECT sort_title FROM series ORDER BY sort_title, id")
        .expect("prepares")
        .query_map([], |r| r.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads");
    assert_eq!(
        series,
        vec!["Series".to_string()],
        "one `Series`, named by both libraries' directories"
    );
}

// --- A title belongs to one series across the store ---------------------------

fn titled(titles: &[(&str, bool)]) -> Vec<crate::librarydoc::SeriesTitle> {
    titles
        .iter()
        .map(|(title, primary)| crate::librarydoc::SeriesTitle {
            title: (*title).to_string(),
            kind: if *primary {
                crate::librarydoc::TitleKind::Romaji
            } else {
                crate::librarydoc::TitleKind::Alt
            },
            primary: *primary,
        })
        .collect()
}

/// A title one series holds is refused to every other: one of the same
/// library, one of another library, and one no directory names.
#[test]
fn a_title_another_series_holds_is_refused_across_the_store() {
    let one = crate::tests::tempdir("derive-titles-one");
    write_pages(&one.path().join("Series").join("Series - v01"), 2);
    write_pages(&one.path().join("Same").join("Same - v01"), 3);
    let two = crate::tests::tempdir("derive-titles-two");
    write_pages(&two.path().join("Other").join("Other - v01"), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, one.path(), None);
    scanned_root(&conn, two.path(), None);
    derive::derive(&conn).expect("derives");
    conn.execute_batch(
        "INSERT INTO series (sort_title) VALUES ('Loose');
         INSERT INTO series_title (series_id, title, is_primary)
         VALUES (last_insert_rowid(), 'Loose', 1);",
    )
    .expect("a series no directory names");
    let id_of = |title: &str| {
        scalar(
            &conn,
            &format!("SELECT id FROM series WHERE sort_title = '{title}'"),
        )
    };
    let held = id_of("Series");

    for title in ["Same", "Other", "Loose"] {
        let edited = id_of(title);
        let refused = crate::librarydoc::set_series_titles(
            &conn,
            edited,
            &titled(&[(title, true), ("Series", false)]),
        )
        .expect_err("a title another series holds");
        assert_eq!(
            refused,
            format!(
                "title `Series` already belongs to series {held}; refusing to give series \
                 {edited} the same text"
            ),
            "refused for `{title}`"
        );
    }
}

// --- A volume held under two directories (overlapping-libraries findings §0) -

use crate::tests::{a_copy_of, a_copy_of_one_volume, member_root_ids, the_member};

/// Spec §1: a byte-identical volume in two libraries is one work, with one
/// position per account. The second library's copy joins the member the
/// first made, so the work keeps its key, slug and position, and either
/// directory's `member_root` row leads to it.
#[test]
fn a_volume_held_in_two_libraries_is_one_work_of_one_member() {
    let (first, second) = a_copy_of_one_volume();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = scanned_root(&conn, first.path(), None);
    derive::derive(&conn).expect("derives the first library");
    let (work_id, key, slug): (i64, String, String) = conn
        .query_row("SELECT id, content_key, slug FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .expect("the one work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [work_id],
    )
    .expect("a position");
    let b = scanned_root(&conn, second.path(), None);
    assert_ne!(a.libraries[0], b.libraries[0], "the fixture: two libraries");

    let report = derive::derive(&conn).expect("derives both");

    assert_eq!(
        (report.members, report.merged, report.rekeyed),
        (1, 0, 0),
        "one member, no merge and no rekey"
    );
    assert_eq!(
        conn.query_row("SELECT id, content_key, slug FROM work", [], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })
        .expect("still one work"),
        (work_id, key, slug),
        "the same work, its key that of one member"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM member"),
        1,
        "one member"
    );
    assert_eq!(member_root_ids(&conn), vec![a.id, b.id], "held under both");
    for root in [a.id, b.id] {
        let slots: Vec<i64> = conn
            .prepare(
                "SELECT p.slot FROM member_root mr
                   JOIN member m ON m.id = mr.member_id
                   JOIN edition e ON e.id = m.edition_id
                   JOIN progress p ON p.work_id = e.work_id
                  WHERE mr.root_id = ?1",
            )
            .expect("prepare")
            .query_map([root], |r| r.get(0))
            .expect("query")
            .collect::<Result<_, _>>()
            .expect("rows");
        assert_eq!(slots, vec![2], "one position, read through root {root}");
    }
}

/// Two byte-identical files under one directory are a member and a spare:
/// as two members their pages would show twice. The first in walk order,
/// `Foo v01 again.cbz`, is the member, with the one `member_root` row, and
/// `Foo v01.cbz` its spare by bytes, not by name.
#[test]
fn two_byte_identical_files_under_one_directory_are_a_member_and_a_spare() {
    let dir = crate::tests::tempdir("derive-copy-one-directory");
    let archive = dir.path().join("Foo").join("Foo v01.cbz");
    crate::scan::tests::write_archive(&archive, 3);
    std::fs::copy(&archive, dir.path().join("Foo").join("Foo v01 again.cbz")).expect("copies");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (report.members, report.spares, report.merged),
        (1, 1, 0),
        "members, spares, merged"
    );
    assert_eq!(
        member_paths(&conn),
        [dir.path()
            .join("Foo")
            .join("Foo v01 again.cbz")
            .to_string_lossy()
            .into_owned()]
    );
    assert_eq!(member_root_ids(&conn), vec![root.id], "one row");
    assert_eq!(
        spare_rows_of(&conn, the_work(&conn)),
        [(
            "raw".to_owned(),
            0,
            dir.path()
                .join("Foo")
                .join("Foo v01.cbz")
                .to_string_lossy()
                .into_owned(),
            hashed(&conn, root.id, "Foo/Foo v01.cbz"),
            Some(root.id),
            3,
            "bytes".to_owned(),
            None
        )],
        "Foo v01.cbz, its spare by bytes"
    );
}

/// A directory of the library called `library` for `dir`, with its edition
/// key set to `edition` where one is given, scanned.
fn root_in(
    conn: &Connection,
    dir: &std::path::Path,
    library: &str,
    edition: Option<&str>,
) -> scan::Root {
    let root = scan::add_root_in(conn, dir, scan::InLibrary::Named(library)).expect("adds");
    if let Some(edition) = edition {
        scan::update_root(
            conn,
            root.id,
            &scan::RootPatch {
                edition_key: Some(Some(edition.to_string())),
                ..Default::default()
            },
        )
        .expect("sets the directory's edition");
    }
    let root = scan::roots(conn)
        .expect("lists")
        .into_iter()
        .find(|r| r.id == root.id)
        .expect("the directory just added");
    scan::scan_root(conn, &root).expect("scans");
    root
}

/// A store with libraries A (70) and B (80) and no directory yet.
fn libraries_a_and_b() -> Library {
    let library = Library::open_in_memory().expect("open");
    library
        .conn()
        .execute(
            "INSERT INTO library (id, name) VALUES (70, 'A'), (80, 'B')",
            [],
        )
        .expect("libraries");
    library
}

/// Every work with its series and volume, every member with its directory
/// and path, and every `member_root` row: what an unchanged pass must leave
/// as it found it.
fn store_shape(conn: &Connection) -> String {
    let works: Vec<(i64, String, Option<f64>)> = conn
        .prepare(
            "SELECT w.id, s.sort_title, w.volume FROM work w
               JOIN series s ON s.id = w.series_id ORDER BY w.id",
        )
        .and_then(|mut q| {
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("works");
    let members: Vec<(i64, String, i64, Option<i64>, String)> = conn
        .prepare(
            "SELECT e.work_id, e.key, m.ordinal, m.root_id, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id ORDER BY e.work_id, e.key, m.ordinal",
        )
        .and_then(|mut q| {
            q.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })?
            .collect()
        })
        .expect("members");
    let held: Vec<(String, i64)> = conn
        .prepare(
            "SELECT m.path, mr.root_id FROM member_root mr
               JOIN member m ON m.id = mr.member_id ORDER BY m.path, mr.root_id",
        )
        .and_then(|mut q| q.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect())
        .expect("member_root");
    format!("works {works:?}; members {members:?}; held {held:?}")
}

/// How far one derive over unchanged files moves the structure counter.
fn an_unchanged_pass_moves(conn: &Connection) -> i64 {
    let before = crate::structure::version(conn).expect("reads");
    derive::derive(conn).expect("derives");
    crate::structure::version(conn).expect("reads") - before
}

/// The series of the one work in the store.
fn the_series(conn: &Connection) -> String {
    conn.query_row(
        "SELECT s.sort_title FROM work w JOIN series s ON s.id = w.series_id",
        [],
        |r| r.get(0),
    )
    .expect("one work in one series")
}

/// `Foo/Foo v01.cbz` under library A's directory, and the same bytes at
/// `Bar/Bar v01.cbz` under library B's, so the two directories' rules name
/// one file in two series. With `b_older`, B's directory is added first and
/// has the lower root id. Returns A's directory, then B's.
fn a_copy_under_two_series(
    b_older: bool,
) -> (Library, scan::Root, scan::Root, [crate::tests::TempDir; 2]) {
    let a_dir = crate::tests::tempdir("derive-two-series-a");
    let archive = a_dir.path().join("Foo").join("Foo v01.cbz");
    write_archive(&archive, 3);
    let b_dir = crate::tests::tempdir("derive-two-series-b");
    std::fs::create_dir_all(b_dir.path().join("Bar")).expect("mkdir");
    std::fs::copy(&archive, b_dir.path().join("Bar").join("Bar v01.cbz")).expect("copies");
    let library = libraries_a_and_b();
    let (a, b) = {
        let conn = library.conn();
        if b_older {
            let b = root_in(&conn, b_dir.path(), "B", None);
            (root_in(&conn, a_dir.path(), "A", None), b)
        } else {
            let a = root_in(&conn, a_dir.path(), "A", None);
            (a, root_in(&conn, b_dir.path(), "B", None))
        }
    };
    (library, a, b, [a_dir, b_dir])
}

/// The ruling of 2026-11-04 on overlapping libraries: a byte-identical file
/// is one work however its directories' rules name it, held under both,
/// named by the oldest directory's rules, and written once per pass, so it
/// moves the structure counter as a copy both directories name alike does.
/// Each library's grant sees it.
#[test]
fn a_copy_whose_directories_name_it_in_two_series_is_one_work_held_under_both() {
    let alike = {
        let (first, second) = a_copy_of_one_volume();
        let library = libraries_a_and_b();
        let conn = library.conn();
        root_in(&conn, first.path(), "A", None);
        root_in(&conn, second.path(), "B", None);
        derive::derive(&conn).expect("derives");
        an_unchanged_pass_moves(&conn)
    };
    for b_older in [false, true] {
        let (library, a, b, _dirs) = a_copy_under_two_series(b_older);
        let conn = library.conn();
        assert_eq!(
            a.id < b.id,
            !b_older,
            "the fixture: the older directory has the lower id"
        );
        let report = derive::derive(&conn).expect("derives");
        let shape = store_shape(&conn);
        let series = if b_older { "Bar" } else { "Foo" };

        assert_eq!(report.works, 1, "b older {b_older}: written as one work");
        assert_eq!(
            scalar(&conn, "SELECT count(*) FROM work"),
            1,
            "b older {b_older}: one work"
        );
        assert_eq!(
            scalar(&conn, "SELECT count(*) FROM member"),
            1,
            "b older {b_older}: one member"
        );
        let mut both = vec![a.id, b.id];
        both.sort_unstable();
        assert_eq!(
            member_root_ids(&conn),
            both,
            "b older {b_older}: held under both"
        );
        assert_eq!(
            the_series(&conn),
            series,
            "b older {b_older}: named by the older directory's rules"
        );
        for pass in 1..=2 {
            assert_eq!(
                an_unchanged_pass_moves(&conn),
                alike,
                "b older {b_older}, pass {pass}: written once, as a copy named alike is"
            );
            assert_eq!(
                store_shape(&conn),
                shape,
                "b older {b_older}, pass {pass}: nothing moves"
            );
        }
        let slug: String = conn
            .query_row("SELECT slug FROM work", [], |r| r.get(0))
            .expect("the slug");
        for root in [a.id, b.id] {
            let seen =
                crate::browse::visible_editions(&conn, &crate::account::Access::roots(vec![root]))
                    .expect("reads");
            assert_eq!(
                seen.get(&slug).cloned(),
                Some(std::collections::HashSet::from(["raw".to_string()])),
                "b older {b_older}: the grant on directory {root} sees it"
            );
        }
    }
}

/// Removing either directory keeps the work and its reader's position, and
/// the next name is the remaining directory's.
#[test]
fn removing_either_directory_of_a_copy_named_in_two_series_keeps_the_work() {
    for b_older in [false, true] {
        for remove_a in [false, true] {
            let (library, a, b, _dirs) = a_copy_under_two_series(b_older);
            let conn = library.conn();
            derive::derive(&conn).expect("derives");
            let work_id = scalar(&conn, "SELECT id FROM work");
            conn.execute(
                "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
                [work_id],
            )
            .expect("a position");
            let (gone, kept, series) = if remove_a {
                (a.id, b.id, "Bar")
            } else {
                (b.id, a.id, "Foo")
            };
            let label = format!("b older {b_older}, removing {gone}");

            let (removal, _) = scan::remove_root(&conn, gone).expect("removes");

            assert_eq!(
                (removal.works, removal.positions),
                (0, 0),
                "{label}: nothing deleted"
            );
            assert_eq!(
                scalar(&conn, "SELECT id FROM work"),
                work_id,
                "{label}: the same work"
            );
            assert_eq!(
                scalar(
                    &conn,
                    "SELECT count(*) FROM progress WHERE work_id = (SELECT id FROM work)"
                ),
                1,
                "{label}: its position"
            );
            assert_eq!(
                member_root_ids(&conn),
                vec![kept],
                "{label}: held under the other"
            );
            assert_eq!(
                the_series(&conn),
                series,
                "{label}: named by the other's rules"
            );
        }
    }
}

/// A held primary is sticky across series too: a copy arriving under an
/// older directory whose rules name another series renames nothing.
#[test]
fn a_copy_named_in_another_series_arriving_under_an_older_directory_renames_nothing() {
    let (library, a, b, dirs) = a_copy_under_two_series(false);
    let conn = library.conn();
    assert!(a.id < b.id, "the fixture: A's directory is older");
    let held = dirs[0].path().join("Foo").join("Foo v01.cbz");
    let aside = crate::tests::tempdir("derive-two-series-aside");
    std::fs::rename(&held, aside.path().join("Foo v01.cbz")).expect("set aside");
    scan::scan_root(&conn, &a).expect("rescans A without it");
    derive::derive(&conn).expect("derives the work under B");
    let work_id = scalar(&conn, "SELECT id FROM work");
    let before = (
        the_member(&conn),
        crate::hand::path_for(&conn, work_id).expect("an address"),
    );
    assert_eq!(before.0.0, Some(b.id), "the fixture: held under B");
    assert_eq!(the_series(&conn), "Bar", "the fixture: named by B's rules");

    std::fs::rename(aside.path().join("Foo v01.cbz"), &held).expect("the copy arrives");
    scan::scan_root(&conn, &a).expect("rescans A");
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        (
            the_member(&conn),
            crate::hand::path_for(&conn, work_id).expect("an address"),
        ),
        before,
        "member.root_id, member.path and the document's address stay"
    );
    assert_eq!(the_series(&conn), "Bar", "and the name");
    assert_eq!(member_root_ids(&conn), vec![a.id, b.id], "held under both");
}

/// The members of `slug`'s `edition` in page order, each as whether `root`'s
/// grant sees it.
fn seen_through(conn: &Connection, root: i64, slug: &str, edition: &str) -> Vec<bool> {
    crate::browse::visible_members(
        conn,
        &crate::account::Access::roots(vec![root]),
        slug,
        Some(edition),
    )
    .expect("reads")
    .remove(edition)
    .unwrap_or_default()
    .into_iter()
    .map(|m| m.visible)
    .collect()
}

/// The slug of the work in `series`.
fn slug_in(conn: &Connection, series: &str) -> String {
    conn.query_row(
        "SELECT w.slug FROM work w JOIN series s ON s.id = w.series_id WHERE s.sort_title = ?1",
        [series],
        |r| r.get(0),
    )
    .expect("one work in the series")
}

/// A volume that shares one of its two files with another directory's
/// volume splits, per file (the ruling of 2026-11-04): the shared file is a
/// copy in the older directory's work, which B's grant sees narrowed to it,
/// and B's other file is a work of its own. The hidden member is the first,
/// so a narrowing that hid nothing would answer differently.
#[test]
fn a_volume_sharing_one_of_its_files_splits_per_file() {
    let a_dir = crate::tests::tempdir("derive-split-a");
    let b_dir = crate::tests::tempdir("derive-split-b");
    let shared = a_dir.path().join("Foo").join("Foo - v01 - part2.cbz");
    write_archive(&a_dir.path().join("Foo").join("Foo - v01 - part1.cbz"), 3);
    write_archive(&shared, 4);
    write_archive(&b_dir.path().join("Bar").join("Bar - v01 - part1.cbz"), 5);
    std::fs::copy(
        &shared,
        b_dir.path().join("Bar").join("Bar - v01 - part2.cbz"),
    )
    .expect("copies");
    let library = libraries_a_and_b();
    let conn = library.conn();
    let a = root_in(&conn, a_dir.path(), "A", None);
    let b = root_in(&conn, b_dir.path(), "B", None);
    assert!(a.id < b.id, "the fixture: A's directory is older");

    let report = derive::derive(&conn).expect("derives");
    let shape = store_shape(&conn);

    assert_eq!(report.works, 2, "two works");
    let foo = slug_in(&conn, "Foo");
    let bar = slug_in(&conn, "Bar");
    assert_eq!(
        seen_through(&conn, a.id, &foo, "raw"),
        [true, true],
        "A sees its volume whole"
    );
    assert_eq!(
        seen_through(&conn, b.id, &foo, "raw"),
        [false, true],
        "B sees A's volume narrowed to the shared file"
    );
    assert_eq!(
        seen_through(&conn, b.id, &bar, "raw"),
        [true],
        "and its other file as a work of its own"
    );
    assert!(
        seen_through(&conn, a.id, &bar, "raw")
            .iter()
            .all(|seen| !seen),
        "which A does not see"
    );
    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives");
        assert_eq!(
            (report.works, report.rekeyed),
            (2, 0),
            "pass {pass}: the same two works, rekeyed by nothing"
        );
        assert_eq!(store_shape(&conn), shape, "pass {pass}: nothing moves");
    }
}

/// The partial shape that only a per-file collapse settles: B's directories
/// give its volume a shared `raw` file and a `zh` file of its own, and `raw`
/// sorts first, so B's group would take `raw` as its hub and hash the key of
/// A's work. The shared file is a copy in A's work and `zh` is a work of B's.
#[test]
fn a_shared_hub_file_beside_an_edition_of_its_own_is_two_works() {
    let a_dir = crate::tests::tempdir("derive-hub-a");
    let raw_dir = crate::tests::tempdir("derive-hub-raw");
    let zh_dir = crate::tests::tempdir("derive-hub-zh");
    let archive = a_dir.path().join("Foo").join("Foo v01.cbz");
    write_archive(&archive, 3);
    std::fs::create_dir_all(raw_dir.path().join("Bar")).expect("mkdir");
    std::fs::copy(&archive, raw_dir.path().join("Bar").join("Bar v01.cbz")).expect("copies");
    write_archive(&zh_dir.path().join("Bar").join("Bar v01.cbz"), 4);
    let library = libraries_a_and_b();
    let conn = library.conn();
    let a = root_in(&conn, a_dir.path(), "A", None);
    let raw = root_in(&conn, raw_dir.path(), "B", None);
    let zh = root_in(&conn, zh_dir.path(), "B", Some("zh"));
    assert!(
        derive::DEFAULT_EDITION_KEY < "zh",
        "the fixture: the shared edition sorts first, so it would be B's hub"
    );

    derive::derive(&conn).expect("derives");
    let shape = store_shape(&conn);

    let foo = slug_in(&conn, "Foo");
    let bar = slug_in(&conn, "Bar");
    assert_ne!(foo, bar, "two works");
    let b_grant = crate::account::Access::roots(vec![raw.id, zh.id]);
    let b_sees = crate::browse::visible_editions(&conn, &b_grant).expect("reads");
    let a_sees = crate::browse::visible_editions(&conn, &crate::account::Access::roots(vec![a.id]))
        .expect("reads");
    let keys = |key: &str| Some(std::collections::HashSet::from([key.to_string()]));
    assert_eq!(
        b_sees.get(&foo).cloned(),
        keys("raw"),
        "B sees the shared file in A's work"
    );
    assert_eq!(b_sees.get(&bar).cloned(), keys("zh"), "and its own edition");
    assert_eq!(a_sees.get(&foo).cloned(), keys("raw"), "A sees its work");
    assert_eq!(a_sees.get(&bar), None, "and not B's edition");
    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives");
        assert_eq!(
            (report.works, report.rekeyed),
            (2, 0),
            "pass {pass}: the same two works, rekeyed by nothing"
        );
        assert_eq!(store_shape(&conn), shape, "pass {pass}: nothing moves");
    }
}

/// What removing a directory leaves of a work whose shared file the other
/// directory's rules name into another work: one work, the file one member of
/// it at the kept directory's copy, no member under no directory, the
/// reader's position carried onto it, and the rehearsal saying the work folds
/// and the position moves. Answers the reader's slot afterwards.
fn removing_the_directory_a_shared_file_was_named_by(
    conn: &Connection,
    gone: &scan::Root,
    kept: &scan::Root,
    slot: i64,
    label: &str,
) -> i64 {
    let (held, sha256, root): (i64, String, Option<i64>) = conn
        .query_row(
            "SELECT e.work_id, m.sha256, m.root_id FROM member m
               JOIN edition e ON e.id = m.edition_id
              WHERE (SELECT count(*) FROM member_root mr WHERE mr.member_id = m.id) = 2",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("the one member held under both directories");
    assert_eq!(
        root,
        Some(gone.id),
        "{label}: the fixture: the shared file is named by the directory removed"
    );
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', ?2)",
        rusqlite::params![held, slot],
    )
    .expect("a position");

    let (cost, rehearsed) = scan::removal_cost(conn, gone.id).expect("rehearses");
    assert_eq!(
        (cost.works, cost.positions),
        (0, 0),
        "{label}: the rehearsal deletes nothing"
    );
    assert_eq!(
        (
            rehearsed.emptied_works,
            rehearsed.moved_positions,
            rehearsed.lost_positions,
            rehearsed.unfolded_works,
        ),
        (1, 1, 0, 0),
        "{label}: the rehearsal folds the work and moves the position: {:?}",
        rehearsed.unfoldable
    );
    let (removal, _) = scan::remove_root(conn, gone.id).expect("removes");
    assert_eq!((removal.works, removal.positions), (0, 0), "{label}");

    assert_eq!(
        scalar(conn, "SELECT count(*) FROM work"),
        1,
        "{label}: no work is left holding the file twice"
    );
    let shared: Vec<(i64, Option<i64>, String)> = conn
        .prepare(
            "SELECT e.work_id, m.root_id, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id WHERE m.sha256 = ?1",
        )
        .and_then(|mut q| {
            q.query_map([&sha256], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("the shared file's members");
    assert_eq!(
        shared.len(),
        1,
        "{label}: one member holds the file: {shared:?}"
    );
    let (surviving, root, path) = &shared[0];
    assert_eq!(*root, Some(kept.id), "{label}: under the kept directory");
    assert!(
        path.starts_with(&kept.path.display().to_string()),
        "{label}: at its copy: {path}"
    );
    assert_eq!(
        scalar(conn, "SELECT count(*) FROM member WHERE root_id IS NULL"),
        0,
        "{label}: no member is left under no directory"
    );
    let positions: Vec<(i64, String, i64)> = conn
        .prepare("SELECT work_id, edition, slot FROM progress")
        .and_then(|mut q| {
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("positions");
    assert_eq!(
        positions.len(),
        1,
        "{label}: the position survives: {positions:?}"
    );
    assert_eq!(
        (positions[0].0, positions[0].1.as_str()),
        (*surviving, "raw"),
        "{label}: on the work holding the file"
    );
    for pass in 1..=2 {
        let report = derive::derive(conn).expect("derives");
        assert_eq!(
            (report.works, report.emptied_works, report.unfolded_works),
            (1, 0, 0),
            "{label}, pass {pass}: nothing more to fold"
        );
    }
    positions[0].2
}

/// The reviewer's second shape: B, the older directory, holds a volume of
/// three part files, one of them byte-identical to a part A's rules
/// file under another series; B goes. The shared file becomes a work of
/// A's, Bar is folded into it, and a reader on the shared file's second page
/// is on it still where nothing before it went.
#[test]
fn removing_the_older_directory_of_a_shared_part_folds_its_work_into_the_copys() {
    for shared_at in [0, 1] {
        let a_dir = crate::tests::tempdir("derive-fold-a");
        let b_dir = crate::tests::tempdir("derive-fold-b");
        let mut pages_before = 0;
        for (at, pages) in [3_usize, 5, 6].into_iter().enumerate() {
            let name = format!("Bar - v01 - part{}.cbz", at + 1);
            let pages = if at == shared_at { 4 } else { pages };
            write_archive(&b_dir.path().join("Bar").join(&name), pages);
            if at < shared_at {
                pages_before += i64::try_from(pages).expect("a few pages");
            }
        }
        std::fs::create_dir_all(a_dir.path().join("Foo")).expect("mkdir");
        std::fs::copy(
            b_dir
                .path()
                .join("Bar")
                .join(format!("Bar - v01 - part{}.cbz", shared_at + 1)),
            a_dir
                .path()
                .join("Foo")
                .join(format!("Foo - v01 - part{}.cbz", shared_at + 1)),
        )
        .expect("copies");
        let library = libraries_a_and_b();
        let conn = library.conn();
        let b = root_in(&conn, b_dir.path(), "B", None);
        let a = root_in(&conn, a_dir.path(), "A", None);
        assert!(b.id < a.id, "the fixture: B's directory is older");
        derive::derive(&conn).expect("derives");
        assert_eq!(
            scalar(&conn, "SELECT count(*) FROM work"),
            1,
            "the fixture: B's volume is one work, the shared file a copy in it"
        );
        let label = format!("shared file at {shared_at}");

        let slot = removing_the_directory_a_shared_file_was_named_by(
            &conn,
            &b,
            &a,
            pages_before + 1,
            &label,
        );

        assert_eq!(the_series(&conn), "Foo", "{label}: named by A's rules");
        if shared_at == 0 {
            assert_eq!(slot, 1, "{label}: on the shared file's second page");
        }
    }
}

/// Removing the directory a copy is named by hands the name to the oldest
/// directory left holding it, as a fresh store would: one file under A, B and
/// C, each naming it in a series of its own; A goes and B's rules name it.
#[test]
fn removing_the_primary_directory_of_a_copy_names_it_by_the_oldest_left() {
    let dirs: Vec<crate::tests::TempDir> = ["Foo", "Bar", "Baz"]
        .iter()
        .map(|series| crate::tests::tempdir(&format!("derive-oldest-{series}")))
        .collect();
    let archive = dirs[0].path().join("Foo").join("Foo v01.cbz");
    write_archive(&archive, 3);
    for (dir, series) in dirs.iter().zip(["Foo", "Bar", "Baz"]).skip(1) {
        std::fs::create_dir_all(dir.path().join(series)).expect("mkdir");
        std::fs::copy(
            &archive,
            dir.path().join(series).join(format!("{series} v01.cbz")),
        )
        .expect("copies");
    }
    let library = libraries_a_and_b();
    let conn = library.conn();
    let a = root_in(&conn, dirs[0].path(), "A", None);
    root_in(&conn, dirs[1].path(), "B", None);
    root_in(&conn, dirs[2].path(), "B", None);
    derive::derive(&conn).expect("derives");
    assert_eq!(the_series(&conn), "Foo", "the fixture: named by A's rules");

    scan::remove_root(&conn, a.id).expect("removes");

    assert_eq!(
        the_series(&conn),
        "Bar",
        "named by the older of the two left"
    );
}

/// The raw and zh shape with A removed: A's `raw` file is a copy in B's
/// `raw` directory, whose rules put it beside B's own `zh` edition in Bar. A
/// goes, and Foo is folded into Bar, the reader on its third page.
#[test]
fn removing_the_directory_of_a_shared_hub_file_folds_its_work_into_the_copys() {
    let a_dir = crate::tests::tempdir("derive-fold-hub-a");
    let raw_dir = crate::tests::tempdir("derive-fold-hub-raw");
    let zh_dir = crate::tests::tempdir("derive-fold-hub-zh");
    let archive = a_dir.path().join("Foo").join("Foo v01.cbz");
    write_archive(&archive, 3);
    std::fs::create_dir_all(raw_dir.path().join("Bar")).expect("mkdir");
    std::fs::copy(&archive, raw_dir.path().join("Bar").join("Bar v01.cbz")).expect("copies");
    write_archive(&zh_dir.path().join("Bar").join("Bar v01.cbz"), 4);
    let library = libraries_a_and_b();
    let conn = library.conn();
    let a = root_in(&conn, a_dir.path(), "A", None);
    let raw = root_in(&conn, raw_dir.path(), "B", None);
    root_in(&conn, zh_dir.path(), "B", Some("zh"));
    derive::derive(&conn).expect("derives");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        2,
        "the fixture: Foo, and Bar's `zh`"
    );

    let slot = removing_the_directory_a_shared_file_was_named_by(&conn, &a, &raw, 2, "hub");

    assert_eq!(the_series(&conn), "Bar", "named by B's rules");
    assert_eq!(slot, 2, "on the file's third page");
    let keys: Vec<String> = conn
        .prepare("SELECT key FROM edition ORDER BY key")
        .and_then(|mut q| q.query_map([], |r| r.get(0))?.collect())
        .expect("keys");
    assert_eq!(keys, ["raw", "zh"], "Bar holds the file beside its own");
}

/// The split volume with its older directory removed: A held Foo's part1 and
/// part2, and B held its own part1 and a copy of part2. Once A goes, B's rules
/// put part2 in Bar beside B's part1, and Foo's edition, part2 alone, is a run
/// of Bar's rather than the same list, so the fold is refused (O243). Foo
/// stays its own work, held under B, with its reader's position, and every
/// derive reports it unfolded until a fold can carry it. No derive after the
/// removal writes Foo, and B holds its file, so it is never marked missing
/// (spec §5).
#[test]
fn removing_the_older_directory_of_a_split_volume_leaves_its_work_unfolded() {
    let a_dir = crate::tests::tempdir("derive-unfolded-a");
    let b_dir = crate::tests::tempdir("derive-unfolded-b");
    let shared = a_dir.path().join("Foo").join("Foo - v01 - part2.cbz");
    write_archive(&a_dir.path().join("Foo").join("Foo - v01 - part1.cbz"), 3);
    write_archive(&shared, 4);
    write_archive(&b_dir.path().join("Bar").join("Bar - v01 - part1.cbz"), 5);
    std::fs::copy(
        &shared,
        b_dir.path().join("Bar").join("Bar - v01 - part2.cbz"),
    )
    .expect("copies");
    let library = libraries_a_and_b();
    let conn = library.conn();
    let a = root_in(&conn, a_dir.path(), "A", None);
    let b = root_in(&conn, b_dir.path(), "B", None);
    derive::derive(&conn).expect("derives");
    let work_in = |series: &str| {
        scalar(
            &conn,
            &format!(
                "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
                  WHERE s.sort_title = '{series}'"
            ),
        )
    };
    let (foo, bar) = (work_in("Foo"), work_in("Bar"));
    let sha256: String = conn
        .query_row(
            "SELECT sha256 FROM member WHERE path = ?1",
            [shared.display().to_string()],
            |r| r.get(0),
        )
        .expect("the shared file's member");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 4)",
        [foo],
    )
    .expect("a position on part2's second page");
    let refused = vec![format!(
        "work {foo} holds edition(s) `raw` with no digest-identical edition on work {bar}; \
         nothing was moved and nothing was deleted"
    )];

    let (cost, rehearsed) = scan::removal_cost(&conn, a.id).expect("rehearses");
    assert_eq!(
        (cost.works, cost.positions),
        (0, 0),
        "the rehearsal deletes nothing"
    );
    assert_eq!(
        (rehearsed.emptied_works, rehearsed.unfolded_works),
        (0, 1),
        "the rehearsal says Foo is not folded"
    );
    assert_eq!(rehearsed.unfoldable, refused, "in absorb's words");
    let (removal, derived) = scan::remove_root(&conn, a.id).expect("removes");
    assert_eq!((removal.works, removal.positions), (0, 0));
    assert_eq!(
        (derived.unfolded_works, derived.unfoldable.clone()),
        (1, refused.clone()),
        "the removal's own derive"
    );

    assert_eq!(scalar(&conn, "SELECT count(*) FROM work"), 2, "two works");
    let foos: Vec<(String, Option<i64>, String)> = conn
        .prepare(
            "SELECT m.sha256, m.root_id, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id WHERE e.work_id = ?1",
        )
        .and_then(|mut q| {
            q.query_map([foo], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("Foo's members");
    assert_eq!(foos.len(), 1, "Foo holds part2 alone: {foos:?}");
    assert_eq!(
        (foos[0].0.as_str(), foos[0].1),
        (sha256.as_str(), Some(b.id)),
        "under B"
    );
    assert!(
        foos[0].2.starts_with(&b.path.display().to_string()),
        "at B's copy: {}",
        foos[0].2
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM member WHERE root_id IS NULL"),
        0,
        "no member under no directory"
    );
    let unmarked = {
        let mut works = vec![(foo, false), (bar, false)];
        works.sort_unstable();
        works
    };
    assert_eq!(
        marks(&conn),
        unmarked,
        "B holds Foo's part2, so no work is marked, the unfolded Foo included"
    );
    let positions = || -> Vec<(i64, String, i64)> {
        conn.prepare("SELECT work_id, edition, slot FROM progress")
            .and_then(|mut q| {
                q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .expect("positions")
    };
    // Past the end of Foo's 4 pages: this removal rewrites no stored slot,
    // and this row, inserted with no anchor, is read at it (O244).
    assert_eq!(
        positions(),
        [(foo, "raw".to_string(), 4)],
        "the position stays on Foo"
    );

    let shape = store_shape(&conn);
    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives");
        assert_eq!(
            (
                report.emptied_works,
                report.unfolded_works,
                report.unfoldable
            ),
            (0, 1, refused.clone()),
            "pass {pass}: reported unfolded again"
        );
        assert_eq!(store_shape(&conn), shape, "pass {pass}: nothing moves");
        assert_eq!(marks(&conn), unmarked, "pass {pass}: no work is marked");
        assert_eq!(
            positions(),
            [(foo, "raw".to_string(), 4)],
            "pass {pass}: the position"
        );
    }
}

/// One edition's directory removed from a work of two: B, the oldest
/// directory, held Bar's `raw` part1, part2 and part3, C held Bar's `en` part1,
/// and A a copy of part2 under Foo. Once B goes, A's rules file part2 in a work
/// of Foo, while Bar's `en` keeps Bar written, so `derive::superseded` never
/// weighs it and its `raw`, part2 alone, stays beside Foo's. Both works hold
/// the file, as O243's ruling keeps them, with the reader's position where it
/// was and nothing reported but a kept edition, and neither is marked missing
/// (spec §5).
#[test]
fn removing_the_directory_of_one_of_two_editions_keeps_its_stale_edition_beside_the_copys_work() {
    let b_dir = crate::tests::tempdir("derive-two-editions-b");
    let c_dir = crate::tests::tempdir("derive-two-editions-c");
    let a_dir = crate::tests::tempdir("derive-two-editions-a");
    let bar = |c: usize| {
        b_dir
            .path()
            .join("Bar")
            .join(format!("Bar - v01 - part{c}.cbz"))
    };
    write_archive(&bar(1), 3);
    write_archive(&bar(2), 4);
    write_archive(&bar(3), 5);
    write_archive(&c_dir.path().join("Bar").join("Bar - v01 - part1.cbz"), 7);
    std::fs::create_dir_all(a_dir.path().join("Foo")).expect("mkdir");
    std::fs::copy(
        bar(2),
        a_dir.path().join("Foo").join("Foo - v01 - part2.cbz"),
    )
    .expect("copies");
    let library = libraries_a_and_b();
    let conn = library.conn();
    let b = root_in(&conn, b_dir.path(), "B", None);
    let c = root_in(&conn, c_dir.path(), "B", Some("en"));
    let a = root_in(&conn, a_dir.path(), "A", None);
    derive::derive(&conn).expect("derives");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        1,
        "the fixture: one work, Bar"
    );
    let bar_work = scalar(&conn, "SELECT id FROM work");
    let sha256: String = conn
        .query_row(
            "SELECT sha256 FROM member WHERE path = ?1",
            [b.path
                .join("Bar")
                .join("Bar - v01 - part2.cbz")
                .display()
                .to_string()],
            |r| r.get(0),
        )
        .expect("part2's member, named by B");
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT count(*) FROM member_root mr JOIN member m ON m.id = mr.member_id
                  WHERE m.sha256 = '{sha256}'"
            ),
        ),
        2,
        "the fixture: part2 is one member, held under B and A"
    );
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 4)",
        [bar_work],
    )
    .expect("a position on part2's second page");
    let reported = |r: &derive::DeriveReport| {
        (
            r.emptied_works,
            r.moved_positions,
            r.lost_positions,
            r.unfolded_works,
            r.kept_editions,
            r.unfoldable.clone(),
        )
    };
    let kept = (0, 0, 0, 0, 1, Vec::<String>::new());

    let (cost, rehearsed) = scan::removal_cost(&conn, b.id).expect("rehearses");
    assert_eq!(
        (cost.works, cost.positions),
        (0, 0),
        "the rehearsal deletes nothing"
    );
    assert_eq!(
        reported(&rehearsed),
        kept,
        "the rehearsal reports a kept edition and nothing else"
    );
    let (removal, derived) = scan::remove_root(&conn, b.id).expect("removes");
    assert_eq!((removal.works, removal.positions), (0, 0));
    assert_eq!(reported(&derived), kept, "the removal's own derive");

    assert_eq!(scalar(&conn, "SELECT count(*) FROM work"), 2, "two works");
    let foo_work = scalar(
        &conn,
        &format!("SELECT id FROM work WHERE id <> {bar_work}"),
    );
    let members_of = |work: i64| -> Vec<(String, String, Option<i64>, String)> {
        conn.prepare(
            "SELECT e.key, m.sha256, m.root_id, m.path FROM member m
               JOIN edition e ON e.id = m.edition_id WHERE e.work_id = ?1
              ORDER BY e.key, m.ordinal",
        )
        .and_then(|mut q| {
            q.query_map([work], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("a work's members")
    };
    let copy = a
        .path
        .join("Foo")
        .join("Foo - v01 - part2.cbz")
        .display()
        .to_string();
    let en = c
        .path
        .join("Bar")
        .join("Bar - v01 - part1.cbz")
        .display()
        .to_string();
    let bars = members_of(bar_work);
    assert_eq!(
        bars.iter()
            .map(|(key, _, root, path)| (key.as_str(), *root, path.as_str()))
            .collect::<Vec<_>>(),
        [
            ("en", Some(c.id), en.as_str()),
            ("raw", Some(a.id), copy.as_str())
        ],
        "Bar keeps `en` and its stale `raw`, at A's copy"
    );
    assert_eq!(bars[1].1, sha256, "the stale `raw` is part2");
    assert_eq!(
        members_of(foo_work),
        [("raw".to_string(), sha256.clone(), Some(a.id), copy.clone())],
        "Foo holds part2 at the same path"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM member WHERE root_id IS NULL"),
        0,
        "no member under no directory"
    );
    let unmarked = {
        let mut works = vec![(bar_work, false), (foo_work, false)];
        works.sort_unstable();
        works
    };
    assert_eq!(
        marks(&conn),
        unmarked,
        "A holds part2 and C holds `en`, so no work is marked"
    );
    let positions = || -> Vec<(i64, String, i64)> {
        conn.prepare("SELECT work_id, edition, slot FROM progress")
            .and_then(|mut q| {
                q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .expect("positions")
    };
    // Past the end of the stale `raw`'s 4 pages: this removal rewrites no
    // stored slot, and this row, inserted with no anchor, is read at it
    // (O244).
    assert_eq!(
        positions(),
        [(bar_work, "raw".to_string(), 4)],
        "the position stays on Bar's `raw`"
    );

    let shape = store_shape(&conn);
    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives");
        assert_eq!(reported(&report), kept, "pass {pass}: a kept edition again");
        assert_eq!(store_shape(&conn), shape, "pass {pass}: nothing moves");
        assert_eq!(marks(&conn), unmarked, "pass {pass}: no work is marked");
        assert_eq!(
            positions(),
            [(bar_work, "raw".to_string(), 4)],
            "pass {pass}: the position"
        );
    }
}

/// The primary copy is the one the work already names, so a copy appearing
/// under a directory of a lower id moves neither `member.path` nor the
/// work's document address.
#[test]
fn a_copy_under_an_older_directory_leaves_the_primary_where_it_was() {
    the_primary_stays_when_a_copy_arrives_under_an_older_directory("Foo v01.cbz", Address::Derived);
}

/// And for a work with no volume, which `held_work` finds by a member's path
/// rather than by its volume: the path it holds is the younger directory's.
#[test]
fn a_copy_of_a_volume_less_work_under_an_older_directory_leaves_the_primary_where_it_was() {
    the_primary_stays_when_a_copy_arrives_under_an_older_directory("Foo.cbz", Address::Derived);
}

/// And for a work a hand series has moved off the address its files resolve,
/// which `held_work` cannot find and content still does. Such a work is the
/// one with a hand document to keep at its address.
#[test]
fn a_copy_under_an_older_directory_leaves_the_primary_of_a_work_a_hand_series_moved() {
    the_primary_stays_when_a_copy_arrives_under_an_older_directory(
        "Foo v01.cbz",
        Address::HandSeries,
    );
}

/// The same for a hand volume.
#[test]
fn a_copy_under_an_older_directory_leaves_the_primary_of_a_work_a_hand_volume_moved() {
    the_primary_stays_when_a_copy_arrives_under_an_older_directory(
        "Foo v01.cbz",
        Address::HandVolume,
    );
}

/// And for a volume-less work a hand series moved, whose path probe is
/// scoped to the series its files resolve.
#[test]
fn a_copy_of_a_volume_less_work_under_an_older_directory_leaves_the_primary_a_hand_series_moved() {
    the_primary_stays_when_a_copy_arrives_under_an_older_directory("Foo.cbz", Address::HandSeries);
}

/// Where the work sits before the copy arrives.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Address {
    /// Where its files resolve.
    Derived,
    /// In a series a person chose.
    HandSeries,
    /// At a volume a person chose.
    HandVolume,
}

fn the_primary_stays_when_a_copy_arrives_under_an_older_directory(name: &str, address: Address) {
    let (first, second) = a_copy_of(name);
    let held = first.path().join("Foo").join(name);
    // A volume-less book alone in `Foo` would stand alone: a second one
    // beside it, in both directories, keeps it in the series `Foo`.
    let beside = (!name.contains(" v01")).then(|| {
        let beside = first.path().join("Foo").join("Foo Extra.cbz");
        write_archive(&beside, 2);
        std::fs::copy(&beside, second.path().join("Foo").join("Foo Extra.cbz"))
            .expect("copies the book beside it");
        "Foo Extra.cbz"
    });
    let moved = crate::tests::tempdir("derive-copy-aside");
    std::fs::rename(&held, moved.path().join(name)).expect("set aside");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = scanned_root(&conn, first.path(), None);
    let b = scanned_root(&conn, second.path(), None);
    assert!(a.id < b.id, "the fixture: the empty directory is older");
    derive::derive(&conn).expect("derives the work under the younger");
    let member = |conn: &Connection| -> (Option<i64>, String, i64, i64) {
        conn.query_row(
            "SELECT m.root_id, m.path, m.id, e.work_id FROM member m
               JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE '%/Foo/' || ?1",
            [name],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .expect("the work's one member")
    };
    let work_id = member(&conn).3;
    let the_member = |conn: &Connection| {
        let (root, path, ..) = member(conn);
        (root, path)
    };
    let before = (
        the_member(&conn),
        crate::hand::path_for(&conn, work_id).expect("an address"),
    );
    assert_eq!(
        before.0.0,
        Some(b.id),
        "the fixture: held under the younger"
    );
    let volume: Option<f64> = conn
        .query_row("SELECT volume FROM work WHERE id = ?1", [work_id], |r| {
            r.get(0)
        })
        .expect("the work's volume");
    assert_eq!(
        volume.is_none(),
        beside.is_some(),
        "the fixture: a volume-less work only where the name carries none"
    );
    match address {
        Address::Derived => {}
        Address::HandSeries => {
            conn.execute("INSERT INTO series (sort_title) VALUES ('Elsewhere')", [])
                .expect("a series of a person's choosing");
            conn.execute(
                "UPDATE work SET series_id_hand = ?1, series_id = ?1 WHERE id = ?2",
                [conn.last_insert_rowid(), work_id],
            )
            .expect("a hand series");
        }
        Address::HandVolume => {
            conn.execute(
                "UPDATE work SET volume_hand = 7, volume = 7 WHERE id = ?1",
                [work_id],
            )
            .expect("a hand volume");
        }
    }
    let at: (String, Option<f64>) = conn
        .query_row(
            "SELECT series.sort_title, work.volume FROM work
               JOIN series ON series.id = work.series_id
              WHERE work.id = ?1",
            [work_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the work's address");
    assert_eq!(
        at == ("Foo".to_string(), volume),
        address == Address::Derived,
        "the fixture: off the address its files resolve only where a hand value moved it"
    );

    std::fs::rename(moved.path().join(name), &held).expect("the copy arrives");
    scan::scan_root(&conn, &a).expect("rescans the older");
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        (
            the_member(&conn),
            crate::hand::path_for(&conn, work_id).expect("an address"),
        ),
        before,
        "member.root_id, member.path and the document's address stay"
    );
    let held_under: Vec<i64> = conn
        .prepare("SELECT root_id FROM member_root WHERE member_id = ?1 ORDER BY root_id")
        .and_then(|mut stmt| stmt.query_map([member(&conn).2], |r| r.get(0))?.collect())
        .expect("reads where the member is held");
    assert_eq!(held_under, vec![a.id, b.id], "held under both");
}

/// A document reimport deletes and reinserts the members, and both
/// directories come back with the member, the column on the one its path
/// names.
#[test]
fn a_document_reimport_over_a_copied_volume_keeps_both_directories() {
    let (first, second) = a_copy_of_one_volume();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = scanned_root(&conn, first.path(), None);
    let b = scanned_root(&conn, second.path(), None);
    derive::derive(&conn).expect("derives");
    let work_id = scalar(&conn, "SELECT id FROM work");
    let before = the_member(&conn);
    assert_eq!(member_root_ids(&conn), vec![a.id, b.id], "the fixture");

    let doc = crate::project::sidecar(&conn, work_id).expect("projects");
    let reimported =
        crate::import::sidecar(&conn, &doc, &first.path().join("taiyaku.json")).expect("reimports");

    assert_eq!(reimported, work_id, "the same work");
    assert_eq!(member_root_ids(&conn), vec![a.id, b.id], "both directories");
    assert_eq!(the_member(&conn), before, "and the primary's");
}

/// Two directories of one library holding a copy are one member too. A work
/// that holds the copy twice, its key hashing two digests, is rekeyed once,
/// and counted.
#[test]
fn two_directories_of_one_library_holding_a_copy_are_one_member_rekeyed_once() {
    let (first, second) = a_copy_of_one_volume();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let mut roots = Vec::new();
    for dir in [first.path(), second.path()] {
        let root = scan::add_root_in(&conn, dir, scan::InLibrary::Named("Manga")).expect("adds");
        scan::scan_root(&conn, &root).expect("scans");
        roots.push(root);
    }
    derive::derive(&conn).expect("derives");
    let work_id = scalar(&conn, "SELECT id FROM work");
    // The copy as a second member, keyed on both digests.
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1, ?1, sha256, pages, ?2 FROM member",
        rusqlite::params![
            second
                .path()
                .join("Foo")
                .join("Foo v01.cbz")
                .to_string_lossy(),
            roots[1].id
        ],
    )
    .expect("the second copy as a member");
    let doubled =
        crate::identity::content_key(&crate::project::sidecar(&conn, work_id).expect("projects"))
            .expect("keys");
    conn.execute(
        "UPDATE work SET content_key = ?1 WHERE id = ?2",
        rusqlite::params![doubled, work_id],
    )
    .expect("keyed on both");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (report.members, report.rekeyed),
        (1, 1),
        "rekeyed to one member"
    );
    assert_eq!(scalar(&conn, "SELECT count(*) FROM member"), 1);
    assert_eq!(
        scalar(&conn, "SELECT id FROM work"),
        work_id,
        "the same work"
    );
    assert_eq!(
        member_root_ids(&conn),
        vec![roots[0].id, roots[1].id],
        "held under both"
    );
    let again = derive::derive(&conn).expect("derives again");
    assert_eq!(again.rekeyed, 0, "once");
}

/// The derived copy pair, with a group naming the member's candidate as
/// `write_roots` receives it: primary under `primary`, a copy under `copy`.
fn copied_group(conn: &Connection, primary: (i64, &str), copy: (i64, &str)) -> super::Group {
    let mut group = super::Group {
        series: Some("Foo".to_string()),
        volume: Some(1.0),
        through: None,
        issue: None,
        reading_place: None,
        no_volume: false,
        entry: false,
        between: None,
        entry_address: None,
        editions: BTreeMap::new(),
        shown_by: BTreeMap::new(),
        copy_of: BTreeMap::new(),
        automatic: BTreeMap::new(),
        hub_hint: None,
    };
    let (sha256, pages): (String, u32) = conn
        .query_row("SELECT sha256, pages FROM member", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("the one member");
    group.editions.insert(
        derive::DEFAULT_EDITION_KEY.to_string(),
        vec![super::Candidate {
            path: primary.1.to_string(),
            rel_path: "Foo/Foo v01.cbz".to_string(),
            root_id: primary.0,
            sha256,
            pages,
            format: taiyaku_read::Format::Zip,
            chapter: None,
            place: None,
            layout: None,
            part: None,
            title: None,
            kind: None,
            language: None,
            copies: vec![super::CopyAt {
                root_id: copy.0,
                path: copy.1.to_string(),
                rel_path: "Foo/Foo v01.cbz".to_string(),
                frozen: false,
            }],
            spares: Vec::new(),
            frozen: false,
            held_by_rule: false,
            series_rule: None,
            volume_hint: None,
            joined_by: None,
            beside: false,
        }],
    );
    group
}

/// The primary is kept where the same edition holds the bytes, not where
/// another edition's member of them sits: `raw` holds them under b, the
/// omnibus under a, and b's entry is put before a's.
#[test]
fn keep_primaries_reads_the_candidates_own_edition() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/a'), (2, '/b')",
        [],
    )
    .expect("roots");
    seed_work_at(
        &conn,
        1,
        "held",
        &[
            ("raw", "/b/Foo/Foo v01.cbz", "same"),
            ("omni", "/a/Omni.cbz", "same"),
        ],
        Some(2),
    );
    conn.execute(
        "UPDATE member SET root_id = 1 WHERE path = '/a/Omni.cbz'",
        [],
    )
    .expect("the omnibus member under a");
    let staged: Vec<super::Staged> = [(1, "/a/Foo/Foo v01.cbz"), (2, "/b/Foo/Foo v01.cbz")]
        .into_iter()
        .map(|(root_id, path)| {
            let mut group = copied_group(&conn, (root_id, path), (root_id, path));
            let mut candidate = group
                .editions
                .remove(derive::DEFAULT_EDITION_KEY)
                .expect("raw")
                .remove(0);
            candidate.copies.clear();
            super::Staged {
                candidate,
                series: Some("Foo".to_string()),
                volume: Some(1.0),
                through: None,
                issue: None,
                reading_place: None,
                no_volume: false,
                edition_key: derive::DEFAULT_EDITION_KEY.to_string(),
                titled: None,
                unless_held: None,
                by_name: false,
            }
        })
        .collect();
    let sha256 = staged[0].candidate.sha256.clone();
    let mut at = [0, 1];

    super::keep_primaries(&conn, &sha256, &staged, &mut at).expect("reads");

    let first = &staged[at[0]].candidate;
    assert_eq!(
        (first.root_id, first.path.as_str()),
        (2, "/b/Foo/Foo v01.cbz"),
        "the primary is the copy raw holds"
    );
}

/// An entry of `sha256` at `path` under directory `root_id`, keyed `raw`.
fn staged_at(root_id: i64, path: &str, sha256: &str) -> super::Staged {
    super::Staged {
        candidate: super::Candidate {
            path: path.to_string(),
            rel_path: path
                .splitn(3, '/')
                .nth(2)
                .expect("under a root")
                .to_string(),
            root_id,
            sha256: sha256.to_string(),
            pages: 1,
            format: taiyaku_read::Format::Zip,
            chapter: None,
            place: None,
            layout: None,
            part: None,
            title: None,
            kind: None,
            language: None,
            copies: Vec::new(),
            spares: Vec::new(),
            frozen: false,
            held_by_rule: false,
            series_rule: None,
            volume_hint: None,
            joined_by: None,
            beside: false,
        },
        series: Some("Foo".to_string()),
        volume: Some(1.0),
        through: None,
        issue: None,
        reading_place: None,
        no_volume: false,
        edition_key: derive::DEFAULT_EDITION_KEY.to_string(),
        titled: None,
        unless_held: None,
        by_name: false,
    }
}

/// Walk order decides between directories, and a member's own path only in
/// the first, the primary's (copies spec §1). A store from before copies
/// holds a member of the bytes under a and one under b, each at its own path.
/// Under a the member's file leads the one walked before it; under b the file
/// walked first leads the member's, as it will once b's member is folded.
#[test]
fn keep_primaries_reads_a_members_own_path_in_the_primarys_directory_only() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/a'), (2, '/b')",
        [],
    )
    .expect("roots");
    let key = derive::DEFAULT_EDITION_KEY;
    seed_work_at(
        &conn,
        1,
        "a",
        &[(key, "/a/Foo/Foo v01.cbz", "same")],
        Some(1),
    );
    seed_work_at(
        &conn,
        2,
        "b",
        &[(key, "/b/Spare/Spare v01.cbz", "same")],
        Some(2),
    );
    let staged = [
        (1, "/a/Bar/Foo v01.cbz"),
        (1, "/a/Foo/Foo v01.cbz"),
        (2, "/b/Other/Other v01.cbz"),
        (2, "/b/Spare/Spare v01.cbz"),
    ]
    .map(|(root_id, path)| staged_at(root_id, path, "same"));
    let mut at = [0, 1, 2, 3];

    super::keep_primaries(&conn, "same", &staged, &mut at).expect("reads");

    assert_eq!(
        at.map(|i| staged[i].candidate.path.as_str()),
        [
            "/a/Foo/Foo v01.cbz",
            "/a/Bar/Foo v01.cbz",
            "/b/Other/Other v01.cbz",
            "/b/Spare/Spare v01.cbz"
        ],
        "under a the file at its member's path, then the one walked before it, then b's in walk \
         order"
    );
}

/// Where each file of `sha256` sits: its edition's key, its name, and its
/// spare's `how`, `None` for a member.
fn where_the_bytes_sit(conn: &Connection, sha256: &str) -> Vec<(String, String, Option<String>)> {
    conn.prepare(
        "SELECT e.key, m.path, NULL FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE m.sha256 = ?1
         UNION ALL
         SELECT e.key, s.path, s.how FROM spare s JOIN edition e ON e.id = s.edition_id
          WHERE s.sha256 = ?1
         ORDER BY 1, 2",
    )
    .and_then(|mut s| {
        s.query_map([sha256], |r| {
            let path: String = r.get(1)?;
            let name = path.rsplit('/').next().unwrap_or_default().to_owned();
            Ok((r.get(0)?, name, r.get(2)?))
        })?
        .collect()
    })
    .expect("reads where the bytes sit")
}

/// A directory added as a root, named `name`, and its root.
fn a_root_named(conn: &Connection, name: &str) -> (crate::tests::TempDir, crate::scan::Root) {
    let dir = crate::tests::tempdir(name);
    let root = scan::add_root(conn, dir.path()).expect("adds the directory");
    (dir, root)
}

/// Writes part10's bytes again as `Foo v03 part10 again.cbz` beside it.
fn part10_again(dir: &std::path::Path) {
    let foo = dir.join("Foo");
    write_archive_labelled(
        &foo.join("Foo v03 part10 again.cbz"),
        3,
        "jpg",
        &foo.join("Foo v03 part10.cbz").to_string_lossy(),
    );
}

/// The copies switch of the library holding `root`.
fn copies_switch(conn: &Connection, root: &crate::scan::Root, on: bool) {
    let library = *root.libraries.first().expect("a directory is in a library");
    crate::libraries::set_each_copy_an_edition(conn, library, on).expect("sets the switch");
}

/// The digest the walk stored for `rel_path`.
fn walked(conn: &Connection, rel_path: &str) -> String {
    conn.query_row(
        "SELECT sha256 FROM scan_entry WHERE rel_path = ?1",
        [rel_path],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("{rel_path} is hashed: {e}"))
}

/// A file its group's stored state holds keeps its place over its bytes
/// again arriving under its directory and named first in walk order, as a
/// copy edition's member (the copies switch on) or a spare by name (off),
/// the bytes arriving with `Foo v03.cbz`, which makes part10 so, or after it:
/// part10 stays, `Foo v03 part10 again.cbz` is its bytes spare, and a second
/// derive writes nothing. Held as a member of `raw` alone, part10 trades
/// places with it at the derive after it stops being one.
#[test]
fn a_held_file_keeps_its_place_over_its_bytes_again_wherever_its_group_holds_it() {
    let cases = [
        ("switch on, with v03", true, true),
        ("switch on, after v03", true, false),
        ("switch off, with v03", false, true),
        ("switch off, after v03", false, false),
    ];
    let (mut answers, mut expected) = (Vec::new(), Vec::new());
    for (at, (case, on, with_v03)) in cases.into_iter().enumerate() {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (dir, root) = a_root_named(&conn, &format!("derive-held-bytes-{at}"));
        let foo = dir.path().join("Foo");
        write_archive(&foo.join("Foo v03 part09.cbz"), 3);
        write_archive(&foo.join("Foo v03 part10.cbz"), 3);
        scan::scan_root(&conn, &root).expect("walks the parts");
        derive::derive(&conn).expect("derives the parts");
        copies_switch(&conn, &root, on);
        write_archive(&foo.join("Foo v03.cbz"), 7);
        if !with_v03 {
            scan::scan_root(&conn, &root).expect("walks v03");
            derive::derive(&conn).expect("derives v03");
        }
        part10_again(dir.path());
        scan::scan_root(&conn, &root).expect("walks the bytes again");
        derive::derive(&conn).expect("derives their arrival");
        let part10 = walked(&conn, "Foo/Foo v03 part10.cbz");
        let arrived = where_the_bytes_sit(&conn, &part10);
        let changes = conn.total_changes();
        derive::derive(&conn).expect("derives again");
        answers.push((
            case,
            arrived,
            conn.total_changes() - changes,
            where_the_bytes_sit(&conn, &part10),
        ));
        let (key, how) = if on {
            ("raw-2", None)
        } else {
            ("raw", Some("name"))
        };
        let kept = vec![
            (
                key.to_owned(),
                "Foo v03 part10 again.cbz".to_owned(),
                Some("bytes".to_owned()),
            ),
            (
                key.to_owned(),
                "Foo v03 part10.cbz".to_owned(),
                how.map(str::to_owned),
            ),
        ];
        expected.push((case, kept.clone(), 0, kept));
    }

    assert_eq!(
        answers, expected,
        "(the case, where part10's bytes sit after their arrival, the rows a second derive changes, \
         where they sit after it)"
    );
}

/// The same four files derived from scratch give one answer whatever was
/// pressed before: walk order names `Foo v03 part10 again.cbz` first, so it
/// holds the place and part10 is its bytes spare, with the switch set from the
/// start or set after a derive the other way, and a second derive writes
/// nothing.
#[test]
fn the_same_files_from_scratch_give_one_answer_whatever_was_pressed_before() {
    let cases = [
        ("off", &[false][..]),
        ("on", &[true][..]),
        ("off, then on", &[false, true][..]),
        ("on, then off", &[true, false][..]),
    ];
    let (mut answers, mut expected) = (Vec::new(), Vec::new());
    for (at, (case, presses)) in cases.into_iter().enumerate() {
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let (dir, root) = a_root_named(&conn, &format!("derive-scratch-bytes-{at}"));
        let foo = dir.path().join("Foo");
        write_archive(&foo.join("Foo v03 part09.cbz"), 3);
        write_archive(&foo.join("Foo v03 part10.cbz"), 3);
        write_archive(&foo.join("Foo v03.cbz"), 7);
        part10_again(dir.path());
        scan::scan_root(&conn, &root).expect("walks the four files");
        for &on in presses {
            copies_switch(&conn, &root, on);
            derive::derive(&conn).expect("derives");
        }
        let part10 = walked(&conn, "Foo/Foo v03 part10.cbz");
        let derived = where_the_bytes_sit(&conn, &part10);
        let changes = conn.total_changes();
        derive::derive(&conn).expect("derives again");
        answers.push((case, derived, conn.total_changes() - changes));
        let on = presses.last().copied().unwrap_or_default();
        let (key, how) = if on {
            ("raw-2", None)
        } else {
            ("raw", Some("name"))
        };
        expected.push((
            case,
            vec![
                (
                    key.to_owned(),
                    "Foo v03 part10 again.cbz".to_owned(),
                    how.map(str::to_owned),
                ),
                (
                    key.to_owned(),
                    "Foo v03 part10.cbz".to_owned(),
                    Some("bytes".to_owned()),
                ),
            ],
            0,
        ));
    }

    assert_eq!(
        answers, expected,
        "(the switch's presses, where part10's bytes sit, the rows a second derive changes)"
    );
}

/// A spare whose bytes sit under two directories is shown again where it was
/// held, whatever was pressed before: `Foo v01.cbz` held under b, its bytes
/// arriving later under a, then `Foo v01b.cbz`, a page longer, under both.
/// v01 is picked back at once, or after v01b was shown and picked; or, the
/// copies switch on, it stays `raw-2` or the switch goes off and on again.
/// Each time v01 is the member at b's path, the document is under its hub's
/// first member's directory, the work keeps its id and a derive after each
/// derive writes nothing.
#[test]
fn a_spare_under_two_directories_is_shown_again_where_it_was_held_whatever_was_pressed_before() {
    #[derive(Clone, Copy)]
    enum Press {
        Pick(&'static str),
        Derive,
        Switch(bool),
    }
    let histories: [(&str, bool, &[Press]); 4] = [
        (
            "pick v01 at once",
            false,
            &[Press::Pick("v01"), Press::Derive],
        ),
        (
            "v01b shown and picked, then v01 picked",
            false,
            &[
                Press::Derive,
                Press::Pick("v01b"),
                Press::Derive,
                Press::Pick("v01"),
                Press::Derive,
            ],
        ),
        ("the switch on", true, &[Press::Derive]),
        (
            "the switch on, off, on",
            true,
            &[
                Press::Derive,
                Press::Switch(false),
                Press::Derive,
                Press::Switch(true),
                Press::Derive,
            ],
        ),
    ];
    let (mut answers, mut expected) = (Vec::new(), Vec::new());
    for (case, on, presses) in histories {
        let (first, second) = crate::tests::a_copy_of("Foo v01.cbz");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let v01_at_a = first.path().join("Foo").join("Foo v01.cbz");
        let aside = crate::tests::tempdir("derive-two-dirs-aside");
        std::fs::rename(&v01_at_a, aside.path().join("Foo v01.cbz")).expect("set aside");
        let roots = [first.path(), second.path()].map(|dir| {
            scan::add_root_in(&conn, dir, scan::InLibrary::Named("Manga")).expect("adds")
        });
        let [a, b] = &roots;
        for root in &roots {
            scan::scan_root(&conn, root).expect("walks");
        }
        derive::derive(&conn).expect("derives v01 under b");
        std::fs::rename(aside.path().join("Foo v01.cbz"), &v01_at_a).expect("arrives under a");
        scan::scan_root(&conn, a).expect("walks a");
        derive::derive(&conn).expect("derives its bytes under a");
        let work_id = scalar(&conn, "SELECT id FROM work");
        let v01 = walked(&conn, "Foo/Foo v01.cbz");
        // v01b is hashed by the first derive that reads it.
        let digest = |rel_path: &str| -> Option<String> {
            conn.query_row(
                "SELECT MAX(sha256) FROM scan_entry WHERE rel_path = ?1",
                [rel_path],
                |r| r.get(0),
            )
            .expect("reads a digest")
        };
        if on {
            copies_switch(&conn, a, true);
        }
        let v01b_at_b = second.path().join("Foo").join("Foo v01b.cbz");
        write_archive(&v01b_at_b, 4);
        std::fs::copy(&v01b_at_b, first.path().join("Foo").join("Foo v01b.cbz"))
            .expect("v01b under a too");
        for root in &roots {
            scan::scan_root(&conn, root).expect("walks v01b");
        }
        let mut again = Vec::new();
        for &press in presses {
            match press {
                Press::Pick(name) => {
                    let (picked, other) = if name == "v01" {
                        (Some(v01.clone()), digest("Foo/Foo v01b.cbz"))
                    } else {
                        (digest("Foo/Foo v01b.cbz"), Some(v01.clone()))
                    };
                    let picked = picked.expect("a copy hashed before its pick");
                    let others: Vec<String> = other.into_iter().collect();
                    crate::copies::put_pick(&conn, &picked, None, &others).expect("picks");
                }
                Press::Derive => {
                    derive::derive(&conn).expect("derives");
                    let changes = conn.total_changes();
                    derive::derive(&conn).expect("derives again");
                    again.push(conn.total_changes() - changes);
                }
                Press::Switch(on) => copies_switch(&conn, a, on),
            }
        }
        let under = |path: &std::path::Path| -> (&str, String) {
            let (letter, root) = if path.starts_with(&a.path) {
                ("a", &a.path)
            } else {
                ("b", &b.path)
            };
            let rest = path.strip_prefix(root).expect("under a directory");
            (letter, rest.to_string_lossy().into_owned())
        };
        let sits = |sha256: &str| -> Vec<(String, String, &str, String)> {
            let mut rows: Vec<(String, String, String)> = conn
                .prepare(
                    "SELECT 'member', e.key, m.path FROM member m
                       JOIN edition e ON e.id = m.edition_id WHERE m.sha256 = ?1
                     UNION ALL
                     SELECT s.how, e.key, s.path FROM spare s
                       JOIN edition e ON e.id = s.edition_id WHERE s.sha256 = ?1",
                )
                .and_then(|mut q| {
                    q.query_map([sha256], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                        .collect()
                })
                .expect("reads where the bytes sit");
            rows.sort();
            rows.into_iter()
                .map(|(kind, key, path)| {
                    let (letter, rest) = under(std::path::Path::new(&path));
                    (kind, key, letter, rest)
                })
                .collect()
        };
        let v01b = walked(&conn, "Foo/Foo v01b.cbz");
        let held: i64 = conn
            .query_row(
                "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.sha256 = ?1",
                [&v01],
                |r| r.get(0),
            )
            .expect("v01 is a member");
        let key: String = conn
            .query_row("SELECT content_key FROM work WHERE id = ?1", [held], |r| {
                r.get(0)
            })
            .expect("the work's key");
        let address = crate::hand::path_for(&conn, held)
            .expect("reads the address")
            .expect("an address");
        let (letter, rest) = under(&address);
        answers.push((
            case,
            sits(&v01),
            sits(&v01b),
            (letter, rest == format!(".taiyaku/{key}.library.json")),
            held == work_id,
            again,
        ));
        let row = |kind: &str, key: &str, dir: &'static str, name: &str| {
            (kind.to_owned(), key.to_owned(), dir, format!("Foo/{name}"))
        };
        let (v01_sits, v01b_sits, hub) = if on {
            (
                vec![row("member", "raw-2", "b", "Foo v01.cbz")],
                vec![row("member", "raw", "a", "Foo v01b.cbz")],
                "a",
            )
        } else {
            (
                vec![row("member", "raw", "b", "Foo v01.cbz")],
                vec![
                    row("name", "raw", "a", "Foo v01b.cbz"),
                    row("name", "raw", "b", "Foo v01b.cbz"),
                ],
                "b",
            )
        };
        let derives = presses
            .iter()
            .filter(|press| matches!(press, Press::Derive))
            .count();
        expected.push((
            case,
            v01_sits,
            v01b_sits,
            (hub, true),
            true,
            vec![0; derives],
        ));
    }

    assert_eq!(
        answers, expected,
        "(the presses, where v01's bytes sit, where v01b's sit, (the document's directory, at \
         the work's key), the work kept, the rows a derive after each derive changes)"
    );
}

/// Migration 018's `member_root_on_update` deletes the old directory's row
/// when the primary moves, though that directory still holds a copy;
/// `write_roots` writes the rows after the column, so both stay.
#[test]
fn a_primary_moving_to_another_copy_keeps_both_directories() {
    let (first, second) = a_copy_of_one_volume();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = scanned_root(&conn, first.path(), None);
    let b = scanned_root(&conn, second.path(), None);
    derive::derive(&conn).expect("derives");
    let work_id = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        the_member(&conn).0,
        Some(a.id),
        "the fixture: primary under a"
    );
    let group = copied_group(&conn, (b.id, "/b"), (a.id, "/a"));
    let mut report = derive::DeriveReport::default();

    super::write_roots(&conn, work_id, &group, &mut report).expect("writes");

    assert_eq!(the_member(&conn).0, Some(b.id), "the primary moved");
    assert_eq!(member_root_ids(&conn), vec![a.id, b.id], "and both stay");
}

/// A copy's directory removed while the derive runs gets no row and is
/// counted, as a primary's is; the primary's row stays.
#[test]
fn a_copys_directory_removed_mid_derive_is_counted_and_gets_no_row() {
    let (first, second) = a_copy_of_one_volume();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = scanned_root(&conn, first.path(), None);
    let b = scanned_root(&conn, second.path(), None);
    derive::derive(&conn).expect("derives");
    let work_id = scalar(&conn, "SELECT id FROM work");
    let group = copied_group(&conn, (a.id, "/a"), (b.id, "/b"));
    conn.execute("DELETE FROM root WHERE id = ?1", [b.id])
        .expect("removes the copy's directory");
    let mut report = derive::DeriveReport::default();

    super::write_roots(&conn, work_id, &group, &mut report)
        .expect("a vanished copy's directory does not fail the write");

    assert_eq!(report.root_removed_mid_derive, 1, "counted");
    assert_eq!(member_root_ids(&conn), vec![a.id], "the primary's row only");
    assert_eq!(the_member(&conn).0, Some(a.id));
}

/// What the comparison below compares: every work, edition, member, position
/// and note, each by its work's content key rather than its id, and each
/// member by its path under `top` and its digest. Root ids are left out.
fn rows_root_ids_aside(conn: &Connection, top: &std::path::Path) -> Vec<String> {
    let top = top
        .canonicalize()
        .expect("canonical")
        .to_string_lossy()
        .into_owned();
    let rows = |sql: &str| -> Vec<String> {
        conn.prepare(sql)
            .expect(sql)
            .query_map([], |r| r.get::<_, String>(0))
            .expect(sql)
            .collect::<rusqlite::Result<_>>()
            .expect(sql)
    };
    [
        "SELECT 'work ' || content_key || ' ' || slug || ' ' || ifnull(volume, '-') || ' '
                || title || ' ' || ifnull(title_hand, '-') || ' ' || reading || ' ' || hub
           FROM work ORDER BY content_key",
        "SELECT 'edition ' || w.content_key || ' ' || e.key
           FROM edition e JOIN work w ON w.id = e.work_id ORDER BY w.content_key, e.key",
        "SELECT 'member ' || w.content_key || ' ' || e.key || ' ' || m.ordinal || ' '
                || m.path || ' ' || m.pages || ' ' || m.sha256
           FROM member m JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
          ORDER BY w.content_key, e.key, m.ordinal",
        "SELECT 'progress ' || w.content_key || ' ' || p.user_id || ' ' || p.edition || ' '
                || p.slot
           FROM progress p JOIN work w ON w.id = p.work_id ORDER BY w.content_key, p.user_id",
        "SELECT 'note ' || w.content_key || ' ' || n.id || ' ' || n.edition || ' ' || n.slot
                || ' ' || n.body
           FROM note n JOIN work w ON w.id = n.work_id ORDER BY w.content_key, n.id",
    ]
    .iter()
    .flat_map(|sql| rows(sql))
    .map(|row| row.replace(&top, "<top>"))
    .collect()
}

/// The plan's "a hand-over does what an in-root rule edit does: no better and
/// no worse". Store A: Kids, at `m/kids` with `edition_key = en`, takes Bleach
/// over from Manga. Store B: Manga alone, with a rule on `kids/` that sets
/// edition `en`. The works, editions, members, positions and notes agree, root
/// ids aside: each Bleach work holds `en` alone, and the reader's rows, which
/// name no page, wait on `raw`. The series agrees too: both name it after the
/// directory holding the volumes, `Bleach`.
#[test]
fn taking_over_a_nested_directory_leaves_the_rows_an_in_root_rule_edit_leaves() {
    let (a_top, a, a_manga) =
        scan::tests::manga_holding("derive-taken-over", scan::tests::NEST_FILES);
    let (taken, kids) = {
        let conn = a.conn();
        scan::tests::read_bleach_v01(&conn, &a_manga);
        let kids = scan::add_root_checked_in(
            &conn,
            &a_manga.path.join("kids"),
            scan::InLibrary::Named("Kids"),
        )
        .expect("adds Kids")
        .root;
        conn.execute(
            "UPDATE root SET edition_key = 'en' WHERE id = ?1",
            [kids.id],
        )
        .expect("Kids names its editions en");
        let kids = scan::Root {
            edition_key: Some("en".to_string()),
            ..kids
        };
        scan::scan_root(&conn, &kids).expect("scans Kids");
        scan::scan_root(&conn, &a_manga).expect("scans Manga");
        (derive::derive(&conn).expect("derives"), kids.id)
    };
    let (b_top, b, b_manga) =
        scan::tests::manga_holding("derive-rule-edit", scan::tests::NEST_FILES);
    let edited = {
        let conn = b.conn();
        scan::tests::read_bleach_v01(&conn, &b_manga);
        crate::rules::create(
            &conn,
            &crate::rules::NewRule {
                ordinal: None,
                enabled: true,
                root_id: Some(b_manga.id),
                kind: crate::rules::RuleKind::Prefix,
                pattern: "kids/".to_string(),
                match_on: crate::rules::MatchOn::Path,
                set_edition_key: Some("en".to_string()),
                set_kind: None,
                set_language: None,
                set_series: None,
                note: None,
            },
        )
        .expect("a rule on kids/ setting en");
        scan::scan_root(&conn, &b_manga).expect("scans Manga");
        derive::derive(&conn).expect("derives")
    };

    assert_eq!(
        (taken.kept_editions, edited.kept_editions),
        (0, 0),
        "no Bleach work keeps raw beside en"
    );
    assert_eq!(
        (taken.waiting_rows, edited.waiting_rows),
        (2, 2),
        "the place and the note name no page, so both wait"
    );
    let (a_rows, b_rows) = (
        rows_root_ids_aside(&a.conn(), a_top.path()),
        rows_root_ids_aside(&b.conn(), b_top.path()),
    );
    assert!(
        a_rows.iter().any(|row| row.starts_with("progress ")) && a_rows.len() > 10,
        "the fixture: {a_rows:#?}"
    );
    assert_eq!(a_rows, b_rows);
    let reader: Vec<&String> = a_rows
        .iter()
        .filter(|row| row.starts_with("progress ") || row.starts_with("note "))
        .collect();
    assert!(
        reader.len() == 2 && reader.iter().all(|row| row.contains(" raw ")),
        "the place and the note name no page, so they wait on raw: {reader:#?}"
    );
    let held: Vec<(String, i64)> = a
        .conn()
        .prepare(
            "SELECT e.key, mr.root_id FROM member m JOIN edition e ON e.id = m.edition_id
               JOIN member_root mr ON mr.member_id = m.id
              WHERE substr(m.path, 1, length(?1) + 1) = ?1 || '/'
              ORDER BY e.key, mr.root_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([a_manga.path.join("kids").to_string_lossy()], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?
            .collect()
        })
        .expect("reads where Bleach's members are held");
    assert_eq!(
        held,
        [("en", kids), ("en", kids)].map(|(key, root)| (key.to_string(), root)),
        "the members are Kids', so a grant of Kids reaches them"
    );
    assert_eq!(
        (
            scan::tests::series_names(&a.conn()),
            scan::tests::series_names(&b.conn())
        ),
        (
            vec!["Bleach".to_string(), "Naruto".to_string()],
            vec!["Bleach".to_string(), "Naruto".to_string()]
        )
    );
}

// --- A work whose files are gone (pre-deploy spec §5) --------------------------

/// `Series/Series v0{n}.cbz` for each volume up to `count`, every one under
/// one directory, and the path of each.
fn a_series_of(label: &str, count: usize) -> (crate::tests::TempDir, Vec<std::path::PathBuf>) {
    let dir = crate::tests::tempdir(label);
    let paths: Vec<_> = (1..=count)
        .map(|n| {
            let path = dir.path().join("Series").join(format!("Series v0{n}.cbz"));
            write_archive(&path, 2 + n);
            path
        })
        .collect();
    (dir, paths)
}

/// The id and slug of the work holding volume `volume`.
fn volume_work(conn: &Connection, volume: i64) -> (i64, String) {
    conn.query_row(
        "SELECT id, slug FROM work WHERE volume = ?1",
        [volume],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect("the volume's work")
}

/// Whether the work holding volume `volume` is marked missing.
fn marked(conn: &Connection, volume: i64) -> bool {
    conn.query_row(
        "SELECT missing_since IS NOT NULL FROM work WHERE volume = ?1",
        [volume],
        |r| r.get(0),
    )
    .expect("reads the volume's mark")
}

/// The mark pass runs after the fold loop: the colour work is marked while its
/// directory is away, and when it comes back under the fold rule the work is
/// folded into the base one, so that derive neither marks it nor counts it
/// found again. Run before the folds, the pass would clear the colour work's
/// mark and count it found again in the derive that then deletes it.
#[test]
fn a_missing_work_folded_away_on_its_return_is_not_counted_found_again() {
    let tree = crate::tests::tempdir("derive-missing-folded");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let colour = two_works_before_the_fold(&tree, &conn);
    let root = scan::roots(&conn)
        .expect("roots")
        .into_iter()
        .next()
        .expect("the fixture's directory");
    let here = tree.path().join("Series - Full Color");
    let outside = crate::tests::tempdir("derive-missing-folded-away");
    let away = outside.path().join("Series - Full Color");
    std::fs::rename(&here, &away).expect("the colour directory goes");
    scan::scan_root(&conn, &root).expect("scans without it");
    let gone = derive::derive(&conn).expect("derives without it");
    let marked = |id: i64| -> Option<bool> {
        use rusqlite::OptionalExtension as _;
        conn.query_row(
            "SELECT missing_since IS NOT NULL FROM work WHERE id = ?1",
            [id],
            |r| r.get(0),
        )
        .optional()
        .expect("reads the mark")
    };
    assert_eq!(
        (gone.marked_missing, marked(colour)),
        (1, Some(true)),
        "the fixture: the colour work is marked"
    );
    std::fs::rename(&away, &here).expect("the colour directory returns");
    write_the_fold_rule(&conn);
    scan::scan_root(&conn, &root).expect("scans with it again");

    let back = derive::derive(&conn).expect("derives with it and the rule");

    assert_eq!(
        (back.emptied_works, marked(colour)),
        (1, None),
        "the fixture: the colour work is folded away"
    );
    assert_eq!(
        (back.marked_missing, back.found_again),
        (0, 0),
        "a work folded away is neither marked nor found again"
    );
}

/// Part D's central claim: a volume whose file goes is marked missing rather
/// than deleted, and when the same bytes come back the mark clears on the
/// same work, so the reading on it survives the gap.
#[test]
fn a_volume_whose_file_goes_is_marked_missing_and_returns_with_its_work_position_and_note() {
    let (dir, paths) = a_series_of("derive-missing-rejoin", 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    let (id, slug) = volume_work(&conn, 2);
    crate::state::put_progress(
        &conn,
        id,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 2,
        },
    )
    .expect("a position");
    seed_notes(&conn, id, 1, "raw", &["n1"]);
    let bytes = std::fs::read(&paths[1]).expect("reads volume 2");

    std::fs::remove_file(&paths[1]).expect("volume 2 goes");
    scan::scan_root(&conn, &root).expect("scans without it");
    derive::derive(&conn).expect("derives without it");
    assert_eq!(
        (marked(&conn, 1), marked(&conn, 2)),
        (false, true),
        "volume 2 is marked, volume 1 is not"
    );
    std::fs::write(&paths[1], &bytes).expect("volume 2 returns, the same bytes");
    scan::scan_root(&conn, &root).expect("scans with it again");
    derive::derive(&conn).expect("derives with it again");

    assert_eq!(
        (marked(&conn, 1), marked(&conn, 2)),
        (false, false),
        "volume 2's mark is cleared"
    );
    assert_eq!(volume_work(&conn, 2), (id, slug), "the same work");
    let positions: Vec<(String, u32)> = crate::state::progress(&conn, id, 1)
        .expect("reads the positions")
        .into_iter()
        .map(|p| (p.edition, p.slot))
        .collect();
    assert_eq!(positions, [("raw".to_string(), 2)], "its position");
    let notes: Vec<String> = crate::state::notes(&conn, id, 1)
        .expect("reads the notes")
        .notes
        .into_iter()
        .map(|n| n.id)
        .collect();
    assert_eq!(notes, ["n1"], "its note");
}

/// Every work's id with whether it is marked missing, by id.
fn marks(conn: &Connection) -> Vec<(i64, bool)> {
    conn.prepare("SELECT id, missing_since IS NOT NULL FROM work ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the marks")
}

/// No scan is the authority for a work whose member was imported (it has no
/// `member_root` row, O54), nor for a work with no member at all, so neither
/// is marked. A work a directory held, whose digest no entry there has, is
/// marked beside them.
#[test]
fn an_imported_work_and_a_work_with_no_member_are_never_marked() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("a directory");
    seed_work(&conn, 1, "scanned", &[("raw", "/r/a.cbz", "aaa")]);
    seed_work_without_root(&conn, 2, "imported", &[("raw", "/x/b.cbz", "bbb")]);
    conn.execute(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (3, 'empty', 'empty', 'Empty', 'rtl', 'raw')",
        [],
    )
    .expect("a work with no edition");

    let answer = derive::mark_missing(&conn);

    assert_eq!(
        (answer, marks(&conn)),
        (Ok((1, 0)), vec![(1, true), (2, false), (3, false)]),
        "the scanned work is marked; the imported one and the empty one are not"
    );
}

/// One member imported is enough: a work with a member under a directory and
/// a member under none (O249's leftover, or a directory removed between a
/// derive's reads and its writes) is never marked, though no directory holds
/// either. A work whose every member is under a directory is marked beside
/// it.
#[test]
fn a_work_with_one_member_under_no_directory_is_never_marked() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("a directory");
    seed_work(
        &conn,
        1,
        "mixed",
        &[("raw", "/r/a.cbz", "aaa"), ("en", "/x/b.cbz", "bbb")],
    );
    conn.execute(
        "UPDATE member SET root_id = NULL WHERE path = '/x/b.cbz'",
        [],
    )
    .expect("one member under no directory");
    seed_work(&conn, 2, "scanned", &[("raw", "/r/c.cbz", "ccc")]);

    let answer = derive::mark_missing(&conn);

    assert_eq!(
        (answer, marks(&conn)),
        (Ok((1, 0)), vec![(1, false), (2, true)]),
        "the mixed work is not marked; the all-scanned one is"
    );
}

/// A `scan_entry` of `sha256` at `rel_path` under directory `root`.
fn held_under(conn: &Connection, root: i64, rel_path: &str, sha256: &str) {
    conn.execute(
        "INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime, sha256)
         VALUES (?1, ?2, 'file', 1, 0, ?3)",
        rusqlite::params![root, rel_path, sha256],
    )
    .expect("a scan entry");
}

/// Decision 2: a member is held only by a directory its `member_root` rows
/// name. Its bytes under another directory do not hold its work, which is
/// marked; a work whose bytes are under its own directory is not.
#[test]
fn a_digest_held_only_under_a_directory_the_member_is_not_under_holds_nothing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/r'), (2, '/s')",
        [],
    )
    .expect("two directories");
    seed_work(&conn, 1, "elsewhere", &[("raw", "/r/a.cbz", "aaa")]);
    seed_work(&conn, 2, "held", &[("raw", "/r/b.cbz", "bbb")]);
    held_under(&conn, 2, "a.cbz", "aaa");
    held_under(&conn, 1, "b.cbz", "bbb");

    let answer = derive::mark_missing(&conn);

    assert_eq!(
        (answer, marks(&conn)),
        (Ok((1, 0)), vec![(1, true), (2, false)]),
        "the work whose bytes are only under the other directory is marked; \
         the one under its own is not"
    );
}

/// The owner's ruling "Path counts too" (O91): an entry at a member's path,
/// under a directory the member is under, holds it whatever its digest, so
/// work 1, its file replaced in place, is not marked. Work 2 is: its second
/// `member_root` row names `/s`, whose entry `b.cbz` is `/s/b.cbz`, not the
/// member's path, though both directories' paths are as long. Work 3 is too:
/// the entry at its path is `/r/n`'s, a directory it is not under. Each entry
/// has no page count, as the walk leaves a file whose pages it does not count,
/// and work 1's still holds it.
#[test]
fn an_entry_at_a_members_path_holds_it_whatever_its_digest() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/r'), (2, '/s'), (3, '/r/n')",
        [],
    )
    .expect("three directories");
    seed_work(&conn, 1, "replaced", &[("raw", "/r/a.cbz", "aaa")]);
    seed_work(&conn, 2, "beside", &[("raw", "/r/b.cbz", "bbb")]);
    conn.execute(
        "INSERT INTO member_root (member_id, root_id)
         SELECT id, 2 FROM member WHERE path = '/r/b.cbz'",
        [],
    )
    .expect("work 2's member is under `/s` too");
    seed_work(&conn, 3, "nested", &[("raw", "/r/n/c.cbz", "ccc")]);
    held_under(&conn, 1, "a.cbz", "new bytes");
    held_under(&conn, 2, "b.cbz", "other bytes");
    held_under(&conn, 3, "c.cbz", "more bytes");

    let answer = derive::mark_missing(&conn);

    assert_eq!(
        (answer, marks(&conn)),
        (Ok((2, 0)), vec![(1, false), (2, true), (3, true)]),
        "the work with an entry at its path is not marked; the one whose entry is \
         at a path as long under another directory, and the one whose path's \
         entry is under a directory it is not under, are"
    );
}

/// The entry must be at the member's path exactly: `a/b.cbz.bak`, which
/// starts with it, holds nothing at `/r/a/b.cbz`, nor does `a/bb.cbz`, which
/// ends with its name, at `/s/a/b.cbz`, nor `d.cbz`, which `/r/x/d.cbz` ends
/// with, so works 1, 2 and 4 are marked. Work 3, beside work 1 with an entry
/// at its own path, is not.
#[test]
fn an_entry_at_a_near_miss_of_a_members_path_holds_nothing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO root (id, path) VALUES (1, '/r'), (2, '/s')",
        [],
    )
    .expect("two directories");
    seed_work(&conn, 1, "longer", &[("raw", "/r/a/b.cbz", "aaa")]);
    seed_work_at(
        &conn,
        2,
        "ends-alike",
        &[("raw", "/s/a/b.cbz", "bbb")],
        Some(2),
    );
    seed_work(&conn, 3, "exact", &[("raw", "/r/a/c.cbz", "ccc")]);
    seed_work(&conn, 4, "shorter", &[("raw", "/r/x/d.cbz", "ddd")]);
    held_under(&conn, 1, "a/b.cbz.bak", "other bytes");
    held_under(&conn, 2, "a/bb.cbz", "more bytes");
    held_under(&conn, 1, "a/c.cbz", "new bytes");
    held_under(&conn, 1, "d.cbz", "still more bytes");

    let answer = derive::mark_missing(&conn);

    assert_eq!(
        (answer, marks(&conn)),
        (
            Ok((3, 0)),
            vec![(1, true), (2, true), (3, false), (4, true)]
        ),
        "the works whose entries only start or end like their paths, or whose \
         path only ends with its entry's, are marked; the one with an entry at \
         its path is not"
    );
}

/// "Path counts too" (O91) asks for something to read at a member's path: a
/// folder volume emptied in place leaves its directory, whose entry the walk
/// keeps and finds empty, and that entry holds nothing, so volume 1 is marked.
/// Volume 2, whose pages are still there, is not.
#[test]
fn a_folder_volume_emptied_in_place_is_marked_missing() {
    let dir = crate::tests::tempdir("derive-missing-emptied-folder");
    let volume = dir.path().join("Series").join("Series - v01");
    write_pages(&volume, 3);
    write_pages(&dir.path().join("Series").join("Series - v02"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    let before = (marked(&conn, 1), marked(&conn, 2));
    for page in std::fs::read_dir(&volume).expect("lists volume 1") {
        std::fs::remove_file(page.expect("a page").path()).expect("a page goes");
    }
    // A directory's entry is re-read only when its `mtime` moves, which the
    // walk compares to the second; see
    // `a_volume_whose_files_change_stays_the_same_work_and_keeps_its_progress`.
    let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
    std::fs::File::open(&volume)
        .expect("open the emptied folder")
        .set_times(std::fs::FileTimes::new().set_modified(later))
        .expect("stamp it as changed");

    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives");

    let pages: Option<i64> = conn
        .query_row(
            "SELECT pages FROM scan_entry WHERE root_id = ?1 AND rel_path = 'Series/Series - v01'",
            [root.id],
            |r| r.get(0),
        )
        .expect("the walk keeps the emptied folder's entry");
    assert_eq!(
        (before, pages, marked(&conn, 1), marked(&conn, 2)),
        ((false, false), Some(0), true, false),
        "both present before; then the emptied folder's entry is kept with no \
         pages, volume 1 is marked and volume 2 is not"
    );
}

/// A scan that hides two works and one that brings one back say so, each
/// count in its own field.
#[test]
fn a_derive_counts_the_works_it_marks_and_the_works_it_finds_again() {
    let (dir, paths) = a_series_of("derive-missing-counts", 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    let bytes = std::fs::read(&paths[1]).expect("reads volume 2");

    std::fs::remove_file(&paths[1]).expect("volume 2 goes");
    std::fs::remove_file(&paths[2]).expect("volume 3 goes");
    scan::scan_root(&conn, &root).expect("scans without them");
    let hidden = derive::derive(&conn).expect("derives without them");
    std::fs::write(&paths[1], &bytes).expect("volume 2 returns");
    scan::scan_root(&conn, &root).expect("scans with it again");
    let found = derive::derive(&conn).expect("derives with it again");

    assert_eq!(
        (hidden.marked_missing, hidden.found_again),
        (2, 0),
        "two works marked, none found again"
    );
    assert_eq!(
        (found.marked_missing, found.found_again),
        (0, 1),
        "none marked, one found again"
    );
}

/// A pass that changes no mark writes no `work` row: each `UPDATE` would
/// otherwise re-index the title and bump the structure counter of every
/// work it matched.
#[test]
fn a_pass_that_changes_no_mark_leaves_the_structure_counter_alone() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("a directory");
    seed_work(&conn, 1, "marked", &[("raw", "/r/a.cbz", "aaa")]);
    conn.execute(
        "UPDATE work SET missing_since = '2026-11-01 00:00:00' WHERE id = 1",
        [],
    )
    .expect("marked already");
    seed_work_without_root(&conn, 2, "imported", &[("raw", "/x/b.cbz", "bbb")]);
    let before = crate::structure::version(&conn).expect("reads the counter");

    let answer = derive::mark_missing(&conn);

    let since: String = conn
        .query_row("SELECT missing_since FROM work WHERE id = 1", [], |r| {
            r.get(0)
        })
        .expect("reads the mark");
    assert_eq!(
        (
            answer,
            crate::structure::version(&conn).expect("reads the counter"),
            since.as_str()
        ),
        (Ok((0, 0)), before, "2026-11-01 00:00:00"),
        "nothing changes: the answer, the structure counter and the mark's date"
    );
}

/// O272 over a store holding a marked work, as a real store keeps one for
/// good: a derive over unchanged files and rules takes no write transaction
/// and keeps the mark and its date. A read that took any marked work for a
/// move would have every quiet scan's derive take the write lock a page
/// turn's save waits for.
#[test]
fn a_derive_over_unchanged_files_with_a_work_marked_commits_nothing() {
    let (dir, paths) = a_series_of("derive-quiet-while-marked", 2);
    let store = crate::tests::tempdir("derive-quiet-while-marked-db");
    let library = Library::open(&store.path().join("library.db")).expect("open");
    let mut conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    std::fs::remove_file(&paths[1]).expect("volume 2 goes");
    scan::scan_root(&conn, &root).expect("scans without it");
    let gone = derive::derive(&conn).expect("derives without it");
    assert_eq!(
        (gone.marked_missing, marked(&conn, 2)),
        (1, true),
        "the fixture: volume 2's work is marked"
    );
    scan::scan_root(&conn, &root).expect("scans again, nothing changed");
    let since = |conn: &Connection| -> String {
        conn.query_row("SELECT missing_since FROM work WHERE volume = 2", [], |r| {
            r.get(0)
        })
        .expect("reads the mark's date")
    };
    let before = since(&conn);

    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    let quiet = quiet.expect("a derive over nothing changed");

    assert_eq!(
        (
            commits,
            quiet.marked_missing,
            quiet.found_again,
            marked(&conn, 2),
            since(&conn)
        ),
        (0, 0, 0, true, before),
        "no commit, nothing marked or found again, the mark and its date kept"
    );
}

/// The mark and the clear commit as one transaction, so a scan another
/// process commits between them cannot have one work marked and cleared in
/// one pass. Counted with no transaction open, where each `UPDATE` would
/// otherwise commit on its own.
#[test]
fn the_mark_and_the_clear_commit_as_one_transaction() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/r')", [])
        .expect("a directory");
    seed_work(&conn, 1, "gone", &[("raw", "/r/a.cbz", "aaa")]);
    seed_work(&conn, 2, "back", &[("raw", "/r/b.cbz", "bbb")]);
    conn.execute(
        "UPDATE work SET missing_since = '2026-11-01 00:00:00' WHERE id = 2",
        [],
    )
    .expect("marked already");
    held_under(&conn, 1, "b.cbz", "bbb");
    let commits = std::sync::Arc::new(AtomicUsize::new(0));
    let counted = std::sync::Arc::clone(&commits);
    conn.commit_hook(Some(move || {
        counted.fetch_add(1, Ordering::Relaxed);
        false
    }))
    .expect("counts the commits");

    let answer = derive::mark_missing(&conn);
    conn.commit_hook(None::<fn() -> bool>)
        .expect("stops counting");

    assert_eq!(
        (answer, marks(&conn), commits.load(Ordering::Relaxed)),
        (Ok((1, 1)), vec![(1, true), (2, false)], 1),
        "one work marked and one cleared, in one commit"
    );
}

/// `Foo/Foo v0{n}.cbz` and `Bar/Bar v0{n}.cbz` for volumes 1 and 2, under one
/// directory: two series of two volumes each.
fn two_series_of_two(label: &str) -> crate::tests::TempDir {
    let dir = crate::tests::tempdir(label);
    for series in ["Foo", "Bar"] {
        for n in 1..=2 {
            let name = format!("{series} v0{n}.cbz");
            write_archive(&dir.path().join(series).join(name), 2 + n);
        }
    }
    dir
}

/// Every work's series and volume, its id, and whether it is marked missing.
fn marks_by_series(conn: &Connection) -> Vec<(String, i64, i64, bool)> {
    conn.prepare(
        "SELECT s.sort_title, CAST(w.volume AS INTEGER), w.id, w.missing_since IS NOT NULL
           FROM work w JOIN series s ON s.id = w.series_id
          ORDER BY s.sort_title, w.volume",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
            .collect()
    })
    .expect("reads the marks")
}

/// [`marks_by_series`] with the marks of series `marked` set, the ids kept.
fn with_marked(works: &[(String, i64, i64, bool)], marked: &str) -> Vec<(String, i64, i64, bool)> {
    works
        .iter()
        .map(|(series, volume, id, _)| (series.clone(), *volume, *id, series == marked))
        .collect()
}

/// O48's scenario, a partial mount: one series' directory leaves the tree and
/// the other stays, so the scan is applied rather than refused, and the derive
/// marks that series' works and no other. Put back, a scan and a derive clear
/// the marks on the same works.
#[test]
fn a_series_directory_that_leaves_the_tree_is_marked_and_returns_on_the_same_works() {
    let dir = two_series_of_two("derive-missing-mount");
    let away = crate::tests::tempdir("derive-missing-mount-away");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    let present = marks_by_series(&conn);
    assert_eq!(
        present
            .iter()
            .map(|(series, volume, _, marked)| (series.as_str(), *volume, *marked))
            .collect::<Vec<_>>(),
        [
            ("Bar", 1, false),
            ("Bar", 2, false),
            ("Foo", 1, false),
            ("Foo", 2, false)
        ],
        "the fixture: four works, none marked"
    );

    std::fs::rename(dir.path().join("Bar"), away.path().join("Bar"))
        .expect("Bar's directory leaves the tree");
    let unmounted = scan::scan_root(&conn, &root).expect("scans without it");
    derive::derive(&conn).expect("derives without it");
    let hidden = marks_by_series(&conn);
    std::fs::rename(away.path().join("Bar"), dir.path().join("Bar"))
        .expect("Bar's directory is back");
    scan::scan_root(&conn, &root).expect("scans with it again");
    derive::derive(&conn).expect("derives with it again");

    assert_eq!(unmounted.refused, None, "the scan was applied");
    assert_eq!(
        hidden,
        with_marked(&present, "Bar"),
        "Bar's works are marked, Foo's are not"
    );
    assert_eq!(
        marks_by_series(&conn),
        present,
        "every mark is cleared, on the same works"
    );
}

/// Decision 8: the mark is per work. Bar's `raw` edition is under library A
/// and its `en` edition under library B; when A's `Bar/` leaves the tree, Bar
/// stays present through B, its `raw` edition kept beside, though one of its
/// members is held nowhere. Qux, under A alone and gone the same way, is
/// marked beside it; Baz keeps A's scan from reading as an empty mount.
#[test]
fn a_work_whose_files_leave_one_library_stays_present_through_the_other() {
    let a_dir = crate::tests::tempdir("derive-missing-per-work-a");
    let b_dir = crate::tests::tempdir("derive-missing-per-work-b");
    let away = crate::tests::tempdir("derive-missing-per-work-away");
    for (dir, series, pages) in [
        (&a_dir, "Bar", 3),
        (&a_dir, "Baz", 4),
        (&a_dir, "Qux", 5),
        (&b_dir, "Bar", 7),
    ] {
        let name = format!("{series} v01.cbz");
        write_archive(&dir.path().join(series).join(name), pages);
    }
    let library = libraries_a_and_b();
    let conn = library.conn();
    let a = root_in(&conn, a_dir.path(), "A", None);
    root_in(&conn, b_dir.path(), "B", Some("en"));
    derive::derive(&conn).expect("derives");
    let present = marks_by_series(&conn);
    assert_eq!(
        (
            present
                .iter()
                .map(|(series, volume, _, marked)| (series.as_str(), *volume, *marked))
                .collect::<Vec<_>>(),
            scalar(
                &conn,
                "SELECT count(*) FROM edition e JOIN work w ON w.id = e.work_id
                  JOIN series s ON s.id = w.series_id WHERE s.sort_title = 'Bar'"
            ),
        ),
        (
            vec![("Bar", 1, false), ("Baz", 1, false), ("Qux", 1, false)],
            2
        ),
        "the fixture: three works, none marked, Bar with an edition per library"
    );

    for series in ["Bar", "Qux"] {
        std::fs::rename(a_dir.path().join(series), away.path().join(series))
            .expect("the series' directory leaves A");
    }
    let unmounted = scan::scan_root(&conn, &a).expect("scans without them");
    let derived = derive::derive(&conn).expect("derives without them");

    assert_eq!(
        (unmounted.refused, derived.kept_editions),
        (None, 1),
        "the fixture: the scan was applied, and Bar's `raw` edition is kept"
    );
    assert_eq!(
        marks_by_series(&conn),
        with_marked(&present, "Qux"),
        "Qux is marked; Bar stays present through B, and Baz is untouched"
    );
}

/// O92: a pattern covering one series forgets its entries, and the derive
/// marks its works. Cleared, a scan and a derive clear the marks on the same
/// works.
#[test]
fn an_excluded_series_is_marked_and_returns_when_the_pattern_is_cleared() {
    let dir = two_series_of_two("derive-missing-exclude");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    let present = marks_by_series(&conn);
    let excluding = |globs: Option<&str>| {
        scan::update_root(
            &conn,
            root.id,
            &scan::RootPatch {
                exclude_globs: Some(globs.map(str::to_string)),
                ..Default::default()
            },
        )
        .expect("sets the pattern");
        scan::roots(&conn)
            .expect("lists")
            .into_iter()
            .find(|r| r.id == root.id)
            .expect("the directory")
    };

    let excluded = scan::scan_root(&conn, &excluding(Some("Bar/"))).expect("scans with it");
    derive::derive(&conn).expect("derives with it");
    let hidden = marks_by_series(&conn);
    scan::scan_root(&conn, &excluding(None)).expect("scans without it");
    derive::derive(&conn).expect("derives without it");

    assert_eq!(
        excluded.forgotten_by_exclusion, 3,
        "Bar's directory and its two volumes"
    );
    assert_eq!(
        hidden,
        with_marked(&present, "Bar"),
        "Bar's works are marked, Foo's are not"
    );
    assert_eq!(
        marks_by_series(&conn),
        present,
        "every mark is cleared, on the same works"
    );
}

/// The pass runs under `Documents::Skip` as under `Reconcile`: a rolled-back
/// preview predicts the mark as it predicts everything else.
#[test]
fn a_derive_that_skips_documents_marks_a_work_whose_file_went() {
    let (dir, paths) = a_series_of("derive-missing-skip", 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    std::fs::remove_file(&paths[1]).expect("volume 2 goes");
    scan::scan_root(&conn, &root).expect("scans without it");

    let report = derive::derive_with(&conn, derive::Documents::Skip).expect("derives");

    assert_eq!(
        (report.marked_missing, marked(&conn, 1), marked(&conn, 2)),
        (1, false, true),
        "volume 2's work is marked and counted; volume 1's is not"
    );
}

/// Three archives no derive has hashed, in two series: two parts of
/// `Alpha` volume 1, which make one work, and `Beta` volume 1. Their paths are
/// in the order a derive reads them.
fn three_undigested_archives(label: &str) -> (crate::tests::TempDir, Vec<std::path::PathBuf>) {
    let dir = crate::tests::tempdir(label);
    let paths: Vec<_> = [
        ("Alpha/Alpha - v01 - part1.cbz", 2),
        ("Alpha/Alpha - v01 - part2.cbz", 3),
        ("Beta/Beta v01.cbz", 4),
    ]
    .into_iter()
    .map(|(rel_path, pages)| {
        let path = dir.path().join(rel_path);
        write_archive(&path, pages);
        path
    })
    .collect();
    (dir, paths)
}

/// Each file's size on disk, which is what the walk records.
fn sizes_of(paths: &[std::path::PathBuf]) -> Vec<u64> {
    paths
        .iter()
        .map(|path| std::fs::metadata(path).expect("stats").len())
        .collect()
}

/// The reports `watch` was given for `step`, in order.
fn reports_at(watch: &Recording, step: Step) -> Vec<Report> {
    watch
        .reports()
        .into_iter()
        .filter(|(at, _, _)| *at == step)
        .collect()
}

#[test]
fn a_watched_derive_counts_bytes_hashed_of_bytes_to_hash_then_works_written() {
    let (tree, paths) = three_undigested_archives("derive-watched-counts");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    let [a, b, c] = sizes_of(&paths)[..] else {
        panic!("three sizes")
    };
    let total = a + b + c;

    let first = Recording::default();
    let outcome = derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &first)
        .expect("first derive");
    let second = Recording::default();
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &second)
        .expect("second derive");

    assert!(matches!(outcome, Outcome::Done(_)), "{outcome:?}");
    assert_eq!(
        first.reports(),
        vec![
            (Step::Hashing, 0, None),
            (Step::Hashing, 0, Some(total)),
            (Step::Hashing, a, Some(total)),
            (Step::Hashing, a + b, Some(total)),
            (Step::Hashing, total, Some(total)),
            (Step::Writing, 0, Some(2)),
            (Step::Writing, 1, Some(2)),
            (Step::Writing, 2, Some(2)),
            (Step::Finishing, 0, None),
        ],
        "hashing with no total while folders are sized, then the bytes hashed before each \
         digest and after the last, then the works written before each work and after the \
         last, then the tail"
    );
    assert_eq!(
        reports_at(&second, Step::Hashing),
        vec![(Step::Hashing, 0, None), (Step::Hashing, 0, Some(0))],
        "every archive is digested, so there is nothing to hash"
    );
}

#[test]
fn the_bytes_to_hash_leave_out_what_classify_does_not_hash() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let held = crate::tests::tempdir("derive-watched-held");
    write_archive(&held.path().join("Delta").join("Delta v01.cbz"), 5);
    scanned_root(&conn, held.path(), None);
    derive::derive(&conn).expect("digests Delta's archive");
    let (tree, paths) = three_undigested_archives("derive-watched-left-out");
    let chapter = tree.path().join("Kaguya").join("Kaguya - c001.cbz");
    write_archive(&chapter, 2);
    let pageless = tree.path().join("Gamma").join("Gamma v01");
    std::fs::create_dir_all(&pageless).expect("mkdir");
    std::fs::write(pageless.join("notes.txt"), "no pages here").expect("writes");
    scanned_root(&conn, tree.path(), None);
    let [a, b, c, k] = sizes_of(&[&paths[..], &[chapter]].concat())[..] else {
        panic!("four sizes")
    };
    let total = a + b + c + k;
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM scan_entry WHERE size > 0 AND (
                 rel_path = 'Kaguya/Kaguya - c001.cbz'
                 OR (rel_path = 'Delta/Delta v01.cbz' AND sha256 IS NOT NULL))"
        ),
        2,
        "the fixture: the loose chapter and the digested entry have bytes a total could count"
    );
    let watch = Recording::default();

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    let Outcome::Done(report) = outcome else {
        panic!("{outcome:?}")
    };
    assert_eq!(
        (report.chapters_in_entries, report.unreadable.no_pages),
        (1, 1),
        "the fixture: one loose chapter and one directory of no pages"
    );
    assert_eq!(
        reports_at(&watch, Step::Hashing),
        vec![
            (Step::Hashing, 0, None),
            (Step::Hashing, 0, Some(total)),
            (Step::Hashing, a, Some(total)),
            (Step::Hashing, a + b, Some(total)),
            (Step::Hashing, a + b + c, Some(total)),
            (Step::Hashing, total, Some(total)),
        ],
        "the three undigested archives and the loose chapter are to hash, each reported \
         before its digest"
    );
}

#[test]
fn a_derive_cancelled_after_one_digest_keeps_it_and_writes_no_work() {
    let (tree, _) = three_undigested_archives("derive-cancel-hashing");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    let watch = Recording::cancelling(|(step, hashed, _)| step == Step::Hashing && hashed > 0);

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    assert_eq!(
        (
            scalar(
                &conn,
                "SELECT count(*) FROM scan_entry WHERE sha256 IS NOT NULL"
            ),
            scalar(&conn, "SELECT count(*) FROM work"),
        ),
        (1, 0),
        "the first archive's digest is kept, and no work is written"
    );
    assert!(
        matches!(outcome, Outcome::Cancelled(Step::Hashing)),
        "{outcome:?}"
    );
}

#[test]
fn a_derive_cancelled_after_one_work_keeps_that_work() {
    let (tree, _) = three_undigested_archives("derive-cancel-writing");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    let watch = Recording::cancelling(|(step, written, _)| step == Step::Writing && written > 0);

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    assert!(
        matches!(outcome, Outcome::Cancelled(Step::Writing)),
        "{outcome:?}"
    );
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work"),
        1,
        "the first work stays, and the second is not written"
    );
}

/// Under a directory of its own, a work whose one file went after it was
/// derived; beside it, two volumes and a directory of two chapters, walked
/// and not derived. The tail would mark the first work missing and raise a
/// proposal about the scanned name already known by the chapters' series.
#[test]
fn a_derive_cancelled_before_the_tail_raises_and_marks_nothing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let away = crate::tests::tempdir("derive-cancel-tail-away");
    let file = away.path().join("Other").join("Other v01.cbz");
    write_archive(&file, 2);
    let other = scanned_root(&conn, away.path(), None);
    derive::derive(&conn).expect("derives Other's work");
    conn.execute("INSERT INTO series (sort_title) VALUES ('Kaguya')", [])
        .expect("a series standing before its chapters are walked");
    record_known_title(&conn, "Kaguya", "Alpha");
    std::fs::remove_file(&file).expect("its file goes");
    scan::scan_root(&conn, &other).expect("walks without it");
    let tree = crate::tests::tempdir("derive-cancel-tail");
    write_archive(&tree.path().join("Alpha").join("Alpha v01.cbz"), 2);
    write_archive(&tree.path().join("Alpha").join("Alpha v02.cbz"), 3);
    write_pages(&tree.path().join("Kaguya").join("Kaguya - c001"), 1);
    write_pages(&tree.path().join("Kaguya").join("Kaguya - c002"), 1);
    scanned_root(&conn, tree.path(), None);
    let marked = "SELECT count(*) FROM work WHERE missing_since IS NOT NULL";
    let proposals = "SELECT count(*) FROM proposal";
    assert_eq!(
        (scalar(&conn, proposals), scalar(&conn, marked)),
        (0, 0),
        "the fixture: nothing raised and nothing marked yet"
    );
    let watch =
        Recording::cancelling(|(step, written, of)| step == Step::Writing && Some(written) == of);

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");
    let cancelled = (
        scalar(&conn, "SELECT count(*) FROM work"),
        scalar(&conn, proposals),
        scalar(&conn, marked),
    );
    let report = derive::derive(&conn).expect("derives to the end");

    assert_eq!(
        cancelled,
        (4, 0, 0),
        "Other's work, both of Alpha's and Kaguya's chapter entry stand; nothing is raised \
         and nothing is marked"
    );
    assert!(
        matches!(outcome, Outcome::Cancelled(Step::Writing)),
        "{outcome:?}"
    );
    assert_eq!(
        report.raised, 1,
        "uncancelled, the same store raises the known title proposal: {report:?}"
    );
    assert_eq!(scalar(&conn, marked), 1, "and marks Other's work missing");
}

/// A folder member's bytes to hash are those of the page files its digest
/// reads: not the directory's own size, not a file that is no page, and not a
/// page an exclude pattern covers.
#[test]
fn a_folder_members_bytes_to_hash_are_its_page_files_sizes() {
    let tree = crate::tests::tempdir("derive-watched-folder");
    let folder = tree.path().join("Gamma").join("Gamma v01");
    std::fs::create_dir_all(&folder).expect("mkdir");
    for (name, size) in [("001.jpg", 1000), ("002.jpg", 2000), ("003.jpg", 3000)] {
        std::fs::write(folder.join(name), vec![b'p'; size]).expect("writes a page");
    }
    std::fs::write(folder.join("notes.txt"), vec![b'n'; 500]).expect("writes a file");
    std::fs::create_dir(folder.join("omake")).expect("mkdir");
    std::fs::write(folder.join("omake/004.jpg"), vec![b'p'; 4000]).expect("writes a page");
    let archive = tree.path().join("Gamma").join("Gamma v02.cbz");
    write_archive(&archive, 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    excluding(&conn, "omake/");
    let [archived] = sizes_of(&[archive])[..] else {
        panic!("one size")
    };
    let total = 6000 + archived;
    let watch = Recording::default();

    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    assert_eq!(
        reports_at(&watch, Step::Hashing),
        vec![
            (Step::Hashing, 0, None),
            (Step::Hashing, 0, Some(total)),
            (Step::Hashing, 6000, Some(total)),
            (Step::Hashing, total, Some(total)),
        ],
        "the folder's three pages, then the archive, of the two together"
    );
}

/// Sizing a folder lists it and stats each page, so a cancel is read before
/// each folder is sized: the derive stops with no total reported and nothing
/// hashed.
#[test]
fn a_derive_cancelled_while_folders_are_sized_reports_no_total_and_hashes_nothing() {
    let tree = crate::tests::tempdir("derive-cancel-sizing");
    write_pages(&tree.path().join("Gamma").join("Gamma v01"), 2);
    write_pages(&tree.path().join("Gamma").join("Gamma v02"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    let watch = Recording::cancelling(|(step, _, of)| step == Step::Hashing && of.is_none());

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    assert_eq!(
        (
            watch.reports(),
            scalar(
                &conn,
                "SELECT count(*) FROM scan_entry WHERE sha256 IS NOT NULL"
            ),
        ),
        (vec![(Step::Hashing, 0, None)], 0),
        "hashing begins with no total, and stops before a folder is sized or hashed"
    );
    assert!(
        matches!(outcome, Outcome::Cancelled(Step::Hashing)),
        "{outcome:?}"
    );
}

// --- A paused directory is frozen (O320) ---------------------------------------

/// What a freeze must leave as it stands, each sorted: the works as
/// `(id, content_key)`, the members as `(work_id, edition key, ordinal, path,
/// sha256, pages)`, and the `member_root` rows as `(member path, root_id)`.
#[derive(Debug, PartialEq)]
pub(super) struct Standing {
    works: Vec<(i64, String)>,
    members: Vec<(i64, String, i64, String, String, i64)>,
    member_roots: Vec<(String, i64)>,
}

pub(super) fn standing(conn: &Connection) -> Standing {
    let mut works: Vec<(i64, String)> = conn
        .prepare("SELECT id, content_key FROM work")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the works");
    let mut members: Vec<(i64, String, i64, String, String, i64)> = conn
        .prepare(
            "SELECT e.work_id, e.key, m.ordinal, m.path, m.sha256, m.pages
               FROM member m JOIN edition e ON e.id = m.edition_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                ))
            })?
            .collect()
        })
        .expect("reads the members");
    let mut member_roots: Vec<(String, i64)> = conn
        .prepare(
            "SELECT m.path, mr.root_id FROM member_root mr JOIN member m ON m.id = mr.member_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the member_root rows");
    works.sort();
    members.sort();
    member_roots.sort();
    Standing {
        works,
        members,
        member_roots,
    }
}

/// `Alpha/Alpha - v01 - part1.cbz` (2 pages) and `part2.cbz` (3 pages) under
/// `dir`: one work of two members once derived.
fn two_file_volume(dir: &std::path::Path) {
    write_archive(&dir.join("Alpha").join("Alpha - v01 - part1.cbz"), 2);
    write_archive(&dir.join("Alpha").join("Alpha - v01 - part2.cbz"), 3);
}

pub(super) fn pause(conn: &Connection, root: &scan::Root) {
    scan::pause(conn, std::slice::from_ref(root)).expect("pauses the directory");
}

/// The digest `root_id`'s row at `rel_path` holds.
fn digest_at(conn: &Connection, root_id: i64, rel_path: &str) -> Option<String> {
    conn.query_row(
        "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root_id, rel_path],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("{rel_path} has a row: {e}"))
}

pub(super) fn digests_under(conn: &Connection, root_id: i64) -> i64 {
    scalar(
        conn,
        &format!(
            "SELECT count(*) FROM scan_entry WHERE root_id = {root_id} AND sha256 IS NOT NULL"
        ),
    )
}

fn member_roots_under(conn: &Connection, root_id: i64) -> i64 {
    scalar(
        conn,
        &format!("SELECT count(*) FROM member_root WHERE root_id = {root_id}"),
    )
}

/// Every member's path, in path order.
pub(super) fn member_paths(conn: &Connection) -> Vec<String> {
    conn.prepare("SELECT path FROM member ORDER BY path")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the members")
}

/// Every spare's path, in path order.
fn spare_paths(conn: &Connection) -> Vec<String> {
    conn.prepare("SELECT path FROM spare ORDER BY path")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the spares")
}

#[test]
fn a_derive_of_another_directory_hashes_none_of_a_paused_one() {
    let (tree, _) = three_undigested_archives("frozen-not-hashed");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    let cancel = Recording::cancelling(|(step, done, _)| step == Step::Hashing && done > 0);
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");
    pause(&conn, &r);
    let other = crate::tests::tempdir("frozen-not-hashed-other");
    let delta = other.path().join("Delta").join("Delta v01.cbz");
    write_archive(&delta, 5);
    scanned_root(&conn, other.path(), None);
    let [s] = sizes_of(&[delta])[..] else {
        panic!("one size")
    };
    assert_eq!(
        digests_under(&conn, r.id),
        1,
        "the fixture: the cancelled derive kept one of R's digests"
    );
    let watch = Recording::default();

    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    assert_eq!(
        reports_at(&watch, Step::Hashing),
        vec![
            (Step::Hashing, 0, None),
            (Step::Hashing, 0, Some(s)),
            (Step::Hashing, s, Some(s)),
        ],
        "only the other directory's archive is to hash"
    );
    assert_eq!(
        (digests_under(&conn, r.id), member_roots_under(&conn, r.id)),
        (1, 0),
        "R's digest stays and none of its works is written"
    );
}

#[test]
fn a_paused_directorys_works_stand_as_they_were_after_a_cancelled_rescan() {
    for hashed in [false, true] {
        let (s_dir, r_dir) = crate::tests::a_copy_of("Foo v01.cbz");
        two_file_volume(r_dir.path());
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        scanned_root(&conn, s_dir.path(), None);
        let r = scanned_root(&conn, r_dir.path(), None);
        derive::derive(&conn).expect("derives");
        let before = standing(&conn);
        assert_eq!(
            (
                before.works.len(),
                before.members.len(),
                before.member_roots.len()
            ),
            (2, 3, 4),
            "the fixture: Alpha's work of two members, and Foo's one member held by both"
        );
        let part2 = "Alpha/Alpha - v01 - part2.cbz";
        let old = digest_at(&conn, r.id, part2);
        write_archive(&r_dir.path().join(part2), 4);
        write_archive(&r_dir.path().join("Foo").join("Foo v01.cbz"), 5);
        scan::scan_root(&conn, &r).expect("walks R again");
        assert_eq!(
            scan::tests::held_reading(&conn, r.id, part2).0,
            old,
            "the fixture: the walk holds part2's old digest"
        );
        if hashed {
            let cancel = Recording::cancelling(|(step, _, _)| step == Step::Writing);
            derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel)
                .expect("derives");
            assert!(
                digest_at(&conn, r.id, part2).is_some_and(|new| Some(&new) != old.as_ref()),
                "the fixture: the cancelled derive hashed part2's new bytes"
            );
        }
        pause(&conn, &r);

        derive::derive(&conn).expect("derives");

        assert_eq!(standing(&conn), before, "hashed: {hashed}");
    }
}

#[test]
fn a_held_reading_survives_a_second_cancelled_scan() {
    let tree = crate::tests::tempdir("frozen-second-cancel");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let before = standing(&conn);
    let part2 = "Alpha/Alpha - v01 - part2.cbz";
    write_archive(&tree.path().join(part2), 4);
    scan::scan_root(&conn, &r).expect("walks R again");
    let cancel = Recording::cancelling(|(step, _, _)| step == Step::Writing);
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");
    assert!(
        digest_at(&conn, r.id, part2).is_some(),
        "the fixture: the first cancelled derive hashed part2"
    );
    pause(&conn, &r);
    scan::unpause(&conn, std::slice::from_ref(&r)).expect("Scan is pressed");
    write_archive(&tree.path().join(part2), 5);
    scan::scan_root(&conn, &r).expect("walks R a third time");
    pause(&conn, &r);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        standing(&conn),
        before,
        "part2's member holds its first digest"
    );
}

/// A count taken again (the reader changed) that differs from the one a
/// paused directory's works were written from is held with the digest, as a
/// changed file's reading is, so the frozen derive keeps the member's pages
/// (O130, O320).
#[test]
fn a_paused_directory_keeps_the_count_its_works_hold_when_a_file_is_counted_again() {
    let tree = crate::tests::tempdir("frozen-recount");
    two_file_volume(tree.path());
    let part2 = tree.path().join(PART2);
    {
        let file = std::fs::File::create(&part2).expect("creates part2");
        let mut zip = zip::ZipWriter::new(file);
        for name in ["000.jpg", "001.jpg", "002.jxl"] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .expect("starts an entry");
            std::io::Write::write_all(&mut zip, format!("not really: part2 {name}").as_bytes())
                .expect("writes an entry");
        }
        zip.finish().expect("finishes part2");
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let digest = digest_at(&conn, r.id, PART2);
    // Counted before signatures existed: part2 at its two JPEG pages, and its
    // work written from that count.
    assert_eq!(
        (
            conn.execute(
                "UPDATE scan_entry SET pages = 2, counted_by = NULL WHERE rel_path = ?1",
                [PART2],
            ),
            conn.execute(
                "UPDATE member SET pages = 2 WHERE path = ?1",
                [r.path.join(PART2).to_string_lossy()],
            ),
        ),
        (Ok(1), Ok(1)),
        "the fixture: part2 counted before signatures existed"
    );
    let before = standing(&conn);
    pause(&conn, &r);
    scan::scan_root(&conn, &r).expect("walks R again");
    let counted: (Option<i64>, Option<String>) = conn
        .query_row(
            "SELECT pages, sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
            rusqlite::params![r.id, PART2],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("reads part2's row");
    assert_eq!(
        (counted, digest.is_some()),
        ((Some(3), digest), true),
        "the fixture: part2 is counted again at three pages and keeps its digest"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        standing(&conn),
        before,
        "part2's member keeps the two pages its work was written from"
    );
}

#[test]
fn a_cancel_while_writing_leaves_exactly_the_works_written() {
    let (tree, paths) = three_undigested_archives("frozen-cancel-writing");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    let cancel = Recording::cancelling(|(step, done, _)| step == Step::Writing && done > 0);
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");
    assert_eq!(
        (
            digests_under(&conn, r.id),
            scalar(&conn, "SELECT count(*) FROM work")
        ),
        (3, 1),
        "the fixture: every archive hashed, and one work written"
    );
    pause(&conn, &r);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM work"),
            member_paths(&conn)
        ),
        (
            1,
            vec![
                paths[0].to_string_lossy().into_owned(),
                paths[1].to_string_lossy().into_owned()
            ]
        ),
        "Alpha's work stands, and Beta's is not written"
    );
}

#[test]
fn a_paused_directory_keeps_its_chapter_only_entries() {
    let tree = crate::tests::tempdir("frozen-chapter-only");
    write_archive(&tree.path().join("Kaguya").join("Kaguya - c001.cbz"), 2);
    write_archive(&tree.path().join("Alpha").join("Alpha v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    let first = derive::derive(&conn).expect("derives");
    assert_eq!(
        (first.series, first.chapters_in_entries),
        (2, 1),
        "the fixture: Kaguya's chapter names a series beside Alpha's"
    );
    pause(&conn, &r);

    let second = derive::derive(&conn).expect("derives");

    assert_eq!(
        (second.series, second.chapters_in_entries),
        (first.series, first.chapters_in_entries),
        "the held chapter is still counted in its series' entry"
    );
}

/// A folder volume added to a paused directory waits, and its chapter
/// directories, new and never hashed, wait with it as any new file does,
/// rather than stand under no claim.
#[test]
fn a_paused_directorys_waiting_folder_volume_keeps_its_chapters_with_it() {
    let tree = crate::tests::tempdir("frozen-waiting-volume");
    write_archive(&tree.path().join("Alpha").join("Alpha v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let volume = tree.path().join("Series").join("Series - v01");
    for chapter in ["c001", "c002", "c003"] {
        write_pages(&volume.join(chapter), 2);
    }
    scan::scan_root(&conn, &r).expect("walks R again");
    pause(&conn, &r);
    let (engine, _) = crate::rules::Engine::load(&conn).expect("loads the rules");
    let shape = crate::rules::shape::Shape::read(&conn, r.id).expect("reads the shape");
    assert!(
        ["c001", "c002", "c003"].iter().all(|chapter| {
            let resolved = engine.resolve(&r, &shape, &format!("Series/Series - v01/{chapter}"));
            resolved.volume.is_none() && resolved.chapter.is_some()
        }),
        "the fixture: each chapter folder resolves a chapter and no volume"
    );
    assert_eq!(
        derive::loose_chapters(&conn).map(|chapters| chapters.len()),
        Ok(0),
        "the fixture: read as the walk saved them, the volume claims its chapters"
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            report.chapters_in_entries,
            report.series,
            scalar(&conn, "SELECT count(*) FROM series")
        ),
        (0, 1, 1),
        "the volume's chapters wait with it: none counted, and no series named for them"
    );
}

/// An entry beneath a directory that waits is read by its own reading, as any
/// other: the archives a directory now claims still make their work while it
/// waits, and the chapters a held volume holds, never hashed, wait for the
/// Scan as any unhashed file does, so they make no member and, unread, are not
/// counted as suppressed (a paused directory's counts can differ, O320).
#[test]
fn entries_beneath_a_waiting_directory_are_read_by_their_own_readings() {
    let tree = crate::tests::tempdir("frozen-beneath-waiting");
    let series = tree.path().join("Series");
    let v01 = series.join("Series - v01");
    write_archive(&v01.join("Series - v01 - part1.cbz"), 2);
    write_archive(&v01.join("Series - v01 - part2.cbz"), 3);
    for chapter in ["c001", "c002"] {
        write_pages(&series.join("Series - v02").join(chapter), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    let first = derive::derive(&conn).expect("derives");
    assert_eq!(
        (first.works, first.members, first.suppressed),
        (2, 3, 2),
        "the fixture: v01's two archives, v02's folder, and v02's chapters suppressed"
    );
    write_pages(&v01, 1);
    scan::scan_root(&conn, &r).expect("walks R again");
    pause(&conn, &r);
    assert_eq!(
        conn.query_row(
            "SELECT pages, sha256, held_sha256 FROM scan_entry
              WHERE root_id = ?1 AND rel_path = 'Series/Series - v01'",
            [r.id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ),
        Ok((Some(1), None::<String>, None::<String>)),
        "the fixture: a page makes v01 a folder volume, and nothing is held for it"
    );

    let second = derive::derive(&conn).expect("derives");

    assert_eq!(
        (second.works, second.members, second.suppressed),
        (first.works, first.members, 0),
        "v01's archives still make its work, and v02's chapters wait unread"
    );
}

#[test]
fn digest_held_members_passes_over_a_paused_directory() {
    let tree = crate::tests::tempdir("frozen-held-members");
    let alpha = "Alpha/Alpha v01.cbz";
    write_archive(&tree.path().join(alpha), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    write_archive(&tree.path().join(alpha), 4);
    scan::scan_root(&conn, &r).expect("walks R again");
    pause(&conn, &r);
    assert!(
        digest_at(&conn, r.id, alpha).is_none()
            && scan::tests::held_reading(&conn, r.id, alpha).0.is_some(),
        "the fixture: the walk cleared the digest and holds the old one"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        digest_at(&conn, r.id, alpha),
        None,
        "the changed file is not hashed"
    );
}

/// How many times `recorder`, [`crate::derive::DIGEST_OPENS`] or
/// [`crate::derive::FOLDER_SIZINGS`], names `rel_path` on the calling thread.
pub(super) fn recorded(
    recorder: &'static std::thread::LocalKey<std::cell::RefCell<Vec<String>>>,
    rel_path: &str,
) -> usize {
    recorder.with_borrow(|paths| paths.iter().filter(|path| *path == rel_path).count())
}

/// O452: a plain derive opens a standing member's file, changed and then
/// gone, once: `classify` finds it gone, and the held members' digest does
/// not open it again.
#[test]
fn a_plain_derive_opens_a_gone_members_file_once() {
    let tree = crate::tests::tempdir("derive-gone-member-once");
    let gamma = "Gamma/Gamma v01.cbz";
    for file in [
        "Alpha/Alpha v01.cbz",
        "Beta/Beta - v01 - part1.cbz",
        "Beta/Beta - v01 - part2.cbz",
        gamma,
        "Zeta/Zeta v01.cbz",
    ] {
        write_archive(&tree.path().join(file), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    write_archive(&tree.path().join(gamma), 5);
    scan::scan_root(&conn, &r).expect("walks R again");
    std::fs::remove_file(tree.path().join(gamma)).expect("Gamma's file goes");
    crate::derive::DIGEST_OPENS.with_borrow_mut(Vec::clear);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        recorded(&crate::derive::DIGEST_OPENS, gamma),
        1,
        "classify opens the gone file, and the held members' digest does not"
    );
    assert_eq!(
        report.unreadable.vanished,
        [tree.path().join(gamma).display().to_string()],
        "the gone file counted vanished, once"
    );
}

#[test]
fn a_fresh_directory_is_read_as_the_walk_saved_it_though_paused() {
    let (tree, _) = three_undigested_archives("frozen-fresh");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    pause(&conn, &r);
    assert!(
        scan::paused(&conn).expect("reads").contains(&r.id),
        "the fixture: R is paused"
    );
    let works = |fresh: &[i64]| {
        derive::derive_watched(
            &conn,
            derive::Documents::Reconcile,
            fresh,
            &Recording::default(),
        )
        .expect("derives");
        scalar(&conn, "SELECT count(*) FROM work")
    };

    let counts = (works(&[]), works(&[r.id]));

    assert_eq!(counts, (0, 2), "frozen, then read fresh");
}

/// `Series - v01 - part1.cbz` (2 pages) and the directory
/// `Series - v01 - part2` (3 pages), one work of two members, with part1
/// stamped: the stamp leaves the directory alone, as it leaves every member
/// that is not a zip.
#[test]
fn a_stamped_file_in_a_paused_directory_keeps_its_member() {
    let tree = crate::tests::tempdir("frozen-stamped");
    write_archive(
        &tree.path().join("Series").join("Series - v01 - part1.cbz"),
        2,
    );
    write_pages(&tree.path().join("Series").join("Series - v01 - part2"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let unstamped = standing(&conn);
    assert_eq!(
        (unstamped.works.len(), unstamped.members.len()),
        (1, 2),
        "the fixture: one work of two members"
    );
    let work_id = unstamped.works[0].0;
    let planned = crate::stamp::plan(&conn, work_id).expect("plans");
    assert_eq!(
        planned.len(),
        1,
        "the fixture: the stamp rewrites part1 alone"
    );
    crate::stamp::apply(&conn, work_id, 1, &planned).expect("stamps");
    let stamped = standing(&conn).members;
    pause(&conn, &r);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        standing(&conn).members,
        stamped,
        "part1's member keeps its new digest, and part2's its own"
    );
}

/// A paused directory's rows that make no structure, an unreadable file, an
/// archive that would not open and a directory of no pages, are still counted:
/// they hash and write nothing, and a report that dropped them would read as
/// the directory having lost them.
#[test]
fn a_paused_directory_still_counts_what_makes_no_structure() {
    let tree = crate::tests::tempdir("frozen-unreadable");
    write_archive(&tree.path().join("Alpha").join("Alpha v01.cbz"), 3);
    std::fs::write(tree.path().join("Alpha").join("notes.7z"), SEVEN_ZIP).expect("writes");
    std::fs::write(
        tree.path().join("Alpha").join("Alpha v02.cbz"),
        b"PK\x03\x04",
    )
    .expect("four bytes of zip signature and nothing behind them");
    let pageless = tree.path().join("Gamma").join("Gamma v01");
    std::fs::create_dir_all(&pageless).expect("mkdir");
    std::fs::write(pageless.join("notes.txt"), "no pages here").expect("writes");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    let first = derive::derive(&conn).expect("derives").unreadable;
    assert_eq!(
        (
            first.by_format.get("7z"),
            first.uncounted.len(),
            first.no_pages
        ),
        (Some(&1), 1, 1),
        "the fixture: the 7-Zip file, the archive that would not open and the directory of no pages"
    );
    pause(&conn, &r);

    let second = derive::derive(&conn).expect("derives").unreadable;

    assert_eq!(
        second.by_format, first.by_format,
        "the 7-Zip file and the file of no known format"
    );
    assert_eq!(
        second.uncounted, first.uncounted,
        "the archive that would not open"
    );
    assert_eq!(second.no_pages, first.no_pages, "the directory of no pages");
}

// --- The held reading is dropped when its work is written (O320) --------------

const PART1: &str = "Alpha/Alpha - v01 - part1.cbz";
const PART2: &str = "Alpha/Alpha - v01 - part2.cbz";
const PART3: &str = "Alpha/Alpha - v01 - part3.cbz";
const BETA: &str = "Beta/Beta v01.cbz";
const FOO: &str = "Foo/Foo v01.cbz";
const BAR: &str = "Bar/Bar v01.cbz";

/// The digest of the reading `root_id`'s row at `rel_path` holds.
fn held_of(conn: &Connection, root_id: i64, rel_path: &str) -> Option<String> {
    scan::tests::held_reading(conn, root_id, rel_path).0
}

/// The digest of the member at `rel_path` under `root`, if one is there.
fn member_digest_at(conn: &Connection, root: &scan::Root, rel_path: &str) -> Option<String> {
    use rusqlite::OptionalExtension as _;
    conn.query_row(
        "SELECT sha256 FROM member WHERE path = ?1",
        [root.path.join(rel_path).to_string_lossy().into_owned()],
        |r| r.get(0),
    )
    .optional()
    .expect("reads the member")
}

/// Each member of `work_id` as `(path, sha256)`, by edition and then in page
/// order.
fn members_by_ordinal(conn: &Connection, work_id: i64) -> Vec<(String, String)> {
    conn.prepare(
        "SELECT m.path, m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect()
    })
    .expect("reads the work's members")
}

/// A pressed Scan reads its directory fresh and writes its works from the
/// current readings, so it drops the readings they replace: a later freeze
/// would otherwise read the work by one it no longer holds.
#[test]
fn a_pressed_scan_drops_the_held_readings_of_what_it_writes() {
    let tree = crate::tests::tempdir("frozen-pressed-drops");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let a2 = digest_at(&conn, r.id, PART2);
    write_archive(&tree.path().join(PART2), 4);
    scan::scan_root(&conn, &r).expect("walks R again");
    pause(&conn, &r);
    assert_eq!(
        (held_of(&conn, r.id, PART2), a2.is_some()),
        (a2.clone(), true),
        "the fixture: the walk holds part2's old digest"
    );

    derive::derive_watched(
        &conn,
        derive::Documents::Reconcile,
        &[r.id],
        &Recording::default(),
    )
    .expect("derives");

    let entry = digest_at(&conn, r.id, PART2);
    assert_eq!(
        (member_digest_at(&conn, &r, PART2) == entry, entry == a2),
        (true, false),
        "part2's member and entry hold one digest, and it is not the old one"
    );
    assert_eq!(
        scan::tests::held_reading(&conn, r.id, PART2),
        (None, None, None, None),
        "part2's held reading is dropped"
    );
}

/// The drop is in the write, so a derive cancelled before it writes keeps the
/// reading the works still hold, which a freeze after it reads them by.
#[test]
fn a_derive_cancelled_before_writing_keeps_the_held_reading() {
    let tree = crate::tests::tempdir("frozen-cancel-keeps");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let a2 = digest_at(&conn, r.id, PART2);
    write_archive(&tree.path().join(PART2), 4);
    scan::scan_root(&conn, &r).expect("walks R again");
    assert_eq!(
        (held_of(&conn, r.id, PART2), a2.is_some()),
        (a2.clone(), true),
        "the fixture: the walk holds part2's old digest"
    );
    let cancel = Recording::cancelling(|(step, _, _)| step == Step::Writing);

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");

    assert!(
        matches!(outcome, Outcome::Cancelled(Step::Writing))
            && digest_at(&conn, r.id, PART2).is_some(),
        "the fixture: the derive hashed part2 and was cancelled before writing"
    );
    assert_eq!(
        held_of(&conn, r.id, PART2),
        a2,
        "part2 still holds its old digest"
    );
}

/// Per work: a cancel between two works drops the readings of the one written
/// and keeps those of the one not, which a freeze after it still reads it by.
#[test]
fn a_cancel_between_works_drops_only_the_written_works_readings() {
    let tree = crate::tests::tempdir("frozen-cancel-between");
    two_file_volume(tree.path());
    write_archive(&tree.path().join(BETA), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let (a2, b1) = (digest_at(&conn, r.id, PART2), digest_at(&conn, r.id, BETA));
    write_archive(&tree.path().join(PART2), 5);
    write_archive(&tree.path().join(BETA), 6);
    scan::scan_root(&conn, &r).expect("walks R again");
    assert_eq!(
        (
            held_of(&conn, r.id, PART2),
            held_of(&conn, r.id, BETA),
            a2.is_some() && b1.is_some(),
            scalar(&conn, "SELECT count(*) FROM work"),
        ),
        (a2, b1.clone(), true, 2),
        "the fixture: Alpha's and Beta's works, and the walk holds both old digests"
    );
    let cancel = Recording::cancelling(|(step, done, _)| step == Step::Writing && done > 0);

    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");

    assert_eq!(
        (held_of(&conn, r.id, PART2), held_of(&conn, r.id, BETA)),
        (None, b1),
        "Alpha's work is written and drops part2's; Beta's is not and keeps its own"
    );
}

/// A copy's entry is read for the work as the primary's is, so writing the
/// work drops the copy's held reading too.
#[test]
fn writing_a_copy_drops_its_entrys_held_reading() {
    let (s_dir, r_dir) = a_copy_of("Foo v01.cbz");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let s = scanned_root(&conn, s_dir.path(), None);
    let r = scanned_root(&conn, r_dir.path(), None);
    derive::derive(&conn).expect("derives");
    for dir in [&s_dir, &r_dir] {
        write_archive_labelled(&dir.path().join(FOO), 4, "jpg", "same");
    }
    scan::scan_root(&conn, &s).expect("walks S again");
    scan::scan_root(&conn, &r).expect("walks R again");
    let old = held_of(&conn, s.id, FOO);
    assert_eq!(
        (
            old.is_some(),
            held_of(&conn, r.id, FOO) == old,
            member_root_ids(&conn)
        ),
        (true, true, vec![s.id, r.id]),
        "the fixture: one member held by both, and both walks hold its old digest"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            held_of(&conn, s.id, FOO),
            held_of(&conn, r.id, FOO),
            member_root_ids(&conn)
        ),
        (None, None, vec![s.id, r.id]),
        "both held readings are dropped, R's as the member's copy"
    );
}

/// A paused directory's entries keep their held readings when another
/// directory's file joins their work: the derive that writes it is frozen for
/// them, and read them by those readings.
#[test]
fn a_paused_directorys_files_keep_their_held_reading_when_another_directory_changes_their_work() {
    let r_dir = crate::tests::tempdir("frozen-joined-r");
    two_file_volume(r_dir.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, r_dir.path(), None);
    derive::derive(&conn).expect("derives");
    let (a1, a2) = (digest_at(&conn, r.id, PART1), digest_at(&conn, r.id, PART2));
    write_archive(&r_dir.path().join(PART2), 4);
    scan::scan_root(&conn, &r).expect("walks R again");
    pause(&conn, &r);
    let s_dir = crate::tests::tempdir("frozen-joined-s");
    write_archive(&s_dir.path().join(PART3), 4);
    let s = scanned_root(&conn, s_dir.path(), None);
    let work_id = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        (
            held_of(&conn, r.id, PART2),
            a1.is_some() && a2.is_some(),
            scalar(&conn, "SELECT count(*) FROM work"),
        ),
        (a2.clone(), true, 1),
        "the fixture: Alpha's one work, and the walk holds part2's old digest"
    );

    derive::derive(&conn).expect("a derive elsewhere");

    let at = |root: &scan::Root, rel_path: &str, sha256: Option<String>| {
        (
            root.path.join(rel_path).to_string_lossy().into_owned(),
            sha256.expect("a digest"),
        )
    };
    let part3 = digest_at(&conn, s.id, PART3);
    assert_eq!(
        members_by_ordinal(&conn, work_id),
        vec![
            at(&r, PART1, a1),
            at(&r, PART2, a2.clone()),
            at(&s, PART3, part3)
        ],
        "S's file joins R's work, which holds part2 at its old digest"
    );
    assert_eq!(
        held_of(&conn, r.id, PART2),
        a2,
        "part2 keeps its held reading"
    );
}

/// A file gone from a paused directory is marked missing as it would be
/// unpaused (no removal is frozen), and when its bytes come back and Scan is
/// pressed it rejoins its work, read fresh, whose reading stays.
#[test]
fn a_file_gone_from_a_paused_directory_is_marked_missing_and_returns_with_its_work_position_and_note()
 {
    let (dir, paths) = a_series_of("frozen-missing-rejoin", 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = root_in(&conn, dir.path(), "Manga", None);
    derive::derive(&conn).expect("derives");
    let (id, slug) = volume_work(&conn, 2);
    crate::state::put_progress(
        &conn,
        id,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 2,
        },
    )
    .expect("a position");
    seed_notes(&conn, id, 1, "raw", &["n1"]);
    let bytes = std::fs::read(&paths[1]).expect("reads volume 2");
    std::fs::remove_file(&paths[1]).expect("volume 2 goes");
    scan::scan_root(&conn, &root).expect("scans without it");
    pause(&conn, &root);
    assert!(
        scan::paused(&conn).expect("reads").contains(&root.id),
        "the fixture: the directory is paused"
    );

    derive::derive(&conn).expect("a derive elsewhere");

    assert_eq!(
        (marked(&conn, 1), marked(&conn, 2)),
        (false, true),
        "volume 2 is marked, volume 1 is not"
    );
    std::fs::write(&paths[1], &bytes).expect("volume 2 returns, the same bytes");
    scan::unpause(&conn, std::slice::from_ref(&root)).expect("Scan is pressed");
    scan::scan_root(&conn, &root).expect("scans with it again");
    derive::derive_watched(
        &conn,
        derive::Documents::Reconcile,
        &[root.id],
        &Recording::default(),
    )
    .expect("derives");
    let positions: Vec<(String, u32)> = crate::state::progress(&conn, id, 1)
        .expect("reads the positions")
        .into_iter()
        .map(|p| (p.edition, p.slot))
        .collect();
    let notes: Vec<String> = crate::state::notes(&conn, id, 1)
        .expect("reads the notes")
        .notes
        .into_iter()
        .map(|n| n.id)
        .collect();
    assert_eq!(
        (
            (marked(&conn, 1), marked(&conn, 2)),
            volume_work(&conn, 2),
            digest_at(&conn, root.id, "Series/Series v02.cbz").is_some(),
            positions,
            notes,
        ),
        (
            (false, false),
            (id, slug),
            true,
            vec![("raw".to_string(), 2)],
            vec!["n1".to_string()],
        ),
        "volume 2's mark is cleared on the same work, read fresh, with its position and note"
    );
}

/// A copy at another path than its primary's has a row of its own: writing
/// the work drops that row's held reading, and while the copy's directory is
/// frozen it keeps it. X's files are parts, so X's new part joins the
/// page sequence and rewrites the work.
#[test]
fn a_copy_at_another_path_has_its_own_rows_held_reading_dropped_or_kept() {
    const X_PART1: &str = "Foo/Foo - v01 - part1.cbz";
    let x_dir = crate::tests::tempdir("frozen-copy-path-x");
    let r_dir = crate::tests::tempdir("frozen-copy-path-r");
    write_archive_labelled(&x_dir.path().join(X_PART1), 3, "jpg", "first");
    write_archive_labelled(&r_dir.path().join(BAR), 3, "jpg", "first");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let x = scanned_root(&conn, x_dir.path(), None);
    let r = scanned_root(&conn, r_dir.path(), None);
    derive::derive(&conn).expect("derives");
    write_archive_labelled(&x_dir.path().join(X_PART1), 4, "jpg", "second");
    write_archive_labelled(&r_dir.path().join(BAR), 4, "jpg", "second");
    scan::scan_root(&conn, &x).expect("walks X again");
    scan::scan_root(&conn, &r).expect("walks R again");
    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM member"),
            member_root_ids(&conn),
            held_of(&conn, r.id, BAR).is_some(),
        ),
        (1, vec![x.id, r.id], true),
        "the fixture: R's Bar is a copy of X's Foo, and the walk holds its old digest"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        (held_of(&conn, r.id, BAR), member_root_ids(&conn)),
        (None, vec![x.id, r.id]),
        "writing the work drops the held reading of R's copy at its own path"
    );

    let second = digest_at(&conn, r.id, BAR);
    write_archive_labelled(&r_dir.path().join(BAR), 5, "jpg", "third");
    scan::scan_root(&conn, &r).expect("walks R a third time");
    pause(&conn, &r);
    write_archive(&x_dir.path().join("Foo").join("Foo - v01 - part2.cbz"), 2);
    scan::scan_root(&conn, &x).expect("walks X a third time");
    assert_eq!(
        (held_of(&conn, r.id, BAR), second.is_some()),
        (second.clone(), true),
        "the fixture: the walk holds Bar's second digest"
    );

    derive::derive(&conn).expect("a derive elsewhere");

    assert_eq!(
        (held_of(&conn, r.id, BAR), member_root_ids(&conn)),
        (second, vec![x.id, x.id, r.id]),
        "X's new file rewrites the work, and R's frozen copy keeps its held reading"
    );
}

/// A file whose mtime moved and whose bytes did not leaves its work as it
/// stands, so no write drops its held reading; the digest found equal to it
/// does, since the held reading is then the current one.
#[test]
fn a_pressed_scan_over_a_file_whose_bytes_did_not_change_drops_its_held_reading() {
    let tree = crate::tests::tempdir("frozen-touched");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let a2 = digest_at(&conn, r.id, PART2);
    // The walk compares `mtime` to the second.
    let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
    std::fs::File::open(tree.path().join(PART2))
        .expect("open part2")
        .set_times(std::fs::FileTimes::new().set_modified(later))
        .expect("stamp it as changed");
    scan::scan_root(&conn, &r).expect("walks R again");
    pause(&conn, &r);
    assert_eq!(
        (
            digest_at(&conn, r.id, PART2),
            held_of(&conn, r.id, PART2),
            a2.is_some()
        ),
        (None, a2, true),
        "the fixture: the walk read part2 as changed and holds its digest"
    );
    assert_eq!(
        conn.execute(
            "UPDATE scan_entry SET held_layout = ?3 WHERE root_id = ?1 AND rel_path = ?2",
            rusqlite::params![r.id, PART2, r#"{"rtl":true,"spreads":[]}"#],
        ),
        Ok(1),
        "the fixture: part2's held reading holds a layout"
    );
    scan::unpause(&conn, std::slice::from_ref(&r)).expect("Scan is pressed");
    scan::scan_root(&conn, &r).expect("walks R a third time");

    derive::derive_watched(
        &conn,
        derive::Documents::Reconcile,
        &[r.id],
        &Recording::default(),
    )
    .expect("derives");

    assert_eq!(
        (
            scan::tests::held_reading(&conn, r.id, PART2),
            scan::tests::layouts_at(&conn, r.id, PART2).1
        ),
        ((None, None, None, None), None),
        "part2 holds no reading"
    );
}

/// Copies at one path under two directories hold a reading each, on a row of
/// their own. S's goes when its work is written from new bytes, or when its
/// bytes are found equal to it; R's, while R is paused, is what R is read by
/// and stays.
#[test]
fn a_paused_copy_at_the_same_path_keeps_its_held_reading_when_the_others_goes() {
    for rewritten in [false, true] {
        let (s_dir, r_dir) = crate::tests::a_copy_of("Foo v01.cbz");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let s = scanned_root(&conn, s_dir.path(), None);
        let r = scanned_root(&conn, r_dir.path(), None);
        derive::derive(&conn).expect("derives");
        let old = digest_at(&conn, r.id, FOO);
        // The walk compares `mtime` to the second.
        let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
        for dir in [s_dir.path(), r_dir.path()] {
            if rewritten {
                write_archive_labelled(&dir.join(FOO), 4, "jpg", "second");
            } else {
                std::fs::File::open(dir.join(FOO))
                    .expect("open Foo")
                    .set_times(std::fs::FileTimes::new().set_modified(later))
                    .expect("stamp it as changed");
            }
        }
        scan::scan_root(&conn, &s).expect("walks S again");
        scan::scan_root(&conn, &r).expect("walks R again");
        pause(&conn, &r);
        // Measured, R's held copy is picked over as any copy is: of unknown
        // height, paused, it would keep the set, and S's new bytes would wait.
        crate::copies::put_height(&conn, old.as_deref().expect("hashed"), Some(1600))
            .expect("measures R's copy");
        assert_eq!(
            (
                held_of(&conn, s.id, FOO),
                held_of(&conn, r.id, FOO),
                old.is_some(),
                member_root_ids(&conn),
            ),
            (old.clone(), old.clone(), true, vec![s.id, r.id]),
            "the fixture: one member under both, and each walk holds its old digest"
        );

        derive::derive(&conn).expect("derives");

        assert_eq!(
            (held_of(&conn, s.id, FOO), held_of(&conn, r.id, FOO)),
            (None, old),
            "rewritten: {rewritten}: S's row drops its held reading and R's keeps its own"
        );
    }
}

/// Migration 27 holds a reading on an entry of a directory that is not paused
/// too, where its digest differs from its member's; the first derive that
/// writes the work from the entry's own reading drops it.
#[test]
fn a_reading_migration_27_held_is_dropped_by_the_derive_that_writes_its_work() {
    let tree = crate::tests::tempdir("frozen-backfilled");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let a2 = digest_at(&conn, r.id, PART2);
    write_archive(&tree.path().join(PART2), 4);
    with_the_old_seeds(&conn);
    conn.execute_batch(&format!(
        "DROP TABLE visitor_mark;
         ALTER TABLE user DROP COLUMN visitor;
         ALTER TABLE series DROP COLUMN issue_name;
         ALTER TABLE work DROP COLUMN issue_put_away;
         ALTER TABLE work DROP COLUMN issue_tag;
         ALTER TABLE work DROP COLUMN issue_order;
         ALTER TABLE work DROP COLUMN issue_track;
         ALTER TABLE work DROP COLUMN issue_reading;
         ALTER TABLE work DROP COLUMN issue_title;
         ALTER TABLE work DROP COLUMN issue_label;
         DROP INDEX member_by_path;
         DROP INDEX series_title_by_title;
         DROP INDEX work_by_sidecar_path;
         DROP INDEX alignment_by_work;
         DROP INDEX scan_entry_by_block_starts;
         ALTER TABLE member DROP COLUMN block_starts;
         ALTER TABLE scan_entry DROP COLUMN block_starts;
         DROP INDEX work_between_address;
         ALTER TABLE work DROP COLUMN between_end;
         ALTER TABLE work DROP COLUMN between_extra;
         ALTER TABLE work DROP COLUMN between_order;
         ALTER TABLE work DROP COLUMN between_side;
         ALTER TABLE work DROP COLUMN between_volume;
         DROP TABLE library_place;
         DROP TABLE library_group;
         DROP TABLE library_arrangement;
         DROP TABLE progress_clear;
         DROP TABLE chapter_placement;
         ALTER TABLE progress DROP COLUMN save_id;
         DROP TABLE reading_direction_writer;
         DROP TABLE reading_direction_work;
         DROP TABLE reading_direction_series;
         DROP TABLE reading_direction_library;
         DROP TABLE reading_direction_global;
         DROP TABLE proposal_processing;
         ALTER TABLE edition DROP COLUMN custom_cover_sha256;
         ALTER TABLE work DROP COLUMN custom_cover_sha256;
         ALTER TABLE series DROP COLUMN custom_cover_sha256;
         ALTER TABLE scan_entry DROP COLUMN held_author;
         ALTER TABLE scan_entry DROP COLUMN author;
         ALTER TABLE scan_entry DROP COLUMN held_cover_entry;
         ALTER TABLE scan_entry DROP COLUMN cover_entry;
         ALTER TABLE scan_entry DROP COLUMN held_layout;
         ALTER TABLE scan_entry DROP COLUMN layout;
         DROP INDEX work_entry_address;
         ALTER TABLE work DROP COLUMN entry_libraries;
         DROP TABLE fingerprint_reading;
         ALTER TABLE work DROP COLUMN chapter_entry;
         ALTER TABLE member DROP COLUMN copy_chapter;
         ALTER TABLE progress DROP COLUMN end_observation;
         ALTER TABLE rule DROP COLUMN kept_seed;
         DROP TABLE chapter_lookup;
         DROP TABLE chapter_match;
         ALTER TABLE edition DROP COLUMN automatic;
         ALTER TABLE edition DROP COLUMN copy_of;
         DROP TABLE derive_owed;
         DROP TABLE spare;
         DROP TABLE copy_pick;
         DROP TABLE page_height;
         ALTER TABLE edition DROP COLUMN shown_by;
         ALTER TABLE work DROP COLUMN volume_end;
         ALTER TABLE library DROP COLUMN each_copy_an_edition;
         ALTER TABLE member ADD COLUMN format TEXT;
         ALTER TABLE edition DROP COLUMN joined_by;
         DROP TABLE match_lookup;
         DROP TABLE content_match;
         DROP TABLE fingerprint;
         ALTER TABLE library DROP COLUMN match_by_content;
         ALTER TABLE scan_entry DROP COLUMN held_sha256;
         ALTER TABLE scan_entry DROP COLUMN held_format;
         ALTER TABLE scan_entry DROP COLUMN held_pages;
         ALTER TABLE scan_entry DROP COLUMN held_title;
         ALTER TABLE scan_entry DROP COLUMN counted_by;
         ALTER TABLE root DROP COLUMN scan_held_at;
         ALTER TABLE root DROP COLUMN scan_reading_at;
         ALTER TABLE root DROP COLUMN scan_cut_reads;
         ALTER TABLE root DROP COLUMN scan_take_ups;
         DROP TABLE server_run;
         UPDATE meta SET value = '26' WHERE key = 'schema_version';
         UPDATE scan_entry SET sha256 = NULL, pages = 4 WHERE rel_path = '{PART2}';"
    ))
    .expect("puts the store back to schema 26, part2 changed and walked");
    crate::schema::migrate(&conn).expect("migrates from 26");
    assert_eq!(
        (
            held_of(&conn, r.id, PART2),
            a2.is_some(),
            scan::paused(&conn).expect("reads").is_empty(),
        ),
        (a2, true, true),
        "the fixture: the upgrade holds part2's member digest, and nothing is paused"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        scan::tests::held_reading(&conn, r.id, PART2),
        (None, None, None, None),
        "the derive that writes part2's new bytes drops its held reading"
    );
}

/// A changed file whose new bytes, hashed before the cancel, are another
/// member's under the same directory is read by its held reading, not as that
/// member's bytes, so its own member stays.
#[test]
fn a_paused_file_hashed_as_another_members_bytes_is_read_by_its_held_reading() {
    let tree = crate::tests::tempdir("frozen-held-first");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let before = standing(&conn);
    let (a1, a2) = (digest_at(&conn, r.id, PART1), digest_at(&conn, r.id, PART2));
    std::fs::copy(tree.path().join(PART1), tree.path().join(PART2))
        .expect("copies part1 over part2");
    scan::scan_root(&conn, &r).expect("walks R again");
    let cancel = Recording::cancelling(|(step, _, _)| step == Step::Writing);
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");
    pause(&conn, &r);
    assert_eq!(
        (
            digest_at(&conn, r.id, PART2),
            held_of(&conn, r.id, PART2),
            a1.is_some() && a1 != a2
        ),
        (a1.clone(), a2.clone(), true),
        "the fixture: part2 was hashed as part1's bytes, and holds its own old digest"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        standing(&conn),
        before,
        "part2's member keeps its own digest"
    );
}

/// A held reading no work holds is not read: a row whose work was written
/// without it keeps a stale one (spec §11.3), and a freeze that read it would
/// bring back a member its work no longer has.
#[test]
fn a_paused_directory_reads_no_held_reading_its_works_no_longer_hold() {
    let tree = crate::tests::tempdir("frozen-stale-held");
    two_file_volume(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let a2 = digest_at(&conn, r.id, PART2);
    write_archive(&tree.path().join(PART2), 0);
    scan::scan_root(&conn, &r).expect("walks R again");
    derive::derive(&conn).expect("derives");
    let before = standing(&conn);
    assert_eq!(
        (
            held_of(&conn, r.id, PART2),
            member_digest_at(&conn, &r, PART2),
            a2.is_some()
        ),
        (a2, None, true),
        "the fixture: part2's work was written without it, and it keeps its old reading held"
    );
    pause(&conn, &r);

    derive::derive(&conn).expect("derives");

    assert_eq!(standing(&conn), before, "part2 makes no member");
}

/// O336: bytes a paused directory reads at a member's path pass there alone,
/// so a file added there and hashed before the cancel, byte for byte that
/// member, waits for the Scan as every other new file does, and is the
/// member's spare then. Read as it is, it would be filed while paused.
#[test]
fn a_copy_added_to_a_paused_directory_and_hashed_before_the_cancel_waits_for_the_scan() {
    let tree = crate::tests::tempdir("frozen-new-copy");
    let (foo, spare) = ("Foo/Foo v01.cbz", "Spare/Foo v01.cbz");
    write_archive(&tree.path().join(foo), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let before = standing(&conn);
    std::fs::create_dir_all(tree.path().join("Spare")).expect("mkdir");
    std::fs::copy(tree.path().join(foo), tree.path().join(spare)).expect("copies Foo");
    scan::scan_root(&conn, &r).expect("walks the copy");
    let cancel = Recording::cancelling(|(step, _, _)| step == Step::Writing);
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");
    assert!(
        digest_at(&conn, r.id, spare).is_some_and(|copy| Some(copy) == digest_at(&conn, r.id, foo)),
        "the fixture: the cancelled derive hashed the copy as Foo's bytes"
    );
    pause(&conn, &r);

    derive::derive(&conn).expect("derives");
    let paused = (standing(&conn), spare_paths(&conn));
    scan::unpause(&conn, std::slice::from_ref(&r)).expect("Scan is pressed");
    scan::scan_root(&conn, &r).expect("walks R again");
    derive::derive(&conn).expect("derives");

    let at = |rel_path: &str| vec![tree.path().join(rel_path).to_string_lossy().into_owned()];
    assert_eq!(
        (paused, member_paths(&conn), spare_paths(&conn)),
        ((before, vec![]), at(foo), at(spare)),
        "the copy waits while paused, and is Foo's spare once Scan is pressed"
    );
}

/// A file changed under a pause keeps each copy of its bytes on its work. The
/// paused directory reads the changed file by its held reading at its member's
/// path; a copy under the same directory, its spare, by its digest at the
/// spare's path; and a copy under a second directory, unpaused, as it is.
/// Skipping a held reading whose bytes another row holds as its digest, in the
/// directory or anywhere, would leave the changed file waiting while paused.
#[test]
fn a_paused_directory_keeps_each_copy_of_a_file_changed_under_the_pause() {
    for apart in [false, true] {
        let (first, second) = crate::tests::a_copy_of("Foo v01.cbz");
        let foo = "Foo/Foo v01.cbz";
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let r = scanned_root(&conn, first.path(), None);
        if apart {
            scanned_root(&conn, second.path(), None);
        } else {
            std::fs::create_dir_all(first.path().join("Spare")).expect("mkdir");
            std::fs::copy(
                second.path().join(foo),
                first.path().join("Spare/Foo v01.cbz"),
            )
            .expect("copies Foo");
            scan::scan_root(&conn, &r).expect("walks the copy");
        }
        derive::derive(&conn).expect("derives");
        let before = (standing(&conn), spare_paths(&conn));
        let at = |rel_path: &str| first.path().join(rel_path).to_string_lossy().into_owned();
        assert_eq!(
            (
                member_paths(&conn),
                before.0.member_roots.len(),
                before.1.clone()
            ),
            (
                vec![at(foo)],
                if apart { 2 } else { 1 },
                if apart {
                    vec![]
                } else {
                    vec![at("Spare/Foo v01.cbz")]
                }
            ),
            "the fixture: the first directory's file the member, beside its spare under one \
             directory or with both directories holding it"
        );
        write_archive(&first.path().join(foo), 4);
        scan::scan_root(&conn, &r).expect("walks the change");
        pause(&conn, &r);

        derive::derive(&conn).expect("derives");

        assert_eq!(
            (standing(&conn), spare_paths(&conn)),
            before,
            "apart: {apart}"
        );
    }
}

/// A rules save under a pause can make a file a chapter beside a byte twin.
/// Until the save no rule reads a chapter; it turns `builtin-chapter` on, and
/// the library matches by content, so a file naming a volume and a chapter is
/// a chapter. A chapter is a member of its series' entry, so it is read as any
/// member is: Bar's member, made a chapter, is read by its digest into Bar's
/// entry and houses its bytes, so Bar's twin waits for the Scan; Foo's twin,
/// made a chapter beside Foo's member, is a second reading of those bytes
/// hashed before the cancel, so it waits too (O336).
#[test]
fn a_rules_save_under_a_pause_reads_the_chapters_it_makes_as_any_member() {
    let tree = crate::tests::tempdir("frozen-rules-save");
    let (foo, foo_twin) = ("Foo/Foo - v01.cbz", "Foo/Foo - v01 - c001.cbz");
    let (bar, bar_twin) = ("Bar/Bar - v01 - c001.cbz", "Bar/Bar - v01.cbz");
    write_archive(&tree.path().join(foo), 3);
    write_archive(&tree.path().join(bar), 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    let chapters: i64 = conn
        .query_row(
            "SELECT id FROM rule WHERE kind = 'builtin-chapter'",
            [],
            |row| row.get(0),
        )
        .expect("the seeded chapter rule");
    let switched = |on: bool| crate::rules::RulePatch {
        enabled: Some(on),
        ..Default::default()
    };
    crate::rules::update(&conn, chapters, &switched(false)).expect("reads no chapter");
    derive::derive(&conn).expect("derives");
    for (from, to) in [(foo, foo_twin), (bar, bar_twin)] {
        std::fs::copy(tree.path().join(from), tree.path().join(to)).expect("copies a twin");
    }
    scan::scan_root(&conn, &r).expect("walks the twins");
    let cancel = Recording::cancelling(|(step, _, _)| step == Step::Writing);
    derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &cancel).expect("derives");
    pause(&conn, &r);
    crate::rules::update(&conn, chapters, &switched(true)).expect("saves the rules");
    let (engine, _) = crate::rules::Engine::load(&conn).expect("loads the rules");
    let shape = crate::rules::shape::Shape::read(&conn, r.id).expect("reads the shape");
    let chapter = |rel_path: &str| {
        derive::is_loose(
            &engine.resolve(&r, &shape, rel_path),
            true,
            &derive::chapter_name(rel_path, &r),
        )
    };
    assert_eq!(
        (
            [foo, foo_twin, bar, bar_twin].map(chapter),
            [(foo, foo_twin), (bar, bar_twin)].map(|(file, twin)| {
                digest_at(&conn, r.id, twin)
                    .is_some_and(|d| Some(d) == digest_at(&conn, r.id, file))
            }),
            member_paths(&conn).len(),
            scalar(&conn, "SELECT count(*) FROM work WHERE chapter_entry = 1"),
        ),
        ([false, true, true, false], [true, true], 2, 0),
        "the fixture: each twin hashed before the cancel, joined to no work, no entry yet, and \
         the save makes Foo's twin and Bar's member chapters"
    );

    derive::derive(&conn).expect("derives");

    let at = |rel_path: &str| tree.path().join(rel_path).to_string_lossy().into_owned();
    let entries: Vec<(String, bool)> = conn
        .prepare(
            "SELECT m.path, w.chapter_entry FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
              ORDER BY m.path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the members");
    assert_eq!(
        (entries, spare_paths(&conn)),
        (vec![(at(bar), true), (at(foo), false)], vec![]),
        "Bar's member in Bar's chapter entry, Foo's a work of its own, and neither twin read"
    );
}

// --- A nested directory takes over the outer rows' readings (O320) -----------

/// The reading `root_id`'s row at `rel_path` holds now, as `(sha256, format,
/// pages, title)`.
fn reading_at(
    conn: &Connection,
    root_id: i64,
    rel_path: &str,
) -> (Option<String>, Option<String>, Option<i64>, Option<String>) {
    conn.query_row(
        "SELECT sha256, format, pages, title FROM scan_entry
          WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root_id, rel_path],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .unwrap_or_else(|e| panic!("{rel_path} has a row: {e}"))
}

/// The nested walk records each file it takes over as a new row, and the row
/// takes the outer row's reading as the walk would have kept it: a file
/// unchanged since keeps its digest, one changed since holds the reading the
/// change clears, and one the outer walk already held keeps that.
#[test]
fn a_nested_directory_takes_over_each_rows_reading_as_the_walk_would_keep_it() {
    let tree = crate::tests::tempdir("take-over-reading");
    let kids = tree.path().join("kids");
    two_file_volume(&kids);
    write_archive(&kids.join(BETA), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let outer = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    write_archive(&kids.join(BETA), 5);
    scan::scan_root(&conn, &outer).expect("walks the outer directory again");
    let under = |rel_path: &str| format!("kids/{rel_path}");
    let part1 = reading_at(&conn, outer.id, &under(PART1));
    let part2 = reading_at(&conn, outer.id, &under(PART2));
    let beta = scan::tests::held_reading(&conn, outer.id, &under(BETA));
    assert_eq!(
        (
            part1.0.is_some(),
            part2.0.is_some(),
            beta.0.is_some(),
            digest_at(&conn, outer.id, &under(BETA))
        ),
        (true, true, true, None),
        "the fixture: part1 and part2 hashed, and Beta's digest held by the outer walk"
    );
    write_archive(&kids.join(PART2), 4);

    let q = scanned_root(&conn, &kids, None);

    assert_eq!(
        (
            (digest_at(&conn, q.id, PART1), held_of(&conn, q.id, PART1)),
            (
                digest_at(&conn, q.id, PART2),
                scan::tests::held_reading(&conn, q.id, PART2)
            ),
            (
                digest_at(&conn, q.id, BETA),
                scan::tests::held_reading(&conn, q.id, BETA)
            ),
        ),
        ((part1.0, None), (None, part2), (None, beta)),
        "part1 keeps its digest, part2 holds the reading it changed from, Beta keeps its held one"
    );
}

/// A nested directory's first scan cancelled after hashing part of a volume it
/// took over leaves the volume whole, paused or not.
#[test]
fn a_nested_directorys_cancelled_first_scan_keeps_the_volume_it_took_over_whole() {
    for paused in [false, true] {
        let tree = crate::tests::tempdir("frozen-take-over");
        let kids = tree.path().join("kids");
        two_file_volume(&kids);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let outer = scanned_root(&conn, tree.path(), None);
        derive::derive(&conn).expect("derives");
        // Touched, so Q's walk holds each digest rather than keeping it, and
        // Q's derive has both files to hash. The walk compares `mtime` to the
        // second.
        let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
        for rel_path in [PART1, PART2] {
            std::fs::File::open(kids.join(rel_path))
                .expect("open the file")
                .set_times(std::fs::FileTimes::new().set_modified(later))
                .expect("stamp it as changed");
        }
        let q = scanned_root(&conn, &kids, None);
        assert_eq!(
            (
                member_paths(&conn).len(),
                member_roots_under(&conn, outer.id),
                member_roots_under(&conn, q.id)
            ),
            (2, 0, 2),
            "the fixture: one work of two members, taken over by Q"
        );
        let cancel = Recording::cancelling(|(step, done, _)| step == Step::Hashing && done > 0);
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[q.id], &cancel)
            .expect("derives");
        assert_eq!(
            (
                digest_at(&conn, q.id, PART1).is_some(),
                digest_at(&conn, q.id, PART2).is_some()
            ),
            (true, false),
            "the fixture: Q's first derive cancelled after hashing part1 alone"
        );
        let before = standing(&conn);
        if paused {
            pause(&conn, &q);
        }

        derive::derive(&conn).expect("a derive of the store");

        assert_eq!(standing(&conn), before, "paused: {paused}");
    }
}

/// A nested directory's first scan cancelled before it hashes a file it took
/// over, whose copy is in another directory, keeps the primary, paused or not:
/// the copy is not left the only reading, to become the primary at the Scan.
#[test]
fn a_nested_directorys_cancelled_first_scan_keeps_the_primary_it_took_over() {
    for paused in [false, true] {
        let outer = crate::tests::tempdir("frozen-take-over-outer");
        let kids = outer.path().join("kids");
        write_archive(&kids.join(FOO), 3);
        let other = crate::tests::tempdir("frozen-take-over-other");
        std::fs::create_dir_all(other.path().join("Foo")).expect("mkdir");
        std::fs::copy(kids.join(FOO), other.path().join(FOO)).expect("copies");
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        scanned_root(&conn, outer.path(), None);
        scanned_root(&conn, other.path(), None);
        derive::derive(&conn).expect("derives");
        let q = scanned_root(&conn, &kids, None);
        assert_eq!(
            crate::tests::the_member(&conn).0,
            Some(q.id),
            "the fixture: Q took over the primary"
        );
        let cancel = Recording::cancelling(|(step, _, _)| step == Step::Hashing);
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[q.id], &cancel)
            .expect("derives");
        if paused {
            pause(&conn, &q);
        }
        derive::derive(&conn).expect("a derive of the store");

        scan::unpause(&conn, std::slice::from_ref(&q)).expect("Scan is pressed");
        scan::scan_root(&conn, &q).expect("walks Q");
        derive::derive_watched(
            &conn,
            derive::Documents::Reconcile,
            &[q.id],
            &crate::progress::Unwatched,
        )
        .expect("derives");

        assert_eq!(
            crate::tests::the_member(&conn).0,
            Some(q.id),
            "paused: {paused}"
        );
    }
}

/// The units a fingerprint pass reads are the entries the derive claims: a
/// volume folder speaks for its chapter folders, each chapter file with no
/// volume speaks for itself, and a series folder or the root for nothing.
/// `Alpha/Extras` has a series and pages but defers to the volume inside it,
/// and `Beta/Beta v01` holds an archive and no page of its own: neither claims.
#[test]
fn claimed_units_are_the_entries_the_derive_claims() {
    let tree = crate::tests::tempdir("claimed-units");
    let volume = tree.path().join("Alpha").join("Alpha - v01");
    write_pages(&volume.join("c001"), 2);
    write_pages(&volume.join("c002"), 2);
    write_pages(
        &tree.path().join("Alpha").join("Extras").join("Alpha v02"),
        2,
    );
    write_archive(
        &tree
            .path()
            .join("Beta")
            .join("Beta v01")
            .join("Beta v01.cbz"),
        3,
    );
    write_archive(&tree.path().join("Kaguya").join("Kaguya - c001.cbz"), 2);
    write_archive(&tree.path().join("Kaguya").join("Kaguya - c002.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");

    let claimed: BTreeMap<String, derive::Claimed> = derive::claimed_units(&conn)
        .expect("lists the claims")
        .into_iter()
        .map(|unit| (unit.rel_path.clone(), unit))
        .collect();

    let folder = claimed.get("Alpha/Alpha - v01").expect("the volume folder");
    assert_eq!(
        folder,
        &derive::Claimed {
            root_id: root.id,
            rel_path: "Alpha/Alpha - v01".to_string(),
            format: Some("dir".to_string()),
            pages: Some(4),
            sha256: digest_at(&conn, root.id, "Alpha/Alpha - v01"),
        },
        "as its row records it"
    );
    assert!(folder.sha256.is_some(), "with the digest the derive took");
    for chapter in ["Alpha/Alpha - v01/c001", "Alpha/Alpha - v01/c002"] {
        assert!(
            !claimed.contains_key(chapter),
            "{chapter}: its volume speaks for it"
        );
    }
    for chapter in ["Kaguya/Kaguya - c001.cbz", "Kaguya/Kaguya - c002.cbz"] {
        assert!(
            claimed.contains_key(chapter),
            "{chapter}: a chapter with no volume speaks for itself"
        );
    }
    for container in ["Alpha", "Beta", "Kaguya", ""] {
        assert!(
            !claimed.contains_key(container),
            "{container:?} speaks for nothing"
        );
    }
    assert!(
        !claimed.contains_key("Alpha/Extras"),
        "a container with a series defers to the volume inside it"
    );
    assert!(
        claimed.contains_key("Alpha/Extras/Alpha v02"),
        "which speaks for itself"
    );
    assert!(
        !claimed.contains_key("Beta/Beta v01"),
        "a volume folder with no page of its own claims nothing"
    );
    assert!(
        claimed.contains_key("Beta/Beta v01/Beta v01.cbz"),
        "the archive inside it speaks for itself"
    );
    assert_eq!(claimed.len(), 5, "and nothing else is claimed");
}

/// A folder counted anew gives its digest up as a changed folder does, so a
/// paused directory's derive reads it by the reading its works were written
/// from until Scan, and Scan takes the digest again (O320).
#[test]
fn a_paused_directory_holds_the_reading_of_a_folder_counted_anew() {
    use crate::scan::tests::{SHORT_FOLDER, counted_short_of_a_page};
    let tree = crate::tests::tempdir("frozen-counted-anew");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = counted_short_of_a_page(&conn, tree.path());
    let digest = digest_at(&conn, root.id, SHORT_FOLDER).expect("the derive took its digest");
    let before = standing(&conn);
    pause(&conn, &root);

    scan::scan_root(&conn, &root).expect("walks it again");
    assert_eq!(
        digest_at(&conn, root.id, SHORT_FOLDER),
        None,
        "the fixture: the walk gave the digest up"
    );
    derive::derive(&conn).expect("derives");

    assert_eq!(standing(&conn), before, "its work stands as it was written");
    assert_eq!(
        held_of(&conn, root.id, SHORT_FOLDER),
        Some(digest.clone()),
        "the frozen derive keeps the reading"
    );
    assert_eq!(
        digest_at(&conn, root.id, SHORT_FOLDER),
        None,
        "and hashes nothing"
    );

    scan::unpause(&conn, std::slice::from_ref(&root)).expect("unpauses");
    scan::scan_root(&conn, &root).expect("walks it for the pressed Scan");
    derive::derive(&conn).expect("derives");

    let taken = digest_at(&conn, root.id, SHORT_FOLDER).expect("Scan takes the digest");
    assert_ne!(taken, digest, "over the third page too");
    assert_eq!(
        conn.query_row("SELECT sha256, pages FROM member", [], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?))
        })
        .expect("the one member"),
        (taken, 3),
        "the member follows"
    );
    assert_eq!(
        held_of(&conn, root.id, SHORT_FOLDER),
        None,
        "the reading is dropped"
    );
}

/// What a derive leaves of a folder volume with a position on it, after
/// `change`: the same work, how many works it reports re-keyed, the position's
/// slot, the member's pages and whether its digest moved.
fn a_folder_volume_after(
    tag: &str,
    change: impl FnOnce(&Connection, &scan::Root),
) -> (bool, usize, i64, i64, bool) {
    use crate::scan::tests::SHORT_FOLDER;
    let tree = crate::tests::tempdir(tag);
    write_pages(&tree.path().join(SHORT_FOLDER), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("first");
    let work: i64 = conn
        .query_row("SELECT id FROM work WHERE volume = 1.0", [], |r| r.get(0))
        .expect("work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 7)",
        [work],
    )
    .expect("progress");
    let digest = digest_at(&conn, root.id, SHORT_FOLDER);

    change(&conn, &root);
    scan::scan_root(&conn, &root).expect("rescan");
    let report = derive::derive(&conn).expect("second");

    let still: i64 = conn
        .query_row("SELECT id FROM work WHERE volume = 1.0", [], |r| r.get(0))
        .expect("one work");
    let slot: i64 = conn
        .query_row(
            "SELECT slot FROM progress WHERE work_id = ?1",
            [still],
            |r| r.get(0),
        )
        .expect("the position survived");
    let pages: i64 = conn
        .query_row("SELECT pages FROM member", [], |r| r.get(0))
        .expect("one member");
    (
        still == work,
        report.rekeyed,
        slot,
        pages,
        digest_at(&conn, root.id, SHORT_FOLDER) != digest,
    )
}

#[test]
fn a_folder_counted_anew_keeps_its_work_and_position_as_a_changed_folder_does() {
    use crate::scan::tests::{SHORT_FOLDER, holds_a_page_it_was_not_counted_with};
    let changed = a_folder_volume_after("derive-folder-changed", |_, root| {
        let dir = root.path.join(SHORT_FOLDER);
        std::fs::write(dir.join("002.jpg"), b"one more page").expect("write");
        let later = std::time::SystemTime::now() + std::time::Duration::from_secs(10);
        std::fs::File::open(&dir)
            .expect("open the member directory")
            .set_times(std::fs::FileTimes::new().set_modified(later))
            .expect("stamp it as changed");
    });
    let counted = a_folder_volume_after("derive-folder-counted", |conn, root| {
        holds_a_page_it_was_not_counted_with(conn, root, SHORT_FOLDER);
    });

    assert_eq!(
        changed,
        (true, 1, 7, 3, true),
        "the fixture: a changed folder"
    );
    assert_eq!(counted, changed, "a folder counted anew goes the same way");
}

// --- Page heights (copies spec §3) ----------------------------------------------

/// A cbz at `path` of one whole PNG page, 4 wide, per height in `heights`.
/// `seed` moves the pixels, so two files of one height list are two copies,
/// not one file's bytes twice.
pub(super) fn write_heights(path: &std::path::Path, heights: &[u32], seed: u32) {
    let sizes: Vec<(u32, u32)> = heights.iter().map(|&height| (4, height)).collect();
    write_sized(path, &sizes, seed);
}

/// Each `page_height` row as the `rel_path` of the file it measured and its
/// height, by path. Every row names a walked file.
fn heights(conn: &Connection) -> Vec<(String, Option<u32>)> {
    let rows: Vec<(String, Option<u32>)> = conn
        .prepare(
            "SELECT e.rel_path, h.height FROM page_height h
               JOIN scan_entry e ON e.sha256 = h.sha256
              ORDER BY e.rel_path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the heights");
    assert_eq!(
        usize::try_from(scalar(conn, "SELECT count(*) FROM page_height")),
        Ok(rows.len()),
        "a row for a file no walk saw: {rows:?}"
    );
    rows
}

/// `(rel_path, height)`, as [`heights`] lists a row.
fn row(rel_path: &str, height: u32) -> (String, Option<u32>) {
    (rel_path.to_string(), Some(height))
}

/// Two copies of v01, their pages 1600, 1600 and 1200 high and 1200 and
/// 1200, are measured by their medians. Their files then change behind the
/// store, with no walk to see it: a second derive opens neither, so the
/// heights stand and it writes nothing.
#[test]
fn a_copy_is_measured_once() {
    let dir = crate::tests::tempdir("heights-once");
    let foo = dir.path().join("Foo");
    write_heights(&foo.join("Foo v01.cbz"), &[1600, 1600, 1200], 0);
    write_heights(&foo.join("Foo v01b.cbz"), &[1200, 1200], 10);
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    scanned_root(&conn, dir.path(), None);
    let measured = [row("Foo/Foo v01.cbz", 1600), row("Foo/Foo v01b.cbz", 1200)];

    derive::derive(&conn).expect("measures");
    assert_eq!(heights(&conn), measured);

    write_heights(&foo.join("Foo v01.cbz"), &[900, 900, 900], 0);
    write_heights(&foo.join("Foo v01b.cbz"), &[900, 900], 10);
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("derives again");

    assert_eq!(heights(&conn), measured, "neither file measured again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "commits, rows changed"
    );
}

/// v01 is alone under its key, so no height can decide anything for it: no
/// row. v02's two copies beside it are measured, so the derive measured.
#[test]
fn a_lone_volume_is_not_measured() {
    let dir = crate::tests::tempdir("heights-lone");
    let foo = dir.path().join("Foo");
    write_heights(&foo.join("Foo v01.cbz"), &[1600], 0);
    write_heights(&foo.join("Foo v02.cbz"), &[1600], 10);
    write_heights(&foo.join("Foo v02b.cbz"), &[1200], 20);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        heights(&conn),
        [row("Foo/Foo v02.cbz", 1600), row("Foo/Foo v02b.cbz", 1200)]
    );
}

/// A's v01 is paused when B brings v01b: B's copy is measured and A's file
/// is not opened (O320). Unpaused, A's copy is measured.
#[test]
fn a_frozen_directorys_copy_is_not_measured() {
    let a = crate::tests::tempdir("heights-frozen-a");
    let b = crate::tests::tempdir("heights-frozen-b");
    write_heights(&a.path().join("Foo").join("Foo v01.cbz"), &[1600], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned_root(&conn, a.path(), None);
    derive::derive(&conn).expect("hashes A's v01");
    scan::pause(&conn, std::slice::from_ref(&root_a)).expect("pauses A");
    write_heights(&b.path().join("Foo").join("Foo v01b.cbz"), &[1200], 10);
    scanned_root(&conn, b.path(), None);

    derive::derive(&conn).expect("derives with A paused");
    assert_eq!(heights(&conn), [row("Foo/Foo v01b.cbz", 1200)]);

    scan::unpause(&conn, std::slice::from_ref(&root_a)).expect("unpauses A");
    derive::derive(&conn).expect("derives with A unpaused");
    assert_eq!(
        heights(&conn),
        [row("Foo/Foo v01.cbz", 1600), row("Foo/Foo v01b.cbz", 1200)],
        "unpaused, A's copy is measured"
    );
}

/// Matching by content off in the only library, the copies are measured all
/// the same: the pick never reads a pair.
#[test]
fn measuring_runs_with_matching_off() {
    let dir = crate::tests::tempdir("heights-matching-off");
    let foo = dir.path().join("Foo");
    write_heights(&foo.join("Foo v01.cbz"), &[1600], 0);
    write_heights(&foo.join("Foo v01b.cbz"), &[1200], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    for &id in &root.libraries {
        crate::libraries::set_match_by_content(&conn, id, false).expect("turns matching off");
    }
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM library WHERE match_by_content"),
        0,
        "the fixture: no library matches by content"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        heights(&conn),
        [row("Foo/Foo v01.cbz", 1600), row("Foo/Foo v01b.cbz", 1200)]
    );
}

/// v01 is the member when v01b arrives, taller and of fewer pages. The
/// preview measures both, so it shows v01b and v01 leaves the members, where
/// by pages v01 would stay; it rolls the heights back with the rest. The
/// derive it previews then does the same.
#[test]
fn a_preview_measures_and_keeps_nothing() {
    let dir = crate::tests::tempdir("heights-preview");
    let foo = dir.path().join("Foo");
    write_heights(&foo.join("Foo v01.cbz"), &[1200, 1200, 1200], 0);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    write_heights(&foo.join("Foo v01b.cbz"), &[1600, 1600], 10);
    scan::scan_root(&conn, &root).expect("walks v01b");
    let members = |conn: &Connection| -> Vec<String> {
        conn.prepare("SELECT path FROM member ORDER BY path")
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .expect("reads the members")
    };
    let v01 = foo.join("Foo v01.cbz").to_string_lossy().into_owned();
    let v01b = foo.join("Foo v01b.cbz").to_string_lossy().into_owned();
    let rules = crate::rules::read(&conn).expect("the rules").0;

    let impact = crate::preview::preview(&conn, &rules).expect("previews");

    assert_eq!(impact.works_orphaned, 1, "v01 leaves the members");
    assert_eq!(heights(&conn), [], "no height kept");
    assert_eq!(members(&conn), [v01], "no member moved");
    derive::derive(&conn).expect("derives");
    assert_eq!(members(&conn), [v01b], "the derive previewed");
    assert_eq!(
        heights(&conn),
        [row("Foo/Foo v01.cbz", 1200), row("Foo/Foo v01b.cbz", 1600)]
    );
}

/// Foo's v01 is deleted and Bar's overwritten with bytes no zip reader opens,
/// both after the walk that saw their copies arrive, so the store still holds
/// them as hashed. Neither gets a row; the report names Foo's as gone and
/// Bar's as unmeasured; and the derive measures the copies beside them.
#[test]
fn a_copy_gone_or_unreadable_when_measured_is_left_unmeasured() {
    let dir = crate::tests::tempdir("heights-gone");
    let (foo, bar) = (dir.path().join("Foo"), dir.path().join("Bar"));
    write_heights(&foo.join("Foo v01.cbz"), &[1600], 0);
    write_heights(&bar.join("Bar v01.cbz"), &[1600], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("hashes both v01s, each alone");
    write_heights(&foo.join("Foo v01b.cbz"), &[1200], 20);
    write_heights(&bar.join("Bar v01b.cbz"), &[1200], 30);
    scan::scan_root(&conn, &root).expect("walks both v01bs");
    std::fs::remove_file(foo.join("Foo v01.cbz")).expect("removes Foo v01");
    std::fs::write(bar.join("Bar v01.cbz"), b"no longer a zip").expect("overwrites Bar v01");

    let report = derive::derive(&conn).expect("a file gone or unreadable stops nothing");

    assert_eq!(
        heights(&conn),
        [row("Bar/Bar v01b.cbz", 1200), row("Foo/Foo v01b.cbz", 1200)]
    );
    let named = |path: std::path::PathBuf| vec![path.to_string_lossy().into_owned()];
    assert_eq!(
        (report.unreadable.vanished, report.unreadable.unmeasured),
        (
            named(foo.join("Foo v01.cbz")),
            named(bar.join("Bar v01.cbz"))
        ),
        "vanished, unmeasured"
    );
}

/// A folder copy whose pages do not open when the derive measures it, each a
/// link to nothing after the walk that hashed it, stays unmeasured: no
/// `page_height` row, named as unmeasured, and a derive again while it stays
/// so writes nothing. Once its pages open again the next derive measures it,
/// 1600 by its median, and shows it by height over v01b (5 pages, 1200 high),
/// which its 3 pages would lose to. Stored as measured with no height it would
/// never be measured again, and v01b would show by its pages.
#[cfg(unix)]
#[test]
fn a_copy_whose_pages_do_not_open_is_measured_once_they_do() {
    let dir = crate::tests::tempdir("heights-unopened");
    let aside = crate::tests::tempdir("heights-unopened-aside");
    let foo = dir.path().join("Foo");
    let folder = foo.join("Foo v01");
    std::fs::create_dir_all(&folder).expect("mkdir the folder");
    let pages = [("1.png", 1600u32), ("2.png", 1700), ("3.png", 1500)];
    for (seed, (name, height)) in (0u32..).zip(pages) {
        std::fs::write(
            folder.join(name),
            taiyaku_read::test_support::print_page(4, height, [0; 4], seed),
        )
        .expect("writes a page");
    }
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("hashes the folder alone");
    write_heights(&foo.join("Foo v01b.cbz"), &[1200; 5], 10);
    scan::scan_root(&conn, &root).expect("walks v01b");
    let (hidden, back) = (aside.path().join("hidden"), aside.path().join("pages"));
    std::fs::create_dir(&hidden).expect("mkdir hidden");
    for (name, _) in pages {
        std::fs::rename(folder.join(name), hidden.join(name)).expect("moves a page aside");
        std::os::unix::fs::symlink(back.join(name), folder.join(name))
            .expect("links the page to nothing");
    }
    let is_folder = |path: &String| path.ends_with("Foo/Foo v01");
    let shown = |conn: &Connection| -> Vec<(bool, Option<String>)> {
        conn.prepare(
            "SELECT m.path, e.shown_by FROM member m JOIN edition e ON e.id = m.edition_id
              ORDER BY m.path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((is_folder(&r.get(0)?), r.get(1)?)))?
                .collect()
        })
        .expect("reads the members")
    };

    let report = derive::derive(&conn).expect("a page that does not open stops nothing");

    assert_eq!(
        (
            heights(&conn),
            report
                .unreadable
                .unmeasured
                .iter()
                .map(is_folder)
                .collect::<Vec<_>>(),
        ),
        (vec![row("Foo/Foo v01b.cbz", 1200)], vec![true]),
        "(the heights, the files left unmeasured)"
    );
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes()),
        (0, changes),
        "a derive again while its pages stay shut writes nothing"
    );

    std::fs::rename(&hidden, &back).expect("the pages open again");
    derive::derive(&conn).expect("measures the folder");

    assert_eq!(
        heights(&conn),
        [row("Foo/Foo v01", 1600), row("Foo/Foo v01b.cbz", 1200)],
        "the folder measured by its median"
    );
    assert_eq!(
        shown(&conn),
        [(true, Some("height".to_owned()))],
        "the folder shown by its height"
    );
}

/// A cbz at `path` of the one page `page`.
fn write_page(path: &std::path::Path, page: &[u8]) {
    use std::io::Write as _;
    std::fs::create_dir_all(path.parent().expect("a directory above")).expect("mkdir");
    let mut zip = zip::ZipWriter::new(std::fs::File::create(path).expect("creates the cbz"));
    zip.start_file("000.jpg", zip::write::SimpleFileOptions::default())
        .expect("starts a page");
    zip.write_all(page).expect("writes a page");
    zip.finish().expect("finishes the cbz");
}

/// O679: a copy is measured by the height its pages are drawn at. v01's page
/// is stored 160 wide and 120 high, and EXIF 6 turns it a quarter, so it is
/// drawn 160 high; v01b's is upright and 150 high, more than 3% under it. So
/// v01 is shown, by its height, where measured as stored, 120 high, it would
/// lose to v01b.
#[test]
fn a_copy_turned_by_its_exif_is_measured_and_shown_by_its_drawn_height() {
    use taiyaku_read::test_support::{jpeg_page, with_exif_orientation};
    let dir = crate::tests::tempdir("heights-turned");
    let foo = dir.path().join("Foo");
    write_page(
        &foo.join("Foo v01.cbz"),
        &with_exif_orientation(&jpeg_page(160, 120), 6),
    );
    write_page(&foo.join("Foo v01b.cbz"), &jpeg_page(110, 150));
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);

    derive::derive(&conn).expect("derives");

    let shown: Vec<(String, Option<String>)> = conn
        .prepare(
            "SELECT m.path, e.shown_by FROM member m JOIN edition e ON e.id = m.edition_id
              ORDER BY m.path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                let path: String = r.get(0)?;
                Ok((path.rsplit('/').next().unwrap_or("").to_owned(), r.get(1)?))
            })?
            .collect()
        })
        .expect("reads the members");
    assert_eq!(
        (heights(&conn), shown),
        (
            vec![row("Foo/Foo v01.cbz", 160), row("Foo/Foo v01b.cbz", 150)],
            vec![("Foo v01.cbz".to_owned(), Some("height".to_owned()))],
        ),
        "(the heights, the member shown and why)"
    );
}

/// The parts' copy is measured by part10, whose height is the one the pick
/// reads for it: of most pages with part11, and first of the two, where part09
/// is first and part11 last. Neither part09 nor part11 is measured.
#[test]
fn a_copy_of_several_files_is_measured_by_its_largest() {
    let dir = crate::tests::tempdir("heights-largest");
    let foo = dir.path().join("Foo");
    write_heights(&foo.join("Foo v03.cbz"), &[1600, 1600], 0);
    write_heights(&foo.join("Foo v03 part09.cbz"), &[1200], 10);
    write_heights(&foo.join("Foo v03 part10.cbz"), &[1400, 1400], 20);
    write_heights(&foo.join("Foo v03 part11.cbz"), &[1300, 1300], 30);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        heights(&conn),
        [
            row("Foo/Foo v03 part10.cbz", 1400),
            row("Foo/Foo v03.cbz", 1600)
        ]
    );
}

/// A cancel read once both copies are hashed stops the derive in hashing,
/// before either is measured; the next derive measures them.
#[test]
fn a_derive_cancelled_before_measuring_measures_nothing() {
    let dir = crate::tests::tempdir("heights-cancel");
    let foo = dir.path().join("Foo");
    write_heights(&foo.join("Foo v01.cbz"), &[1600], 0);
    write_heights(&foo.join("Foo v01b.cbz"), &[1200], 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);
    let watch = Recording::cancelling(|(step, done, of)| step == Step::Hashing && of == Some(done));

    let outcome =
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch).expect("derives");

    assert!(
        matches!(outcome, Outcome::Cancelled(Step::Hashing)),
        "{outcome:?}"
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM scan_entry WHERE sha256 IS NOT NULL"
        ),
        2,
        "the fixture: both copies hashed before the cancel"
    );
    assert_eq!(heights(&conn), [], "neither measured");
    derive::derive(&conn).expect("derives");
    assert_eq!(
        heights(&conn),
        [row("Foo/Foo v01.cbz", 1600), row("Foo/Foo v01b.cbz", 1200)]
    );
}

// --- Spares in the store (copies spec §1, §6) ---------------------------------

/// One `spare` row: its edition's key, ordinal, path, digest, directory,
/// pages, how it was found and the pair that found it.
type SpareRow = (
    String,
    i64,
    String,
    String,
    Option<i64>,
    i64,
    String,
    Option<i64>,
);

/// Every `spare` row of work `work_id`, by edition key, ordinal and path.
fn spare_rows_of(conn: &Connection, work_id: i64) -> Vec<SpareRow> {
    conn.prepare(
        "SELECT e.key, s.ordinal, s.path, s.sha256, s.root_id, s.pages, s.how, s.pair_id
           FROM spare s JOIN edition e ON e.id = s.edition_id
          WHERE e.work_id = ?1
          ORDER BY e.key, s.ordinal, s.path",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work_id], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
                r.get(6)?,
                r.get(7)?,
            ))
        })?
        .collect()
    })
    .expect("reads the spares")
}

/// Each edition of work `work_id` with why it shows the copy it does, by key.
fn shown_by_of(conn: &Connection, work_id: i64) -> Vec<(String, Option<String>)> {
    conn.prepare("SELECT key, shown_by FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| {
            stmt.query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the editions")
}

/// Every work's id, slug and hub, by id.
fn work_ids(conn: &Connection) -> Vec<(i64, String, String)> {
    conn.prepare("SELECT id, slug, hub FROM work ORDER BY id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the works")
}

/// The one work in the store.
fn the_work(conn: &Connection) -> i64 {
    let works = work_ids(conn);
    assert_eq!(works.len(), 1, "one work: {works:?}");
    works[0].0
}

/// The digest the derive wrote onto `root_id`'s row at `rel_path`.
fn hashed(conn: &Connection, root_id: i64, rel_path: &str) -> String {
    digest_at(conn, root_id, rel_path).unwrap_or_else(|| panic!("{rel_path} is hashed"))
}

/// A spare row of edition `raw` at `rel_path` under `root`, found by name.
fn named_spare(
    conn: &Connection,
    root: &scan::Root,
    rel_path: &str,
    ordinal: i64,
    pages: i64,
) -> SpareRow {
    (
        "raw".to_owned(),
        ordinal,
        root.path.join(rel_path).to_string_lossy().into_owned(),
        hashed(conn, root.id, rel_path),
        Some(root.id),
        pages,
        "name".to_owned(),
        None,
    )
}

/// Three copies of v01 under one key in A, of 3, 4 and 5 pages, and v01b's
/// bytes under B too: the pages order them, and B's file is a copy of A's
/// v01b, so one spare is held at two paths.
fn three_copies() -> (crate::tests::TempDir, crate::tests::TempDir) {
    let a = crate::tests::tempdir("spares-three-a");
    let b = crate::tests::tempdir("spares-three-b");
    let foo = a.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    write_archive(&foo.join("Foo v01b.cbz"), 4);
    write_archive(&foo.join("Foo v01c.cbz"), 5);
    std::fs::create_dir_all(b.path().join("Foo")).expect("makes B's Foo");
    std::fs::copy(
        foo.join("Foo v01b.cbz"),
        b.path().join("Foo").join("Foo v01b.cbz"),
    )
    .expect("copies v01b under B");
    (a, b)
}

/// [`three_copies`], both directories in one library, walked: a library
/// reaching B and not A would keep v01b apart (copies spec §5).
fn three_copies_scanned(
    conn: &Connection,
    a: &std::path::Path,
    b: &std::path::Path,
) -> (scan::Root, scan::Root) {
    (scanned_in_copies(conn, a), scanned_in_copies(conn, b))
}

/// `dir` added to the library Copies and walked.
fn scanned_in_copies(conn: &Connection, dir: &std::path::Path) -> scan::Root {
    let root =
        scan::add_root_in(conn, dir, scan::InLibrary::Named("Copies")).expect("adds the directory");
    scan::scan_root(conn, &root).expect("walks it");
    root
}

/// v01c shows; v01b, then v01, are its spares: v01b once under each
/// directory holding its bytes, both rows at its one place in the order.
#[test]
fn spares_are_written_per_path_with_their_order() {
    let (a, b) = three_copies();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (root_a, root_b) = three_copies_scanned(&conn, a.path(), b.path());

    let report = derive::derive(&conn).expect("derives");

    let work = the_work(&conn);
    assert_eq!(
        member_paths(&conn),
        [a.path()
            .join("Foo")
            .join("Foo v01c.cbz")
            .to_string_lossy()
            .into_owned()],
        "the copy of most pages shows"
    );
    let mut expected = vec![
        named_spare(&conn, &root_a, "Foo/Foo v01b.cbz", 0, 4),
        named_spare(&conn, &root_b, "Foo/Foo v01b.cbz", 0, 4),
        named_spare(&conn, &root_a, "Foo/Foo v01.cbz", 1, 3),
    ];
    expected.sort();
    assert_eq!(
        hashed(&conn, root_a.id, "Foo/Foo v01b.cbz"),
        hashed(&conn, root_b.id, "Foo/Foo v01b.cbz"),
        "the fixture: B holds A's v01b"
    );
    assert_eq!(
        spare_rows_of(&conn, work),
        expected,
        "a row per path, in pick order"
    );
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "shown for its pages"
    );
    assert_eq!(report.spares, 2, "two spare files: {report:?}");
}

/// A derive over the fixture above, once a spare row and then the reason
/// are taken behind its back, writes each back; a third derive, with nothing
/// changed, commits nothing and counts as a pass that writes.
#[test]
fn a_second_derive_writes_nothing() {
    let (a, b) = three_copies();
    let library = Library::open_in_memory().expect("open");
    let mut conn = library.conn();
    three_copies_scanned(&conn, a.path(), b.path());
    derive::derive(&conn).expect("first derive");
    let work = the_work(&conn);
    let derived = (spare_rows_of(&conn, work), shown_by_of(&conn, work));
    assert_eq!(derived.0.len(), 3, "the fixture: three spare rows");

    conn.execute("DELETE FROM spare WHERE ordinal = 1", [])
        .expect("a spare the next derive writes back");
    derive::derive(&conn).expect("a derive that writes the spare back");
    assert_eq!(
        spare_rows_of(&conn, work),
        derived.0,
        "the spare is written back"
    );
    conn.execute("UPDATE edition SET shown_by = NULL", [])
        .expect("a reason the next derive writes back");
    let writing = derive::derive(&conn).expect("a derive that writes the reason back");
    assert_eq!(
        shown_by_of(&conn, work),
        derived.1,
        "the reason is written back"
    );

    let changes = conn.total_changes();
    let counter = crate::structure::version(&conn).expect("reads");
    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    let quiet = quiet.expect("a derive over nothing changed");

    assert_eq!(quiet, writing, "counted as a pass that writes");
    assert_eq!(commits, 0, "no write transaction committed");
    assert_eq!(conn.total_changes(), changes, "no row changed");
    assert_eq!(
        crate::structure::version(&conn).expect("reads"),
        counter,
        "the structure counter stays"
    );
}

/// v01 alone, then v01b of more pages beside it: the work keeps its id, slug
/// and hub, shows v01b, and holds v01 as its spare.
#[test]
fn a_new_better_copy_changes_the_shown_copy_and_keeps_the_work() {
    let dir = crate::tests::tempdir("spares-better-copy");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    let was = work_ids(&conn);
    assert_eq!(
        (was.len(), shown_by_of(&conn, was[0].0)),
        (1, vec![("raw".to_owned(), None)]),
        "the fixture: one work showing its one copy for no reason"
    );
    write_archive(&foo.join("Foo v01b.cbz"), 5);
    scan::scan_root(&conn, &root).expect("walks v01b");

    derive::derive(&conn).expect("derives v01b");

    assert_eq!(work_ids(&conn), was, "one work, its id, slug and hub kept");
    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01b.cbz").to_string_lossy().into_owned()],
        "v01b shows"
    );
    assert_eq!(
        spare_rows_of(&conn, was[0].0),
        [named_spare(&conn, &root, "Foo/Foo v01.cbz", 0, 3)],
        "v01 is its spare"
    );
    assert_eq!(
        shown_by_of(&conn, was[0].0),
        [("raw".to_owned(), Some("pages".to_owned()))]
    );
}

/// A book no volume numbers, titled by a rule, then a copy of more pages
/// under the same title: no address finds a volume-less work, so only the
/// path of the copy it showed, now a spare, finds it again (spec §6).
#[test]
fn a_volume_less_work_whose_shown_copy_changes_keeps_its_id() {
    let dir = crate::tests::tempdir("spares-volume-less");
    let book = dir.path().join("Homer").join("The Odyssey (Fagles)");
    write_archive(&book.join("The Odyssey (Fagles).cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^Homer/(?<title>The Odyssey)\\b', 'path')",
        [],
    )
    .expect("a rule titling every Odyssey alike");
    derive::derive(&conn).expect("derives the book");
    let was = work_ids(&conn);
    assert_eq!(was.len(), 1, "the fixture: one work: {was:?}");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work WHERE volume IS NULL"),
        1,
        "the fixture: a work of no volume"
    );
    let named = || -> (String, String) {
        conn.query_row("SELECT title, slug FROM work", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .expect("the work's title and slug")
    };
    let was_named = named();
    write_archive(&book.join("The Odyssey (Fagles) HQ.cbz"), 5);
    scan::scan_root(&conn, &root).expect("walks the second copy");

    derive::derive(&conn).expect("derives the second copy");

    assert_eq!(work_ids(&conn), was, "one work, its id kept");
    assert_eq!(
        member_paths(&conn),
        [book
            .join("The Odyssey (Fagles) HQ.cbz")
            .to_string_lossy()
            .into_owned()],
        "the copy of more pages shows"
    );
    assert_eq!(
        spare_rows_of(&conn, was[0].0),
        [named_spare(
            &conn,
            &root,
            "Homer/The Odyssey (Fagles)/The Odyssey (Fagles).cbz",
            0,
            3
        )],
        "the copy it showed is its spare"
    );
    assert_eq!(named(), was_named, "its title and slug kept");
}

/// O320: a walk saw the spare's bytes change, and its directory is paused
/// before any derive reads them. The paused derive reads the spare by the
/// reading its work holds, so the members and spares stay as they were.
#[test]
fn a_paused_directorys_spare_stays_a_spare() {
    let dir = crate::tests::tempdir("spares-paused");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    write_archive(&foo.join("Foo v01b.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    let before = (
        members_by_ordinal(&conn, work),
        spare_rows_of(&conn, work),
        shown_by_of(&conn, work),
    );
    assert_eq!(
        before.1,
        [named_spare(&conn, &root, "Foo/Foo v01.cbz", 0, 3)],
        "the fixture: v01 is v01b's spare"
    );
    write_archive(&foo.join("Foo v01.cbz"), 4);
    scan::scan_root(&conn, &root).expect("walks the changed spare");
    pause(&conn, &root);
    assert_eq!(
        held_of(&conn, root.id, "Foo/Foo v01.cbz"),
        Some(before.1[0].3.clone()),
        "the fixture: the walk holds the spare's old digest"
    );

    derive::derive(&conn).expect("derives with the directory paused");

    assert_eq!(
        (
            members_by_ordinal(&conn, work),
            spare_rows_of(&conn, work),
            shown_by_of(&conn, work)
        ),
        before,
        "the members, spares and reason as they were"
    );
}

/// A byte copy beside its member is the member's spare, and a paused derive
/// reads it at its own path: set aside as a second reading of the member's
/// bytes, it would leave its edition until the Scan.
#[test]
fn a_paused_directorys_byte_spare_stays_a_spare() {
    let dir = crate::tests::tempdir("spares-paused-bytes");
    let (foo, spare) = ("Foo/Foo v01.cbz", "Spare/Foo v01.cbz");
    write_archive(&dir.path().join(foo), 3);
    std::fs::create_dir_all(dir.path().join("Spare")).expect("mkdir");
    std::fs::copy(dir.path().join(foo), dir.path().join(spare)).expect("copies Foo");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    let before = (
        members_by_ordinal(&conn, work),
        spare_rows_of(&conn, work),
        shown_by_of(&conn, work),
    );
    assert_eq!(
        before
            .1
            .iter()
            .map(|row| (row.2.as_str(), row.6.as_str()))
            .collect::<Vec<_>>(),
        [(dir.path().join(spare).to_string_lossy().as_ref(), "bytes")],
        "the fixture: the copy is Foo v01's spare by its bytes"
    );
    pause(&conn, &root);

    derive::derive(&conn).expect("derives with the directory paused");

    assert_eq!(
        (
            members_by_ordinal(&conn, work),
            spare_rows_of(&conn, work),
            shown_by_of(&conn, work)
        ),
        before,
        "the members, spares and reason as they were"
    );
}

/// A spare is no member, and its directory, where no member is, holds no
/// `member_root` row: nothing that reads members reaches it.
#[test]
fn a_spare_has_no_member_row_and_no_member_root() {
    let (a, b) = three_copies();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (root_a, root_b) = three_copies_scanned(&conn, a.path(), b.path());

    derive::derive(&conn).expect("derives");

    let work = the_work(&conn);
    let spare_digests: BTreeSet<String> = spare_rows_of(&conn, work)
        .into_iter()
        .map(|row| row.3)
        .collect();
    assert_eq!(spare_digests.len(), 2, "the fixture: two spare files");
    for digest in &spare_digests {
        assert_eq!(
            scalar(
                &conn,
                &format!("SELECT count(*) FROM member WHERE sha256 = '{digest}'")
            ),
            0,
            "{digest} is no member"
        );
    }
    let shown = hashed(&conn, root_a.id, "Foo/Foo v01c.cbz");
    let roots: Vec<(String, i64)> = conn
        .prepare(
            "SELECT m.sha256, mr.root_id FROM member_root mr JOIN member m ON m.id = mr.member_id
              ORDER BY mr.root_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the member roots");
    assert_eq!(
        roots,
        [(shown, root_a.id)],
        "only the shown copy's directory"
    );
    assert!(
        roots.iter().all(|(_, root)| *root != root_b.id),
        "B, holding only a spare, has no row"
    );
}

/// A preview of the rules as they stand, once a copy of more pages arrives,
/// shows v01 leaving the members and keeps no spare and no reason; the
/// derive it previewed writes both.
#[test]
fn a_preview_shows_spares_and_keeps_none() {
    let dir = crate::tests::tempdir("spares-preview");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    let work = the_work(&conn);
    write_archive(&foo.join("Foo v01b.cbz"), 5);
    scan::scan_root(&conn, &root).expect("walks v01b");
    let rules = crate::rules::read(&conn).expect("the rules").0;

    let impact = crate::preview::preview(&conn, &rules).expect("previews");

    assert_eq!(
        impact.works_orphaned, 1,
        "v01 leaves the members: {impact:?}"
    );
    assert_eq!(
        (spare_rows_of(&conn, work), shown_by_of(&conn, work)),
        (vec![], vec![("raw".to_owned(), None)]),
        "no spare and no reason kept"
    );
    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01.cbz").to_string_lossy().into_owned()],
        "no member moved"
    );
    derive::derive(&conn).expect("derives");
    assert_eq!(
        (spare_rows_of(&conn, work), shown_by_of(&conn, work)),
        (
            vec![named_spare(&conn, &root, "Foo/Foo v01.cbz", 0, 3)],
            vec![("raw".to_owned(), Some("pages".to_owned()))]
        ),
        "the derive previewed"
    );
}

/// A held at v01 alone was paused, so its edition stores no reason; B then
/// brings v01b of more pages. The set keeps A's copy shown, for the reason
/// the edition stores, which is none: the paused derive writes NULL rather
/// than the step that would have decided.
#[test]
fn a_kept_shown_copy_with_no_stored_reason_keeps_none() {
    let a = crate::tests::tempdir("spares-kept-reason-a");
    let b = crate::tests::tempdir("spares-kept-reason-b");
    write_archive(&a.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root_a = scanned_in_copies(&conn, a.path());
    derive::derive(&conn).expect("derives A's v01");
    let work = the_work(&conn);
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), None)],
        "the fixture: one copy, shown for no reason"
    );
    pause(&conn, &root_a);
    write_archive(&b.path().join("Foo").join("Foo v01b.cbz"), 5);
    let root_b = scanned_in_copies(&conn, b.path());

    derive::derive(&conn).expect("derives with A paused");

    assert_eq!(
        member_paths(&conn),
        [a.path()
            .join("Foo")
            .join("Foo v01.cbz")
            .to_string_lossy()
            .into_owned()],
        "A's copy still shows"
    );
    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root_b, "Foo/Foo v01b.cbz", 0, 5)],
        "B's copy is its spare"
    );
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), None)],
        "and the reason stays none"
    );
}

/// A pressed Scan writes a spare from its current reading, so it drops the
/// reading that one replaces, as it drops a member's: a later freeze would
/// otherwise read the spare by bytes its work no longer holds.
#[test]
fn a_pressed_scan_drops_a_spares_held_reading() {
    let dir = crate::tests::tempdir("spares-pressed-drops");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    write_archive(&foo.join("Foo v01b.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    let old = hashed(&conn, root.id, "Foo/Foo v01.cbz");
    write_archive(&foo.join("Foo v01.cbz"), 4);
    scan::scan_root(&conn, &root).expect("walks the changed spare");
    pause(&conn, &root);
    assert_eq!(
        held_of(&conn, root.id, "Foo/Foo v01.cbz"),
        Some(old.clone()),
        "the fixture: the walk holds the spare's old digest"
    );

    derive::derive_watched(
        &conn,
        derive::Documents::Reconcile,
        &[root.id],
        &Recording::default(),
    )
    .expect("derives");

    let now = hashed(&conn, root.id, "Foo/Foo v01.cbz");
    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01.cbz", 0, 4)],
        "the spare is written from its new bytes"
    );
    assert_ne!(now, old, "the fixture: new bytes");
    assert_eq!(
        scan::tests::held_reading(&conn, root.id, "Foo/Foo v01.cbz"),
        (None, None, None, None),
        "its held reading is dropped"
    );
}

// --- Retiring editions whose files became spares (copies spec §1, §6) --------

/// Each page flag on work `work_id`, as its edition's key, its kind and its
/// page.
fn page_flags_of(conn: &Connection, work_id: i64) -> Vec<(String, String, i64)> {
    conn.prepare(
        "SELECT e.key, f.kind, f.page FROM page_flag f JOIN edition e ON e.id = f.edition_id
          WHERE e.work_id = ?1
          ORDER BY e.key, f.kind, f.page",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect()
    })
    .expect("reads the page flags")
}

/// How many rows of `table` work `work_id` holds under edition key `key`.
fn rows_under(conn: &Connection, table: &str, work_id: i64, key: &str) -> i64 {
    conn.query_row(
        &format!("SELECT count(*) FROM {table} WHERE work_id = ?1 AND edition = ?2"),
        rusqlite::params![work_id, key],
        |r| r.get(0),
    )
    .expect(table)
}

/// `Foo v01` (5 pages) and `Foo v01b` (3), v01b keyed `raw-2` by a rule and
/// derived, so the work holds `raw` and `raw-2`, one copy each.
fn keyed_apart(label: &str) -> (crate::tests::TempDir, Library, scan::Root) {
    let dir = crate::tests::tempdir(label);
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
             VALUES (99, 'regex', 'v01b', 'path', 'raw-2')",
            [],
        )
        .expect("a rule keying v01b apart");
        derive::derive(&conn).expect("derives raw and raw-2");
        root
    };
    (dir, library, root)
}

/// Review Focus 1: with the rule gone, v01b is v01's copy under `raw`, of
/// fewer pages, so its spare, and `raw-2`, holding nothing else, would serve
/// it. It is retired: no edition holds the spare, no spare row is left on
/// `raw-2` (one an earlier derive wrote is planted there), and its reader's
/// position and note, and the alignment naming it, wait on the work under its
/// key. A retired edition no longer stands, so it is not one kept. What a
/// person set on it goes with it, counted: a spread flag, a credit flag, a
/// person's credit and a hand-set label, four rows.
#[test]
fn an_edition_left_standing_on_a_spare_is_retired() {
    let (_dir, library, root) = keyed_apart("retire-spare");
    let conn = library.conn();
    let work = the_work(&conn);
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), None), ("raw-2".to_owned(), None)],
        "the fixture: raw and raw-2, one copy each"
    );
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw-2', 2, '2026-11-22 00:00:00')",
        [work],
    )
    .expect("a position on raw-2");
    conn.execute(
        "INSERT INTO note (user_id, id, work_id, edition, slot, body, created, updated)
         VALUES (1, 'n', ?1, 'raw-2', 1, 'kept', 'now', 'now')",
        [work],
    )
    .expect("a note on raw-2");
    conn.execute(
        "INSERT INTO alignment (work_id, from_key, to_key, by) VALUES (?1, 'raw', 'raw-2', 'solver')",
        [work],
    )
    .expect("an alignment naming raw-2");
    conn.execute(
        "INSERT INTO spare (edition_id, sha256, root_id, path, pages, how, ordinal)
         SELECT id, 'feed', NULL, '/elsewhere/Foo v01c.cbz', 2, 'name', 0
           FROM edition WHERE key = 'raw-2'",
        [],
    )
    .expect("a spare row an earlier derive wrote on raw-2");
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 0 FROM edition WHERE key = 'raw-2';
         INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'credit', 1 FROM edition WHERE key = 'raw-2';
         INSERT INTO person (id, name) VALUES (1, 'a translator');
         INSERT INTO credit (person_id, role, edition_id)
         SELECT 1, 'group', id FROM edition WHERE key = 'raw-2';
         UPDATE edition SET label = 'Second scan', label_hand = 'Second scan'
          WHERE key = 'raw-2';",
    )
    .expect("what a person set on raw-2");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("the rule goes");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "raw-2 is gone"
    );
    assert_eq!(report.discarded_rows, 4, "counted as it goes: {report:?}");
    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01b.cbz", 0, 3)],
        "v01b is raw's spare, and no spare row is left on raw-2"
    );
    assert_eq!(
        member_paths(&conn),
        [root
            .path
            .join("Foo")
            .join("Foo v01.cbz")
            .to_string_lossy()
            .into_owned()],
        "no edition holds the spare"
    );
    assert_eq!(
        (
            rows_under(&conn, "progress", work, "raw-2"),
            rows_under(&conn, "note", work, "raw-2")
        ),
        (1, 1),
        "the position and the note wait under raw-2"
    );
    assert_eq!(
        scalar(
            &conn,
            &format!("SELECT count(*) FROM alignment WHERE work_id = {work} AND to_key = 'raw-2'")
        ),
        1,
        "the alignment naming raw-2 is kept"
    );
    assert_eq!(
        (report.retired_editions, report.kept_editions),
        (1, 0),
        "{report:?}"
    );
}

/// `raw-2` holds v01's two part files, keyed apart by a rule. With the rule
/// gone and part2's bytes now no archive, part1 is a spare of `raw`, which
/// shows v01 for its pages, and part2 is a file the scan holds and this derive
/// places nowhere, one it cannot account for: the edition stands, counted kept
/// and as one left standing on a spare, on this derive and the next alike.
#[test]
fn an_edition_holding_any_file_that_is_no_spare_stands() {
    let dir = crate::tests::tempdir("retire-not-every-file");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 6);
    write_archive(&foo.join("Foo v01 part1.cbz"), 2);
    write_archive(&foo.join("Foo v01 part2.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'regex', ' part', 'path', 'raw-2')",
        [],
    )
    .expect("a rule keying the parts apart");
    derive::derive(&conn).expect("derives raw and raw-2");
    let work = the_work(&conn);
    assert_eq!(
        members_by_ordinal(&conn, work).len(),
        3,
        "the fixture: v01 under raw, both parts under raw-2"
    );
    std::fs::write(foo.join("Foo v01 part2.cbz"), b"no archive at all")
        .expect("part2's bytes are no archive now");
    scan::scan_root(&conn, &root).expect("walks the changed part2");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("the rule goes");

    let first = derive::derive(&conn).expect("derives");
    let again = derive::derive(&conn).expect("derives again");

    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01 part1.cbz", 0, 2)],
        "the fixture: part1 is raw's spare"
    );
    assert_eq!(
        shown_by_of(&conn, work),
        [
            ("raw".to_owned(), Some("pages".to_owned())),
            ("raw-2".to_owned(), None)
        ],
        "raw-2 stands"
    );
    for derived in [&first, &again] {
        assert_eq!(
            (
                derived.retired_editions,
                derived.unretired_editions,
                derived.kept_editions
            ),
            (0, 1, 1),
            "{derived:?}"
        );
    }
}

/// Ruling (a): `raw-2` holds v01's two part files, keyed apart by a rule;
/// with the rule gone and part2 gone from the directory, part1 is a spare of
/// `raw` and part2 is gone, so nothing but a spare's pages is left to serve.
#[test]
fn an_edition_holding_a_spare_and_a_file_gone_is_retired() {
    let dir = crate::tests::tempdir("retire-spare-and-gone");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 6);
    write_archive(&foo.join("Foo v01 part1.cbz"), 2);
    write_archive(&foo.join("Foo v01 part2.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'regex', ' part', 'path', 'raw-2')",
        [],
    )
    .expect("a rule keying the parts apart");
    derive::derive(&conn).expect("derives raw and raw-2");
    let work = the_work(&conn);
    std::fs::remove_file(foo.join("Foo v01 part2.cbz")).expect("part2 goes");
    scan::scan_root(&conn, &root).expect("walks without part2");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("the rule goes");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01 part1.cbz", 0, 2)],
        "the fixture: part1 is raw's spare"
    );
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "raw-2 is gone"
    );
    assert_eq!(
        (
            report.retired_editions,
            report.unretired_editions,
            report.kept_editions
        ),
        (1, 0, 0),
        "{report:?}"
    );
}

/// Ruling (a): a leftover `raw-2`, set by SQL to hold v01b and then v01 as a
/// renumbered key can leave it. With the rule gone, v01 is `raw`'s member and
/// v01b its spare, so `raw-2` would serve v01b's pages and is retired.
#[test]
fn a_leftover_holding_a_member_and_a_spare_is_retired() {
    let (_dir, library, root) = keyed_apart("retire-member-and-spare");
    let conn = library.conn();
    let work = the_work(&conn);
    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT (SELECT id FROM edition WHERE key = 'raw-2'), 1, path, sha256, pages, root_id
           FROM member WHERE edition_id = (SELECT id FROM edition WHERE key = 'raw')",
        [],
    )
    .expect("v01 as raw-2's second member");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("the rule goes");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01b.cbz", 0, 3)],
        "the fixture: v01b is raw's spare"
    );
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "raw-2 is gone"
    );
    assert_eq!(
        (report.retired_editions, report.unretired_editions),
        (1, 0),
        "{report:?}"
    );
}

/// Review Focus 5: a rule files Bar's v01 into Foo, which holds v01 under the
/// same key and more pages, so Bar's file is Foo's spare, found by name. That
/// is fold evidence, so Bar's work folds into Foo's: the reader's position
/// moves onto Foo's `raw`, which keeps why it shows its copy, and no edition
/// holds the spare.
#[test]
fn a_rule_that_files_a_volume_onto_its_copy_folds_the_old_work() {
    let dir = crate::tests::tempdir("retire-filed-onto-copy");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 5);
    write_archive(&dir.path().join("Bar").join("Bar v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives two works");
    let work_of = |title: &str| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE ?1",
            [format!("%/{title} v01.cbz")],
            |r| r.get(0),
        )
        .expect(title)
    };
    let (foo, bar) = (work_of("Foo"), work_of("Bar"));
    assert_ne!(foo, bar, "the fixture: two works");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 1, '2026-11-22 00:00:00')",
        [bar],
    )
    .expect("a position on Bar");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Bar/', 'path', 'Foo')",
        [],
    )
    .expect("a rule filing Bar's volume into Foo");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        work_ids(&conn).into_iter().map(|w| w.0).collect::<Vec<_>>(),
        [foo],
        "Bar's work folded away: {report:?}"
    );
    assert_eq!(
        spare_rows_of(&conn, foo),
        [named_spare(&conn, &root, "Bar/Bar v01.cbz", 0, 3)],
        "the fixture: Bar's file is Foo's spare, by name"
    );
    assert_eq!(
        shown_by_of(&conn, foo),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "Foo's raw keeps why it shows its copy"
    );
    assert_eq!(
        member_paths(&conn),
        [root
            .path
            .join("Foo")
            .join("Foo v01.cbz")
            .to_string_lossy()
            .into_owned()],
        "no edition holds the spare"
    );
    assert_eq!(
        rows_under(&conn, "progress", foo, "raw"),
        1,
        "the position is on Foo's raw"
    );
    assert_eq!(
        (report.emptied_works, report.retired_editions),
        (1, 0),
        "{report:?}"
    );
}

/// An edition the scan stopped naming keeps nothing an earlier derive filed
/// as its spares: `en`, labelled by hand and holding Foo's v01 with Bar's v01
/// its spare, stands once its rules go, and when a rule files Bar's v01 onto
/// Foo again, Bar's work folds onto `raw`, the edition this derive filed the
/// spare in, not onto `en`, whose key sorts first and whose old row would
/// cover it.
#[test]
fn a_fold_follows_the_spares_this_derive_wrote_not_a_kept_editions() {
    let dir = crate::tests::tempdir("spares-kept-edition-fold");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 5);
    write_archive(&dir.path().join("Bar").join("Bar v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    let bar_into_foo = || {
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
             VALUES (98, 'prefix', 'Bar/', 'path', 'Foo')",
            [],
        )
        .expect("a rule filing Bar's volume into Foo");
    };
    bar_into_foo();
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'prefix', '', 'path', 'en')",
        [],
    )
    .expect("a rule keying every file en");
    derive::derive(&conn).expect("derives en with Bar's v01 its spare");
    let foo = the_work(&conn);
    assert_eq!(
        spare_rows_of(&conn, foo)
            .into_iter()
            .map(|row| (row.0, row.2))
            .collect::<Vec<_>>(),
        [(
            "en".to_owned(),
            root.path
                .join("Bar/Bar v01.cbz")
                .to_string_lossy()
                .into_owned()
        )],
        "the fixture: en holds Bar's v01 as a spare"
    );
    label_by_hand(&conn, "en");
    conn.execute("DELETE FROM rule WHERE ordinal IN (98, 99)", [])
        .expect("drops both rules");
    derive::derive(&conn).expect("derives raw beside en, and Bar's own work");
    assert_eq!(
        shown_by_of(&conn, foo)
            .into_iter()
            .map(|(key, _)| key)
            .collect::<Vec<_>>(),
        ["en", "raw"],
        "the fixture: en stands beside raw"
    );
    assert_eq!(spare_rows_of(&conn, foo), [], "en keeps no spare");
    assert_eq!(
        shown_by_of(&conn, foo),
        [("en".to_owned(), None), ("raw".to_owned(), None)],
        "nor why it showed its copy over them"
    );
    let bar: i64 = conn
        .query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE '%/Bar v01.cbz'",
            [],
            |r| r.get(0),
        )
        .expect("Bar's work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 1, '2026-11-23 00:00:00')",
        [bar],
    )
    .expect("a position on Bar");
    bar_into_foo();

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        work_ids(&conn).into_iter().map(|w| w.0).collect::<Vec<_>>(),
        [foo],
        "Bar's work folded away: {report:?}"
    );
    assert_eq!(
        (
            rows_under(&conn, "progress", foo, "raw"),
            rows_under(&conn, "progress", foo, "en"),
        ),
        (1, 0),
        "the position is on raw"
    );
}

/// The key-shape ruling: a rule keys Foo's v01 `raw-2`; once the rule goes,
/// v01 shows under `raw` on the same work, and `raw-2`, holding it too, is
/// retired and counted, though a rule made it.
#[test]
fn a_rule_made_key_n_whose_file_shows_under_its_key_again_is_retired() {
    let dir = crate::tests::tempdir("retire-rule-made-key-n");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'regex', 'v01', 'path', 'raw-2')",
        [],
    )
    .expect("a rule keying v01 raw-2");
    derive::derive(&conn).expect("derives raw-2");
    let work = the_work(&conn);
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw-2".to_owned(), None)],
        "the fixture: v01 under raw-2"
    );
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("drops the rule");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (the_work(&conn), shown_by_of(&conn, work)),
        (work, vec![("raw".to_owned(), None)]),
        "raw-2 is gone: {report:?}"
    );
    assert_eq!(report.retired_editions, 1, "{report:?}");
}

/// Each edition of work `work_id` by key, with its members' file names in
/// member order.
fn files_by_key(conn: &Connection, work_id: i64) -> Vec<(String, String)> {
    conn.prepare(
        "SELECT e.key, m.path FROM edition e JOIN member m ON m.edition_id = e.id
          WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
    )
    .and_then(|mut stmt| {
        stmt.query_map([work_id], |r| {
            let path: String = r.get(1)?;
            Ok((r.get(0)?, path.rsplit('/').next().unwrap_or("").to_owned()))
        })?
        .collect()
    })
    .expect("reads the editions")
}

/// Foo's v01 under `raw-2`, by rule 99, which the test then changes.
fn keyed_by_a_rule(label: &str) -> (crate::tests::TempDir, Library, scan::Root, i64) {
    let dir = crate::tests::tempdir(label);
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let (root, work) = {
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        conn.execute(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
             VALUES (99, 'regex', 'v01', 'path', 'raw-2')",
            [],
        )
        .expect("a rule keying v01 raw-2");
        derive::derive(&conn).expect("derives raw-2");
        let work = the_work(&conn);
        assert_eq!(
            files_by_key(&conn, work),
            [("raw-2".to_owned(), "Foo v01.cbz".to_owned())],
            "the fixture: v01 under raw-2"
        );
        (root, work)
    };
    (dir, library, root, work)
}

/// A rule-made `raw-2` whose file the rule now keys `raw-3` on the same
/// work is a renumbered key of `raw`'s set: it is retired, so the file
/// shows once.
#[test]
fn a_rule_made_key_n_whose_file_shows_under_another_key_of_its_set_is_retired() {
    let (_dir, library, _root, work) = keyed_by_a_rule("retire-rule-made-key-m");
    let conn = library.conn();
    conn.execute(
        "UPDATE rule SET set_edition_key = 'raw-3' WHERE ordinal = 99",
        [],
    )
    .expect("keys v01 raw-3");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (the_work(&conn), files_by_key(&conn, work)),
        (work, vec![("raw-3".to_owned(), "Foo v01.cbz".to_owned())]),
        "raw-2 is gone: {report:?}"
    );
    assert_eq!(report.retired_editions, 1, "{report:?}");
}

/// A rule-made `raw-2` whose file the rule now keys `en` is retired: `en` is
/// no key of `raw`'s set, so the file was not renumbered within it, but it
/// shows under another key of its work.
#[test]
fn a_rule_made_key_n_whose_file_shows_under_a_key_of_no_set_is_retired() {
    let (_dir, library, _root, work) = keyed_by_a_rule("retire-rule-made-key-en");
    let conn = library.conn();
    conn.execute(
        "UPDATE rule SET set_edition_key = 'en' WHERE ordinal = 99",
        [],
    )
    .expect("keys v01 en");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (the_work(&conn), files_by_key(&conn, work)),
        (work, vec![("en".to_owned(), "Foo v01.cbz".to_owned())]),
        "raw-2 is gone: {report:?}"
    );
    assert_eq!(
        (report.retired_editions, report.kept_editions),
        (1, 0),
        "{report:?}"
    );
}

/// A rule-made `raw-2` whose file shows under `raw` again with new bytes is
/// retired: its path, written as a member, accounts for it, though the digest
/// it stored is written nowhere.
#[test]
fn a_rule_made_key_n_whose_file_shows_changed_under_its_key_again_is_retired() {
    let (dir, library, root, work) = keyed_by_a_rule("retire-rule-made-key-changed");
    let conn = library.conn();
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 4);
    scan::scan_root(&conn, &root).expect("rescans v01's new bytes");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("drops the rule");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (the_work(&conn), files_by_key(&conn, work)),
        (work, vec![("raw".to_owned(), "Foo v01.cbz".to_owned())]),
        "raw-2 is gone: {report:?}"
    );
    assert_eq!(
        (report.retired_editions, report.unretired_editions),
        (1, 0),
        "{report:?}"
    );
}

/// A library whose every edition this derive wrote gives retire nothing to
/// look for, so it reads no member row; one it did not write sends it looking.
#[test]
fn retire_looks_only_where_an_edition_is_unwritten() {
    let dir = crate::tests::tempdir("retire-looks");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    let asks = |written: &[(i64, &str)]| {
        let written = written
            .iter()
            .map(|(work, key)| (*work, (*key).to_owned()))
            .collect();
        super::may_retire(&conn, &written).expect("asks")
    };

    assert_eq!(
        [
            asks(&[(work, "raw")]),
            asks(&[]),
            asks(&[(work, "en")]),
            asks(&[(work + 1, "raw")]),
        ],
        [false, true, true, true],
        "raw written, nothing written, another key written, another work's raw written"
    );
}

/// The keys [`super::copy_set_of`] reads as a copy's own, and the set each is
/// a copy of: a copy's key is `<key>-N` with N in ASCII digits from 2.
#[test]
fn a_key_is_a_copys_own_only_with_ascii_digits_from_2() {
    let read = ["raw-2", "raw-02", "en-raw-3", "raw-1", "raw-+2", "raw-2b"]
        .map(|key| (key, super::copy_set_of(key)));

    assert_eq!(
        read,
        [
            ("raw-2", Some("raw")),
            ("raw-02", Some("raw")),
            ("en-raw-3", Some("en-raw")),
            ("raw-1", None),
            ("raw-+2", None),
            ("raw-2b", None),
        ],
        "each key and the set it is a copy of"
    );
}

/// A work this derive did not write, its files all gone and marked missing,
/// keeps no spare row: its spare's file is gone from the scan. A fold that
/// takes such a work in this derive reads its spares first (copies spec §6).
#[test]
fn a_work_this_derive_did_not_write_keeps_no_spare_whose_file_is_gone() {
    let dir = crate::tests::tempdir("spares-unwritten-work");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 with v01b its spare");
    let work = the_work(&conn);
    let spares = spare_rows_of(&conn, work);
    assert_eq!(spares.len(), 1, "the fixture: v01b is v01's spare");
    for file in ["Foo v01.cbz", "Foo v01b.cbz"] {
        std::fs::remove_file(foo.join(file)).expect("deletes a copy");
    }
    scan::scan_root(&conn, &root).expect("walks again");

    let report = derive::derive(&conn).expect("derives with Foo gone");

    assert_eq!(report.marked_missing, 1, "the fixture: {report:?}");
    assert_eq!(spare_rows_of(&conn, work), [], "no spare row stands");
}

/// A fold reads the spares of the work it takes before the derive clears
/// them: Bar's `raw` shows v01 (8 pages) with v01b (6) its spare, and a place
/// there is anchored on v01b's page 5 and stored at slot 2, which names v01's
/// page 1. A rule files Bar into Foo, whose `raw` shows Foo's v01 (10) with
/// both of Bar's copies its spares, so Bar's work folds onto it. The carried
/// place is stored at page 5's slot, 5; planned without Bar's spares, from
/// its stored slot, it would keep the 2 its page disagrees with.
#[test]
fn a_fold_places_a_place_on_a_spare_it_clears_by_the_page_it_opens() {
    let dir = crate::tests::tempdir("spares-cleared-after-the-folds");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 10);
    write_archive(&dir.path().join("Bar").join("Bar v01.cbz"), 8);
    write_archive(&dir.path().join("Bar").join("Bar v01b.cbz"), 6);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives Foo's work and Bar's");
    let work_of = |title: &str| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE ?1",
            [format!("%/{title} v01.cbz")],
            |r| r.get(0),
        )
        .expect(title)
    };
    let (foo, bar) = (work_of("Foo"), work_of("Bar"));
    let v01b = hashed(&conn, root.id, "Bar/Bar v01b.cbz");
    assert_eq!(
        spare_rows_of(&conn, bar),
        [named_spare(&conn, &root, "Bar/Bar v01b.cbz", 0, 6)],
        "the fixture: v01b is Bar's spare"
    );
    crate::state::put_progress(
        &conn,
        bar,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 5,
        },
    )
    .expect("a place at v01's page 5");
    conn.execute(
        "UPDATE progress SET at_sha256 = ?1, slot = 2 WHERE work_id = ?2",
        rusqlite::params![v01b, bar],
    )
    .expect("anchors the place on v01b's page 5 at slot 2");
    let on_v01b_page_5 = (Some(v01b.clone()), Some(0), Some(5), None);
    let answered = |work: i64| -> Vec<(String, u32)> {
        crate::state::progress(&conn, work, 1)
            .expect("reads the place")
            .into_iter()
            .map(|position| (position.edition, position.slot))
            .collect()
    };
    assert_eq!(
        (anchor_columns(&conn, "progress", bar), answered(bar)),
        (on_v01b_page_5.clone(), vec![("raw".to_owned(), 5)]),
        "the fixture: the place stands on v01b's page 5 and answers its slot, 5"
    );
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Bar/', 'path', 'Foo')",
        [],
    )
    .expect("a rule filing Bar's volume into Foo");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        work_ids(&conn).into_iter().map(|w| w.0).collect::<Vec<_>>(),
        [foo],
        "Bar's work folded away: {report:?}"
    );
    assert_eq!(
        (
            member_paths(&conn),
            spare_rows_of(&conn, foo)
                .into_iter()
                .map(|row| row.3)
                .collect::<Vec<_>>()
        ),
        (
            vec![
                root.path
                    .join("Foo/Foo v01.cbz")
                    .to_string_lossy()
                    .into_owned()
            ],
            vec![hashed(&conn, root.id, "Bar/Bar v01.cbz"), v01b.clone()]
        ),
        "the fixture: Foo's raw shows its v01 with both of Bar's copies its spares"
    );
    let stored: i64 = conn
        .query_row(
            "SELECT slot FROM progress WHERE user_id = 1 AND work_id = ?1 AND edition = 'raw'",
            [foo],
            |r| r.get(0),
        )
        .expect("the carried place");
    let (edition, reading) = crate::project::layout(&conn, foo, "raw")
        .expect("reads raw")
        .expect("raw stands");
    assert_eq!(
        (stored, edition.member_page(5, reading)),
        (
            5,
            Some(taiyaku_core::MemberPage {
                sha256: hashed(&conn, root.id, "Foo/Foo v01.cbz"),
                nth: 0,
                page: 5,
                half: None,
            })
        ),
        "the carried place is stored at slot 5, page 5's"
    );
    assert_eq!(
        (anchor_columns(&conn, "progress", foo), answered(foo)),
        (on_v01b_page_5, vec![("raw".to_owned(), 5)]),
        "its anchor still names v01b's page 5, and it answers slot 5"
    );
}

/// A paused directory's edition the scan no longer names, kept for its hand
/// label, keeps the spare rows its last derive wrote, as the derive reads none
/// of its files (O320).
#[test]
fn a_paused_kept_edition_keeps_its_spares() {
    let dir = crate::tests::tempdir("spares-paused-kept");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'prefix', '', 'path', 'en')",
        [],
    )
    .expect("a rule keying every file en");
    derive::derive(&conn).expect("derives en with v01b its spare");
    let work = the_work(&conn);
    let spares = spare_rows_of(&conn, work);
    assert_eq!(spares.len(), 1, "the fixture: en holds v01b as a spare");
    label_by_hand(&conn, "en");
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("drops the rule");
    pause(&conn, &root);

    let report = derive::derive(&conn).expect("derives with the directory paused");

    assert_eq!(
        shown_by_of(&conn, work),
        [
            ("en".to_owned(), Some("pages".to_owned())),
            ("raw".to_owned(), Some("pages".to_owned()))
        ],
        "the fixture: en stands beside raw: {report:?}"
    );
    assert_eq!(
        spare_rows_of(&conn, work)
            .into_iter()
            .filter(|row| row.0 == "en")
            .collect::<Vec<_>>(),
        spares,
        "en keeps its spare"
    );
}

/// The upgrade's shape, set by SQL: v01 and v01b stitched into one `raw`, no
/// spare rows. The derive rewrites `raw` with v01b its spare, and retires
/// nothing: the one edition is one this derive wrote.
#[test]
fn the_upgrade_shape_is_not_retired() {
    let dir = crate::tests::tempdir("retire-upgrade-shape");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1, path, sha256, pages, root_id FROM spare;
         DELETE FROM spare;
         UPDATE edition SET shown_by = NULL;",
    )
    .expect("stitches v01b back into raw");
    assert_eq!(
        members_by_ordinal(&conn, work).len(),
        2,
        "the fixture: two members, stitched"
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(work_ids(&conn).len(), 1, "one work");
    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01.cbz").to_string_lossy().into_owned()],
        "raw shows v01"
    );
    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01b.cbz", 0, 3)],
        "v01b is its spare"
    );
    assert_eq!(
        shown_by_of(&conn, work),
        [("raw".to_owned(), Some("pages".to_owned()))],
        "raw stands, rewritten"
    );
    assert_eq!(report.retired_editions, 0, "{report:?}");
}

/// The upgrade's shape of a byte copy, set by SQL: v01 and its bytes again
/// stitched into one `raw`, no spare rows. The derive rewrites `raw` with
/// the copy its spare by bytes, though the work held it as a member: it is the
/// work this group writes, whose member no fold is asked about, and nothing is
/// retired.
#[test]
fn the_upgrade_shape_of_a_byte_copy_files_it_a_spare_of_its_own_work() {
    let dir = crate::tests::tempdir("retire-upgrade-bytes");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    std::fs::copy(foo.join("Foo v01.cbz"), foo.join("Foo v01 again.cbz")).expect("copies");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1, path, sha256, pages, root_id FROM spare;
         DELETE FROM spare;",
    )
    .expect("stitches the copy back into raw");
    assert_eq!(
        members_by_ordinal(&conn, work).len(),
        2,
        "the fixture: two members, stitched"
    );

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            work_ids(&conn).len(),
            member_paths(&conn),
            spare_rows_of(&conn, work),
            report.retired_editions,
            report.spares,
        ),
        (
            1,
            vec![foo.join("Foo v01 again.cbz").to_string_lossy().into_owned()],
            vec![(
                "raw".to_owned(),
                0,
                foo.join("Foo v01.cbz").to_string_lossy().into_owned(),
                hashed(&conn, root.id, "Foo/Foo v01.cbz"),
                Some(root.id),
                3,
                "bytes".to_owned(),
                None,
            )],
            0,
            1,
        ),
        "one work, raw showing the file first in walk order with the other its spare, nothing \
         retired: {report:?}"
    );
}

/// A spread flag on page 1 and a credit flag on page 2 of v01, alone; then
/// v01b of more pages arrives and shows. Each flag measured a page of v01,
/// now a spare, so both are dropped and counted, and none is on v01b's
/// pages. A person's credit names no page, so it stays.
#[test]
fn a_better_copy_drops_the_old_copys_page_flags() {
    let dir = crate::tests::tempdir("flags-better-copy");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'credit', 2 FROM edition;
         INSERT INTO person (id, name) VALUES (1, 'a translator');
         INSERT INTO credit (person_id, role, edition_id)
         SELECT 1, 'group', id FROM edition;",
    )
    .expect("flags and a credit on v01's edition");
    write_archive(&foo.join("Foo v01b.cbz"), 5);
    scan::scan_root(&conn, &root).expect("walks v01b");

    let report = derive::derive(&conn).expect("derives v01b");

    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01b.cbz").to_string_lossy().into_owned()],
        "the fixture: v01b shows"
    );
    assert_eq!(page_flags_of(&conn, work), [], "no flag on raw");
    assert_eq!(report.dropped_page_flags, 2, "{report:?}");
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM credit WHERE edition_id IS NOT NULL"
        ),
        1,
        "the person's credit stays"
    );
}

/// v01 shows and holds two flags. v01b of fewer pages arrives and is its
/// spare, then v01 is repacked: neither changes the copy `raw` shows, so each
/// flag stays on its page and none is counted.
#[test]
fn a_derive_that_keeps_the_shown_copy_keeps_its_page_flags() {
    let dir = crate::tests::tempdir("flags-kept");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'credit', 4 FROM edition;",
    )
    .expect("flags on v01's edition");
    let flags = vec![
        ("raw".to_owned(), "credit".to_owned(), 4),
        ("raw".to_owned(), "spread".to_owned(), 1),
    ];
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    scan::scan_root(&conn, &root).expect("walks v01b");

    let spared = derive::derive(&conn).expect("derives v01b");

    assert_eq!(
        spare_rows_of(&conn, work),
        [named_spare(&conn, &root, "Foo/Foo v01b.cbz", 0, 3)],
        "the fixture: v01b is v01's spare"
    );
    assert_eq!(page_flags_of(&conn, work), flags, "kept with a spare added");
    assert_eq!(spared.dropped_page_flags, 0, "{spared:?}");

    write_archive_labelled(&foo.join("Foo v01.cbz"), 5, "jpg", "repacked");
    scan::scan_root(&conn, &root).expect("walks the repacked v01");
    let repacked = derive::derive(&conn).expect("derives the repacked v01");

    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01.cbz").to_string_lossy().into_owned()],
        "the fixture: v01 still shows"
    );
    assert_eq!(page_flags_of(&conn, work), flags, "kept over a repack");
    assert_eq!(repacked.dropped_page_flags, 0, "{repacked:?}");
}

/// `Foo v01` (5 pages) shows by its pages and `Foo v01b` (3) is its spare;
/// `raw` holds a spread flag on page 1 and a credit flag on page 4, each a
/// page of v01. Answers the directory, the store, the work and each copy's
/// digest.
fn flagged_with_a_spare(label: &str) -> (crate::tests::TempDir, Library, i64, String, String) {
    let dir = crate::tests::tempdir(label);
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let (work, v01, v01b) = {
        let conn = library.conn();
        let root = scanned_root(&conn, dir.path(), None);
        derive::derive(&conn).expect("derives v01 and its spare");
        conn.execute_batch(
            "INSERT INTO page_flag (edition_id, kind, page)
             SELECT id, 'spread', 1 FROM edition;
             INSERT INTO page_flag (edition_id, kind, page)
             SELECT id, 'credit', 4 FROM edition;",
        )
        .expect("flags on v01's pages");
        let digest = |rel_path: &str| {
            digest_at(&conn, root.id, rel_path).unwrap_or_else(|| panic!("{rel_path} is hashed"))
        };
        (
            the_work(&conn),
            digest("Foo/Foo v01.cbz"),
            digest("Foo/Foo v01b.cbz"),
        )
    };
    (dir, library, work, v01, v01b)
}

/// Ruling F2 for a pick: picking v01b shows it, so the flags on v01's pages
/// go and are counted; a flag then set on v01b's page 1 goes the same way
/// when the pick is undone and v01 shows again. None is moved onto the other
/// copy's pages.
#[test]
fn pick_drops_the_old_copys_page_flags() {
    let (dir, library, work, _, v01b) = flagged_with_a_spare("flags-pick");
    let conn = library.conn();
    let foo = dir.path().join("Foo");

    crate::copies::put_pick(&conn, &v01b, Some(1), &[]).expect("picks v01b");
    let picked = derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01b.cbz").to_string_lossy().into_owned()],
        "the fixture: v01b shows"
    );
    assert_eq!(page_flags_of(&conn, work), [], "no flag on raw");
    assert_eq!(picked.dropped_page_flags, 2, "{picked:?}");

    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 1 FROM edition",
        [],
    )
    .expect("a flag on v01b's page 1");
    assert_eq!(
        crate::copies::drop_pick(&conn, &v01b),
        Ok(true),
        "undoes the pick"
    );
    let unpicked = derive::derive(&conn).expect("derives the automatic pick");

    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01.cbz").to_string_lossy().into_owned()],
        "the fixture: v01 shows again"
    );
    assert_eq!(page_flags_of(&conn, work), [], "no flag on raw");
    assert_eq!(unpicked.dropped_page_flags, 1, "{unpicked:?}");
}

/// A pick of the copy already shown changes why it shows and nothing it
/// shows, so every flag stays on its page and none is counted.
#[test]
fn a_pick_of_the_shown_copy_keeps_its_page_flags() {
    let (dir, library, work, v01, _) = flagged_with_a_spare("flags-pick-shown");
    let conn = library.conn();

    crate::copies::put_pick(&conn, &v01, Some(1), &[]).expect("picks v01");
    let report = derive::derive(&conn).expect("derives the pick");

    assert_eq!(
        (member_paths(&conn), shown_by_of(&conn, work)),
        (
            vec![
                dir.path()
                    .join("Foo")
                    .join("Foo v01.cbz")
                    .to_string_lossy()
                    .into_owned()
            ],
            vec![("raw".to_owned(), Some("pick".to_owned()))]
        ),
        "the fixture: v01 shows, now by the pick"
    );
    assert_eq!(
        page_flags_of(&conn, work),
        [
            ("raw".to_owned(), "credit".to_owned(), 4),
            ("raw".to_owned(), "spread".to_owned(), 1),
        ],
        "both flags stay"
    );
    assert_eq!(report.dropped_page_flags, 0, "{report:?}");
}

/// A derive after a pick has been derived, with nothing changed, commits
/// nothing, counted as `a_derive_over_unchanged_files_writes_nothing` counts:
/// the edition stores `pick`, its spare and its member as the pick put them,
/// so a pass that read any of them as changed would rewrite the work. On disk,
/// so another connection can see a commit.
#[test]
fn a_derive_after_a_derived_pick_writes_nothing() {
    let dir = crate::tests::tempdir("pick-quiet");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let store = crate::tests::tempdir("pick-quiet-store");
    let db = store.path().join("library.db");
    let library = Library::open(&db).expect("open");
    let mut conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 and its spare");
    let v01b = digest_at(&conn, root.id, "Foo/Foo v01b.cbz").expect("v01b is hashed");
    crate::copies::put_pick(&conn, &v01b, Some(1), &[]).expect("picks v01b");
    derive::derive(&conn).expect("derives the pick");
    let work = the_work(&conn);
    assert_eq!(
        (member_paths(&conn), shown_by_of(&conn, work)),
        (
            vec![foo.join("Foo v01b.cbz").to_string_lossy().into_owned()],
            vec![("raw".to_owned(), Some("pick".to_owned()))]
        ),
        "the fixture: the pick shows v01b"
    );

    let watcher = Connection::open(&db).expect("a second connection");
    let data_version = |c: &Connection| -> i64 {
        c.query_row("PRAGMA data_version", [], |r| r.get(0))
            .expect("data_version")
    };
    let seen = data_version(&watcher);
    let changes = conn.total_changes();
    let counter = crate::structure::version(&conn).expect("reads");

    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    quiet.expect("a derive over nothing changed");

    assert_eq!(commits, 0, "no write transaction committed");
    assert_eq!(conn.total_changes(), changes, "no row changed");
    assert_eq!(
        crate::structure::version(&conn).expect("reads"),
        counter,
        "the structure counter stays"
    );
    assert_eq!(
        data_version(&watcher),
        seen,
        "another connection sees no commit"
    );
}

/// `raw-2`, v01b's edition, is the work's hub: the work was first derived
/// with v01b alone under the rule. Retired, it leaves the work the hub this
/// derive hashed its key over, not a key no edition holds.
#[test]
fn a_retired_hub_gives_its_work_the_hub_this_derive_hashed() {
    let dir = crate::tests::tempdir("retire-hub");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'regex', 'v01b', 'path', 'raw-2')",
        [],
    )
    .expect("a rule keying v01b apart");
    derive::derive(&conn).expect("derives raw-2 alone");
    let work = the_work(&conn);
    write_archive(&foo.join("Foo v01.cbz"), 5);
    scan::scan_root(&conn, &root).expect("walks v01");
    derive::derive(&conn).expect("derives raw beside it");
    assert_eq!(
        (
            work_ids(&conn)[0].2.as_str(),
            shown_by_of(&conn, work).len()
        ),
        ("raw-2", 2),
        "the fixture: one work holding raw and raw-2, its hub raw-2"
    );
    conn.execute("DELETE FROM rule WHERE ordinal = 99", [])
        .expect("the rule goes");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(report.retired_editions, 1, "the fixture: {report:?}");
    assert_eq!(
        work_ids(&conn)[0].2,
        "raw",
        "the work's hub is an edition it holds"
    );
}

/// Ruling (b): Bar's v01 and v01b stitched into one `raw` (set by SQL, its
/// key as such a store hashed it), then a rule files Bar into Foo, which holds
/// v01. Bar's v01 has the most pages, so Foo's `raw` shows it, with Foo's v01
/// and Bar's v01b its spares: Bar's edition is held by Foo's as a member and a
/// spare, and folds there with its reader's position.
#[test]
fn a_rule_that_files_a_stitched_volume_onto_its_copy_folds_the_old_work() {
    let dir = crate::tests::tempdir("retire-stitched-onto-copy");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 4);
    write_archive(&dir.path().join("Bar").join("Bar v01.cbz"), 5);
    write_archive(&dir.path().join("Bar").join("Bar v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives two works");
    let work_of = |title: &str| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE ?1",
            [format!("%/{title} v01.cbz")],
            |r| r.get(0),
        )
        .expect(title)
    };
    let (foo, bar) = (work_of("Foo"), work_of("Bar"));
    conn.execute_batch(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1, path, sha256, pages, root_id FROM spare;
         DELETE FROM spare;
         UPDATE edition SET shown_by = NULL;",
    )
    .expect("stitches Bar's v01b into its raw");
    conn.execute(
        "UPDATE work SET content_key = 'stitched' WHERE id = ?1",
        [bar],
    )
    .expect("the key a stitched store hashed");
    assert_eq!(
        members_by_ordinal(&conn, bar).len(),
        2,
        "the fixture: Bar's raw holds both"
    );
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 1, '2026-11-22 00:00:00')",
        [bar],
    )
    .expect("a position on Bar");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Bar/', 'path', 'Foo')",
        [],
    )
    .expect("a rule filing Bar's volume into Foo");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        member_paths(&conn),
        [root
            .path
            .join("Bar")
            .join("Bar v01.cbz")
            .to_string_lossy()
            .into_owned()],
        "the fixture: Foo's raw shows Bar's v01"
    );
    assert_eq!(
        work_ids(&conn).into_iter().map(|w| w.0).collect::<Vec<_>>(),
        [foo],
        "Bar's work folded away: {report:?}"
    );
    assert_eq!(
        rows_under(&conn, "progress", foo, "raw"),
        1,
        "the position is on Foo's raw"
    );
    assert_eq!(
        (report.emptied_works, report.unfolded_works),
        (1, 0),
        "{report:?}"
    );
}

/// A rule files Bar's v01 into Foo, where it is a spare, but each work holds a
/// different hand-set title, so the fold is refused; Bar's `raw` then holds
/// only a spare and is retired. The refusal says so rather than that nothing
/// was deleted, and Bar's work stands with its reader's position.
#[test]
fn a_refused_fold_whose_edition_is_retired_says_so() {
    let dir = crate::tests::tempdir("retire-after-refusal");
    write_archive(&dir.path().join("Foo").join("Foo v01.cbz"), 5);
    write_archive(&dir.path().join("Bar").join("Bar v01.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives two works");
    let work_of = |title: &str| -> i64 {
        conn.query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path LIKE ?1",
            [format!("%/{title} v01.cbz")],
            |r| r.get(0),
        )
        .expect(title)
    };
    let (foo, bar) = (work_of("Foo"), work_of("Bar"));
    for (work, title) in [(foo, "Foo by hand"), (bar, "Bar by hand")] {
        conn.execute(
            "UPDATE work SET title_hand = ?2 WHERE id = ?1",
            rusqlite::params![work, title],
        )
        .expect("a hand-set title");
    }
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 1, '2026-11-22 00:00:00')",
        [bar],
    )
    .expect("a position on Bar");
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_series)
         VALUES (99, 'prefix', 'Bar/', 'path', 'Foo')",
        [],
    )
    .expect("a rule filing Bar's volume into Foo");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (report.unfolded_works, report.retired_editions),
        (1, 1),
        "the fixture: refused, then retired: {report:?}"
    );
    assert_eq!(
        (
            shown_by_of(&conn, bar),
            rows_under(&conn, "progress", bar, "raw")
        ),
        (vec![], 1),
        "Bar stands with no edition and its position"
    );
    let [why] = report.unfoldable.as_slice() else {
        panic!("one refusal: {report:?}");
    };
    assert!(
        !why.contains("nothing was deleted") && why.contains("`raw` were then retired"),
        "{why}"
    );
}

/// A volume and its bytes again under one directory are a member and a spare;
/// a rule then keys the volume `en`. The file `raw` holds is `en`'s member, not
/// a spare, though its digest is the spare's, so `raw` is retired for its key,
/// as it would be with no copy beside it.
#[test]
fn an_old_edition_holding_a_file_shown_beside_its_copy_is_retired() {
    let dir = crate::tests::tempdir("retire-file-shown-beside-copy");
    let archive = dir.path().join("Foo").join("Foo v01.cbz");
    write_archive(&archive, 3);
    std::fs::copy(&archive, dir.path().join("Foo").join("Foo v01 again.cbz")).expect("copies");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    let first = derive::derive(&conn).expect("derives");
    assert_eq!(
        (first.members, first.spares),
        (1, 1),
        "the fixture: a member and a spare"
    );
    let work = the_work(&conn);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key)
         VALUES (99, 'prefix', '', 'path', 'en')",
        [],
    )
    .expect("a rule keying every file en");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        shown_by_of(&conn, work),
        [("en".to_owned(), None)],
        "raw is gone"
    );
    assert_eq!(
        spare_rows_of(&conn, work)
            .into_iter()
            .filter(|row| row.0 == "en")
            .map(|row| row.2)
            .collect::<Vec<_>>(),
        [root
            .path
            .join("Foo")
            .join("Foo v01.cbz")
            .to_string_lossy()
            .into_owned()],
        "the fixture: the copy is en's spare"
    );
    assert_eq!(
        (report.retired_editions, report.kept_editions),
        (1, 0),
        "{report:?}"
    );
}

/// v01 shows with v01b, of fewer pages, its spare, and v01 holds a spread
/// flag and a credit flag; then v01 is deleted. v01b shows now, which was a
/// spare, so the shown copy changed: both flags measured v01's pages and are
/// dropped, not restored onto v01b's.
#[test]
fn a_shown_copy_deleted_drops_its_page_flags_off_the_spare_that_shows() {
    let dir = crate::tests::tempdir("flags-shown-deleted");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    write_archive(&foo.join("Foo v01b.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'credit', 2 FROM edition;",
    )
    .expect("flags on v01's pages");
    std::fs::remove_file(foo.join("Foo v01.cbz")).expect("v01 goes");
    scan::scan_root(&conn, &root).expect("walks without v01");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01b.cbz").to_string_lossy().into_owned()],
        "the fixture: v01b shows"
    );
    assert_eq!(page_flags_of(&conn, work), [], "no flag on v01b's pages");
    assert_eq!(report.dropped_page_flags, 2, "{report:?}");
}

/// v01 shows alone and holds two flags; then it is re-encoded at its path
/// with fewer pages, and v01c arrives with more, so v01c shows and v01's path
/// holds a spare: the shown copy changed, and the flags are dropped.
#[test]
fn a_shown_copy_re_encoded_and_beaten_drops_its_page_flags() {
    let dir = crate::tests::tempdir("flags-shown-re-encoded");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 5);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives v01 alone");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'spread', 1 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page)
         SELECT id, 'credit', 2 FROM edition;",
    )
    .expect("flags on v01's pages");
    write_archive_labelled(&foo.join("Foo v01.cbz"), 3, "jpg", "re-encoded");
    write_archive(&foo.join("Foo v01c.cbz"), 4);
    scan::scan_root(&conn, &root).expect("walks the re-encoded v01 and v01c");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        member_paths(&conn),
        [foo.join("Foo v01c.cbz").to_string_lossy().into_owned()],
        "the fixture: v01c shows"
    );
    assert_eq!(
        spare_rows_of(&conn, work)
            .into_iter()
            .map(|row| row.2)
            .collect::<Vec<_>>(),
        [foo.join("Foo v01.cbz").to_string_lossy().into_owned()],
        "the fixture: v01's path holds a spare"
    );
    assert_eq!(page_flags_of(&conn, work), [], "no flag on v01c's pages");
    assert_eq!(report.dropped_page_flags, 2, "{report:?}");
}

// --- The upgrade from a store of stitched copies (copies spec §6) ----------------

/// The four anchor columns of reader 1's row in `table` on work `work_id`.
fn anchor_columns(
    conn: &Connection,
    table: &str,
    work_id: i64,
) -> (Option<String>, Option<i64>, Option<i64>, Option<String>) {
    conn.query_row(
        &format!(
            "SELECT at_sha256, at_nth, at_page, at_half FROM {table}
              WHERE user_id = 1 AND work_id = ?1"
        ),
        [work_id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )
    .expect(table)
}

/// Copies spec Checks 3, Review Focus 5: v01 (222 pages) and v01b (10) set by
/// SQL into one `raw` as members 0 and 1, no spare rows, keyed as that store
/// hashed them; spreads on edition pages 3 (v01's) and 230 (v01b's page 8); a
/// place and a note on v01b's page 5, slot 228. The derive shows v01, the first
/// copy. The work keeps its id; the place opens v01's page 5, slot 6, not the
/// last page 228 clamps to; the note stays stale at 228. Page 3's flag stands;
/// page 230's is deleted and counted, and not put on page 8.
#[test]
fn a_stitched_store_upgrades_onto_its_works() {
    let dir = crate::tests::tempdir("upgrade-stitched");
    let foo = dir.path().join("Foo");
    write_archive(&foo.join("Foo v01.cbz"), 222);
    write_archive(&foo.join("Foo v01b.cbz"), 10);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, dir.path(), None);
    derive::derive(&conn).expect("derives");
    let work = the_work(&conn);
    conn.execute_batch(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1, path, sha256, pages, root_id FROM spare;
         DELETE FROM spare;
         UPDATE edition SET shown_by = NULL;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 3 FROM edition;
         INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 230 FROM edition;",
    )
    .expect("stitches v01b into raw and flags pages 3 and 230");
    let stitched = crate::project::sidecar(&conn, work).expect("projects the stitched work");
    conn.execute(
        "UPDATE work SET content_key = ?1 WHERE id = ?2",
        rusqlite::params![
            crate::identity::content_key(&stitched).expect("hashes it"),
            work
        ],
    )
    .expect("the key a stitched store hashed");
    let digests: Vec<String> = stitched.editions["raw"]
        .members
        .iter()
        .map(|member| member.sha256.clone())
        .collect();
    let [v01, v01b] = digests.as_slice() else {
        panic!("the fixture: raw holds two members, stitched: {digests:?}");
    };
    crate::state::put_progress(
        &conn,
        work,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: 228,
        },
    )
    .expect("a place at slot 228");
    crate::state::put_notes(
        &conn,
        work,
        1,
        &crate::Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "foo".into(),
            notes: vec![crate::Note {
                text: None,
                id: "on-v01b".into(),
                edition: "raw".into(),
                slot: 228,
                region: None,
                color: None,
                body: "a note on v01b's page 5".into(),
                created: "2026-11-22T00:00:00Z".into(),
                updated: "2026-11-22T00:00:00Z".into(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a note at slot 228");
    let on_v01b_page_5 = (Some(v01b.clone()), Some(0), Some(5), None);
    assert_eq!(
        (
            anchor_columns(&conn, "progress", work),
            anchor_columns(&conn, "note", work),
        ),
        (on_v01b_page_5.clone(), on_v01b_page_5.clone()),
        "the fixture: the place and the note stand on v01b's page 5"
    );

    let report = derive::derive(&conn).expect("derives the upgrade");

    assert_eq!(
        work_ids(&conn).into_iter().map(|w| w.0).collect::<Vec<_>>(),
        [work],
        "the work keeps its id"
    );
    assert_eq!(
        members_by_ordinal(&conn, work),
        [(
            foo.join("Foo v01.cbz").to_string_lossy().into_owned(),
            v01.clone()
        )],
        "the fixture: raw shows v01, the copy that was first"
    );
    assert_eq!(
        spare_rows_of(&conn, work)
            .into_iter()
            .map(|row| row.3)
            .collect::<Vec<_>>(),
        std::slice::from_ref(v01b),
        "the fixture: v01b is its spare"
    );
    let flags = page_flags_of(&conn, work);
    let on_page = |page: i64| -> Vec<&(String, String, i64)> {
        flags.iter().filter(|flag| flag.2 == page).collect()
    };
    assert_eq!(
        on_page(3),
        [&("raw".to_string(), "spread".to_string(), 3)],
        "the flag on v01's own page 3 stands"
    );
    assert!(
        on_page(230).is_empty(),
        "the flag on v01b's page 8 is deleted: {flags:?}"
    );
    assert!(
        on_page(8).is_empty(),
        "and not put on v01's page 8: {flags:?}"
    );
    assert_eq!(flags.len(), 1, "no flag on any other page: {flags:?}");
    assert_eq!(report.dropped_page_flags, 1, "{report:?}");
    let place: Vec<(String, u32)> = crate::state::progress(&conn, work, 1)
        .expect("reads the place")
        .into_iter()
        .map(|position| (position.edition, position.slot))
        .collect();
    let (edition, reading) = crate::project::layout(&conn, work, "raw")
        .expect("reads raw")
        .expect("raw stands");
    assert_eq!(
        (place, edition.member_page(6, reading)),
        (
            vec![("raw".to_string(), 6)],
            Some(taiyaku_core::MemberPage {
                sha256: v01.clone(),
                nth: 0,
                page: 5,
                half: None,
            })
        ),
        "the place opens slot 6, v01's page 5"
    );
    assert_eq!(
        anchor_columns(&conn, "progress", work),
        on_v01b_page_5,
        "the place's anchor is not rewritten"
    );
    let notes: Vec<(String, u32, bool)> = crate::state::notes(&conn, work, 1)
        .expect("reads the note")
        .notes
        .into_iter()
        .map(|note| (note.id, note.slot, note.stale))
        .collect();
    assert_eq!(
        notes,
        [("on-v01b".to_string(), 228, true)],
        "the note stays at its slot, stale"
    );
}

/// A place and a note by the schema's own user on work `work` (slug `slug`),
/// on its `raw`: the place at `place`, the note at `note`.
fn save_a_place_and_a_note(conn: &Connection, work: i64, slug: &str, place: u32, note: u32) {
    crate::state::put_progress(
        conn,
        work,
        1,
        &crate::Progress {
            edition: "raw".into(),
            slot: place,
        },
    )
    .expect("saves a place");
    crate::state::put_notes(
        conn,
        work,
        1,
        &crate::Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: slug.into(),
            notes: vec![crate::Note {
                text: None,
                id: "a-note".into(),
                edition: "raw".into(),
                slot: note,
                region: None,
                color: None,
                body: "a note".into(),
                created: "2026-11-22T00:00:00Z".into(),
                updated: "2026-11-22T00:00:00Z".into(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("saves a note");
}

/// A saved row as stored: its table, edition, slot, and its anchor's digest
/// and page.
type ReadersRow = (String, String, i64, Option<String>, Option<i64>);

/// Every place and note on work `id`, places first, as stored.
fn readers_rows(conn: &Connection, id: i64) -> Vec<ReadersRow> {
    let mut rows = Vec::new();
    for table in ["progress", "note"] {
        let read: Vec<ReadersRow> = conn
            .prepare(&format!(
                "SELECT '{table}', edition, slot, at_sha256, at_page FROM {table}
                  WHERE work_id = ?1 ORDER BY edition, slot"
            ))
            .and_then(|mut stmt| {
                stmt.query_map([id], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
                })?
                .collect()
            })
            .expect("reads the saved rows");
        rows.extend(read);
    }
    rows
}

/// The two ranges of [`two_ranges_stitched_before_ranges_leave_no_file_on_two_works`].
const TWO_RANGES: [&str; 2] = [
    "Oshinoko/Oshinoko v01-03.cbz",
    "Oshinoko/Oshinoko v01-05.cbz",
];

/// Two ranges a store before ranges read as one volume and stitched into one
/// edition, as main held Kaguya `v11-15` and `v11-23b`, with a place on the
/// second's second page and a note on the first's third. Each range takes a
/// book of its own, as from scratch, and no group writes the stitched work,
/// which `superseded` cannot fold into one: its edition is retired, so no file
/// is a member of two works, and it stands with no edition, not missing, its
/// readers' rows as saved. A second derive writes nothing.
#[test]
fn two_ranges_stitched_before_ranges_leave_no_file_on_two_works() {
    let (_tree, library, _root) = ranged_library("derive-two-ranges-stitched", &TWO_RANGES);
    let mut conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    let stitched = the_work(&conn);
    stitch_as_before_copies(&conn, stitched);
    assert_eq!(
        book(&conn, stitched).1,
        ["Oshinoko v01-03.cbz", "Oshinoko v01-05.cbz"],
        "the fixture: both ranges stitched into one edition"
    );
    save_a_place_and_a_note(&conn, stitched, "oshinoko-v01", 4, 2);
    let saved = readers_rows(&conn, stitched);
    let digests: Vec<String> = members_by_ordinal(&conn, stitched)
        .into_iter()
        .map(|(_, sha256)| sha256)
        .collect();
    assert_eq!(
        saved,
        [
            (
                "progress".to_string(),
                "raw".to_string(),
                4,
                Some(digests[1].clone()),
                Some(1)
            ),
            (
                "note".to_string(),
                "raw".to_string(),
                2,
                Some(digests[0].clone()),
                Some(2)
            ),
        ],
        "the fixture: the place on the second range's second page, the note on the first's third"
    );
    read_ranges_again(&conn);

    let report = derive::derive(&conn).expect("derives with ranges");

    assert_eq!(
        TWO_RANGES.map(|file| {
            let name = file.rsplit('/').next().unwrap_or_default();
            holders_of(&conn, name).len()
        }),
        [1, 1],
        "each range's file is a member of one work: {report:?}"
    );
    let (first, second) = (
        holder(&conn, "Oshinoko v01-03.cbz"),
        holder(&conn, "Oshinoko v01-05.cbz"),
    );
    assert_eq!(
        work_ids(&conn),
        [
            (stitched, "oshinoko-v01".to_string(), "raw".to_string()),
            (first, "oshinoko-v01-03".to_string(), "raw".to_string()),
            (second, "oshinoko-v01-05".to_string(), "raw".to_string()),
        ],
        "the stitched work stands beside a work for each range"
    );
    assert_eq!(
        [
            book(&conn, stitched),
            book(&conn, first),
            book(&conn, second)
        ],
        [
            book_row(1.0, None, "oshinoko-v01", "Oshinoko v01-03", &[]),
            book_row(
                1.0,
                Some(3.0),
                "oshinoko-v01-03",
                "Volumes 1–3",
                &["Oshinoko v01-03.cbz"]
            ),
            book_row(
                1.0,
                Some(5.0),
                "oshinoko-v01-05",
                "Volumes 1–5",
                &["Oshinoko v01-05.cbz"]
            ),
        ],
        "the stitched work holds no file; each range its own"
    );
    let count = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect("counts") };
    assert_eq!(
        (
            count(&format!(
                "SELECT count(*) FROM edition WHERE work_id = {stitched}"
            )),
            count(&format!(
                "SELECT count(*) FROM work WHERE id = {stitched} AND missing_since IS NOT NULL"
            )),
            count("SELECT count(*) FROM spare"),
            count("SELECT count(*) FROM edition"),
            count("SELECT count(*) FROM member"),
        ),
        (0, 0, 0, 2, 2),
        "no edition on the stitched work, not marked missing; no spare; two editions and two \
         members stored, as reported"
    );
    assert_eq!(
        (
            readers_rows(&conn, stitched),
            readers_rows(&conn, first),
            readers_rows(&conn, second)
        ),
        (saved, vec![], vec![]),
        "the place and the note wait on the stitched work as saved"
    );
    assert_eq!(
        (
            (report.editions, report.members, report.ranged),
            (report.retired_editions, report.unretired_editions),
            (report.emptied_works, report.unfolded_works),
            report.unfoldable.clone(),
        ),
        ((2, 2, 2), (1, 0), (0, 0), Vec::<String>::new()),
        "two works written; the stitched edition retired and counted: {report:?}"
    );
    let (_fresh_tree, fresh, _fresh_root) = ranged_library("derive-two-ranges-fresh", &TWO_RANGES);
    let fresh = fresh.conn();
    derive::derive(&fresh).expect("derives the same files from scratch");
    assert_eq!(
        [
            book(&fresh, holder(&fresh, "Oshinoko v01-03.cbz")),
            book(&fresh, holder(&fresh, "Oshinoko v01-05.cbz")),
        ],
        [book(&conn, first), book(&conn, second)],
        "each range's book as a derive from scratch writes it"
    );
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    let again = again.expect("derives again");
    assert_eq!(
        (
            commits,
            conn.total_changes() - changes,
            again.retired_editions
        ),
        (0, 0, 0),
        "a second derive commits, changes and retires nothing"
    );
}

/// Work `id`'s hand title and derived title.
fn titles(conn: &Connection, id: i64) -> (Option<String>, Option<String>) {
    conn.query_row(
        "SELECT title_hand, title_derived FROM work WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .unwrap_or_else(|e| panic!("work {id}: {e}"))
}

/// [`a_range_written_before_ranges_gains_its_end`]'s store with a title a
/// person set on the range's work: the work gains its end and keeps the hand
/// title, while the derived title it falls back to is the range's. A second
/// derive writes nothing.
#[test]
fn a_hand_title_on_a_range_written_before_ranges_stands_as_it_gains_its_end() {
    let (_tree, library, _root) = ranged_library(
        "derive-range-hand-titled",
        &["Oshinoko/Oshinoko v01-03.cbz"],
    );
    let mut conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    let range = holder(&conn, "Oshinoko v01-03.cbz");
    conn.execute(
        "UPDATE work SET title_hand = 'Oshi no Ko 1-3', title = 'Oshi no Ko 1-3' WHERE id = ?1",
        [range],
    )
    .expect("a person titles the range's work");
    read_ranges_again(&conn);

    derive::derive(&conn).expect("derives with ranges");

    assert_eq!(
        (book(&conn, range), titles(&conn, range)),
        (
            book_row(
                1.0,
                Some(3.0),
                "oshinoko-v01",
                "Oshi no Ko 1-3",
                &["Oshinoko v01-03.cbz"]
            ),
            (
                Some("Oshi no Ko 1-3".to_string()),
                Some("Volumes 1–3".to_string())
            )
        ),
        "its end written, the hand title shown, the derived title the range's"
    );
    let changes = conn.total_changes();
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (commits, conn.total_changes() - changes),
        (0, 0),
        "a second derive commits and changes nothing"
    );
}

/// [`a_range_written_before_ranges_gains_its_end`]'s store with the volume a
/// person set on the range's work: a hand volume numbers the book whole, so it
/// gains no end and is no range, and keeps the title it had. Its edition's
/// language is changed behind its back, so the derive writes the work.
#[test]
fn a_range_written_before_ranges_numbered_by_hand_keeps_its_title() {
    let (_tree, library, _root) = ranged_library(
        "derive-range-hand-numbered",
        &["Oshinoko/Oshinoko v01-03.cbz"],
    );
    let mut conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    let range = holder(&conn, "Oshinoko v01-03.cbz");
    conn.execute("UPDATE work SET volume_hand = 1 WHERE id = ?1", [range])
        .expect("a person numbers the range's work");
    conn.execute("UPDATE edition SET language = 'xx'", [])
        .expect("changes the edition's language");
    read_ranges_again(&conn);

    derive::derive(&conn).expect("derives with ranges");

    assert_eq!(
        (book(&conn, range), titles(&conn, range)),
        (
            book_row(
                1.0,
                None,
                "oshinoko-v01",
                "Oshinoko v01-03",
                &["Oshinoko v01-03.cbz"]
            ),
            (None, Some("Oshinoko v01-03".to_string()))
        ),
        "volume 1 by hand, no end, titled by its file as before"
    );
    let language: Option<String> = conn
        .query_row("SELECT language FROM edition", [], |r| r.get(0))
        .expect("the edition's language");
    assert_ne!(
        language.as_deref(),
        Some("xx"),
        "the fixture: the derive wrote the work"
    );
    let changes = conn.total_changes();
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (commits, conn.total_changes() - changes),
        (0, 0),
        "a second derive commits and changes nothing"
    );
}

/// A range and its copy a store before ranges stitched into one edition, as
/// main held `Oshinoko v06-07` and `v06-07s fix`, a place and a note on the
/// copy's second page, slot 4. No address finds the work, nor the shown
/// copy's key; the key that store hashed does, so the work keeps its id and
/// slug (copies spec Checks 3) and is written as from scratch, the second
/// copy a spare. The place opens the shown copy's second page, slot 1, its
/// anchor as saved; the note stays at slot 4, stale (§6). A second derive
/// writes nothing.
#[test]
fn a_range_stitched_with_its_copy_before_ranges_keeps_its_work() {
    let files = [
        "Oshinoko/Oshinoko v01-03.cbz",
        "Oshinoko/Oshinoko v01-03b.cbz",
    ];
    let (_tree, library, _root) = ranged_library("derive-range-copy-stitched", &files);
    let mut conn = library.conn();
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    let work = the_work(&conn);
    stitch_as_before_copies(&conn, work);
    let digests: Vec<String> = members_by_ordinal(&conn, work)
        .into_iter()
        .map(|(_, sha256)| sha256)
        .collect();
    let [first, copy] = digests.as_slice() else {
        panic!("the fixture: the range and its copy stitched into one edition: {digests:?}");
    };
    save_a_place_and_a_note(&conn, work, "oshinoko-v01", 4, 4);
    let on_the_copys_second_page = (Some(copy.clone()), Some(0), Some(1), None);
    assert_eq!(
        (
            book(&conn, work),
            anchor_columns(&conn, "progress", work),
            anchor_columns(&conn, "note", work),
        ),
        (
            book_row(
                1.0,
                None,
                "oshinoko-v01",
                "Oshinoko v01-03",
                &["Oshinoko v01-03.cbz", "Oshinoko v01-03b.cbz"]
            ),
            on_the_copys_second_page.clone(),
            on_the_copys_second_page.clone(),
        ),
        "the fixture: both copies stitched into `raw`, the place and the note on the copy's \
         second page"
    );
    read_ranges_again(&conn);

    let report = derive::derive(&conn).expect("derives with ranges");

    assert_eq!(
        work_ids(&conn),
        [(work, "oshinoko-v01".to_string(), "raw".to_string())],
        "the work keeps its id and slug: {report:?}"
    );
    assert_eq!(
        (
            book(&conn, work),
            members_by_ordinal(&conn, work)
                .into_iter()
                .map(|(_, sha256)| sha256)
                .collect::<Vec<_>>(),
            spare_rows_of(&conn, work)
                .into_iter()
                .map(|row| (row.0, row.1, row.3, row.5, row.6))
                .collect::<Vec<_>>(),
        ),
        (
            book_row(
                1.0,
                Some(3.0),
                "oshinoko-v01",
                "Volumes 1–3",
                &["Oshinoko v01-03.cbz"]
            ),
            vec![first.clone()],
            vec![("raw".to_string(), 0, copy.clone(), 3, "name".to_string())],
        ),
        "the range's book: its first copy shown, the second its spare by name"
    );
    let place: Vec<(String, u32)> = crate::state::progress(&conn, work, 1)
        .expect("reads the place")
        .into_iter()
        .map(|position| (position.edition, position.slot))
        .collect();
    let notes: Vec<(String, u32, bool)> = crate::state::notes(&conn, work, 1)
        .expect("reads the note")
        .notes
        .into_iter()
        .map(|note| (note.id, note.slot, note.stale))
        .collect();
    assert_eq!(
        (
            place,
            anchor_columns(&conn, "progress", work),
            notes,
            anchor_columns(&conn, "note", work),
        ),
        (
            vec![("raw".to_string(), 1)],
            on_the_copys_second_page.clone(),
            vec![("a-note".to_string(), 4, true)],
            on_the_copys_second_page,
        ),
        "the place opens the shown copy's second page, the note stays at slot 4, stale; \
         neither anchor rewritten"
    );
    assert_eq!(
        (
            (report.rekeyed, report.ranged, report.spares),
            (report.emptied_works, report.unfolded_works),
            (report.retired_editions, report.unretired_editions),
            report.unfoldable.clone(),
        ),
        ((1, 1, 1), (0, 0), (0, 0), Vec::<String>::new()),
        "the work rekeyed onto its shown copy, nothing folded or retired: {report:?}"
    );
    let (_fresh_tree, fresh, _fresh_root) = ranged_library("derive-range-copy-fresh", &files);
    let fresh = fresh.conn();
    derive::derive(&fresh).expect("derives the same files from scratch");
    let fresh_work = the_work(&fresh);
    let without_slug = |((volume, end, _, title), files): BookRow| ((volume, end, title), files);
    let spares = |conn: &Connection, id: i64| -> Vec<(String, i64, String, i64, String)> {
        spare_rows_of(conn, id)
            .into_iter()
            .map(|row| {
                let name = row.2.rsplit('/').next().unwrap_or_default().to_string();
                (row.0, row.1, name, row.5, row.6)
            })
            .collect()
    };
    assert_eq!(
        (
            without_slug(book(&fresh, fresh_work)),
            spares(&fresh, fresh_work)
        ),
        (without_slug(book(&conn, work)), spares(&conn, work)),
        "the book and its spare as a derive from scratch writes them"
    );
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    let again = again.expect("derives again");
    assert_eq!(
        (commits, conn.total_changes() - changes, again.rekeyed),
        (0, 0, 0),
        "a second derive commits, changes and rekeys nothing"
    );
}

/// [`a_range_stitched_with_its_copy_before_ranges_keeps_its_work`] with the
/// shown copy sorting after its spare: `v01-03b` has more pages and shows,
/// and the store before copies stitched `v01-03` first, in name order, as it
/// merged an edition. The key that store hashed is over the files in that
/// order, so the work keeps its id. A second derive writes nothing.
#[test]
fn a_range_stitched_after_the_copy_it_shows_now_keeps_its_work() {
    let (tree, library, root) = ranged_library(
        "derive-range-copy-stitched-after",
        &[
            "Oshinoko/Oshinoko v01-03.cbz",
            "Oshinoko/Oshinoko v01-03b.cbz",
        ],
    );
    write_archive(&tree.path().join("Oshinoko/Oshinoko v01-03b.cbz"), 5);
    let mut conn = library.conn();
    scan::scan_root(&conn, &root).expect("rescans the longer copy");
    read_ranges_as_their_first_volume(&conn);
    derive::derive(&conn).expect("derives as before ranges");
    let work = the_work(&conn);
    conn.execute_batch(
        "UPDATE member SET ordinal = ordinal + 100;
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, ordinal, path, sha256, pages, root_id FROM spare;
         UPDATE member SET ordinal = ordinal - 99 WHERE ordinal >= 100;
         DELETE FROM spare;
         UPDATE edition SET shown_by = NULL;",
    )
    .expect("stitches the spare in before the copy shown");
    let stitched = crate::project::sidecar(&conn, work).expect("projects the stitched work");
    conn.execute(
        "UPDATE work SET content_key = ?1 WHERE id = ?2",
        rusqlite::params![
            crate::identity::content_key(&stitched).expect("hashes it"),
            work
        ],
    )
    .expect("the key a stitched store hashed");
    let digests: Vec<String> = members_by_ordinal(&conn, work)
        .into_iter()
        .map(|(_, sha256)| sha256)
        .collect();
    assert_eq!(
        book(&conn, work).1,
        ["Oshinoko v01-03.cbz", "Oshinoko v01-03b.cbz"],
        "the fixture: stitched in name order"
    );
    read_ranges_again(&conn);

    let report = derive::derive(&conn).expect("derives with ranges");

    assert_eq!(
        work_ids(&conn),
        [(work, "oshinoko-v01".to_string(), "raw".to_string())],
        "the work keeps its id and slug: {report:?}"
    );
    assert_eq!(
        (
            book(&conn, work).1,
            members_by_ordinal(&conn, work)
                .into_iter()
                .map(|(_, sha256)| sha256)
                .collect::<Vec<_>>(),
            spare_rows_of(&conn, work)
                .into_iter()
                .map(|row| row.3)
                .collect::<Vec<_>>(),
        ),
        (
            vec!["Oshinoko v01-03b.cbz".to_string()],
            vec![digests[1].clone()],
            vec![digests[0].clone()],
        ),
        "`v01-03b` shown and `v01-03` its spare"
    );
    let changes = conn.total_changes();
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (commits, conn.total_changes() - changes),
        (0, 0),
        "a second derive commits and changes nothing"
    );
}

/// One file named as the range `from`, derived, then renamed on disk to
/// `to` with its bytes as they were and rescanned: the next derive finds the
/// work by its bytes under a range its row does not hold. `before` is the
/// fixture, the book the first derive wrote. Answers the work.
fn a_range_renamed(
    label: &str,
    (from, to): (&str, &str),
    before: &BookRow,
) -> (crate::tests::TempDir, Library, i64) {
    let (tree, library, root) = ranged_library(label, &[&format!("Oshinoko/{from}")]);
    let work = {
        let conn = library.conn();
        derive::derive(&conn).expect("derives the file as first named");
        let work = the_work(&conn);
        assert_eq!(&book(&conn, work), before, "the fixture: as first named");
        let at = |name: &str| tree.path().join("Oshinoko").join(name);
        std::fs::rename(at(from), at(to)).expect("renames it");
        scan::scan_root(&conn, &root).expect("rescans");
        work
    };
    (tree, library, work)
}

/// The derive after [`a_range_renamed`]: the one work stands, its book
/// `after` and its hand and derived titles `titled`, `ranged` ranges
/// counted, and a second derive writes nothing.
fn assert_renamed(
    library: &Library,
    work: i64,
    after: &BookRow,
    titled: (Option<&str>, &str),
    ranged: usize,
) {
    let mut conn = library.conn();
    let report = derive::derive(&conn).expect("derives the renamed file");
    assert_eq!(
        the_work(&conn),
        work,
        "the work its bytes find, and no other"
    );
    assert_eq!(&book(&conn, work), after, "its book");
    assert_eq!(
        titles(&conn, work),
        (titled.0.map(str::to_string), Some(titled.1.to_string())),
        "its hand title and its derived title"
    );
    assert_eq!(
        (report.works, report.editions, report.members, report.ranged),
        (1, 1, 1, ranged),
        "one work of one file counted, a range or not: {report:?}"
    );
    let changes = conn.total_changes();
    let (commits, _) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (commits, conn.total_changes() - changes),
        (0, 0),
        "a second derive commits and changes nothing"
    );
}

/// A range renamed to a later end, `v01-03` to `v01-04`: its first volume is
/// the same, so only the end says its range changed, and the work is titled
/// by the range it holds now (copies spec §2), its slug as it was.
#[test]
fn a_range_renamed_to_another_end_is_titled_by_its_range() {
    let (_tree, library, work) = a_range_renamed(
        "derive-range-end-renamed",
        ("Oshinoko v01-03.cbz", "Oshinoko v01-04.cbz"),
        &book_row(
            1.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 1–3",
            &["Oshinoko v01-03.cbz"],
        ),
    );
    assert_renamed(
        &library,
        work,
        &book_row(
            1.0,
            Some(4.0),
            "oshinoko-v01-03",
            "Volumes 1–4",
            &["Oshinoko v01-04.cbz"],
        ),
        (None, "Volumes 1–4"),
        1,
    );
}

/// A range renamed to a later first volume, `v01-03` to `v02-03`: its end
/// is the same, so only the first volume says its range changed.
#[test]
fn a_range_renamed_to_another_first_volume_is_titled_by_its_range() {
    let (_tree, library, work) = a_range_renamed(
        "derive-range-first-renamed",
        ("Oshinoko v01-03.cbz", "Oshinoko v02-03.cbz"),
        &book_row(
            1.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 1–3",
            &["Oshinoko v01-03.cbz"],
        ),
    );
    assert_renamed(
        &library,
        work,
        &book_row(
            2.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 2–3",
            &["Oshinoko v02-03.cbz"],
        ),
        (None, "Volumes 2–3"),
        1,
    );
}

/// A range renamed to one volume, `v02-04` to `v02`: its end goes, so it is
/// a single volume again and titled by its file as one scanned new is, no
/// range counted.
#[test]
fn a_range_renamed_to_one_volume_is_titled_by_its_file() {
    let (_tree, library, work) = a_range_renamed(
        "derive-range-end-gone",
        ("Oshinoko v02-04.cbz", "Oshinoko v02.cbz"),
        &book_row(
            2.0,
            Some(4.0),
            "oshinoko-v02-04",
            "Volumes 2–4",
            &["Oshinoko v02-04.cbz"],
        ),
    );
    assert_renamed(
        &library,
        work,
        &book_row(
            2.0,
            None,
            "oshinoko-v02-04",
            "Oshinoko v02",
            &["Oshinoko v02.cbz"],
        ),
        (None, "Oshinoko v02"),
        0,
    );
}

/// A range a person titled, renamed to a later end: the hand title stands,
/// and the derived title it falls back to when cleared is the new range's.
#[test]
fn a_hand_title_on_a_renamed_range_stands_over_its_new_range() {
    let (_tree, library, work) = a_range_renamed(
        "derive-range-renamed-hand-titled",
        ("Oshinoko v01-03.cbz", "Oshinoko v01-04.cbz"),
        &book_row(
            1.0,
            Some(3.0),
            "oshinoko-v01-03",
            "Volumes 1–3",
            &["Oshinoko v01-03.cbz"],
        ),
    );
    library
        .conn()
        .execute(
            "UPDATE work SET title_hand = 'Oshi no Ko 1-4', title = 'Oshi no Ko 1-4' WHERE id = ?1",
            [work],
        )
        .expect("a person titles the range");
    assert_renamed(
        &library,
        work,
        &book_row(
            1.0,
            Some(4.0),
            "oshinoko-v01-03",
            "Oshi no Ko 1-4",
            &["Oshinoko v01-04.cbz"],
        ),
        (Some("Oshi no Ko 1-4"), "Volumes 1–4"),
        1,
    );
}

/// Each edition of work `id` and its members' file names, by key.
fn files_by_edition(conn: &Connection, id: i64) -> Vec<(String, Vec<String>)> {
    let mut editions: Vec<(String, Vec<String>)> = Vec::new();
    let rows: Vec<(String, String)> = conn
        .prepare(
            "SELECT e.key, m.path FROM edition e JOIN member m ON m.edition_id = e.id
              WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([id], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the work's editions");
    for (key, path) in rows {
        let name = path.rsplit('/').next().unwrap_or_default().to_string();
        match editions.last_mut() {
            Some((last, files)) if *last == key => files.push(name),
            _ => editions.push((key, vec![name])),
        }
    }
    editions
}

/// The three ranges of [`two_editions_stitched_before_ranges`]: two under
/// the originals' directory and one under the scans'.
const THREE_RANGES: [&str; 3] = [
    "Raw/Oshinoko/Oshinoko v01-03.cbz",
    "Raw/Oshinoko/Oshinoko v01-05.cbz",
    "Scans/Oshinoko/Oshinoko v01-07.cbz",
];

/// One work of two editions as a store before ranges held three ranges it
/// read as one volume: `raw`, its hub, the originals' two stitched, and `scan`
/// the scans' one. With ranges read each file is a book of its own and no
/// group writes this work: `raw`'s files sit on two works, `scan`'s on one.
/// Answers the scans' directory and the work.
fn two_editions_stitched_before_ranges(
    label: &str,
) -> (crate::tests::TempDir, Library, scan::Root, i64) {
    let tree = archives(label, &THREE_RANGES);
    let library = Library::open_in_memory().expect("open");
    let (scans, work) = {
        let conn = library.conn();
        let raw = scan::add_root(&conn, &tree.path().join("Raw")).expect("adds the originals");
        let scans = scan::add_root(&conn, &tree.path().join("Scans")).expect("adds the scans");
        conn.execute(
            "UPDATE root SET edition_key = 'scan' WHERE id = ?1",
            [scans.id],
        )
        .expect("keys the scans");
        for root in [&raw, &scans] {
            scan::scan_root(&conn, root).expect("scans");
        }
        read_ranges_as_their_first_volume(&conn);
        derive::derive(&conn).expect("derives as before ranges");
        let work = the_work(&conn);
        stitch_as_before_copies(&conn, work);
        assert_eq!(
            (work_ids(&conn), files_by_edition(&conn, work)),
            (
                vec![(work, "oshinoko-v01".to_string(), "raw".to_string())],
                vec![
                    (
                        "raw".to_string(),
                        vec![
                            "Oshinoko v01-03.cbz".to_string(),
                            "Oshinoko v01-05.cbz".to_string()
                        ]
                    ),
                    ("scan".to_string(), vec!["Oshinoko v01-07.cbz".to_string()]),
                ]
            ),
            "the fixture: one work, its hub `raw` two ranges stitched, `scan` the third"
        );
        read_ranges_again(&conn);
        (scans, work)
    };
    (tree, library, scans, work)
}

/// [`two_editions_stitched_before_ranges`], every file on disk: `scan`'s one
/// file sits on one other work, which alone would retire nothing, but the
/// work's files are on three works between them, so both editions go. Taken
/// an edition at a time, `raw` would go and its work stand with a hub it does
/// not hold beside `scan`, whose file would be a member of two works. A
/// second derive writes nothing.
#[test]
fn a_work_no_group_writes_loses_every_edition_once_other_works_hold_its_files() {
    let (_tree, library, _scans, stitched) =
        two_editions_stitched_before_ranges("derive-two-editions-scattered");
    let mut conn = library.conn();

    let report = derive::derive(&conn).expect("derives with ranges");

    let names = THREE_RANGES.map(|file| file.rsplit('/').next().unwrap_or_default());
    assert_eq!(
        names.map(|name| holders_of(&conn, name).len()),
        [1, 1, 1],
        "each file is a member of one work: {report:?}"
    );
    let [first, second, third] = names.map(|name| holder(&conn, name));
    assert_eq!(
        (
            files_by_edition(&conn, stitched),
            [first, second, third].map(|id| (book(&conn, id).0.2, files_by_edition(&conn, id))),
        ),
        (
            vec![],
            [
                ("oshinoko-v01-03", "raw", names[0]),
                ("oshinoko-v01-05", "raw", names[1]),
                ("oshinoko-v01-07", "scan", names[2]),
            ]
            .map(|(slug, key, name)| (
                slug.to_string(),
                vec![(key.to_string(), vec![name.to_string()])]
            )),
        ),
        "the stitched work holds no edition; each range a book of its own under its key"
    );
    assert_eq!(
        (
            book(&conn, stitched).0,
            (report.editions, report.members, report.ranged),
            (report.retired_editions, report.unretired_editions),
            (report.emptied_works, report.unfolded_works),
        ),
        (
            (
                Some(1.0),
                None,
                "oshinoko-v01".to_string(),
                "Oshinoko v01-03".to_string()
            ),
            (3, 3, 3),
            (2, 0),
            (0, 0)
        ),
        "the stitched work stands as it was numbered and titled; both its editions retired \
         and counted: {report:?}"
    );
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (
            commits,
            conn.total_changes() - changes,
            again.expect("derives again").retired_editions
        ),
        (0, 0, 0),
        "a second derive commits, changes and retires nothing"
    );
}

/// [`two_editions_stitched_before_ranges`] with the scans' file gone from the
/// scan and a place and a note on the stitched work. A file gone is
/// accounted, as the retirement counts it, and the originals' files sit on two
/// works, so both editions go, `scan`'s gone file with its edition: each file
/// still scanned is a member of one work, and the stitched work stands with no
/// edition, not missing, its readers' rows as saved. A second derive writes
/// nothing.
#[test]
fn a_work_no_group_writes_loses_every_edition_though_one_of_its_files_is_gone() {
    let (tree, library, scans, stitched) =
        two_editions_stitched_before_ranges("derive-two-editions-one-gone");
    let mut conn = library.conn();
    save_a_place_and_a_note(&conn, stitched, "oshinoko-v01", 4, 2);
    let saved = readers_rows(&conn, stitched);
    assert_eq!(saved.len(), 2, "the fixture: a place and a note");
    std::fs::remove_file(tree.path().join(THREE_RANGES[2])).expect("deletes the scans' range");
    scan::scan_root(&conn, &scans).expect("rescans the scans");

    let report = derive::derive(&conn).expect("derives with ranges");

    let names = THREE_RANGES.map(|file| file.rsplit('/').next().unwrap_or_default());
    assert_eq!(
        names.map(|name| holders_of(&conn, name).len()),
        [1, 1, 0],
        "each raw range a member of one work, the gone file of none: {report:?}"
    );
    let (first, second) = (holder(&conn, names[0]), holder(&conn, names[1]));
    assert_eq!(
        work_ids(&conn),
        [
            (stitched, "oshinoko-v01".to_string(), "raw".to_string()),
            (first, "oshinoko-v01-03".to_string(), "raw".to_string()),
            (second, "oshinoko-v01-05".to_string(), "raw".to_string()),
        ],
        "the stitched work stands beside a work for each raw range"
    );
    assert_eq!(
        [
            book(&conn, stitched),
            book(&conn, first),
            book(&conn, second)
        ],
        [
            book_row(1.0, None, "oshinoko-v01", "Oshinoko v01-03", &[]),
            book_row(
                1.0,
                Some(3.0),
                "oshinoko-v01-03",
                "Volumes 1–3",
                &["Oshinoko v01-03.cbz"]
            ),
            book_row(
                1.0,
                Some(5.0),
                "oshinoko-v01-05",
                "Volumes 1–5",
                &["Oshinoko v01-05.cbz"]
            ),
        ],
        "the stitched work holds no file; each raw range its own"
    );
    let count = |sql: &str| -> i64 { conn.query_row(sql, [], |r| r.get(0)).expect("counts") };
    assert_eq!(
        (
            count(&format!(
                "SELECT count(*) FROM edition WHERE work_id = {stitched}"
            )),
            count(&format!(
                "SELECT count(*) FROM work WHERE id = {stitched} AND missing_since IS NOT NULL"
            )),
            count("SELECT count(*) FROM spare"),
            count("SELECT count(*) FROM edition"),
            count("SELECT count(*) FROM member"),
        ),
        (0, 0, 0, 2, 2),
        "no edition on the stitched work, not marked missing; no spare; two editions and two \
         members stored, as reported"
    );
    assert_eq!(
        (
            readers_rows(&conn, stitched),
            readers_rows(&conn, first),
            readers_rows(&conn, second)
        ),
        (saved, vec![], vec![]),
        "the place and the note wait on the stitched work as saved"
    );
    assert_eq!(
        (
            (report.editions, report.members, report.ranged),
            (report.retired_editions, report.unretired_editions),
            (report.emptied_works, report.unfolded_works),
        ),
        ((2, 2, 2), (2, 0), (0, 0)),
        "two books written; both editions retired and counted: {report:?}"
    );
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (
            commits,
            conn.total_changes() - changes,
            again.expect("derives again").retired_editions
        ),
        (0, 0, 0),
        "a second derive commits, changes and retires nothing"
    );
}

/// [`two_editions_stitched_before_ranges`] with the scans' directory paused
/// and a place and a note on the stitched work. The scans' entry holds no
/// digest and no held reading, so a frozen derive cannot read it and it
/// waits, still scanned: the work keeps every edition, all or none, and its
/// readers' rows, the originals' files standing on it beside their own books
/// while the pause holds it, and no other file on two works. A second derive
/// writes nothing.
#[test]
fn a_work_no_group_writes_keeps_every_edition_while_a_paused_directory_holds_one_of_its_files() {
    let (_tree, library, scans, stitched) =
        two_editions_stitched_before_ranges("derive-two-editions-one-paused");
    let mut conn = library.conn();
    save_a_place_and_a_note(&conn, stitched, "oshinoko-v01", 4, 2);
    let saved = readers_rows(&conn, stitched);
    assert_eq!(saved.len(), 2, "the fixture: a place and a note");
    // As a walk before held readings left a changed file (`027_held_reading.sql`).
    conn.execute(
        "UPDATE scan_entry SET sha256 = NULL WHERE root_id = ?1 AND held_sha256 IS NULL",
        [scans.id],
    )
    .expect("clears the scans' digest");
    scan::pause(&conn, std::slice::from_ref(&scans)).expect("pauses the scans");

    let report = derive::derive(&conn).expect("derives with ranges");

    assert_eq!(
        files_by_edition(&conn, stitched),
        [
            (
                "raw".to_string(),
                vec![
                    "Oshinoko v01-03.cbz".to_string(),
                    "Oshinoko v01-05.cbz".to_string()
                ]
            ),
            ("scan".to_string(), vec!["Oshinoko v01-07.cbz".to_string()]),
        ],
        "both editions stand on the stitched work: {report:?}"
    );
    let names = THREE_RANGES.map(|file| file.rsplit('/').next().unwrap_or_default());
    let holders = names.map(|name| holders_of(&conn, name));
    assert_eq!(
        holders.clone().map(|on| on.len()),
        [2, 2, 1],
        "each raw range on its own book and the stitched work; the paused file on one work: \
         {report:?}"
    );
    assert_eq!(
        (
            holders[0].contains(&stitched),
            holders[1].contains(&stitched),
            holders[2].clone()
        ),
        (true, true, vec![stitched]),
        "the stitched work holds each raw range and the paused file"
    );
    assert_eq!(
        readers_rows(&conn, stitched),
        saved,
        "the place and the note stand as saved"
    );
    assert_eq!(
        (
            (report.editions, report.members, report.ranged),
            (report.retired_editions, report.unretired_editions),
            (report.emptied_works, report.unfolded_works),
        ),
        ((2, 2, 2), (0, 0), (0, 0)),
        "two books written, nothing retired or folded: {report:?}"
    );
    let changes = conn.total_changes();
    let (commits, again) = commits_during(&mut conn, derive::derive);
    assert_eq!(
        (
            commits,
            conn.total_changes() - changes,
            again.expect("derives again").retired_editions
        ),
        (0, 0, 0),
        "a second derive commits, changes and retires nothing"
    );
}

/// The file, and the page of it, that each page of an edition shows: `b`'s
/// pages count from its own first, past `a`'s three, and none is past both.
#[test]
fn page_of_reads_each_page_from_its_files_first() {
    let files = [("a", 3), ("b", 2)];

    let read: Vec<Option<(&str, i64)>> = (0..6).map(|page| super::page_of(&files, page)).collect();

    assert_eq!(
        read,
        [
            Some(("a", 0)),
            Some(("a", 1)),
            Some(("a", 2)),
            Some(("b", 0)),
            Some(("b", 1)),
            None
        ]
    );
}

/// A book waiting for Scan in a paused directory makes no series directory of
/// it, so a lone book there stands alone as it was derived rather than taking
/// the series seeded rule 4 reads from its name (O320).
#[test]
fn a_file_waiting_in_a_paused_directory_leaves_a_lone_books_series_as_it_was() {
    let tree = crate::tests::tempdir("frozen-lone-book");
    let mises = tree.path().join("Mises");
    write_archive(&mises.join("Ludwig von Mises - Human Action.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        series_of(&conn, work),
        None,
        "the fixture: the book is lone, so rule 4's `Ludwig` is no series"
    );
    write_archive(&mises.join("Socialism.cbz"), 4);
    scan::scan_root(&conn, &r).expect("walks the second book");
    pause(&conn, &r);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        member_paths(&conn),
        [mises
            .join("Ludwig von Mises - Human Action.cbz")
            .to_string_lossy()
            .into_owned()],
        "the second book waits for Scan"
    );
    assert_eq!(
        (every_work(&conn), series_of(&conn, work)),
        (vec![work], None),
        "and the first stands alone as it was"
    );
}

/// Derived under seeded rule 1, which files the book under its author, then
/// paused, then derived under the directory rule (Review Focus 2).
#[test]
fn a_one_shot_in_a_paused_directory_stands_alone_and_keeps_its_work() {
    let tree = crate::tests::tempdir("frozen-one-shot");
    let rel = "Author/Book (Pub)/Book (Pub).epub";
    a_book(tree.path(), rel, None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    with_the_old_seeds(&conn);
    let r = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives under seeded rule 1");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            Some("Author".to_owned()),
            None,
            vec![edition("raw", &[rel])]
        )],
        "the fixture: the book is in its author's series"
    );
    pause(&conn, &r);
    upgraded(&conn);

    derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, None, vec![edition("raw", &[rel])])],
        "the book stands alone"
    );
    assert_eq!(
        scalar(&conn, "SELECT id FROM work"),
        work,
        "on the work it was derived onto"
    );
}

/// [`Filed`]'s members by path and series alone.
fn by_path(filed: &Filed) -> Vec<(&str, Option<&str>)> {
    filed
        .iter()
        .map(|(rel, series, ..)| (rel.as_str(), series.as_deref()))
        .collect()
}

/// Each of `files` written under `tree` as an archive of two pages, scanned
/// into a store under seeded rule 1 and derived there, as a store stands
/// before the upgrade.
fn derived_under_the_old_seeds(tree: &std::path::Path, files: &[&str]) -> Library {
    for rel in files {
        write_archive(&tree.join(rel), 2);
    }
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        with_the_old_seeds(&conn);
        scanned_root(&conn, tree, None);
        derive::derive(&conn).expect("derives under seeded rule 1");
    }
    library
}

/// A series directory at a root's top named with its volume range keeps its
/// series, under its own name, and every work through the upgrade, as seeded
/// rule 1 filed them: a root is no series, so a top directory is never a
/// volume of one. Rule 4 reads no series in `Berserk Vol. 01`, because its
/// pattern needs a lower-case `v`, and reads `Vagabond` in `Vagabond v01`,
/// over which O89 keeps the directory's name.
#[test]
fn a_top_directory_named_as_a_range_keeps_its_series_through_the_upgrade() {
    let tree = crate::tests::tempdir("derive-top-range");
    let library = derived_under_the_old_seeds(
        tree.path(),
        &[
            "Berserk v01-03 (Digital)/Berserk Vol. 01.cbz",
            "Berserk v01-03 (Digital)/Berserk Vol. 02.cbz",
            "Berserk v01-03 (Digital)/Berserk Vol. 03.cbz",
            "Vagabond (Vol. 1-2) [Digital]/Vagabond v01.cbz",
            "Vagabond (Vol. 1-2) [Digital]/Vagabond v02.cbz",
        ],
    );
    let conn = library.conn();
    let before = filed(&conn, tree.path());
    let (berserk, vagabond) = (
        Some("Berserk v01-03 (Digital)"),
        Some("Vagabond (Vol. 1-2) [Digital]"),
    );
    assert_eq!(
        by_path(&before),
        [
            ("Berserk v01-03 (Digital)/Berserk Vol. 01.cbz", berserk),
            ("Berserk v01-03 (Digital)/Berserk Vol. 02.cbz", berserk),
            ("Berserk v01-03 (Digital)/Berserk Vol. 03.cbz", berserk),
            ("Vagabond (Vol. 1-2) [Digital]/Vagabond v01.cbz", vagabond),
            ("Vagabond (Vol. 1-2) [Digital]/Vagabond v02.cbz", vagabond),
        ],
        "the fixture: seeded rule 1 files each under its directory"
    );
    upgraded(&conn);

    derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(
        filed(&conn, tree.path()),
        before,
        "each in the series and on the work it was"
    );
}

/// A root that is one series, held as a directory per volume at its top:
/// each directory holds one numbered book, so each volume is in a series
/// named after its directory, as seeded rule 1 and O89 named it, on the work
/// it was.
#[test]
fn a_root_of_volume_directories_keeps_a_series_per_directory() {
    let tree = crate::tests::tempdir("derive-root-of-volumes");
    let library = derived_under_the_old_seeds(
        tree.path(),
        &["Berserk v01/Berserk v01.cbz", "Berserk v02/Berserk v02.cbz"],
    );
    let conn = library.conn();
    let before = filed(&conn, tree.path());
    assert_eq!(
        by_path(&before),
        [
            ("Berserk v01/Berserk v01.cbz", Some("Berserk v01")),
            ("Berserk v02/Berserk v02.cbz", Some("Berserk v02")),
        ],
        "the fixture: seeded rule 1 files each under its directory"
    );
    upgraded(&conn);

    derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(
        filed(&conn, tree.path()),
        before,
        "each in its directory's series and on the work it was"
    );
}

/// The readers of every row a paused directory holds read its lone book in
/// the series its derive gives, not the one a book waiting for Scan would
/// give it (O320).
#[test]
fn the_readers_of_every_row_read_a_paused_lone_book_as_its_derive_does() {
    let fixture = crate::tests::library_with_a_lone_book_paused_beside_one_waiting();
    let conn = fixture.conn();
    derive::derive(&conn).expect("derives with the directory paused");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM work WHERE series_id IS NULL"),
        1,
        "the fixture: the paused derive leaves the lone book standing alone"
    );

    assert_eq!(
        derive::rel_paths_for_series(&conn, "Mises"),
        Ok(vec![]),
        "the directory holds one book for the derive, so it is no series' material"
    );
    assert_eq!(
        derive::rel_paths_for_series(&conn, "Ludwig"),
        Ok(vec![]),
        "and no rule reads Ludwig from its name"
    );
}

#[test]
fn a_stale_directory_above_a_nested_root_makes_no_series_directory() {
    // Read as a book, Manga's `x/a` would make `x` hold two and file
    // `Book.epub` in a series named `x`.
    let top = crate::tests::tempdir("derive-stale-dir-shape");
    let m = top.path().join("m");
    a_book(&m, "x/Book.epub", None);
    write_pages(&m.join("x/a/kids/S/S - v01"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let manga = scan::add_root_checked_in(&conn, &m, scan::InLibrary::Named("Manga"))
        .expect("adds Manga")
        .root;
    scan::scan_root(&conn, &manga).expect("walks m");
    let kids =
        scan::add_root_checked_in(&conn, &m.join("x/a/kids"), scan::InLibrary::Named("Kids"))
            .expect("adds Kids")
            .root;
    scan::scan_root(&conn, &kids).expect("Kids takes its rows over");
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT pages FROM scan_entry WHERE root_id = {} AND rel_path = 'x/a'",
                manga.id
            )
        ),
        2,
        "the fixture: Manga's row above Kids keeps the count of its walk before Kids"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, top.path()),
        [
            (None, None, vec![edition("raw", &["m/x/Book.epub"])]),
            (
                Some("S".to_owned()),
                Some(1.0),
                vec![edition("raw", &["m/x/a/kids/S/S - v01"])]
            ),
        ],
        "the book stands alone, and the volume is Kids'"
    );
}

/// `tree`, holding one chapter at its top, derived as a root under the
/// directory rule: the chapter stands alone as a book in no series and no
/// entry, and raises nothing.
fn one_chapter_in_no_series_stands_alone(tree: &std::path::Path) {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree, None);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            report.chapters_in_entries,
            report.works,
            report.series,
            report.raised
        ),
        (0, 1, 0, 0),
        "chapters in entries, works, series, raised"
    );
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM work WHERE series_id IS NULL AND chapter_entry = 0"
        ),
        1,
        "the work is a book in no series, not an entry"
    );
    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM series"),
            scalar(&conn, "SELECT count(*) FROM proposal")
        ),
        (0, 0),
        "series and proposal rows"
    );
}

#[test]
fn a_chapter_file_at_the_top_of_a_root_stands_alone_and_raises_nothing() {
    let tree = crate::tests::tempdir("derive-loose-chapter");
    write_archive(&tree.path().join("Kaguya - c001.cbz"), 2);
    one_chapter_in_no_series_stands_alone(tree.path());
}

#[test]
fn a_chapter_image_directory_at_the_top_of_a_root_stands_alone_and_raises_nothing() {
    let tree = crate::tests::tempdir("derive-loose-chapter-dir");
    write_pages(&tree.path().join("Kaguya - c001"), 2);
    one_chapter_in_no_series_stands_alone(tree.path());
}

/// Where a rule names the series of one chapter at a root's top and no rule
/// names the other's, the named chapter goes to its entry and the other
/// stands alone, whichever chapter comes first.
/// Each of two roots holds the same two chapters, and a rule scoped to each
/// names a different one.
#[test]
fn a_named_chapter_at_a_roots_top_keeps_its_series_beside_one_in_none() {
    let trees = [
        crate::tests::tempdir("derive-loose-named-first"),
        crate::tests::tempdir("derive-loose-named-last"),
    ];
    for tree in &trees {
        for file in ["A - c001.cbz", "B - c001.cbz"] {
            write_archive(&tree.path().join(file), 2);
        }
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let roots = trees
        .each_ref()
        .map(|tree| scanned_root(&conn, tree.path(), None));
    for (root, series) in roots.iter().zip(["A", "B"]) {
        conn.execute(
            "INSERT INTO rule (ordinal, root_id, kind, pattern, match_on, set_series)
             VALUES (10, ?1, 'prefix', ?2, 'name', ?3)",
            rusqlite::params![root.id, format!("{series} - "), series],
        )
        .expect("a rule naming one chapter's series");
    }

    derive::derive(&conn).expect("derives");

    let entries: Vec<String> = conn
        .prepare(
            "SELECT s.sort_title FROM work w JOIN series s ON s.id = w.series_id
              WHERE w.chapter_entry = 1
              ORDER BY s.sort_title",
        )
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the chapter entries");
    assert_eq!(entries, ["A", "B"], "an entry for each named series");
    assert_eq!(
        scalar(
            &conn,
            "SELECT count(*) FROM work WHERE series_id IS NULL AND chapter_entry = 0"
        ),
        2,
        "the unnamed chapter in each root stands alone"
    );
}

// --- A work across a series change ------------------------------------------

/// A one-shot alone in its directory.
const LOOK_BACK: &str = "Look Back/Look Back (2022).cbz";

/// A tree holding [`LOOK_BACK`] of two pages, scanned and derived under
/// the directory rule, where it stands alone, or under seeded rule 1 where
/// `old_seeds` is set, which files it in the series `Look Back`; with the
/// id of its one work.
fn look_back(label: &str, old_seeds: bool) -> (crate::tests::TempDir, Library, scan::Root, i64) {
    let tree = crate::tests::tempdir(label);
    write_archive(&tree.path().join(LOOK_BACK), 2);
    let library = Library::open_in_memory().expect("open");
    let (root, work) = {
        let conn = library.conn();
        if old_seeds {
            with_the_old_seeds(&conn);
        }
        let root = scanned_root(&conn, tree.path(), None);
        derive::derive(&conn).expect("derives");
        (root, scalar(&conn, "SELECT id FROM work"))
    };
    (tree, library, root, work)
}

/// What a reader saved on `work`'s `raw` edition: a position, two notes, a
/// pin and a stamp alias.
fn read_on(conn: &Connection, work: i64) {
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [work],
    )
    .expect("a position");
    seed_notes(conn, work, 1, "raw", &["n1", "n2"]);
    crate::book_pins::pin(
        conn,
        work,
        &crate::book_pins::Pin {
            edition: "raw".to_string(),
            hub_block: 0,
            block: 0,
        },
    )
    .expect("a pin");
    conn.execute(
        "INSERT INTO stamp_alias (work_id, edition, was_sha256, was_nth, now_sha256, now_nth)
         VALUES (?1, 'raw', 'stamped', 0, 'moved', 0)",
        [work],
    )
    .expect("a stamp alias");
}

/// The work each row [`read_on`] saves is on, row by row, by table.
fn read_rows(conn: &Connection) -> Vec<(&'static str, Vec<i64>)> {
    ["progress", "note", "book_pin", "stamp_alias"]
        .into_iter()
        .map(|table| {
            let on = conn
                .prepare(&format!("SELECT work_id FROM {table} ORDER BY work_id"))
                .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
                .expect(table);
            (table, on)
        })
        .collect()
}

/// [`read_rows`] with every row [`read_on`] saved on `work`.
fn all_on(work: i64) -> Vec<(&'static str, Vec<i64>)> {
    vec![
        ("progress", vec![work]),
        ("note", vec![work, work]),
        ("book_pin", vec![work]),
        ("stamp_alias", vec![work]),
    ]
}

/// Every work's id, in order.
fn every_work(conn: &Connection) -> Vec<i64> {
    conn.prepare("SELECT id FROM work ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
        .expect("reads the works")
}

/// The `sort_title` of `work`'s series, `None` in none.
fn series_of(conn: &Connection, work: i64) -> Option<String> {
    conn.query_row(
        "SELECT s.sort_title FROM work w LEFT JOIN series s ON s.id = w.series_id
          WHERE w.id = ?1",
        [work],
        |r| r.get(0),
    )
    .expect("reads the work")
}

/// `work`'s `content_key`.
fn key_of(conn: &Connection, work: i64) -> String {
    conn.query_row("SELECT content_key FROM work WHERE id = ?1", [work], |r| {
        r.get(0)
    })
    .expect("reads the work")
}

/// A page added to a one-shot standing alone: its content key names no row,
/// so only its address finds its work, which is in no series.
#[test]
fn a_standalone_book_whose_bytes_change_keeps_its_work() {
    let (tree, library, root, work) = look_back("derive-alone-rewritten", false);
    let conn = library.conn();
    assert_eq!(
        series_of(&conn, work),
        None,
        "the fixture: the one-shot stands alone"
    );
    read_on(&conn, work);
    let was = key_of(&conn, work);
    write_archive(&tree.path().join(LOOK_BACK), 3);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    assert_eq!(every_work(&conn), [work], "one work, the one it was");
    assert_ne!(key_of(&conn, work), was, "the fixture: its bytes changed");
    assert_eq!(series_of(&conn, work), None, "in no series");
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// The first derive under the directory rule takes a one-shot out of the
/// series seeded rule 1 gave it, onto the work it was on.
#[test]
fn a_book_leaving_its_series_keeps_its_work() {
    let (_tree, library, _root, work) = look_back("derive-leaves", true);
    let conn = library.conn();
    assert_eq!(
        series_of(&conn, work),
        Some("Look Back".to_owned()),
        "the fixture: seeded rule 1 files it under its directory"
    );
    read_on(&conn, work);
    upgraded(&conn);

    derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(every_work(&conn), [work], "one work, the one it was");
    assert_eq!(series_of(&conn, work), None, "in no series");
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// Review Focus 1: a one-shot re-downloaded since the last scan, on the first
/// derive under the directory rule. Its content key and its series both
/// changed, so its row is found by its file in the series it leaves.
#[test]
fn a_book_leaving_its_series_while_its_bytes_change_keeps_its_work() {
    let (tree, library, root, work) = look_back("derive-leaves-rewritten", true);
    let conn = library.conn();
    assert_eq!(
        series_of(&conn, work),
        Some("Look Back".to_owned()),
        "the fixture: seeded rule 1 files it under its directory"
    );
    read_on(&conn, work);
    let was = key_of(&conn, work);
    upgraded(&conn);
    write_archive(&tree.path().join(LOOK_BACK), 3);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(every_work(&conn), [work], "one work, the one it was");
    assert_ne!(key_of(&conn, work), was, "the fixture: its bytes changed");
    assert_eq!(series_of(&conn, work), None, "in no series");
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// Review Focus 1's mirror: a second book arrives in a one-shot's directory,
/// making it a series directory, as the one-shot's own bytes change. Its row
/// is found by its file in no series.
#[test]
fn a_book_joining_a_series_while_its_bytes_change_keeps_its_work() {
    let (tree, library, root, work) = look_back("derive-joins-rewritten", false);
    let conn = library.conn();
    assert_eq!(
        series_of(&conn, work),
        None,
        "the fixture: the one-shot stands alone"
    );
    read_on(&conn, work);
    let was = key_of(&conn, work);
    write_archive(&tree.path().join(LOOK_BACK), 3);
    write_archive(&tree.path().join("Look Back/Look Back (2023).cbz"), 2);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        holders_of(&conn, "Look Back (2022).cbz"),
        [work],
        "the one-shot is on the work it was"
    );
    assert_ne!(key_of(&conn, work), was, "the fixture: its bytes changed");
    let ids = every_work(&conn);
    assert_eq!(
        ids.len(),
        2,
        "and the book that arrived on one of its own: {ids:?}"
    );
    for id in ids {
        assert_eq!(
            series_of(&conn, id),
            Some("Look Back".to_owned()),
            "work {id} is in the directory's series"
        );
    }
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// The series a one-shot leaves holds no work and is kept, hidden, with the
/// title and the tag a person gave it; a second book in its directory brings
/// the one-shot back into that series row.
#[test]
fn an_emptied_series_is_kept_hidden_with_its_titles_and_returns_with_a_book() {
    let (tree, library, root, work) = look_back("derive-series-emptied", true);
    let conn = library.conn();
    let series: i64 = conn
        .query_row("SELECT series_id FROM work WHERE id = ?1", [work], |r| {
            r.get(0)
        })
        .expect("the fixture: seeded rule 1 files it under its directory");
    conn.execute(
        "INSERT INTO series_title (series_id, title, kind, is_primary, hand)
         VALUES (?1, 'ルックバック', 'native', 0, 1)",
        [series],
    )
    .expect("a title by hand");
    conn.execute("INSERT INTO tag (name) VALUES ('one-shot')", [])
        .expect("a tag");
    conn.execute(
        "INSERT INTO series_tag (series_id, tag_id) VALUES (?1, last_insert_rowid())",
        [series],
    )
    .expect("the series tagged");
    let titles = |conn: &Connection| -> Vec<(String, bool)> {
        conn.prepare("SELECT title, hand FROM series_title WHERE series_id = ?1 ORDER BY title")
            .and_then(|mut stmt| {
                stmt.query_map([series], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .expect("reads the titles")
    };
    let tags = |conn: &Connection| -> Vec<String> {
        conn.prepare(
            "SELECT tag.name FROM series_tag JOIN tag ON tag.id = series_tag.tag_id
              WHERE series_tag.series_id = ?1 ORDER BY tag.name",
        )
        .and_then(|mut stmt| stmt.query_map([series], |r| r.get(0))?.collect())
        .expect("reads the tags")
    };
    let listed = |conn: &Connection| -> Vec<i64> {
        crate::browse::series(conn, &crate::account::Access::Every, 1, None)
            .expect("lists the series")
            .into_iter()
            .map(|card| card.id)
            .collect()
    };
    let given = (titles(&conn), tags(&conn));
    assert_eq!(
        given,
        (
            vec![
                ("Look Back".to_owned(), false),
                ("ルックバック".to_owned(), true)
            ],
            vec!["one-shot".to_owned()]
        ),
        "the fixture: the series' titles and tag"
    );
    assert_eq!(listed(&conn), [series], "the fixture: the series is listed");
    upgraded(&conn);

    let report = derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(series_of(&conn, work), None, "the one-shot stands alone");
    assert_eq!(
        scalar(
            &conn,
            &format!(
                "SELECT count(*) FROM series WHERE id = {series} AND sort_title = 'Look Back'"
            )
        ),
        1,
        "its series row stands"
    );
    assert_eq!(
        (titles(&conn), tags(&conn)),
        given,
        "with its titles and its tag"
    );
    assert_eq!(listed(&conn), Vec::<i64>::new(), "and is not listed");
    assert_eq!(
        report.series_holding_no_work, 1,
        "it is counted as holding no work"
    );

    write_archive(&tree.path().join("Look Back/Look Back (2023).cbz"), 2);
    scan::scan_root(&conn, &root).expect("rescans");
    let again = derive::derive(&conn).expect("derives with a second book");

    let in_series: Vec<i64> = conn
        .prepare("SELECT id FROM work WHERE series_id = ?1 ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([series], |r| r.get(0))?.collect())
        .expect("reads the series' works");
    assert_eq!(
        in_series.len(),
        2,
        "both books are in that series row: {in_series:?}"
    );
    assert_eq!(in_series[0], work, "the one-shot among them, on its work");
    assert_eq!(
        (titles(&conn), tags(&conn)),
        given,
        "with its titles and its tag"
    );
    assert_eq!(listed(&conn), [series], "listed again");
    assert_eq!(again.series_holding_no_work, 0, "and holding works");
}

/// A book standing alone at a root's top whose name reads a volume: the volume
/// is on its work row and in no key, so its changed bytes find its row by its
/// file.
#[test]
fn a_standalone_numbered_book_whose_bytes_change_keeps_its_work() {
    let tree = crate::tests::tempdir("derive-alone-numbered-rewritten");
    let rel = "1 - Look Back.epub";
    a_book(tree.path(), rel, None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, Some(1.0), vec![edition("raw", &[rel])])],
        "the fixture: volume 1 in no series"
    );
    read_on(&conn, work);
    let was = key_of(&conn, work);
    let _ = taiyaku_read::test_support::epub_with(tree.path(), rel, "", &[rel, "a chapter more"]);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    assert_eq!(every_work(&conn), [work], "one work, the one it was");
    assert_ne!(key_of(&conn, work), was, "the fixture: its bytes changed");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, Some(1.0), vec![edition("raw", &[rel])])],
        "volume 1 in no series"
    );
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// Two books standing alone at two roots' tops, each read as volume 1: no
/// volume is an address in no series, so neither group is sent to a volume's
/// address, where the other's row stands.
#[test]
fn standalone_numbered_books_keep_their_own_works_when_one_changes() {
    let top = crate::tests::tempdir("derive-alone-numbered-two");
    let (a, b) = (top.path().join("a"), top.path().join("b"));
    a_book(&a, "1 - A.epub", None);
    a_book(&b, "1 - B.epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, &a, None);
    let b_root = scanned_root(&conn, &b, None);
    derive::derive(&conn).expect("derives");
    let (first, second) = (
        holders_of(&conn, "1 - A.epub"),
        holders_of(&conn, "1 - B.epub"),
    );
    assert_eq!(
        works_under(&conn, top.path()),
        [
            (None, Some(1.0), vec![edition("raw", &["a/1 - A.epub"])]),
            (None, Some(1.0), vec![edition("raw", &["b/1 - B.epub"])]),
        ],
        "the fixture: two works at volume 1 in no series"
    );
    assert!(
        first < second,
        "the fixture: A's work is the older, {first:?} {second:?}"
    );
    let was = key_of(&conn, second[0]);
    let _ = taiyaku_read::test_support::epub_with(
        &b,
        "1 - B.epub",
        "",
        &["1 - B.epub", "a chapter more"],
    );
    scan::scan_root(&conn, &b_root).expect("rescans B");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (
            holders_of(&conn, "1 - A.epub"),
            holders_of(&conn, "1 - B.epub")
        ),
        (first.clone(), second.clone()),
        "each book on its own work"
    );
    assert_ne!(
        key_of(&conn, second[0]),
        was,
        "the fixture: B's bytes changed"
    );
    assert_eq!(every_work(&conn).len(), 2, "and no third");
    assert_eq!(
        report.rekeyed, 1,
        "only B's work is found at an address its key left"
    );
}

/// A book standing alone at a root's top whose name reads a volume joins the
/// series a rule gives it as its bytes change: no row stands at its series'
/// volume, so its row is found by its file in no series.
#[test]
fn a_numbered_book_joining_a_series_while_its_bytes_change_keeps_its_work() {
    let tree = crate::tests::tempdir("derive-numbered-joins-rewritten");
    let rel = "1 - Look Back.epub";
    a_book(tree.path(), rel, None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, Some(1.0), vec![edition("raw", &[rel])])],
        "the fixture: volume 1 in no series"
    );
    read_on(&conn, work);
    let was = key_of(&conn, work);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^\\d+ - (?<series>.+)\\.epub$', 'name')",
        [],
    )
    .expect("a rule naming its series");
    let _ = taiyaku_read::test_support::epub_with(tree.path(), rel, "", &[rel, "a chapter more"]);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    assert_eq!(every_work(&conn), [work], "one work, the one it was");
    assert_ne!(key_of(&conn, work), was, "the fixture: its bytes changed");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(
            Some("Look Back".to_owned()),
            Some(1.0),
            vec![edition("raw", &[rel])]
        )],
        "volume 1 of the series the rule names"
    );
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// The fall-through's claims half: a numbered book standing alone is renamed
/// to volume 2 as a new file takes its old name and a rule gives both a
/// series. The row the old name holds is found by that path, and its bytes,
/// now volume 2's, claim it: the reader's rows stay with the book they read.
#[test]
fn a_book_joining_a_series_leaves_its_row_to_the_volume_holding_its_bytes() {
    let tree = crate::tests::tempdir("derive-numbered-joins-renamed");
    let (one, two) = ("1 - Look Back.epub", "2 - Look Back.epub");
    a_book(tree.path(), one, None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(
        works_under(&conn, tree.path()),
        [(None, Some(1.0), vec![edition("raw", &[one])])],
        "the fixture: volume 1 in no series"
    );
    read_on(&conn, work);
    let was = key_of(&conn, work);
    conn.execute(
        "INSERT INTO rule (ordinal, kind, pattern, match_on)
         VALUES (99, 'regex', '^\\d+ - (?<series>.+)\\.epub$', 'name')",
        [],
    )
    .expect("a rule naming its series");
    std::fs::rename(tree.path().join(one), tree.path().join(two)).expect("renames the book");
    let _ = taiyaku_read::test_support::epub_with(tree.path(), one, "", &["another book"]);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        holders_of(&conn, two),
        [work],
        "the renamed book is on the work it was"
    );
    assert_eq!(key_of(&conn, work), was, "with its bytes");
    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (
                Some("Look Back".to_owned()),
                Some(1.0),
                vec![edition("raw", &[one])]
            ),
            (
                Some("Look Back".to_owned()),
                Some(2.0),
                vec![edition("raw", &[two])]
            ),
        ],
        "volume 2 on that work, and the new file at volume 1 on one of its own"
    );
    assert_eq!(read_rows(&conn), all_on(work), "what was read on it");
}

/// After a book was renamed to `new` as a new file took its old name `old`
/// (both file names): the book keeps `work`, its content key `was` and what
/// was read on it, and the new file is a work of its own.
fn kept_through_a_rename(conn: &Connection, work: i64, was: &str, old: &str, new: &str) {
    assert_eq!(
        holders_of(conn, new),
        [work],
        "the renamed book is on the work it was"
    );
    assert_eq!(key_of(conn, work), was, "with its bytes");
    let fresh = holders_of(conn, old);
    assert!(
        fresh.len() == 1 && fresh[0] != work,
        "the new file is on a work of its own: {fresh:?}"
    );
    assert_eq!(read_rows(conn), all_on(work), "what was read on it");
}

/// A numbered book standing alone at a root's top is renamed to volume 2 as a
/// new file takes its old name: its bytes, which the renamed file's group
/// holds, keep its row from the new file at its old path.
#[test]
fn a_standalone_numbered_book_renamed_as_a_new_file_takes_its_name_keeps_its_work() {
    let tree = crate::tests::tempdir("derive-alone-numbered-renamed");
    let (one, two) = ("1 - Look Back.epub", "2 - Look Back.epub");
    a_book(tree.path(), one, None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(series_of(&conn, work), None, "the fixture: it stands alone");
    read_on(&conn, work);
    let was = key_of(&conn, work);
    std::fs::rename(tree.path().join(one), tree.path().join(two)).expect("renames the book");
    let _ = taiyaku_read::test_support::epub_with(tree.path(), one, "", &["another book"]);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    kept_through_a_rename(&conn, work, &was, one, two);
}

/// [`a_standalone_numbered_book_renamed_as_a_new_file_takes_its_name_keeps_its_work`]
/// for a one-shot with no number.
#[test]
fn a_standalone_book_renamed_as_a_new_file_takes_its_name_keeps_its_work() {
    let tree = crate::tests::tempdir("derive-alone-renamed");
    let (alpha, beta) = ("Alpha.cbz", "Beta.cbz");
    write_archive(&tree.path().join(alpha), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let work = scalar(&conn, "SELECT id FROM work");
    assert_eq!(series_of(&conn, work), None, "the fixture: it stands alone");
    read_on(&conn, work);
    let was = key_of(&conn, work);
    std::fs::rename(tree.path().join(alpha), tree.path().join(beta)).expect("renames the book");
    write_archive(&tree.path().join(alpha), 3);
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    kept_through_a_rename(&conn, work, &was, alpha, beta);
}

/// Each member's path under `tree`, with its work's series, volume and id.
type Filed = Vec<(String, Option<String>, Option<f64>, i64)>;

/// Every member, as [`Filed`], in path order.
fn filed(conn: &Connection, tree: &std::path::Path) -> Filed {
    let prefix = format!("{}/", tree.display());
    let rows: Vec<(String, Option<String>, Option<f64>, i64)> = conn
        .prepare(
            "SELECT m.path, s.sort_title, w.volume, w.id FROM member m
               JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
               LEFT JOIN series s ON s.id = w.series_id
              ORDER BY m.path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("reads the members");
    rows.into_iter()
        .map(|(path, series, volume, work)| {
            let path = path
                .strip_prefix(&prefix)
                .map_or_else(|| path.clone(), str::to_owned);
            (path, series, volume, work)
        })
        .collect()
}

/// A member's path, its work's series and volume, and the paths of every
/// member of its work.
type Shelved = (String, Option<String>, Option<f64>, Vec<String>);

/// [`Filed`] with each work named by the paths of its members, so two stores
/// compare by how they group their files and not by the ids they minted.
fn by_shelf_mates(filed: &Filed) -> Vec<Shelved> {
    filed
        .iter()
        .map(|(path, series, volume, work)| {
            let mates = filed
                .iter()
                .filter(|(.., other)| other == work)
                .map(|(mate, ..)| mate.clone())
                .collect();
            (path.clone(), series.clone(), *volume, mates)
        })
        .collect()
}

/// A tree of one-directory-deep layouts, scanned and derived, under seeded
/// rule 1 where `old_seeds` is set; the alt translation keyed apart and paired
/// with the official volumes by content, and derived again so it joins them as
/// the guest a held series would keep from moving.
fn one_directory_deep(label: &str, old_seeds: bool) -> (crate::tests::TempDir, Library) {
    let tree = crate::tests::tempdir(label);
    let archives = [
        "Series/Series - v01.cbz",
        "Series/Series - v02.cbz",
        "[Oshi no Ko]/[Oshi no Ko] - v01 (2023).cbz",
        "[Oshi no Ko]/[Oshi no Ko] - v02 (2023).cbz",
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v02.cbz",
        "Death Note (Colored Cabinet)/Death Note - v01 (Colored Cabinet).cbz",
        "Death Note (Colored Cabinet)/Death Note - v02 (Colored Cabinet).cbz",
        "GTO - 14 Days in Shonan/GTO - v01.cbz",
        "GTO - 14 Days in Shonan/GTO - v02.cbz",
        "Kaguya-sama - Alt Translated/Kaguya-sama - c001.cbz",
        "Kaguya-sama - Alt Translated/Kaguya-sama - c002.cbz",
        "Kaguya-sama - Alt Translated/Kaguya-sama - c003.cbz",
        "Hunter x Hunter - Kurapika/Hunter x Hunter - Kurapika's Memories - v01.cbz",
        LOOK_BACK,
    ];
    for (pages, archive) in (2..).zip(archives) {
        write_archive(&tree.path().join(archive), pages);
    }
    let volume = tree.path().join("Vagabond/Vagabond - v01");
    write_pages(&volume.join("Vagabond - v01 - c001"), 2);
    write_pages(&volume.join("Vagabond - v01 - c002"), 2);
    let library = Library::open_in_memory().expect("open");
    {
        let conn = library.conn();
        if old_seeds {
            with_the_old_seeds(&conn);
        }
        conn.execute_batch(
            "INSERT INTO rule (ordinal, kind, pattern, match_on, set_edition_key, set_kind)
             VALUES (98, 'prefix', '[Oshi no Ko]/', 'path', NULL, 'official'),
                    (99, 'prefix', '[Oshi no Ko] - Alt Translated/', 'path', 'fan', 'fan');",
        )
        .expect("the official volumes host the alt translation, keyed apart");
        let root = scanned_root(&conn, tree.path(), None);
        derive::derive(&conn).expect("derives");
        for v in ["v01", "v02"] {
            let official = super::joins::tests::digest(
                &conn,
                &root,
                &format!("[Oshi no Ko]/[Oshi no Ko] - {v} (2023).cbz"),
            );
            let fan = super::joins::tests::digest(
                &conn,
                &root,
                &format!("[Oshi no Ko] - Alt Translated/[Oshi no Ko] - {v}.cbz"),
            );
            super::joins::tests::read(&conn, &official, "whole");
            super::joins::tests::read(&conn, &fan, "whole");
            super::joins::tests::pair(&conn, &official, &fan, 0.95);
        }
        derive::derive(&conn).expect("joins");
    }
    (tree, library)
}

/// The anti-goal: no manga series laid out one directory deep comes apart
/// under the directory rule, on the upgrade or in a store made new. Look
/// Back, alone in its directory, alone stands alone.
#[test]
fn one_directory_deep_layouts_keep_every_series() {
    let (tree, library) = one_directory_deep("derive-one-deep", true);
    let conn = library.conn();
    let was = filed(&conn, tree.path());
    let chapters = "Kaguya-sama - Alt Translated";
    let chapters_were = derive::rel_paths_for_series(&conn, chapters).expect("reads");
    let work_of = |filed: &Filed, path: &str| {
        filed
            .iter()
            .find(|(at, ..)| at == path)
            .unwrap_or_else(|| panic!("{path} is a member"))
            .3
    };
    assert_eq!(
        work_of(&was, "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz"),
        work_of(&was, "[Oshi no Ko]/[Oshi no Ko] - v01 (2023).cbz"),
        "the fixture: the alt translation joined the official volume's work"
    );
    assert_eq!(chapters_were.len(), 3, "the fixture: the series' chapters");
    let expected: Filed = was
        .iter()
        .map(|(path, series, volume, work)| {
            let series = if path == LOOK_BACK {
                None
            } else {
                series.clone()
            };
            (path.clone(), series, *volume, *work)
        })
        .collect();

    upgraded(&conn);
    let report = derive::derive(&conn).expect("derives under the directory rule");

    let now = filed(&conn, tree.path());
    assert_eq!(now.len(), expected.len(), "{now:#?}");
    for (now, expected) in now.iter().zip(&expected) {
        assert_eq!(now, expected, "{}: upgraded", expected.0);
    }
    assert_eq!(
        (
            derive::rel_paths_for_series(&conn, chapters).expect("reads"),
            report.chapters_in_entries
        ),
        (chapters_were, 3),
        "the chapters stay in the series' entry"
    );

    let (fresh_tree, fresh) = one_directory_deep("derive-one-deep-new", false);
    let made_new = by_shelf_mates(&filed(&fresh.conn(), fresh_tree.path()));
    let expected = by_shelf_mates(&expected);
    assert_eq!(made_new.len(), expected.len(), "{made_new:#?}");
    for (made_new, expected) in made_new.iter().zip(&expected) {
        assert_eq!(made_new, expected, "{}: made new", expected.0);
    }
}

/// Seeded rule 4 reads `Ludwig` from `Ludwig von Mises - …`, and a lone
/// book with no volume is no series of one.
#[test]
fn rule_four_needs_a_volume_on_a_lone_book() {
    let tree = crate::tests::tempdir("derive-ludwig");
    let ludwig = "Ludwig von Mises/Human Action/Ludwig von Mises - Human Action.epub";
    a_book(tree.path(), ludwig, None);
    write_archive(&tree.path().join("Alone - v01.cbz"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (None, None, vec![edition("raw", &[ludwig])]),
            (
                Some("Alone".to_owned()),
                Some(1.0),
                vec![edition("raw", &["Alone - v01.cbz"])]
            ),
        ]
    );
}

/// A 7-Zip file and a fixed-layout EPUB are no books, so the one EPUB beside
/// them stands alone; two EPUBs make their directory a series.
#[test]
fn a_directory_of_one_book_and_files_beside_it_is_that_books_own() {
    let tree = crate::tests::tempdir("derive-one-book-beside");
    a_book(tree.path(), "Klara/Klara.epub", None);
    std::fs::write(tree.path().join("Klara/Klara.7z"), SEVEN_ZIP).expect("writes the 7-Zip file");
    let _ = taiyaku_read::test_support::epub_with(
        &tree.path().join("Klara"),
        "Klara (fixed).epub",
        r#"<meta property="rendition:layout">pre-paginated</meta>"#,
        &["Klara, laid out"],
    );
    a_book(tree.path(), "Pair/A.epub", None);
    a_book(tree.path(), "Pair/B.epub", None);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    let formats: Vec<(String, String)> = conn
        .prepare("SELECT rel_path, format FROM scan_entry WHERE rel_path LIKE 'Klara/%' ORDER BY rel_path")
        .and_then(|mut stmt| stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect())
        .expect("reads the entries");
    assert_eq!(
        formats,
        [
            ("Klara/Klara (fixed).epub", "epub-fixed"),
            ("Klara/Klara.7z", "7z"),
            ("Klara/Klara.epub", "epub-reflow"),
        ]
        .map(|(rel, format)| (rel.to_owned(), format.to_owned())),
        "the fixture: one book and two files that are none"
    );

    derive::derive(&conn).expect("derives");

    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (None, None, vec![edition("raw", &["Klara/Klara.epub"])]),
            (
                Some("Pair".to_owned()),
                None,
                vec![edition("raw", &["Pair/A.epub"])]
            ),
            (
                Some("Pair".to_owned()),
                None,
                vec![edition("raw", &["Pair/B.epub"])]
            ),
        ]
    );
}

/// A store whose rule 1 was edited before the migration to the directory
/// rule, then upgraded: rule 1 still takes the series from the first
/// directory under the root, on or off as `enabled` says.
fn with_a_kept_rule_one(conn: &Connection, enabled: bool) {
    with_the_old_seeds(conn);
    conn.execute(
        "UPDATE rule SET pattern = '^(?<series>[^/]+)/.', enabled = ?1 WHERE id = 1",
        [enabled],
    )
    .expect("rule 1 edited, as a person edits it");
    upgraded(conn);
}

/// A derive names the rule 1 the migration kept, by its id, its place in the
/// list, its name and whether it is on; a store that kept none names none.
#[test]
fn a_derive_reports_the_kept_seed_rule() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    with_a_kept_rule_one(&conn, false);

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        report.kept_seed_rule,
        Some(crate::rules::KeptSeedRule {
            id: 1,
            position: 2,
            name: "series from the first directory under the root".to_owned(),
            enabled: false,
        }),
        "after the directory rule, as the migration placed it"
    );
    let fresh = Library::open_in_memory().expect("open");
    assert_eq!(
        derive::derive(&fresh.conn())
            .expect("derives")
            .kept_seed_rule,
        None,
        "a store that kept no rule 1"
    );
}

/// Review Focus 4: an edited rule 1, kept, wins over the directory rule as a
/// later rule does. The book alone in its own directory is filed under its
/// author, and so are the books of the series directory the directory rule
/// would name.
#[test]
fn an_edited_rule_1_still_wins_over_the_directory_rule() {
    let tree = crate::tests::tempdir("derive-kept-rule-one");
    let book = "Author/Book/Book.epub";
    let first = "Author/Saga/First.epub";
    let second = "Author/Saga/Second.epub";
    for rel in [book, first, second] {
        a_book(tree.path(), rel, None);
    }
    let fresh = Library::open_in_memory().expect("open");
    scanned_root(&fresh.conn(), tree.path(), None);
    derive::derive(&fresh.conn()).expect("derives");
    let saga = Some("Saga".to_owned());
    assert_eq!(
        works_under(&fresh.conn(), tree.path()),
        [
            (None, None, vec![edition("raw", &[book])]),
            (saga.clone(), None, vec![edition("raw", &[first])]),
            (saga, None, vec![edition("raw", &[second])]),
        ],
        "the fixture: the directory rule alone"
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    with_a_kept_rule_one(&conn, true);
    scanned_root(&conn, tree.path(), None);

    derive::derive(&conn).expect("derives");

    let author = Some("Author".to_owned());
    assert_eq!(
        works_under(&conn, tree.path()),
        [
            (author.clone(), None, vec![edition("raw", &[book])]),
            (author.clone(), None, vec![edition("raw", &[first])]),
            (author, None, vec![edition("raw", &[second])]),
        ]
    );
}

/// A seeded rule 1 a person dragged below seeded rule 4 has the last word on
/// the series, so a volume whose name reads more than its directory's name
/// is filed under its directory. The directory rule takes that place in the
/// order, so it keeps the last word, and the volume its series and its work.
#[test]
fn a_rule_1_dragged_below_rule_4_leaves_the_directory_rule_in_its_place() {
    let tree = crate::tests::tempdir("derive-moved-rule-one");
    for rel in ["Berserk/Berserk Deluxe v01.cbz", "Berserk/Berserk v02.cbz"] {
        write_archive(&tree.path().join(rel), 2);
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    with_the_old_seeds(&conn);
    conn.execute("UPDATE rule SET ordinal = 10 WHERE id = 1", [])
        .expect("rule 1 dragged below rule 4");
    scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives under the old seeds");
    let before = filed(&conn, tree.path());
    assert_eq!(
        by_path(&before),
        [
            ("Berserk/Berserk Deluxe v01.cbz", Some("Berserk")),
            ("Berserk/Berserk v02.cbz", Some("Berserk")),
        ],
        "the fixture: rule 1, last, files both under their directory"
    );
    upgraded(&conn);

    derive::derive(&conn).expect("derives under the directory rule");

    assert_eq!(
        filed(&conn, tree.path()),
        before,
        "each in the series and on the work it was"
    );
}

/// A derive that fails writing a book in no series names the book by its
/// file, the one name it has, so the message says which book it was.
#[test]
fn a_failed_write_of_a_book_in_no_series_names_its_file() {
    let tree = crate::tests::tempdir("derive-named-alone");
    write_pages(&tree.path().join("Look Back"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("first derive");
    let work_id = scalar(&conn, "SELECT id FROM work");
    conn.execute("UPDATE member SET root_id = NULL", [])
        .expect("clearing the roots, so the derive writes the work again");
    refuse_the_series_update(&conn, work_id);

    let refused = derive::derive(&conn).expect_err("the refusal fails the derive");

    assert!(
        refused.contains(&format!("attaching work {work_id} to `Look Back`:")),
        "{refused}"
    );
}

#[path = "between_tests.rs"]
mod between_tests;

/// The offsets refresh runs on every derive, so its digest lookup must be a
/// seek: a scan of `scan_entry` per member would grow with the square of the
/// library. Nor may it build a temporary table: that copies every book's
/// offsets on a derive with nothing owed.
#[test]
fn the_block_offsets_refresh_looks_each_digest_up_by_index() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (read, write) = super::block_starts_statements();
    for sql in [read, write] {
        let mut stmt = conn
            .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
            .expect("plans");
        let plan: Vec<String> = stmt
            .query_map([], |r| r.get(3))
            .expect("reads the plan")
            .collect::<Result<_, _>>()
            .expect("plan rows");
        assert!(
            plan.iter()
                .any(|step| step.contains("USING INDEX scan_entry_by_block_starts")),
            "{plan:?}"
        );
        assert!(
            !plan
                .iter()
                .any(|step| step.split_whitespace().take(2).eq(["SCAN", "e"])),
            "{plan:?}"
        );
        assert!(
            !plan.iter().any(|step| step.contains("MATERIALIZE")),
            "{plan:?}"
        );
    }
}

/// A group standing alone finds its row by its files' paths on every derive,
/// so each probe must start from the members at the path. Asked of each
/// `work` row in turn it reads every work, with no early stop behind its
/// `ORDER BY`, and a derive reads the whole table once per file standing alone.
#[test]
fn a_held_works_path_probes_start_from_the_members_at_the_path() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (in_hub, in_any) = super::held_by_path_statements();
    for sql in [in_hub, in_any] {
        let mut stmt = conn
            .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
            .expect("plans");
        let asked = rusqlite::params![None::<i64>, "/r/a.cbz", None::<f64>, false, false, false];
        let plan: Vec<String> = stmt
            .query_map(asked, |r| r.get(3))
            .expect("reads the plan")
            .collect::<Result<_, _>>()
            .expect("plan rows");
        assert!(
            plan.iter().any(|step| step.starts_with("SEARCH member ")
                && step.contains("USING INDEX member_by_path (path=?)")),
            "{plan:?}"
        );
        assert!(
            !plan.iter().any(|step| step.starts_with("SCAN ")),
            "{plan:?}"
        );
    }
}

/// [`super::held_by_path_statements`]' two questions as they read asked of
/// each `work` row in turn, which is what the probes must go on answering.
fn path_probes_asked_of_each_work() -> [String; 2] {
    let held_first = super::HELD_FIRST;
    ["AND edition.key = work.hub", ""].map(|in_hub| {
        format!(
            "SELECT work.id, work.hub, work.content_key,
                    CASE WHEN work.chapter_entry = 1 THEN work.entry_libraries END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.between_order END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.between_extra END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.between_end END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.entry_libraries END
               FROM work
              WHERE (?4 OR work.series_id IS ?1 OR work.series_id IS NULL)
                AND work.volume IS ?3 AND (?5 OR work.chapter_entry = 0)
                AND (?6 OR work.between_volume IS NULL)
                AND EXISTS (SELECT 1 FROM edition
                              JOIN member ON member.edition_id = edition.id
                             WHERE edition.work_id = work.id {in_hub}
                               AND member.path = ?2)
              ORDER BY {held_first}, work.id"
        )
    })
}

/// Works of every kind the path probes tell apart, several holding
/// `/r/a.cbz`: two standing alone with it in their hub, the older held by no
/// directory; a volume-less work of a series with it outside its hub; a
/// chapter entry and a between-volume work with it in theirs. Two volumes of
/// two series share `/r/c.cbz`, and one work holds `/r/f.cbz` twice.
fn works_sharing_paths(conn: &Connection) {
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/r');
         INSERT INTO series (id, sort_title) VALUES (1, 'S'), (2, 'T');
         INSERT INTO work (id, content_key, slug, title, reading, hub, series_id, volume)
         VALUES (1, 'k1', 'w1', 'W1', 'rtl', 'raw', NULL, NULL),
                (2, 'k2', 'w2', 'W2', 'rtl', 'raw', NULL, NULL),
                (3, 'k3', 'w3', 'W3', 'rtl', 'en', 1, NULL),
                (4, 'k4', 'w4', 'W4', 'rtl', 'raw', 1, 1.0),
                (5, 'k5', 'w5', 'W5', 'rtl', 'raw', 2, 1.0),
                (8, 'k8', 'w8', 'W8', 'rtl', 'raw', NULL, NULL);
         INSERT INTO work (id, content_key, slug, title, reading, hub, series_id,
                           chapter_entry, entry_libraries)
         VALUES (6, 'k6', 'w6', 'W6', 'rtl', 'raw', 1, 1, '1');
         INSERT INTO work (id, content_key, slug, title, reading, hub, series_id,
                           between_volume, between_side, between_order, entry_libraries)
         VALUES (7, 'k7', 'w7', 'W7', 'rtl', 'raw', 1, 1.0, 1, 1.5, '1');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (10, 1, 'raw', 'Raw'), (20, 2, 'raw', 'Raw'), (21, 2, 'en', 'English'),
                (30, 3, 'en', 'English'), (31, 3, 'raw', 'Raw'), (40, 4, 'raw', 'Raw'),
                (50, 5, 'raw', 'Raw'), (60, 6, 'raw', 'Raw'), (70, 7, 'raw', 'Raw'),
                (80, 8, 'raw', 'Raw');
         INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (10, 0, '/r/a.cbz', 'a', 3, NULL),
                (20, 0, '/r/a.cbz', 'a', 3, 1), (21, 0, '/r/a.en.cbz', 'a-en', 3, 1),
                (30, 0, '/r/b.en.cbz', 'b-en', 3, 1),
                (31, 0, '/r/b.cbz', 'b', 3, 1), (31, 1, '/r/a.cbz', 'a', 3, 1),
                (40, 0, '/r/c.cbz', 'c', 3, 1), (50, 0, '/r/c.cbz', 'c', 3, 1),
                (60, 0, '/r/d/ch1.cbz', 'd', 3, 1), (60, 1, '/r/a.cbz', 'a', 3, 1),
                (70, 0, '/r/e.cbz', 'e', 3, 1), (70, 1, '/r/a.cbz', 'a', 3, 1),
                (80, 0, '/r/f.cbz', 'f', 3, 1), (80, 1, '/r/f.cbz', 'f', 3, 1);",
    )
    .expect("the works, their editions and their files");
}

/// Starting from the members at the path changes how the probes read and
/// nothing of what they answer: over every series, volume and kind of group a
/// probe is asked for, each returns the rows, whole and in the order, that
/// the same question returns asked of each `work` row.
#[test]
fn a_held_works_path_probes_read_the_rows_asking_each_work_reads() {
    type Rows = Vec<Vec<rusqlite::types::Value>>;
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    works_sharing_paths(&conn);
    let rows = |sql: &str, asked: &[&dyn rusqlite::ToSql]| -> Rows {
        let mut stmt = conn.prepare_cached(sql).expect("prepares");
        let width = stmt.column_count();
        stmt.query_map(asked, |row| (0..width).map(|at| row.get(at)).collect())
            .expect("asks")
            .collect::<Result<_, _>>()
            .expect("rows")
    };
    let ids = |rows: &Rows| -> Vec<rusqlite::types::Value> {
        rows.iter().map(|row| row[0].clone()).collect()
    };
    let (in_hub, in_any) = super::held_by_path_statements();
    let [each_in_hub, each_in_any] = path_probes_asked_of_each_work();
    let alone: [&dyn rusqlite::ToSql; 6] = [
        &None::<i64>,
        &"/r/a.cbz",
        &None::<f64>,
        &false,
        &false,
        &false,
    ];
    assert_eq!(
        ids(&rows(&in_hub, &alone)),
        [2.into(), 1.into()],
        "the row a directory holds first, then the older"
    );
    let in_a_series: [&dyn rusqlite::ToSql; 6] = [
        &Some(1_i64),
        &"/r/a.cbz",
        &None::<f64>,
        &false,
        &true,
        &true,
    ];
    assert_eq!(
        ids(&rows(&in_any, &in_a_series)),
        [2.into(), 3.into(), 6.into(), 7.into(), 1.into()],
        "every kind of row, a path outside its hub included"
    );

    let paths = [
        "/r/a.cbz",
        "/r/a.en.cbz",
        "/r/b.cbz",
        "/r/c.cbz",
        "/r/d/ch1.cbz",
        "/r/e.cbz",
        "/r/f.cbz",
        "/r/held-by-none.cbz",
    ];
    let mut found = 0;
    for series in [None, Some(1_i64), Some(2)] {
        for path in paths {
            for volume in [None, Some(1.0_f64), Some(2.0)] {
                for flags in 0..8_u8 {
                    let (any, entry, between) = (flags & 1 != 0, flags & 2 != 0, flags & 4 != 0);
                    let asked: [&dyn rusqlite::ToSql; 6] =
                        [&series, &path, &volume, &any, &entry, &between];
                    for (probe, each) in [(&in_hub, &each_in_hub), (&in_any, &each_in_any)] {
                        let read = rows(probe, &asked);
                        assert_eq!(
                            read,
                            rows(each, &asked),
                            "series {series:?}, `{path}`, volume {volume:?}, flags {flags:03b}"
                        );
                        found += read.len();
                    }
                }
            }
        }
    }
    assert!(found > 100, "the probes found rows to compare: {found}");
}
