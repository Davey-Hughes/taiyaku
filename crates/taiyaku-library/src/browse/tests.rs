use super::*;
use crate::finished::tests::comic_position;
use crate::scan::tests::{write_archive, write_pages};
use crate::{Library, Progress, derive, scan, state};

/// Two roots, one series, one volume in each — the shape spec C1 §5.1 is
/// designed around, and the only one where the filter can be seen working.
///
/// Both roots are directories of one library: a work gathers its editions
/// within a library, and a root of its own library would hold a work of its
/// own. **That library is numbered 70**, apart from the directories, so a
/// narrowing that read a library id as a directory id finds nothing rather
/// than the English directory that happens to share its number.
pub(crate) fn two_root_library() -> (
    Library,
    i64,
    i64,
    crate::tests::TempDir,
    crate::tests::TempDir,
) {
    let en = crate::tests::tempdir("browse-en");
    write_pages(&en.path().join("Series").join("Series - v01"), 2);
    let raw = crate::tests::tempdir("browse-raw");
    write_pages(&raw.path().join("Series").join("Series - v01"), 2);

    let library = Library::open_in_memory().expect("in-memory");
    let (en_id, raw_id) = {
        let conn = library.conn();
        conn.execute("INSERT INTO library (id, name) VALUES (70, 'Manga')", [])
            .expect("the library, numbered apart from its directories");
        let en_root =
            scan::add_root_in(&conn, en.path(), scan::InLibrary::Named("Manga")).expect("adds en");
        let raw_root = scan::add_root_in(&conn, raw.path(), scan::InLibrary::Named("Manga"))
            .expect("adds raw");
        // **Each root declares its own edition key**, or both default to
        // `raw` and derivation puts their copies of a volume under ONE edition — which
        // is correct behaviour and makes this fixture unable to show a filter
        // hiding one edition and keeping another.
        conn.execute(
            "UPDATE root SET edition_key = 'en' WHERE id = ?1",
            [en_root.id],
        )
        .expect("names the English root's edition");
        conn.execute(
            "UPDATE root SET edition_key = 'raw' WHERE id = ?1",
            [raw_root.id],
        )
        .expect("names the raw root's edition");
        let en_root = scan::roots(&conn)
            .expect("re-reads the roots")
            .into_iter()
            .find(|r| r.id == en_root.id)
            .expect("the English root");
        let raw_root = scan::roots(&conn)
            .expect("re-reads the roots")
            .into_iter()
            .find(|r| r.id == raw_root.id)
            .expect("the raw root");
        scan::scan_root(&conn, &en_root).expect("scans en");
        scan::scan_root(&conn, &raw_root).expect("scans raw");
        derive::derive(&conn).expect("derives");
        (en_root.id, raw_root.id)
    };
    (library, en_id, raw_id, en, raw)
}

#[test]
fn marked_work_lookup_can_allow_an_empty_series_but_still_requires_explicit_works() {
    let (library, ..) = two_root_library();
    let conn = library.conn();
    let (work, series): (i64, i64) = conn
        .query_row("SELECT id, series_id FROM work", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .unwrap();
    conn.execute("INSERT INTO series (sort_title) VALUES ('Empty')", [])
        .unwrap();
    let empty = conn.last_insert_rowid();
    let lookup = |works: &[i64], series: &[i64], require_series_match| {
        marked_works(
            &conn,
            &Access::Every,
            Scope::All,
            works,
            series,
            require_series_match,
        )
        .unwrap()
    };

    assert_eq!(lookup(&[work], &[empty], true), None);
    assert_eq!(
        lookup(&[work], &[empty], false)
            .unwrap()
            .into_keys()
            .collect::<Vec<_>>(),
        [work],
    );
    assert_eq!(
        lookup(&[], &[series, empty], false)
            .unwrap()
            .into_keys()
            .collect::<Vec<_>>(),
        [work],
    );
    assert_eq!(lookup(&[work + 1], &[series, empty], false), None);
}

/// Two libraries, scanned and derived.
///
/// - **Manga**: the English and raw directories of `two_root_library`, edition
///   keys `en` and `raw`, one series `Series` whose one work holds both
///   editions.
/// - **comics**: one directory holding a `Series` of its own (the same title, so
///   a second series row, and byte-identical pages, so a second work) and a
///   series `Other`. Its edition key is the default, `raw`.
///
/// Lower-case `comics` on purpose: listed by name (`COLLATE NOCASE`) it comes
/// first, by bytes or by id it comes second.
///
/// **The libraries are numbered 70 and 80**, apart from the directories, so a
/// query that read a library id as a directory id finds nothing rather than the
/// directory that happens to share its number.
struct TwoLibraries {
    library: Library,
    manga: i64,
    comics: i64,
    en_root: i64,
    raw_root: i64,
    comics_root: i64,
    _dirs: [crate::tests::TempDir; 3],
}

fn two_library_store() -> TwoLibraries {
    let en = crate::tests::tempdir("browse-lib-en");
    write_pages(&en.path().join("Series").join("Series - v01"), 2);
    let raw = crate::tests::tempdir("browse-lib-raw");
    write_pages(&raw.path().join("Series").join("Series - v01"), 2);
    let comics = crate::tests::tempdir("browse-lib-comics");
    write_pages(
        &comics
            .path()
            .join("Comics Series")
            .join("Comics Series - v01"),
        2,
    );
    write_pages(&comics.path().join("Other").join("Other - v01"), 3);

    let library = Library::open_in_memory().expect("in-memory");
    let (manga, comics_id, en_root, raw_root, comics_root) = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (id, name) VALUES (70, 'Manga'), (80, 'comics')",
            [],
        )
        .expect("two libraries, numbered apart from their directories");
        let en_root = scan::add_root_in(&conn, en.path(), scan::InLibrary::Named("Manga"))
            .expect("adds en")
            .id;
        let raw_root = scan::add_root_in(&conn, raw.path(), scan::InLibrary::Named("Manga"))
            .expect("adds raw")
            .id;
        let comics_root = scan::add_root_in(&conn, comics.path(), scan::InLibrary::Named("comics"))
            .expect("adds comics")
            .id;
        conn.execute(
            "UPDATE root SET edition_key = 'en' WHERE id = ?1",
            [en_root],
        )
        .expect("names the English directory's edition");
        conn.execute(
            "UPDATE root SET edition_key = 'raw' WHERE id = ?1",
            [raw_root],
        )
        .expect("names the raw directory's edition");
        // Re-read, so each directory is walked carrying the key just set.
        for root in scan::roots(&conn).expect("re-reads the roots") {
            scan::scan_root(&conn, &root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        let library_of = |root: i64| crate::test_support::library_of_root(&conn, root);
        (
            library_of(en_root),
            library_of(comics_root),
            en_root,
            raw_root,
            comics_root,
        )
    };
    TwoLibraries {
        library,
        manga,
        comics: comics_id,
        en_root,
        raw_root,
        comics_root,
        _dirs: [en, raw, comics],
    }
}

/// The ids of the series holding a member under a library's directories,
/// which is what narrowing to a library reads: one series can be in both.
fn series_of(library: &Library, library_id: i64) -> Vec<i64> {
    let conn = library.conn();
    let mut stmt = conn
        .prepare(
            "SELECT DISTINCT s.id FROM series s
               JOIN work w ON w.series_id = s.id JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id JOIN library_root r ON r.root_id = m.root_id
              WHERE r.library_id = ?1 ORDER BY s.id",
        )
        .expect("prepares");
    stmt.query_map([library_id], |r| r.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<Vec<i64>>>()
        .expect("reads")
}

/// An imported work — one with a `sidecar_path` and no series.
///
/// **The digest is derived from the title**, because `import::sidecar`
/// reconciles by `content_key` first: two works whose members share a sha256
/// are one work, and two calls to this helper with one constant digest would
/// produce a single row.
fn import_a_work(library: &Library, title: &str, path: &str) {
    let conn = library.conn();
    let digest: String = title
        .bytes()
        .map(|b| format!("{b:02x}"))
        .collect::<String>()
        .repeat(8);
    let json = format!(
        r#"{{"taiyaku":1,"work":{{"title":"{title}","reading":"rtl"}},
            "editions":{{"raw":{{"label":"raw","members":[
              {{"path":"raw/{title}.cbz","sha256":"{digest}","pages":2}}]}}}},
            "hub":"raw","alignments":[]}}"#
    );
    let doc = taiyaku_core::Sidecar::from_json(&json).expect("parses");
    crate::import::sidecar(&conn, &doc, std::path::Path::new(path)).expect("imports");
}

/// One root, one series, **two** volumes — the smallest fixture where
/// `unread == works` and `unread == works - 1` are different numbers.
///
/// `two_root_library` has a single volume, so every count it can produce is 1
/// or 0, and a test over it passes whether or not the progress join works.
fn two_volume_library() -> (Library, i64, crate::tests::TempDir) {
    let dir = crate::tests::tempdir("browse-two-volumes");
    write_pages(&dir.path().join("Series").join("Series - v01"), 2);
    write_pages(&dir.path().join("Series").join("Series - v02"), 2);

    let library = Library::open_in_memory().expect("in-memory");
    let root_id = {
        let conn = library.conn();
        let root = scan::add_root(&conn, dir.path()).expect("adds the root");
        scan::scan_root(&conn, &root).expect("scans");
        derive::derive(&conn).expect("derives");
        root.id
    };
    (library, root_id, dir)
}

/// The ids of this library's works, lowest volume first.
fn work_ids(library: &Library) -> Vec<i64> {
    let conn = library.conn();
    let mut stmt = conn
        .prepare("SELECT id FROM work ORDER BY volume, id")
        .expect("prepares");
    stmt.query_map([], |row| row.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<Vec<i64>>>()
        .expect("reads")
}

#[test]
fn access_every_sees_every_root() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let cards = series(&conn, &Access::Every, 1, None).expect("lists");
    assert_eq!(cards.len(), 1, "one series");
    assert_eq!(cards[0].editions, 2, "both editions are visible");
    assert_eq!(cards[0].works, 1, "one volume, held in two roots");
}

/// **`Only` with no directory sees nothing, at every public function**: the
/// access `account::access_for` reads for a grant whose library holds no
/// directory, which a clause left out would read as every library.
///
/// The fixture holds what each function could leak: a series whose work has
/// two editions, an alignment between them and a reader's open position, an
/// imported (unfiled) work, and a member gone from disk. Each function is
/// asked with `Every` first, so every empty answer below is the filter's and
/// not the fixture's.
#[test]
fn only_with_no_dir_sees_nothing() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    let scanned = work_ids(&library)[0];
    align(&library, scanned, "en", "raw");
    import_a_work(&library, "Imported", "/x/taiyaku.json");
    let conn = library.conn();
    conn.execute("DELETE FROM scan_entry WHERE root_id = ?1", [en_id])
        .expect("the en member has left the disk");
    state::put_progress(
        &conn,
        scanned,
        1,
        &Progress {
            edition: "en".into(),
            slot: 0,
        },
    )
    .expect("reader 1 is partway through the work");
    let series_id: i64 = conn
        .query_row("SELECT id FROM series", [], |row| row.get(0))
        .expect("the one series");
    let editions: Vec<i64> = conn
        .prepare("SELECT id FROM edition WHERE work_id = ?1")
        .expect("prepares")
        .query_map([scanned], |row| row.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads");
    let library_id: i64 = crate::test_support::library_of_root(&conn, en_id);
    let slug = "series-v01";

    let granted_nothing = Access::Only {
        roots: Vec::new(),
        libraries: Vec::new(),
    };
    for access in [Access::Every, granted_nothing] {
        let sees = access == Access::Every;
        let series = series(&conn, &access, 1, None).expect("lists series");
        assert_eq!(!series.is_empty(), sees, "series, {access:?}");
        let unfiled = unfiled(&conn, &access, 1, None).expect("lists unfiled");
        assert_eq!(!unfiled.is_empty(), sees, "unfiled, {access:?}");
        let hits = search(&conn, &access, 1, "Series", None).expect("searches");
        assert_eq!(!hits.series.is_empty(), sees, "search, {access:?}");
        let home = home(&conn, &access, 1, None).expect("reads home");
        assert_eq!(!home.added.is_empty(), sees, "home's added, {access:?}");
        assert_eq!(
            !home.continuing.is_empty(),
            sees,
            "home's continuing, {access:?}"
        );
        assert!(home.read.is_empty(), "nothing is finished");
        let one = one_series(&conn, &access, 1, series_id, None).expect("reads the series");
        assert_eq!(one.is_some(), sees, "one_series, {access:?}");
        let detail = work(&conn, &access, 1, slug).expect("reads the work");
        assert_eq!(detail.is_some(), sees, "work, {access:?}");
        let cover = cover_work(&conn, &access, series_id).expect("reads the cover");
        assert_eq!(cover.is_some(), sees, "cover_work, {access:?}");
        let scope = library_scope(&conn, &access, library_id).expect("reads the scope");
        assert_eq!(scope.is_some(), sees, "library_scope, {access:?}");
        let visible = sees_edition(&conn, &access, slug, "en");
        assert_eq!(visible, sees, "visible_members, {access:?}");
        let all = visible_editions(&conn, &access).expect("lists editions");
        assert_eq!(!all.is_empty(), sees, "visible_editions, {access:?}");
        let missing = missing_by_edition(&conn, &access, &editions).expect("counts");
        assert_eq!(!missing.is_empty(), sees, "missing_by_edition, {access:?}");
        let libraries = status(&conn, &access).expect("lists libraries").libraries;
        assert_eq!(!libraries.is_empty(), sees, "status, {access:?}");
        // Every public path reaches the pair only through rows the edition
        // clause already admitted, so the pair's own reading of this access
        // is asked of the one function that reads it alone.
        let pairs = alignments_of(&conn, &access, scanned).expect("lists pairs");
        assert_eq!(!pairs.is_empty(), sees, "alignments_of, {access:?}");
    }
}

#[test]
fn a_grant_hides_the_editions_it_does_not_name_and_keeps_the_work() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let cards = series(&conn, &Access::roots(vec![en_id]), 1, None).expect("lists");
    assert_eq!(cards.len(), 1, "the work is still listed");
    assert_eq!(cards[0].editions, 1, "only the granted root's edition");
    assert_eq!(cards[0].works, 1, "the count is computed after the filter");
}

/// An imported work is **`unfiled`, not a series of its own** — `import.rs`
/// never writes `series_id`, so no series row is created and `series()`
/// returns one either way. Spec C1 §5.4.
///
/// **NULL excludes itself**, which is what lets it need no special case: an
/// imported member has `root_id` NULL, so a restricted account does not see
/// it, and an unrestricted one does.
#[test]
fn an_imported_work_is_unfiled_rather_than_a_series_of_its_own() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    import_a_work(&library, "Imported", "/x/taiyaku.json");

    let conn = library.conn();
    assert_eq!(
        series(&conn, &Access::Every, 1, None).expect("lists").len(),
        1,
        "an import creates no series, so the grid still holds one"
    );
    assert_eq!(
        unfiled(&conn, &Access::Every, 1, None)
            .expect("lists")
            .len(),
        1,
        "unrestricted sees the imported work in the unfiled bucket"
    );
    assert!(
        unfiled(&conn, &Access::roots(vec![en_id]), 1, None)
            .expect("lists")
            .is_empty(),
        "a restricted account sees no work that sits under no root"
    );
}

/// A work in no series answers the `Unread` chip itself, as a series answers
/// it through `SeriesCard::unread`: no position for **this** reader, so one
/// reader's position leaves the work unread for another.
#[test]
fn a_work_in_no_series_is_unread_until_its_reader_has_a_position() {
    let (library, _en_id, _raw_id, _en, _raw) = two_root_library();
    import_a_work(&library, "Imported", "/x/taiyaku.json");
    let conn = library.conn();
    let unread_for = |user_id: i64| -> Vec<bool> {
        unfiled(&conn, &Access::Every, user_id, None)
            .expect("lists unfiled")
            .iter()
            .map(|w| w.unread)
            .collect()
    };
    assert_eq!(unread_for(1), [true], "no reader has a position yet");

    let work_id = unfiled(&conn, &Access::Every, 1, None).expect("lists unfiled")[0].id;
    state::put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: "raw".into(),
            slot: 0,
        },
    )
    .expect("reader 1 opens the work");
    assert_eq!(unread_for(1), [false], "reader 1 has started it");
    assert_eq!(unread_for(2), [true], "reader 2 has not");
}

/// A position in an edition the grant hides still marks the work read, as
/// it marks its series read: a work's `unread` and `SeriesCard::unread` both
/// ask for a position in **any** edition, so the Unread chip judges a book and
/// a series alike under every grant.
#[test]
fn a_position_in_an_edition_the_grant_hides_still_marks_the_work_read() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    // `work_ids` before `library.conn()` — see the comment in
    // `one_position_leaves_the_rest_of_the_series_unread`.
    let ids = work_ids(&library);
    let conn = library.conn();
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, '2026-12-04T00:00:00Z')",
        [ids[0]],
    )
    .expect("a position in the raw edition");
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("the series");

    let (card, works) = one_series(&conn, &Access::roots(vec![en_id]), 1, series_id, None)
        .expect("reads")
        .expect("visible through the English root");
    let work = works.first().expect("the series' one work");
    assert_eq!(
        work.editions
            .iter()
            .map(|e| e.key.as_str())
            .collect::<Vec<_>>(),
        ["en"],
        "the fixture tells: the grant hides the edition the position is in"
    );
    assert_eq!(
        card.unread, 0,
        "the series counts the hidden edition's position"
    );
    assert!(!work.unread, "and so does its work");
}

/// O64. Contrast `an_imported_work_is_unfiled_rather_than_a_series_of_its_own`
/// directly above: a member genuinely new to the document has no held row and
/// correctly gets `root_id` NULL, but a member `two_root_library`'s own scan
/// already stamped is not new — a `library import` over the same work (the
/// route a hand-corrected `taiyaku.json` reimport opens) must not blank it.
///
/// A blanked `root_id` would make `browse.rs`'s `IN (…)` filter exclude the
/// member by SQL's own rules, so the work would vanish from a root-restricted
/// grant that could see it before the reimport.
#[test]
fn a_reimport_over_a_scanned_work_keeps_its_roots_grant() {
    let (library, en_id, raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let (work_id, slug): (i64, String) = conn
        .query_row("SELECT id, slug FROM work LIMIT 1", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("reads the work the scan derived");

    // The baseline this test's failure would otherwise be mistaken for: both
    // roots see the work before any reimport touches it.
    assert!(
        work(&conn, &Access::roots(vec![en_id]), 1, &slug)
            .expect("reads")
            .is_some(),
        "the en root sees the work before the reimport"
    );
    assert!(
        work(&conn, &Access::roots(vec![raw_id]), 1, &slug)
            .expect("reads")
            .is_some(),
        "the raw root sees the work before the reimport"
    );

    // A `library import` over the very document this work already is —
    // exactly the route `taiyaku library import` opens when re-importing a
    // hand-corrected `taiyaku.json`. Reconciling by `content_key`, this lands
    // on the same row rather than minting a second work.
    let doc = crate::project::sidecar(&conn, work_id).expect("projects the current document");
    crate::import::sidecar(&conn, &doc, std::path::Path::new("/x/taiyaku.json"))
        .expect("reimports");

    assert!(
        work(&conn, &Access::roots(vec![en_id]), 1, &slug)
            .expect("reads")
            .is_some(),
        "the en root's grant must still see a work its own scan stamped"
    );
    assert!(
        work(&conn, &Access::roots(vec![raw_id]), 1, &slug)
            .expect("reads")
            .is_some(),
        "the raw root's grant must still see a work its own scan stamped"
    );
}

#[test]
fn a_work_is_found_by_slug_within_the_grant() {
    let (library, en_id, raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let slug: String = conn
        .query_row("SELECT slug FROM work LIMIT 1", [], |row| row.get(0))
        .expect("reads a slug");
    assert!(
        work(&conn, &Access::Every, 1, &slug)
            .expect("reads")
            .is_some()
    );
    assert!(
        work(&conn, &Access::roots(vec![en_id]), 1, &slug)
            .expect("reads")
            .is_some()
    );
    assert!(
        work(&conn, &Access::roots(vec![raw_id]), 1, &slug)
            .expect("reads")
            .is_some()
    );
}

/// A work whose every edition sits outside the grant is `None`, which is the
/// same answer as one that does not exist.
#[test]
fn a_work_entirely_outside_the_grant_is_none() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    import_a_work(&library, "Imported", "/x/taiyaku.json");
    let conn = library.conn();
    let slug: String = conn
        .query_row("SELECT slug FROM work WHERE series_id IS NULL", [], |row| {
            row.get(0)
        })
        .expect("reads the imported slug");
    assert!(
        work(&conn, &Access::Every, 1, &slug)
            .expect("reads")
            .is_some()
    );
    assert!(
        work(&conn, &Access::roots(vec![en_id]), 1, &slug)
            .expect("reads")
            .is_none(),
        "a restricted account cannot reach a work under no root"
    );
}

/// A filed work names its series as the grid shows it. The series is numbered
/// 41, apart from the work, and holds a first-written alias before its primary
/// title beside a `sort_title` that is neither, so the work's own id or a title
/// read by any other rule answers something else.
#[test]
fn a_filed_work_carries_its_series_id_and_display_title() {
    let (library, _en_id, _raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let (work_id, slug): (i64, String) = conn
        .query_row("SELECT id, slug FROM work LIMIT 1", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("reads the work the scan derived");
    assert_ne!(
        work_id, 41,
        "the series must be numbered apart from the work"
    );
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (41, 'Scanned Name');
         INSERT INTO series_title (series_id, title, kind, is_primary)
              VALUES (41, 'First Written', 'alt', 0), (41, 'Shown Title', 'english', 1);",
    )
    .expect("a series titled three ways");
    conn.execute("UPDATE work SET series_id = 41 WHERE id = ?1", [work_id])
        .expect("files the work under it");

    let detail = work(&conn, &Access::Every, 1, &slug)
        .expect("reads")
        .expect("the work is visible");
    let series = detail.series.expect("a filed work names its series");
    assert_eq!(series.id, 41, "the series' id, not the work's");
    assert_eq!(
        series.title, "Shown Title",
        "the primary title the grid shows"
    );
}

/// An imported work is filed in no series, so it has no series page to name
/// (spec C1 §5.4). The library beside it holds a series, so a read that did
/// not ask which series this work is in would find one.
#[test]
fn an_unfiled_work_carries_no_series() {
    let (library, _en_id, _raw_id, _en, _raw) = two_root_library();
    import_a_work(&library, "Imported", "/x/taiyaku.json");
    let conn = library.conn();
    let slug: String = conn
        .query_row("SELECT slug FROM work WHERE series_id IS NULL", [], |row| {
            row.get(0)
        })
        .expect("reads the imported slug");

    let detail = work(&conn, &Access::Every, 1, &slug)
        .expect("reads")
        .expect("the work is visible");
    assert_eq!(detail.series, None);
}

/// Series and unfiled works are listed with a digit run read as its number,
/// so `2` comes before `10` (O724). As text, `NOCASE` puts `10` first.
///
/// Each `10` is written before its `2`, so it has the lower id, and neither
/// the order of ids nor the order of bytes is the answer. Search keeps the
/// first [`LIST_CAP`] series in this order, so its hits are pinned too.
#[test]
fn series_and_unfiled_works_list_by_the_numbers_in_their_titles() {
    let library = Library::open_in_memory().expect("in-memory");
    for (title, path) in [
        ("Filed ten", "/filed-ten/taiyaku.json"),
        ("Filed two", "/filed-two/taiyaku.json"),
        ("Vol 10", "/vol-10/taiyaku.json"),
        ("Vol 2", "/vol-2/taiyaku.json"),
    ] {
        import_a_work(&library, title, path);
    }
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (61, 'Scanned ten'), (62, 'Scanned two');
         INSERT INTO series_title (series_id, title, kind, is_primary)
              VALUES (61, 'Saga 10', 'english', 1), (62, 'Saga 2', 'english', 1);
         UPDATE work SET series_id = 61 WHERE title = 'Filed ten';
         UPDATE work SET series_id = 62 WHERE title = 'Filed two';",
    )
    .expect("files two of the works under two series");

    assert_eq!(
        titles(series(&conn, &Access::Every, 1, None).expect("lists the series")),
        ["Saga 2", "Saga 10"],
        "the series grid"
    );
    let hits = search(&conn, &Access::Every, 1, "Saga", None).expect("searches");
    assert_eq!(
        titles(hits.series),
        ["Saga 2", "Saga 10"],
        "search's series"
    );
    let unfiled: Vec<String> = unfiled(&conn, &Access::Every, 1, None)
        .expect("lists the unfiled works")
        .into_iter()
        .map(|w| w.title)
        .collect();
    assert_eq!(unfiled, ["Vol 2", "Vol 10"], "the works in no series");
    let hits = search(&conn, &Access::Every, 1, "Vol", None).expect("searches");
    let unfiled_hits: Vec<String> = hits.unfiled.into_iter().map(|w| w.title).collect();
    assert_eq!(
        unfiled_hits,
        ["Vol 2", "Vol 10"],
        "search's works in no series"
    );
}

#[test]
fn dotted_titles_sort_by_separate_digit_runs_in_every_search_hit() {
    let library = Library::open_in_memory().expect("in-memory");
    let earlier: Vec<_> = (1..=19).map(|n| format!("Vol 0 Part {n}")).collect();
    let dotted = ["Vol 1.10", "Vol 1.5"];
    for (index, title) in dotted
        .into_iter()
        .chain(earlier.iter().rev().map(String::as_str))
        .enumerate()
    {
        import_a_work(&library, title, &format!("/unfiled-{index}/taiyaku.json"));
        let filed = format!("Filed {title}");
        import_a_work(&library, &filed, &format!("/filed-{index}/taiyaku.json"));
        let conn = library.conn();
        conn.execute("INSERT INTO series (sort_title) VALUES (?1)", [title])
            .expect("creates a series");
        conn.execute(
            "UPDATE work SET series_id = last_insert_rowid() WHERE title = ?1",
            [&filed],
        )
        .expect("files a work in the series");
    }

    let conn = library.conn();
    let grid_series = titles(series(&conn, &Access::Every, 1, None).expect("lists the series"));
    let grid_unfiled: Vec<_> = unfiled(&conn, &Access::Every, 1, None)
        .expect("lists the unfiled works")
        .into_iter()
        .map(|w| w.title)
        .collect();
    STATEMENTS.with(|count| count.set(0));
    let one = search(&conn, &Access::Every, 1, "Vol 1.5", None).expect("searches");
    let one_cost = STATEMENTS.with(|count| count.replace(0));
    assert_eq!((one.series.len(), one.unfiled.len()), (1, 1));
    let hits = search(&conn, &Access::Every, 1, "Vol", None).expect("searches");
    assert_eq!(STATEMENTS.with(std::cell::Cell::get), one_cost);
    let hit_series = titles(hits.series);
    let hit_unfiled: Vec<_> = hits.unfiled.into_iter().map(|w| w.title).collect();

    for list in [&grid_series, &grid_unfiled, &hit_series, &hit_unfiled] {
        assert_eq!(list.len(), 21);
        assert_eq!(list.get(..19), Some(earlier.as_slice()));
        assert_eq!(&list[19..], ["Vol 1.5", "Vol 1.10"]);
    }
    assert_eq!(
        home(&conn, &Access::Every, 1, None)
            .expect("home")
            .added
            .len(),
        20
    );
}

#[test]
fn search_ranks_the_shared_contract_vectors() {
    #[derive(serde::Deserialize)]
    struct Contract {
        ranking: Vec<Vector>,
    }
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Vector {
        name: String,
        query: String,
        candidates: Vec<Candidate>,
        expected_order: Vec<String>,
    }
    #[derive(serde::Deserialize)]
    struct Candidate {
        id: String,
        title: String,
        #[serde(default)]
        kind: Option<String>,
        #[serde(default)]
        aliases: Vec<String>,
        #[serde(default)]
        volumes: Vec<String>,
        #[serde(default)]
        authors: Vec<String>,
    }

    let contract: Contract = serde_json::from_str(include_str!(
        "../../../../docs/contracts/library-search-ranking.json"
    ))
    .expect("reads shared search ranking contract");

    for vector in contract.ranking {
        let library = Library::open_in_memory().expect("in-memory");
        let conn = library.conn();
        conn.execute("INSERT INTO root (id, path) VALUES (1, '/lib')", [])
            .expect("adds root");
        let mut series_ids = std::collections::HashMap::new();
        let mut unfiled_slugs = std::collections::HashMap::new();
        let mut next_work_id = 1_i64;
        let mut next_edition_id = 1_i64;
        let mut next_member_id = 1_i64;
        let mut next_series_id = 1_i64;

        let mut add_member = |edition_id: i64, author: Option<&str>| {
            let member_id = next_member_id;
            next_member_id += 1;
            let rel_path = format!("m-{member_id}.cbz");
            let full_path = format!("/lib/{rel_path}");
            let sha = format!("sha-{member_id}");
            conn.execute(
                "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
                 VALUES (?1, ?2, ?3, ?4, ?5, 2, 1)",
                rusqlite::params![member_id, edition_id, member_id, full_path, sha],
            )
            .expect("inserts member");
            conn.execute(
                "INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime, sha256, pages, author)
                 VALUES (1, ?1, 'file', 10, 0, ?2, 2, ?3)",
                rusqlite::params![rel_path, sha, author],
            )
            .expect("inserts scan_entry");
        };

        for candidate in &vector.candidates {
            let is_unfiled = candidate.kind.as_deref() == Some("unfiled");
            if is_unfiled {
                let work_id = next_work_id;
                next_work_id += 1;
                let edition_id = next_edition_id;
                next_edition_id += 1;
                let slug = format!("u-{work_id}");
                conn.execute(
                    "INSERT INTO work (id, content_key, slug, title, reading, hub)
                     VALUES (?1, ?2, ?3, ?4, 'ltr', 'raw')",
                    rusqlite::params![work_id, format!("ck-{work_id}"), slug, candidate.title],
                )
                .expect("inserts unfiled work");
                conn.execute(
                    "INSERT INTO edition (id, work_id, key, label)
                     VALUES (?1, ?2, 'raw', 'raw')",
                    rusqlite::params![edition_id, work_id],
                )
                .expect("inserts unfiled edition");
                if candidate.authors.is_empty() {
                    add_member(edition_id, None);
                } else {
                    for author in &candidate.authors {
                        add_member(edition_id, Some(author.as_str()));
                    }
                }
                unfiled_slugs.insert(slug, candidate.id.clone());
            } else {
                let series_id = next_series_id;
                next_series_id += 1;
                conn.execute(
                    "INSERT INTO series (id, sort_title) VALUES (?1, ?2)",
                    rusqlite::params![series_id, format!("zzz{series_id}")],
                )
                .expect("inserts series");
                conn.execute(
                    "INSERT INTO series_title (series_id, title, kind, is_primary)
                     VALUES (?1, ?2, 'english', 1)",
                    rusqlite::params![series_id, candidate.title],
                )
                .expect("inserts primary title");
                for alias in &candidate.aliases {
                    conn.execute(
                        "INSERT INTO series_title (series_id, title, kind, is_primary)
                         VALUES (?1, ?2, 'alt', 0)",
                        rusqlite::params![series_id, alias],
                    )
                    .expect("inserts alias title");
                }
                let vol_titles: Vec<String> = if candidate.volumes.is_empty() {
                    vec![format!("zzz{series_id}")]
                } else {
                    candidate.volumes.clone()
                };
                let mut first_edition_id = None;
                for vol_title in &vol_titles {
                    let work_id = next_work_id;
                    next_work_id += 1;
                    let edition_id = next_edition_id;
                    next_edition_id += 1;
                    conn.execute(
                        "INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
                         VALUES (?1, ?2, ?3, ?4, ?5, 'ltr', 'raw')",
                        rusqlite::params![
                            work_id,
                            series_id,
                            format!("ck-{work_id}"),
                            format!("w-{work_id}"),
                            vol_title
                        ],
                    )
                    .expect("inserts filed work");
                    conn.execute(
                        "INSERT INTO edition (id, work_id, key, label)
                         VALUES (?1, ?2, 'raw', 'raw')",
                        rusqlite::params![edition_id, work_id],
                    )
                    .expect("inserts filed edition");
                    if first_edition_id.is_none() {
                        first_edition_id = Some(edition_id);
                    }
                    add_member(edition_id, None);
                }
                let author_edition = first_edition_id.expect("at least one edition");
                for author in &candidate.authors {
                    add_member(author_edition, Some(author.as_str()));
                }
                series_ids.insert(series_id, candidate.id.clone());
            }
        }

        let hits = search(&conn, &Access::Every, 1, &vector.query, None).expect("searches");
        let got_order: Vec<&str> = hits
            .order
            .iter()
            .map(|item| match item {
                SearchHitRef::Series(id) => series_ids[id].as_str(),
                SearchHitRef::Unfiled(slug) => unfiled_slugs[slug].as_str(),
            })
            .collect();
        let expected: Vec<&str> = vector.expected_order.iter().map(String::as_str).collect();
        assert_eq!(got_order, expected, "vector {}", vector.name);

        let series_in_order: Vec<&str> = hits
            .order
            .iter()
            .filter_map(|item| match item {
                SearchHitRef::Series(id) => Some(series_ids[id].as_str()),
                SearchHitRef::Unfiled(_) => None,
            })
            .collect();
        let series_vec: Vec<&str> = hits
            .series
            .iter()
            .map(|card| series_ids[&card.id].as_str())
            .collect();
        assert_eq!(
            series_vec, series_in_order,
            "series relative order for {}",
            vector.name
        );

        let unfiled_in_order: Vec<&str> = hits
            .order
            .iter()
            .filter_map(|item| match item {
                SearchHitRef::Series(_) => None,
                SearchHitRef::Unfiled(slug) => Some(unfiled_slugs[slug].as_str()),
            })
            .collect();
        let unfiled_vec: Vec<&str> = hits
            .unfiled
            .iter()
            .map(|card| unfiled_slugs[&card.slug].as_str())
            .collect();
        assert_eq!(
            unfiled_vec, unfiled_in_order,
            "unfiled relative order for {}",
            vector.name
        );
    }
}

#[test]
fn search_keeps_best_rank_across_multiple_rows_for_one_series() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute("INSERT INTO root (id, path) VALUES (1, '/lib')", [])
        .expect("adds root");
    let seed = |id: i64, primary: &str, alias: &str, vol: &str, author: &str| {
        conn.execute(
            "INSERT INTO series (id, sort_title) VALUES (?1, 'zzz')",
            [id],
        )
        .expect("series");
        // Insert alias before primary so row arrival order puts the weaker title first.
        conn.execute(
            "INSERT INTO series_title (series_id, title, kind, is_primary)
             VALUES (?1, ?2, 'alt', 0)",
            rusqlite::params![id, alias],
        )
        .expect("alias");
        conn.execute(
            "INSERT INTO series_title (series_id, title, kind, is_primary)
             VALUES (?1, ?2, 'english', 1)",
            rusqlite::params![id, primary],
        )
        .expect("primary");
        conn.execute(
            "INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
             VALUES (?1, ?1, ?2, ?3, ?4, 'ltr', 'raw')",
            rusqlite::params![id, format!("ck-{id}"), format!("w-{id}"), vol],
        )
        .expect("work");
        conn.execute(
            "INSERT INTO edition (id, work_id, key, label) VALUES (?1, ?1, 'raw', 'raw')",
            [id],
        )
        .expect("edition");
        let rel = format!("s-{id}.cbz");
        conn.execute(
            "INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
             VALUES (?1, ?1, 0, ?2, ?3, 2, 1)",
            rusqlite::params![id, format!("/lib/{rel}"), format!("sha-{id}")],
        )
        .expect("member");
        conn.execute(
            "INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime, sha256, pages, author)
             VALUES (1, ?1, 'file', 10, 0, ?2, 2, ?3)",
            rusqlite::params![rel, format!("sha-{id}"), author],
        )
        .expect("scan_entry");
    };

    seed(4, "Kino - Shiori", "Foo O - Shi", "Hoshi", "Oshi no Ko");
    seed(3, "Kino - Shiori", "Foo O - Shi", "Oshi no Ko", "Hoshi");
    seed(
        2,
        "Kino - Shiori",
        "Oshi no Ko",
        "Kino - Shiori",
        "Kino - Shiori",
    );
    seed(
        1,
        "Oshi no Ko",
        "Kino - Shiori",
        "Kino - Shiori",
        "Kino - Shiori",
    );

    let hits = search(&conn, &Access::Every, 1, "oshi", None).expect("searches");
    let got: Vec<i64> = hits.series.iter().map(|s| s.id).collect();
    assert_eq!(got, [1, 2, 3, 4]);
    assert_eq!(
        hits.order,
        [1, 2, 3, 4]
            .into_iter()
            .map(SearchHitRef::Series)
            .collect::<Vec<_>>()
    );
}

#[test]
fn search_rank_ignores_metadata_outside_the_callers_grant() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/visible'), (2, '/hidden');
         INSERT INTO series (id, sort_title) VALUES (1, 'Alpha'), (2, 'Hoshi');
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
           VALUES (10, 1, 'ck-10', 'w-10', 'Kino - Shiori', 'ltr', 'raw'),
                  (11, 1, 'ck-11', 'w-11', 'Oshi', 'ltr', 'raw'),
                  (20, 2, 'ck-20', 'w-20', 'ZZZ', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
           VALUES (10, 10, 'raw', 'raw'),
                  (11, 11, 'raw', 'raw'),
                  (12, 10, 'alt', 'alt'),
                  (20, 20, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
           VALUES (10, 10, 0, '/visible/a.cbz', 'sha-10', 2, 1),
                  (11, 11, 0, '/hidden/b.cbz', 'sha-11', 2, 2),
                  (12, 12, 0, '/hidden/a-alt.cbz', 'sha-12', 2, 2),
                  (20, 20, 0, '/visible/c.cbz', 'sha-20', 2, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime, sha256, pages, author)
           VALUES (1, 'a.cbz', 'file', 10, 0, 'sha-10', 2, NULL),
                  (2, 'b.cbz', 'file', 10, 0, 'sha-11', 2, 'Oshi'),
                  (2, 'a-alt.cbz', 'file', 10, 0, 'sha-12', 2, 'Oshi'),
                  (1, 'c.cbz', 'file', 10, 0, 'sha-20', 2, NULL);",
    )
    .expect("seeds two-root ranking fixture");

    let all = search(&conn, &Access::Every, 1, "oshi", None).expect("searches all");
    assert_eq!(titles(all.series), ["Alpha", "Hoshi"]);

    let visible =
        search(&conn, &Access::roots(vec![1]), 1, "oshi", None).expect("searches visible");
    assert_eq!(titles(visible.series), ["Hoshi", "Alpha"]);
    assert_eq!(
        visible.order,
        [SearchHitRef::Series(2), SearchHitRef::Series(1)]
    );
}

#[test]
fn search_uses_primary_title_fallback_rule_for_field_priority() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/lib');
         INSERT INTO series (id, sort_title) VALUES (1, 'Fallback 1'), (2, 'Fallback 2');
         INSERT INTO series_title (series_id, title, kind, is_primary)
           VALUES (1, 'Oshi A', 'alt', 0),
                  (1, 'Oshi B', 'alt', 0),
                  (2, 'Oshi B', 'alt', 0),
                  (2, 'Oshi A', 'alt', 0);
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
           VALUES (1, 1, 'ck-1', 'w-1', 'ZZZ', 'ltr', 'raw'),
                  (2, 2, 'ck-2', 'w-2', 'ZZZ', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
           VALUES (1, 1, 'raw', 'raw'),
                  (2, 2, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
           VALUES (1, 1, 0, '/lib/1.cbz', 'sha-1', 2, 1),
                  (2, 2, 0, '/lib/2.cbz', 'sha-2', 2, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime, sha256, pages)
           VALUES (1, '1.cbz', 'file', 10, 0, 'sha-1', 2),
                  (1, '2.cbz', 'file', 10, 0, 'sha-2', 2);",
    )
    .expect("seeds fallback primary-title fixture");

    let hits_a = search(&conn, &Access::Every, 1, "Oshi A", None).expect("searches Oshi A");
    assert_eq!(titles(hits_a.series), ["Oshi A", "Oshi B"]);
    assert_eq!(
        hits_a.order,
        [SearchHitRef::Series(1), SearchHitRef::Series(2)]
    );

    let hits_b = search(&conn, &Access::Every, 1, "Oshi B", None).expect("searches Oshi B");
    assert_eq!(titles(hits_b.series), ["Oshi B", "Oshi A"]);
    assert_eq!(
        hits_b.order,
        [SearchHitRef::Series(2), SearchHitRef::Series(1)]
    );
}

#[test]
fn search_matches_the_shared_multilingual_vectors() {
    #[derive(serde::Deserialize)]
    struct Vector {
        title: String,
        query: String,
        matches: bool,
    }
    let vectors: Vec<Vector> = serde_json::from_str(include_str!(
        "../../../../docs/contracts/library-search.json"
    ))
    .expect("reads shared search contract");
    let library = Library::open_in_memory().expect("in-memory");
    import_a_work(&library, "Unfiled", "/unfiled/taiyaku.json");
    import_a_work(&library, "Filed", "/filed/taiyaku.json");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Fallback');
         UPDATE work SET series_id = 1 WHERE title = 'Filed';",
    )
    .expect("files one work");

    for Vector {
        title,
        query,
        matches,
    } in vectors
    {
        conn.execute(
            "UPDATE work SET title = ? WHERE series_id IS NULL",
            [&title],
        )
        .expect("sets the standalone title");
        conn.execute("UPDATE series SET sort_title = ?", [&title])
            .expect("sets the series' fallback display title");
        let hits = search(&conn, &Access::Every, 1, &query, None).expect("searches");
        assert_eq!(
            (hits.series.len(), hits.unfiled.len()),
            (usize::from(matches), usize::from(matches)),
            "{query:?} against {title:?}"
        );
    }
}

#[test]
fn search_matches_normalized_aliases_and_display_titles() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let series = the_series(&conn);
    conn.execute(
        "INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (?, '[Oshi no Ko]', 'english', 0), (?, 'ｶﾞﾗｽの森', 'native', 1)",
        [series, series],
    )
    .expect("adds titles");
    for query in ["oshinoko", "ガラス"] {
        let hits = search(&conn, &Access::Every, 1, query, None).expect("searches");
        assert_eq!(titles(hits.series), ["ｶﾞﾗｽの森"], "{query}");
    }
}

#[test]
fn search_does_not_match_unvoiced_kana_against_nfd_voiced_titles() {
    let library = Library::open_in_memory().expect("in-memory");
    import_a_work(&library, "カ\u{3099}ラスの森", "/unfiled/taiyaku.json");
    import_a_work(&library, "Filed", "/filed/taiyaku.json");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Fallback');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'アサカ\u{3099}オ', 'native', 1);
         UPDATE work SET series_id = 1 WHERE title = 'Filed';",
    )
    .expect("files one work with an NFD series title");

    for query in ["カ", "アサカ"] {
        let hits = search(&conn, &Access::Every, 1, query, None).expect("searches");
        assert!(
            hits.series.is_empty() && hits.unfiled.is_empty(),
            "{query:?} must not match an NFD voiced kana title"
        );
    }
    let unfiled = search(&conn, &Access::Every, 1, "ガラス", None).expect("searches");
    assert_eq!(unfiled.unfiled.len(), 1);
    let series = search(&conn, &Access::Every, 1, "アサガオ", None).expect("searches");
    assert_eq!(series.series.len(), 1);
}

#[test]
fn search_ignores_sort_title_when_series_title_exists() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let series = the_series(&conn);
    conn.execute(
        "UPDATE series SET sort_title = 'LegacySortOnly' WHERE id = ?",
        [series],
    )
    .expect("sets a distinct sort_title");

    let stale = search(&conn, &Access::Every, 1, "LegacySortOnly", None).expect("searches");
    assert!(
        stale.series.is_empty(),
        "sort_title is only a fallback when a series has no series_title rows"
    );
}

#[test]
fn search_finds_a_series_by_its_title() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let hits = search(&conn, &Access::Every, 1, "Series", None).expect("searches");
    assert_eq!(hits.series.len(), 1);
    assert!(hits.unfiled.is_empty());
}

/// Search reads **both** FTS indexes, so a work is findable by its own title
/// even when it belongs to no series — spec C1 §5.4.
#[test]
fn search_finds_an_unfiled_work_by_its_own_title() {
    let (library, _, _, _en, _raw) = two_root_library();
    import_a_work(&library, "Hanayome", "/x/taiyaku.json");
    let conn = library.conn();
    let hits = search(&conn, &Access::Every, 1, "Hanayome", None).expect("searches");
    assert!(hits.series.is_empty(), "no series is named Hanayome");
    assert_eq!(hits.unfiled.len(), 1, "the work itself is the hit");
    assert_eq!(hits.unfiled[0].title, "Hanayome");
}

#[test]
fn an_empty_query_searches_for_nothing_rather_than_everything() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let hits = search(&conn, &Access::Every, 1, "   ", None).expect("searches");
    assert!(hits.series.is_empty() && hits.unfiled.is_empty());
}

/// The cover falls back to the lowest-volume work while `cover_work_id` is
/// NULL, which it is for every series in every library — spec C1 §5.2.
#[test]
fn the_cover_falls_back_to_the_lowest_volume_when_none_is_set() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("reads the series");
    assert!(
        cover_work(&conn, &Access::Every, series_id)
            .expect("reads")
            .is_some()
    );
}

/// A hand-set cover is honoured.
#[test]
fn a_hand_set_cover_wins_over_the_fallback() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let (series_id, work_id): (i64, i64) = conn
        .query_row(
            "SELECT s.id, w.id FROM series s JOIN work w ON w.series_id = s.id LIMIT 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("reads");
    conn.execute(
        "UPDATE series SET cover_work_id = ?1 WHERE id = ?2",
        [work_id, series_id],
    )
    .expect("sets a cover");
    assert_eq!(
        cover_work(&conn, &Access::Every, series_id)
            .expect("reads")
            .expect("a cover")
            .work_id,
        work_id
    );
}

/// `home` orders `continuing` by when each work was last read.
///
/// **Asserting order rather than membership is the point.** The ordering
/// subquery binds `user_id` a second time, and getting the count right but the
/// order wrong is the quiet neighbouring mistake.
#[test]
fn continuing_is_ordered_by_when_each_work_was_last_read() {
    let (library, _, _, _en, _raw) = two_root_library();
    import_a_work(&library, "Older", "/older/taiyaku.json");
    import_a_work(&library, "Newer", "/newer/taiyaku.json");

    let conn = library.conn();
    let ids: Vec<i64> = {
        let mut stmt = conn
            .prepare("SELECT id FROM work WHERE series_id IS NULL ORDER BY id")
            .expect("prepares");
        stmt.query_map([], |row| row.get(0))
            .expect("reads")
            .collect::<rusqlite::Result<_>>()
            .expect("reads")
    };
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, '2026-08-01T00:00:00Z')",
        [ids[0]],
    )
    .expect("older position");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, '2026-08-19T00:00:00Z')",
        [ids[1]],
    )
    .expect("newer position");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(home.continuing.len(), 2);
    assert_eq!(home.continuing[0].id, ids[1], "most recently read first");
    assert!(
        home.read.is_empty(),
        "neither position is finished, so nothing is in `read`"
    );
}

/// An observation at the end counts even without `completed_at`.
#[test]
fn a_position_at_its_end_is_read_and_completed_at_decides_nothing() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated, completed_at)
         VALUES (1, ?1, 'raw', 0, '2026-08-19 00:00:00', '2026-08-19 00:00:00'),
                (1, ?2, 'raw', 1, '2026-08-19 00:00:00', NULL)",
        [v1, v2],
    )
    .expect("volume 1 marked completed on its first slot, volume 2 on its end");

    let legacy = home(&conn, &Access::Every, 1, None).expect("reads legacy positions");
    assert_eq!(card_ids(&legacy.continuing), [v1, v2]);
    assert!(
        legacy.read.is_empty(),
        "even a terminal slot needs evidence"
    );
    comic_position(&conn, v2, "raw", 1, "2026-08-19 00:00:00");
    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&home.continuing),
        [v1],
        "volume 1 is on its first slot, whatever its completed_at says"
    );
    assert_eq!(
        card_ids(&home.read),
        [v2],
        "volume 2 is on its end, with no completed_at"
    );
    assert!(
        card_ids(&home.added).contains(&v2),
        "a finished work is still newly added"
    );
}

/// A spread is two slots, so a volume ending in one ends on the spread's
/// second slot. Each volume's last page, page 2, is a spread: volume 1 is
/// left on slot 2, the spread's first, and volume 2 on slot 3, its end.
#[test]
fn a_volume_left_on_its_last_pairs_first_slot_is_still_continuing() {
    let dir = crate::tests::tempdir("browse-last-spread");
    write_pages(&dir.path().join("Series").join("Series - v01"), 3);
    write_pages(&dir.path().join("Series").join("Series - v02"), 3);
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adds the root");
    scan::scan_root(&conn, &root).expect("scans");
    derive::derive(&conn).expect("derives");
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    conn.execute(
        "INSERT INTO page_flag (edition_id, kind, page) SELECT id, 'spread', 2 FROM edition",
        [],
    )
    .expect("makes each volume's last page a spread");
    comic_position(&conn, v1, "raw", 2, "2026-08-19 00:00:00");
    comic_position(&conn, v2, "raw", 3, "2026-08-19 00:00:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&home.continuing),
        [v1],
        "slot 2 is the spread's first half, not the end"
    );
    assert_eq!(card_ids(&home.read), [v2], "slot 3 is the end");
}

/// `two_root_library`'s two roots (`en`, `raw`), but **two volumes** in each
/// — the smallest fixture where one work can hold a position in more than one
/// edition while a second work exists, so an ordering test cannot pass by
/// having only one row to sort.
///
/// [`library_with_volumes`] at two, under its own name because the tests below
/// read as statements about two works rather than about a parameter.
fn library_with_two_works() -> (Library, crate::tests::TempDir, crate::tests::TempDir) {
    library_with_volumes(2)
}

/// A work sorts by the newest of its positions, not by an arbitrary one.
///
/// A scalar subquery over a work's several positions, such as
/// `(SELECT updated FROM progress p WHERE p.work_id = w.id AND p.user_id = ?)`,
/// returns whichever row SQLite reaches first and reports no error, so the
/// ordering would be arbitrary among a work's editions.
///
/// **The old position is put on `en` and the new one on `raw`, deliberately.**
/// `progress` has no index but its own primary key, `(user_id, work_id,
/// edition)`, so an unordered scan of it — exactly what a scalar subquery
/// runs — reaches `en` before `raw` for a fixed work: `'en' < 'raw'`
/// lexically. Putting the newer timestamp on `raw` means such a query reaches
/// the *older* row first for `ids[0]` and reports it as that work's position —
/// the one arrangement a single-position fixture cannot produce, and the
/// reason this test needs two positions on one work to mean anything.
#[test]
fn continuing_sorts_on_the_newest_position_a_work_holds() {
    let (library, _en, _raw) = library_with_two_works();
    let ids = work_ids(&library);
    let conn = library.conn();

    // Work `ids[0]` was touched long ago in `en` and just now in `raw`; work
    // `ids[1]` in between. Newest-first must therefore put `ids[0]` ahead of
    // `ids[1]`.
    state::put_progress(
        &conn,
        ids[0],
        1,
        &Progress {
            edition: "en".into(),
            slot: 0,
        },
    )
    .expect("an old en position");
    conn.execute(
        "UPDATE progress SET updated = '2020-01-01 00:00:00'
          WHERE work_id = ?1 AND edition = 'en'",
        [ids[0]],
    )
    .expect("backdates it");
    state::put_progress(
        &conn,
        ids[1],
        1,
        &Progress {
            edition: "raw".into(),
            slot: 0,
        },
    )
    .expect("a position in between");
    conn.execute(
        "UPDATE progress SET updated = '2024-01-01 00:00:00' WHERE work_id = ?1",
        [ids[1]],
    )
    .expect("backdates it");
    state::put_progress(
        &conn,
        ids[0],
        1,
        &Progress {
            edition: "raw".into(),
            slot: 0,
        },
    )
    .expect("a fresh raw position, newer than both of the above");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    let order: Vec<i64> = home.continuing.iter().map(|w| w.id).collect();
    assert_eq!(
        order,
        vec![ids[0], ids[1]],
        "work 0's newest position (`raw`, just now) is the newest of all"
    );
}

/// The newest position decides whether a work is finished: the one its card
/// opens, whatever another edition's says. `en` stands on its end and `raw`
/// on its first slot, and only which is newer changes between the reads. In
/// the third they share a second, which goes to `en` as `opens` breaks it.
#[test]
fn the_newest_position_decides_whether_a_work_is_finished() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .expect("the one work");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'en', 1, '2026-08-02 09:00:00'),
                (1, ?1, 'raw', 0, '2026-08-02 08:00:00')",
        [work],
    )
    .expect("en on its end, raw on its first slot");
    comic_position(&conn, work, "en", 1, "2026-08-02 09:00:00");
    let dated = |en: &str, raw: &str| {
        conn.execute(
            "UPDATE progress SET updated = CASE edition WHEN 'en' THEN ?1 ELSE ?2 END",
            [en, raw],
        )
        .expect("dates the two positions");
        home(&conn, &Access::Every, 1, None).expect("reads home")
    };

    let en_newer = dated("2026-08-02 09:00:00", "2026-08-02 08:00:00");
    assert_eq!(card_ids(&en_newer.read), [work], "en, on its end, is newer");
    assert!(
        en_newer.continuing.is_empty(),
        "and raw's open position does not keep it: {:?}",
        card_ids(&en_newer.continuing)
    );

    let raw_newer = dated("2026-08-02 09:00:00", "2026-08-02 10:00:00");
    assert_eq!(
        card_ids(&raw_newer.continuing),
        [work],
        "raw, on its first slot, is newer"
    );
    assert!(
        raw_newer.read.is_empty(),
        "and en's end does not finish it: {:?}",
        card_ids(&raw_newer.read)
    );

    let one_second = dated("2026-08-02 10:00:00", "2026-08-02 10:00:00");
    assert_eq!(
        card_ids(&one_second.read),
        [work],
        "a tie goes to en, before raw"
    );
    assert!(one_second.continuing.is_empty(), "so nothing continues");
    assert_eq!(
        one_second.read[0].opens, "en",
        "the card opens the edition that decided"
    );
}

/// An edition that grows past a finished position is being read again: its
/// end is read afresh from the edition as it is now. A second member of two
/// pages joins volume 1 after its reader reached the first member's last page.
#[test]
fn an_edition_grown_past_a_finished_position_is_continuing_again() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    comic_position(&conn, v1, "raw", 1, "2026-08-02 09:00:00");

    let before = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(card_ids(&before.read), [v1], "finished at two pages");
    assert_eq!(
        card_ids(&before.continuing),
        [v2],
        "so not continuing, and volume 2 is next"
    );

    conn.execute(
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, ordinal + 1, path || '-more', 'more-' || sha256, 2, root_id
           FROM member
          WHERE edition_id = (SELECT id FROM edition WHERE work_id = ?1)",
        [v1],
    )
    .expect("a second member joins the edition");

    let after = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&after.continuing),
        [v1],
        "slot 1 is now the first member's last page, not the end"
    );
    assert!(after.read.is_empty(), "so no longer read");
}

/// A newest position on an edition the grant hides is not at an end, even when
/// an older one, on an edition it shows, is: the grant was narrowed after the
/// reading, and the work stays in Continue even though both positions carry
/// terminal evidence.
#[test]
fn a_newest_position_the_grant_hides_keeps_the_work_continuing() {
    let (library, _en_id, raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .expect("the one work");
    comic_position(&conn, work, "raw", 1, "2026-08-02 08:00:00");
    comic_position(&conn, work, "en", 1, "2026-08-02 09:00:00");
    let before = home(&conn, &Access::Every, 1, None).expect("reads home before narrowing");
    assert_eq!(
        card_ids(&before.read),
        [work],
        "en's evidence is valid with both grants"
    );

    let home = home(&conn, &Access::roots(vec![raw_id]), 1, None).expect("reads home");
    assert_eq!(
        card_ids(&home.continuing),
        [work],
        "the newest position is on an edition the grant hides"
    );
    assert_eq!(
        home.continuing_times.get(&work).map(String::as_str),
        Some("2026-08-02T09:00:00Z")
    );
    assert!(
        home.read.is_empty(),
        "raw's end is not the newest position: {:?}",
        card_ids(&home.read)
    );
}

/// Two roots of one library, each holding a part of `Series` volume 1
/// (`part1`, `part2`), added with no `edition_key` on either.
///
/// Both fall back to `DEFAULT_EDITION_KEY`, so derivation merges their members
/// into **one** edition. `two_root_library` renames the keys to avoid exactly
/// this, so it cannot show a merged edition. Parts, as one volume file under
/// each would be two copies of it rather than one page sequence.
fn merged_edition_library() -> (
    Library,
    i64,
    i64,
    crate::tests::TempDir,
    crate::tests::TempDir,
) {
    let a = crate::tests::tempdir("browse-merge-a");
    write_pages(&a.path().join("Series").join("Series - v01 - part1"), 2);
    let b = crate::tests::tempdir("browse-merge-b");
    write_pages(&b.path().join("Series").join("Series - v01 - part2"), 3);

    let library = Library::open_in_memory().expect("in-memory");
    let (a_id, b_id) = {
        let conn = library.conn();
        let ra =
            scan::add_root_in(&conn, a.path(), scan::InLibrary::Named("Manga")).expect("adds a");
        let rb =
            scan::add_root_in(&conn, b.path(), scan::InLibrary::Named("Manga")).expect("adds b");
        scan::scan_root(&conn, &ra).expect("scans a");
        scan::scan_root(&conn, &rb).expect("scans b");
        derive::derive(&conn).expect("derives");
        (ra.id, rb.id)
    };
    (library, a_id, b_id, a, b)
}

/// **A merged edition's counts cover only the members the grant allows.** When
/// two roots merge their part files of a volume into one edition, a reader
/// granted only one of them must not see member and page counts covering both.
#[test]
fn a_merged_edition_counts_only_the_members_the_grant_allows() {
    let (library, a_id, b_id, _a, _b) = merged_edition_library();
    let conn = library.conn();

    let all = series(&conn, &Access::Every, 1, None).expect("lists");
    assert_eq!(all.len(), 1);
    assert_eq!(
        all[0].editions, 1,
        "two roots with no edition_key merge their part files of a volume into one \
         edition — the shape that made this leak reachable by default"
    );

    let slug: String = conn
        .query_row("SELECT slug FROM work LIMIT 1", [], |row| row.get(0))
        .expect("reads a slug");

    let unrestricted = work(&conn, &Access::Every, 1, &slug)
        .expect("reads")
        .expect("visible");
    let total: i64 = unrestricted.card.editions.iter().map(|e| e.members).sum();
    assert_eq!(total, 2, "both roots' members");

    for (root, label) in [(a_id, "a"), (b_id, "b")] {
        let seen = work(&conn, &Access::roots(vec![root]), 1, &slug)
            .expect("reads")
            .expect("visible");
        let members: i64 = seen.card.editions.iter().map(|e| e.members).sum();
        assert_eq!(
            members, 1,
            "root {label}: a granted reader must be counted only their own members"
        );
    }
}

/// Whether `access` sees a member of `slug`'s `edition`: the page routes'
/// grant check, which `taiyaku-serve`'s `view::of_edition` reads from
/// [`visible_members`].
pub(crate) fn sees_edition(conn: &Connection, access: &Access, slug: &str, edition: &str) -> bool {
    visible_members(conn, access, slug, Some(edition))
        .expect("reads")
        .get(edition)
        .is_some_and(|members| members.iter().any(|member| member.visible))
}

/// The same boundary at the page level: `visible_members` is what the page
/// routes ask, and a merged edition must still be visible to each grant that
/// holds part of it, and to no grant that holds none of it.
#[test]
fn a_merged_edition_is_visible_to_either_grant_and_an_unheld_root_sees_nothing() {
    let (library, a_id, b_id, _a, _b) = merged_edition_library();
    let unheld = crate::tests::tempdir("browse-merge-unheld");
    write_pages(&unheld.path().join("Other").join("Other - v01"), 1);
    let conn = library.conn();
    let unheld_id = scan::add_root_in(&conn, unheld.path(), scan::InLibrary::Named("Manga"))
        .expect("adds a third directory")
        .id;
    let slug: String = conn
        .query_row("SELECT slug FROM work LIMIT 1", [], |row| row.get(0))
        .expect("reads a slug");
    let key: String = conn
        .query_row("SELECT key FROM edition LIMIT 1", [], |row| row.get(0))
        .expect("reads the edition key");

    assert!(sees_edition(&conn, &Access::Every, &slug, &key));
    assert!(sees_edition(&conn, &Access::roots(vec![a_id]), &slug, &key));
    assert!(
        sees_edition(&conn, &Access::roots(vec![b_id]), &slug, &key),
        "the second directory's grant sees the edition too"
    );
    assert!(
        !sees_edition(&conn, &Access::roots(vec![unheld_id]), &slug, &key),
        "a directory holding neither member sees nothing of it"
    );
    assert!(
        !sees_edition(&conn, &Access::roots(vec![a_id]), &slug, "no-such-edition"),
        "an edition that does not exist is not visible"
    );
    assert!(
        !sees_edition(&conn, &Access::roots(vec![a_id]), "no-such-work", &key),
        "a work that does not exist is not visible"
    );
}

/// Narrowing reads each member of a merged edition, in the order the sidecar
/// lists them, so each grant must be told which of the two roots' members it
/// sees, where each sits, and which file it is.
#[test]
fn visible_members_flags_each_member_of_a_merged_edition_in_ordinal_order() {
    let (library, a_id, b_id, _a, _b) = merged_edition_library();
    let conn = library.conn();
    let (slug, key): (String, String) = conn
        .query_row(
            "SELECT w.slug, e.key FROM work w JOIN edition e ON e.work_id = w.id",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("the fixture: one work of one edition");
    let shape: Vec<(i64, i64, String, String)> = conn
        .prepare("SELECT pages, root_id, sha256, path FROM member ORDER BY ordinal")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .expect("lists the members");
    assert_eq!(
        shape
            .iter()
            .map(|(pages, root, _, _)| (*pages, *root))
            .collect::<Vec<_>>(),
        [(2, a_id), (3, b_id)],
        "the fixture: a's two pages are member 0, b's three member 1"
    );
    assert_ne!(shape[0].2, shape[1].2, "the fixture: two different files");
    assert_ne!(shape[0].3, shape[1].3, "the fixture: at two paths");
    let read_as = |visible: &[bool]| -> Vec<SeenMember> {
        shape
            .iter()
            .zip(visible)
            .map(|((_, _, sha256, path), &visible)| SeenMember {
                sha256: sha256.clone(),
                path: path.clone(),
                visible,
            })
            .collect()
    };

    let flags = |roots: Vec<i64>, edition: Option<&str>| {
        visible_members(&conn, &Access::roots(roots), &slug, edition).expect("reads")
    };
    for (roots, seen) in [
        (vec![a_id], [true, false]),
        (vec![b_id], [false, true]),
        (vec![a_id, b_id], [true, true]),
        (vec![], [false, false]),
    ] {
        assert_eq!(
            flags(roots.clone(), None),
            HashMap::from([(key.clone(), read_as(&seen))]),
            "granted {roots:?}"
        );
    }
    assert_eq!(
        flags(vec![a_id], Some(&key)),
        HashMap::from([(key.clone(), read_as(&[true, false]))]),
        "asked for its one edition"
    );
    assert!(
        flags(vec![a_id], Some("no-such-edition")).is_empty(),
        "an edition the work does not have has no flags"
    );
    assert!(
        visible_members(&conn, &Access::roots(vec![a_id]), "no-such-work", None)
            .expect("reads")
            .is_empty(),
        "a work that does not exist has no flags"
    );
}

/// The owner's rulings "Narrow the grant" and "Path counts too" (O91): a
/// member with no entry under a directory whose walk misses its path is
/// outside that directory's grant, and one with an entry of its bytes or at
/// its path is inside it whatever the patterns. Volume 1 has a copy in `a`
/// (Manga's) and `b` (Comics'); `a` comes to exclude it and its scan forgets
/// `a`'s entry with no derive after, so both `member_root` rows stay. Each
/// pattern is asked as `a`'s walk asks, Manga holds it ([`held_in`]) by the
/// same rule, and a row whose directory its path is not under counts as before.
#[test]
fn a_member_with_no_entry_is_outside_the_grant_of_a_directory_whose_walk_misses_it() {
    let a = crate::tests::tempdir("browse-reach-a");
    let b = crate::tests::tempdir("browse-reach-b");
    let volume = |dir: &crate::tests::TempDir| dir.path().join("Series").join("Series - v01");
    write_pages(&volume(&a), 2);
    // The same bytes, so the two are one member with a copy in each.
    std::fs::create_dir_all(volume(&b)).expect("mkdir");
    for page in std::fs::read_dir(volume(&a)).expect("lists `a`'s pages") {
        let page = page.expect("a page").path();
        std::fs::copy(&page, volume(&b).join(page.file_name().expect("a name")))
            .expect("copies a page");
    }
    // Something `a` still reads once `Series/` is excluded, so its scan is
    // not refused as an empty read (§8.1).
    write_pages(&a.path().join("Other").join("Other - v01"), 2);
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let ra = scan::add_root_in(&conn, a.path(), scan::InLibrary::Named("Manga")).expect("adds a");
    let rb = scan::add_root_in(&conn, b.path(), scan::InLibrary::Named("Comics")).expect("adds b");
    scan::scan_root(&conn, &ra).expect("scans a");
    scan::scan_root(&conn, &rb).expect("scans b");
    derive::derive(&conn).expect("derives");
    let (slug, key, primary, held): (String, String, i64, i64) = conn
        .query_row(
            "SELECT w.slug, e.key, m.root_id,
                    (SELECT count(*) FROM member_root mr WHERE mr.member_id = m.id)
               FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE m.path = ?1",
            [ra.path
                .join("Series")
                .join("Series - v01")
                .to_string_lossy()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .expect("the fixture: volume 1's member names its copy in `a`");
    assert_eq!(
        (primary, held),
        (ra.id, 2),
        "the fixture: held in `a` and `b`"
    );
    let set = |globs: Option<&str>| {
        conn.execute(
            "UPDATE root SET exclude_globs = ?1 WHERE id = ?2",
            rusqlite::params![globs, ra.id],
        )
        .expect("sets `a`'s patterns");
    };
    let manga: i64 = conn
        .query_row(
            "SELECT library_id FROM library_root WHERE root_id = ?1",
            [ra.id],
            |r| r.get(0),
        )
        .expect("Manga, `a`'s library");
    let seen = |label: &str| {
        let sees = |access: Access| sees_edition(&conn, &access, &slug, &key);
        (
            label.to_owned(),
            [
                sees(Access::roots(vec![ra.id])),
                sees(Access::roots(vec![rb.id])),
                sees(Access::roots(vec![ra.id, rb.id])),
                sees(Access::Every),
                held_in(&conn, manga)
                    .expect("reads Manga's")
                    .contains(&slug),
            ],
        )
    };

    set(Some("Series/"));
    let mut table = vec![seen("an entry, excluded")];
    // As a derive leaves `a`'s entry once the volume is replaced in place by
    // other bytes and its rules make no member of them.
    let replaced = |sha256: &str| {
        conn.execute(
            "UPDATE scan_entry SET sha256 = ?1
              WHERE root_id = ?2 AND rel_path = 'Series/Series - v01'",
            rusqlite::params![sha256, ra.id],
        )
        .expect("sets `a`'s entry's digest")
    };
    let digest: String = conn
        .query_row(
            "SELECT sha256 FROM scan_entry
              WHERE root_id = ?1 AND rel_path = 'Series/Series - v01'",
            [ra.id],
            |r| r.get(0),
        )
        .expect("`a`'s entry");
    assert_eq!(replaced("other bytes"), 1, "the fixture: `a`'s entry");
    table.push(seen("an entry of other bytes at its path, excluded"));
    replaced(&digest);
    let excluding = scan::roots(&conn)
        .expect("roots")
        .into_iter()
        .find(|root| root.id == ra.id)
        .expect("`a`");
    let report = scan::scan_root(&conn, &excluding).expect("scans `a` excluding `Series/`");
    assert!(report.refused.is_none(), "{report:?}");
    let entries = |root: i64| -> i64 {
        conn.query_row(
            "SELECT count(*) FROM scan_entry se JOIN member m ON m.sha256 = se.sha256
              WHERE se.root_id = ?1 AND m.path LIKE '%Series - v01'",
            [root],
            |r| r.get(0),
        )
        .expect("counts the volume's entries")
    };
    assert_eq!(
        (entries(ra.id), entries(rb.id)),
        (0, 1),
        "the fixture: `a`'s scan forgot its entry and `b` keeps one"
    );
    table.push(seen("no entry, its directory excluded"));
    set(Some("Series/Series - v01/"));
    table.push(seen("no entry, excluded as a directory"));
    set(Some("Other/"));
    table.push(seen("no entry, a pattern elsewhere"));
    set(None);
    table.push(seen("no entry, no pattern"));
    set(Some("Series/"));
    // As a scan of `b` that found its copy gone would leave it.
    conn.execute("DELETE FROM scan_entry WHERE root_id = ?1", [rb.id])
        .expect("forgets `b`'s entries");
    table.push(seen("no entry in either, `a` excluded"));
    let row = |label: &str, cells: [bool; 5]| (label.to_owned(), cells);
    assert_eq!(
        table,
        [
            row("an entry, excluded", [true, true, true, true, true]),
            row(
                "an entry of other bytes at its path, excluded",
                [true, true, true, true, true]
            ),
            row(
                "no entry, its directory excluded",
                [false, true, true, true, false]
            ),
            row(
                "no entry, excluded as a directory",
                [false, true, true, true, false]
            ),
            row(
                "no entry, a pattern elsewhere",
                [true, true, true, true, true]
            ),
            row("no entry, no pattern", [true, true, true, true, true]),
            row(
                "no entry in either, `a` excluded",
                [false, true, true, true, false]
            ),
        ],
        "[a, b, a and b, every, held in Manga]"
    );
}

/// A work whose every edition sits outside the grant is invisible to the page
/// routes too — the check that makes per-root sharing a boundary rather than a
/// browse filter.
#[test]
fn a_work_outside_the_grant_is_invisible_to_the_page_check() {
    let (library, en_id, raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let slug: String = conn
        .query_row("SELECT slug FROM work LIMIT 1", [], |row| row.get(0))
        .expect("reads a slug");

    assert!(sees_edition(
        &conn,
        &Access::roots(vec![en_id]),
        &slug,
        "en"
    ));
    assert!(
        !sees_edition(&conn, &Access::roots(vec![en_id]), &slug, "raw"),
        "the raw edition lives under a root this grant does not hold"
    );
    assert!(sees_edition(
        &conn,
        &Access::roots(vec![raw_id]),
        &slug,
        "raw"
    ));
}

/// `cover_work` answers `None` for a series that does not exist rather than
/// erroring — a 500-versus-404 difference would be an enumeration oracle.
#[test]
fn a_cover_for_a_series_that_does_not_exist_is_none_rather_than_an_error() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    assert_eq!(
        cover_work(&conn, &Access::Every, 9999).expect("does not error"),
        None
    );
}

/// The cover names an edition the grant allows, never `work.hub` when the
/// grant hides it.
#[test]
fn the_cover_names_a_visible_edition_rather_than_the_hub() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    conn.execute("UPDATE work SET hub = 'raw'", [])
        .expect("points the hub at the edition the grant will hide");
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("reads the series");

    let target = cover_work(&conn, &Access::roots(vec![en_id]), series_id)
        .expect("reads")
        .expect("a cover");
    assert_eq!(
        target.edition, "en",
        "the cover comes from the granted root, not from the hidden hub"
    );
}

#[test]
fn search_finds_one_work_among_similar_titles() {
    let (library, _, _, _en, _raw) = two_root_library();
    for n in 0..30 {
        import_a_work(
            &library,
            &format!("Volume{n:02}"),
            &format!("/v{n:02}/taiyaku.json"),
        );
    }
    let conn = library.conn();
    let hits = search(&conn, &Access::Every, 1, "Volume05", None).expect("searches");
    assert_eq!(hits.unfiled.len(), 1, "the one exact match is found");
    assert_eq!(hits.unfiled[0].title, "Volume05");
}

/// `one_series` returns the series and its works, not `None`.
///
/// **O62, folded into this test rather than a parallel one**: this is the
/// series page's own shape, and `missing` is a field on the same
/// `EditionCard` `works[0].editions` already carries — a second test would
/// duplicate this whole fixture to assert one more field on it. The `en`
/// edition's `scan_entry` is deleted here to stand in for
/// `scan::forget_unseen` finding the file gone on a real rescan, without
/// running a second scan just to remove one row; `member` survives exactly as
/// `forget_unseen` leaves it.
#[test]
fn one_series_returns_the_series_and_its_works() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    let conn = library.conn();
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("reads the series");

    let (card, works) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads")
        .expect("the series is visible");
    assert_eq!(card.id, series_id);
    assert_eq!(works.len(), 1, "its one volume");
    assert_eq!(works[0].editions.len(), 2, "both editions");
    assert!(
        works[0].editions.iter().all(|e| e.missing == 0),
        "nothing has left disk yet"
    );

    conn.execute("DELETE FROM scan_entry WHERE root_id = ?1", [en_id])
        .expect("simulates forget_unseen dropping the en root's scan_entry");

    let (_card, works) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads")
        .expect("still visible — the member row, and so the work, survives");
    let en = works[0]
        .editions
        .iter()
        .find(|e| e.key == "en")
        .expect("the en edition");
    let raw = works[0]
        .editions
        .iter()
        .find(|e| e.key == "raw")
        .expect("the raw edition");
    assert_eq!(
        en.missing, 1,
        "its one member's scan_entry is gone, while the member row survives"
    );
    assert_eq!(en.members, 1, "the member row itself is untouched");
    assert_eq!(raw.missing, 0, "the raw edition's file is still on disk");

    assert!(
        one_series(&conn, &Access::Every, 1, 9999, None)
            .expect("reads")
            .is_none(),
        "a series that does not exist is None, and the id is what decides it"
    );
}

#[test]
fn either_a_series_alias_or_a_work_title_can_match_a_series() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();

    // A name only the series has.
    conn.execute(
        "INSERT INTO series_title (series_id, title, kind, is_primary)
         SELECT id, 'Quintessential', 'english', 0 FROM series LIMIT 1",
        [],
    )
    .expect("gives the series an alias no work carries");

    // A name only the work has.
    conn.execute(
        "UPDATE work SET title = 'Nakano' WHERE series_id IS NOT NULL",
        [],
    )
    .expect("gives the work a title the series does not carry");

    let by_series = search(&conn, &Access::Every, 1, "Quintessential", None).expect("searches");
    assert_eq!(by_series.series.len(), 1, "a series alias finds the series");

    let by_work = search(&conn, &Access::Every, 1, "Nakano", None).expect("searches");
    assert_eq!(by_work.series.len(), 1, "a work title finds its series");
}

#[test]
fn a_series_nobody_has_opened_is_entirely_unread() {
    let (library, _root, _dir) = two_volume_library();
    let conn = library.conn();
    let cards = series(&conn, &Access::Every, 1, None).expect("lists series");
    let card = cards.first().expect("one series");
    assert_eq!(card.works, 2, "the fixture has two volumes");
    assert_eq!(card.unread, 2, "neither has been opened");
}

#[test]
fn one_position_leaves_the_rest_of_the_series_unread() {
    let (library, _root, _dir) = two_volume_library();
    // `work_ids` before `library.conn()`, deliberately: `Library::conn` locks
    // a `Mutex<Connection>`, not reentrant, and this test's own `conn` binding
    // would still be held across the call otherwise — the two calls deadlock
    // on the same thread.
    let ids = work_ids(&library);
    let conn = library.conn();
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, '2026-08-19T00:00:00Z')",
        [ids[0]],
    )
    .expect("a position on volume 1");

    let cards = series(&conn, &Access::Every, 1, None).expect("lists series");
    let card = cards.first().expect("one series");
    assert_eq!(card.unread, 1, "volume 2 is still unread");
    assert_ne!(card.unread, card.works, "the series is no longer untouched");
}

/// **The test that pins the `user_id` binding.** With the parameter bound in
/// the wrong order — or not bound at all — this reads as if reader 1 had
/// opened the volume, and every other test in this file still passes.
#[test]
fn another_readers_position_does_not_mark_this_one_read() {
    let (library, _root, _dir) = two_volume_library();
    // `work_ids` before `library.conn()` — see the comment in
    // `one_position_leaves_the_rest_of_the_series_unread`.
    let ids = work_ids(&library);
    let conn = library.conn();
    // Migration 1 inserts only user 1; a second row for this test alone, the
    // same way `state::tests::notes_are_isolated_per_user` does — `progress`
    // FK-references `user`, and every real connection (including this
    // in-memory one) runs with `PRAGMA foreign_keys = ON`.
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
        [],
    )
    .expect("second user");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (2, ?1, 'raw', 0, '2026-08-19T00:00:00Z')",
        [ids[0]],
    )
    .expect("reader 2's position");

    let cards = series(&conn, &Access::Every, 1, None).expect("lists series");
    assert_eq!(
        cards.first().expect("one series").unread,
        2,
        "reader 1 has opened nothing"
    );
}

#[test]
fn added_is_the_highest_work_id_in_the_series() {
    let (library, _root, _dir) = two_volume_library();
    // `work_ids` before `library.conn()` — see the comment in
    // `one_position_leaves_the_rest_of_the_series_unread`.
    let ids = work_ids(&library);
    let conn = library.conn();
    let cards = series(&conn, &Access::Every, 1, None).expect("lists series");
    assert_eq!(
        cards.first().expect("one series").added,
        *ids.iter().max().expect("two works"),
    );
}

/// **The test that pins parameter order when the grant is non-empty.** Every
/// test above calls `series` with `Access::Every`, and `root_clause` contributes
/// zero placeholders in that case — so the query carries exactly one `?`
/// regardless of which order `series` pushes `roots` and `user_id` in, and a
/// swap between them is invisible. `en_id` gives the query a second
/// placeholder, and the decoy progress row is deliberately keyed to the
/// root's own id: if `user_id`'s hole were ever bound with a root's value
/// instead of reader 99's, this row would wrongly look like reader 99 had
/// opened the work.
#[test]
fn a_restricted_grant_still_binds_user_id_after_its_own_roots() {
    let (library, en_id, _raw_id, _en, _raw) = two_root_library();
    // `work_ids` before `library.conn()` — see the comment in
    // `one_position_leaves_the_rest_of_the_series_unread`.
    let ids = work_ids(&library);
    let conn = library.conn();
    // A user sharing the root's id, so a root value leaking into the
    // `user_id` hole would masquerade as this reader. Migration 1 already
    // seats user 1, which is what `en_id` resolves to for a fresh library —
    // `OR IGNORE` keeps this test from assuming that rather than stating it.
    conn.execute(
        "INSERT OR IGNORE INTO user (id, name, password_hash, role)
         VALUES (?1, 'decoy', '!', 'user')",
        [en_id],
    )
    .expect("a user sharing the granted root's id");
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (99, 'reader', '!', 'user')",
        [],
    )
    .expect("the reader actually running the query");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (?1, ?2, 'en', 0, '2026-08-19T00:00:00Z')",
        [en_id, ids[0]],
    )
    .expect("a position belonging to the root-id user, not reader 99");

    let cards = series(&conn, &Access::roots(vec![en_id]), 99, None).expect("lists series");
    let card = cards
        .first()
        .expect("the series, restricted to the en root");
    assert_eq!(
        card.editions, 1,
        "only the granted root's edition is counted"
    );
    assert_eq!(
        card.unread, 1,
        "reader 99 has opened nothing, whichever hole user_id was bound to"
    );
    assert_eq!(card.added, ids[0], "the fixture's one work");
}

#[test]
fn a_library_narrows_the_grid_to_its_own_series() {
    let s = two_library_store();
    let conn = s.library.conn();

    let all = series(&conn, &Access::Every, 1, None).expect("lists");
    assert_eq!(all.len(), 3, "both libraries, unnarrowed");

    let manga = series(&conn, &Access::Every, 1, Some(s.manga)).expect("lists");
    let ids: Vec<i64> = manga.iter().map(|c| c.id).collect();
    drop(conn);
    assert_eq!(ids, series_of(&s.library, s.manga), "Manga's one series");
    assert_eq!(manga[0].editions, 2, "with both its directories' editions");

    let conn = s.library.conn();
    let comics = series(&conn, &Access::Every, 1, Some(s.comics)).expect("lists");
    let mut ids: Vec<i64> = comics.iter().map(|c| c.id).collect();
    ids.sort_unstable();
    drop(conn);
    assert_eq!(
        ids,
        series_of(&s.library, s.comics),
        "comics' two series, and not Manga's Series"
    );
    assert!(comics.iter().all(|c| c.editions == 1));
}

/// **The narrowing never widens the grant.** A caller granted Manga asking
/// for comics is answered nothing, on every listing that narrows.
#[test]
fn a_library_outside_the_grant_answers_nothing() {
    let s = two_library_store();
    import_a_work(&s.library, "Imported", "/x/taiyaku.json");
    let conn = s.library.conn();
    let grant = Access::Only {
        roots: vec![s.en_root, s.raw_root],
        libraries: vec![s.manga],
    };
    let narrowed = Some(s.comics);
    assert!(
        series(&conn, &grant, 1, narrowed)
            .expect("lists")
            .is_empty()
    );
    assert!(
        unfiled(&conn, &grant, 1, narrowed)
            .expect("lists")
            .is_empty()
    );
    let hits = search(&conn, &grant, 1, "Series", narrowed).expect("searches");
    assert!(hits.series.is_empty() && hits.unfiled.is_empty());
    let home = home(&conn, &grant, 1, narrowed).expect("reads home");
    assert!(home.added.is_empty() && home.continuing.is_empty() && home.read.is_empty());
}

/// **A library with no directory of its own answers nothing**, never the caller's
/// whole access in its place ([`library_scope`]'s `None`). Unrestricted
/// caller, so a leak would be the whole store.
#[test]
fn a_library_that_does_not_exist_answers_nothing_rather_than_everything() {
    let s = two_library_store();
    let conn = s.library.conn();
    assert!(
        series(&conn, &Access::Every, 1, Some(9_999))
            .expect("lists")
            .is_empty()
    );
    assert!(
        home(&conn, &Access::Every, 1, Some(9_999))
            .expect("reads")
            .added
            .is_empty()
    );
    assert!(
        library_scope(&conn, &Access::Every, 9_999)
            .expect("reads")
            .is_none()
    );

    // A library with no directory, which nothing public makes (O205), written
    // by hand: the same answer.
    conn.execute("INSERT INTO library (name) VALUES ('Empty')", [])
        .expect("a library with no directory");
    let empty = conn.last_insert_rowid();
    assert!(
        series(&conn, &Access::Every, 1, Some(empty))
            .expect("lists")
            .is_empty()
    );
    assert!(
        library_scope(&conn, &Access::Every, empty)
            .expect("reads")
            .is_none()
    );
}

/// **The grant's share, not the library's whole.** Grants are whole libraries
/// through the API, but `browse` takes any directory list; this pins the
/// intersection, which a narrowing to the library's directories alone would fail
/// (Manga's series would show both editions).
#[test]
fn the_narrowing_reads_the_dirs_the_library_and_the_grant_share() {
    let s = two_library_store();
    let conn = s.library.conn();
    let grant = Access::Only {
        roots: vec![s.en_root, s.comics_root],
        libraries: vec![s.manga, s.comics],
    };
    let cards = series(&conn, &grant, 1, Some(s.manga)).expect("lists");
    assert_eq!(cards.len(), 1);
    assert_eq!(cards[0].editions, 1, "the English edition only");
    let scope = library_scope(&conn, &grant, s.manga)
        .expect("reads")
        .expect("Manga, through its English directory");
    assert_eq!(scope.name, "Manga");
    assert_eq!(scope.dirs, vec![s.en_root]);
}

/// Each of home's three lists narrows. Positions: continuing on Manga's work
/// and comics' `Other`; on its end on comics' `Series`, two pages long.
#[test]
fn every_home_list_narrows_to_the_library() {
    let s = two_library_store();
    let (manga_work, comics_series_work, other_work) = {
        let conn = s.library.conn();
        let one = |sql: &str, p: i64| -> i64 {
            conn.query_row(sql, [p], |r| r.get(0)).expect("one work")
        };
        (
            one(
                "SELECT DISTINCT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
                  WHERE m.root_id = ?1",
                s.en_root,
            ),
            one(
                "SELECT DISTINCT w.id FROM work w JOIN series x ON x.id = w.series_id
                   JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
                  WHERE m.root_id = ?1 AND x.sort_title = 'Comics Series'",
                s.comics_root,
            ),
            one(
                "SELECT DISTINCT w.id FROM work w JOIN series x ON x.id = w.series_id
                   JOIN edition e ON e.work_id = w.id JOIN member m ON m.edition_id = e.id
                  WHERE m.root_id = ?1 AND x.sort_title = 'Other'",
                s.comics_root,
            ),
        )
    };
    {
        let conn = s.library.conn();
        for (work, edition, slot) in [(manga_work, "en", 0), (other_work, "raw", 0)] {
            conn.execute(
                "INSERT INTO progress (user_id, work_id, edition, slot, updated)
                 VALUES (1, ?1, ?2, ?3, '2026-10-17T00:00:00Z')",
                rusqlite::params![work, edition, slot],
            )
            .expect("a position");
        }
        comic_position(&conn, comics_series_work, "raw", 1, "2026-10-17T00:00:00Z");
    }
    let conn = s.library.conn();
    let ids = |works: &[WorkCard]| works.iter().map(|w| w.id).collect::<Vec<_>>();

    let comics = home(&conn, &Access::Every, 1, Some(s.comics)).expect("reads home");
    assert_eq!(ids(&comics.continuing), vec![other_work]);
    assert_eq!(ids(&comics.read), vec![comics_series_work]);
    let mut added = ids(&comics.added);
    added.sort_unstable();
    let mut want = vec![comics_series_work, other_work];
    want.sort_unstable();
    assert_eq!(added, want);

    let manga = home(&conn, &Access::Every, 1, Some(s.manga)).expect("reads home");
    assert_eq!(ids(&manga.continuing), vec![manga_work]);
    assert_eq!(ids(&manga.added), vec![manga_work]);
    assert!(
        manga.read.is_empty(),
        "the one finished work is comics', so Manga's read list is empty"
    );
}

/// Both halves of a search narrow: the series to the library's own, and the
/// unfiled works to none, since an imported work is in no library.
#[test]
fn search_narrowed_to_a_library_finds_only_its_series() {
    let s = two_library_store();
    import_a_work(&s.library, "Imported Series", "/x/taiyaku.json");
    let conn = s.library.conn();
    let all = search(&conn, &Access::Every, 1, "Series", None).expect("searches");
    assert_eq!(
        all.series.len(),
        2,
        "a series matching `Series` in each library"
    );
    assert_eq!(all.unfiled.len(), 1, "and the imported work, in neither");
    let comics = search(&conn, &Access::Every, 1, "Series", Some(s.comics)).expect("searches");
    assert!(
        comics.unfiled.is_empty(),
        "an imported work is in no library: {:?}",
        comics.unfiled
    );
    let ids: Vec<i64> = comics.series.iter().map(|c| c.id).collect();
    drop(conn);
    let theirs = series_of(&s.library, s.comics);
    assert_eq!(ids.len(), 1);
    assert!(
        theirs.contains(&ids[0]),
        "comics' `Comics Series`, not Manga's `Series`"
    );
}

/// An imported work is in no library: asking for one leaves the unfiled
/// bucket empty, by the grant's own rule (`IN (…)` is false for NULL).
#[test]
fn asking_for_a_library_leaves_the_unfiled_bucket_empty() {
    let s = two_library_store();
    import_a_work(&s.library, "Imported", "/x/taiyaku.json");
    let conn = s.library.conn();
    assert_eq!(
        unfiled(&conn, &Access::Every, 1, None)
            .expect("lists")
            .len(),
        1
    );
    assert!(
        unfiled(&conn, &Access::Every, 1, Some(s.manga))
            .expect("lists")
            .is_empty()
    );
}

/// An alignment row for a work, written directly: derivation only mints these
/// from a sidecar, and every fixture here is scanned.
fn align(library: &Library, work_id: i64, from: &str, to: &str) {
    let conn = library.conn();
    conn.execute(
        "INSERT INTO alignment (work_id, from_key, to_key, by, verdict, slots, paired)
         VALUES (?1, ?2, ?3, 'solver', 'good', 20, 18)",
        rusqlite::params![work_id, from, to],
    )
    .expect("an alignment");
}

#[test]
fn a_work_carries_the_verdict_and_paired_count_of_each_pair() {
    let (library, _en, _raw, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let detail = work(&conn, &Access::Every, 1, "series-v01")
        .expect("reads the work")
        .expect("a work with that slug");
    assert_eq!(detail.alignments.len(), 1);
    let pair = &detail.alignments[0];
    assert_eq!(pair.from, "en");
    assert_eq!(pair.to, "raw");
    assert_eq!(pair.verdict.as_deref(), Some("good"));
    assert_eq!(pair.paired, Some(18));
    assert_eq!(pair.slots, Some(20));
}

/// **A grant that hides one side hides the pair.** Listing an alignment against
/// an edition the reader cannot open would name material the grant withheld.
#[test]
fn an_alignment_naming_a_hidden_edition_is_not_listed() {
    let (library, en_id, _raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let detail = work(&conn, &Access::roots(vec![en_id]), 1, "series-v01")
        .expect("reads the work")
        .expect("the work survives on its English edition");
    assert_eq!(detail.card.editions.len(), 1, "only the English edition");
    assert!(
        detail.alignments.is_empty(),
        "the pair names an edition this grant hides"
    );
}

/// **The positive case the two tests above cannot tell apart.** Both pass a
/// grant that leaves the query with zero or one root placeholder, so neither
/// can distinguish a working `alignments_of` from one that always returns
/// nothing once `roots` is non-empty. Granting *both* sides of the pair gives
/// the statement four root placeholders plus the trailing `work_id`, and
/// checks the alignment's content rather than only that the list is non-empty.
#[test]
fn a_grant_naming_both_sides_of_a_pair_returns_the_alignment() {
    let (library, en_id, raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let detail = work(&conn, &Access::roots(vec![en_id, raw_id]), 1, "series-v01")
        .expect("reads the work")
        .expect("the work survives on both editions");
    assert_eq!(
        detail.alignments.len(),
        1,
        "the pair is visible when the grant holds both roots"
    );
    let pair = &detail.alignments[0];
    assert_eq!(pair.from, "en");
    assert_eq!(pair.to, "raw");
    assert_eq!(pair.verdict.as_deref(), Some("good"));
    assert_eq!(pair.paired, Some(18));
}

/// **The `aligned` counts and the alignment list are one question.** A pair
/// whose raw side sits under a root this reader does not hold must be counted
/// by neither, or one screen contradicts itself, in the module whose whole
/// reason for existing is that its counts are computed after the filter.
#[test]
fn an_alignment_naming_a_hidden_edition_is_counted_by_neither_the_work_nor_the_grid() {
    let (library, en_id, _raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let detail = work(&conn, &Access::roots(vec![en_id]), 1, "series-v01")
        .expect("reads the work")
        .expect("the work survives on its English edition");
    assert!(
        !detail.card.aligned,
        "the only pair names an edition this grant hides"
    );
    assert!(
        detail.alignments.is_empty(),
        "and the flag agrees with the list beside it"
    );

    let cards = series(&conn, &Access::roots(vec![en_id]), 1, None).expect("lists series");
    assert_eq!(
        cards.first().expect("one series").aligned,
        0,
        "so the grid draws no mark either"
    );
}

/// The positive half, without which the test above passes on a clause that
/// always answers false.
#[test]
fn an_alignment_wholly_inside_the_grant_is_counted_by_both() {
    let (library, en_id, raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let detail = work(&conn, &Access::roots(vec![en_id, raw_id]), 1, "series-v01")
        .expect("reads the work")
        .expect("the work survives on both editions");
    assert!(detail.card.aligned, "both sides are held");
    assert_eq!(detail.alignments.len(), 1, "and the list says the same");

    let cards = series(&conn, &Access::roots(vec![en_id, raw_id]), 1, None).expect("lists series");
    assert_eq!(cards.first().expect("one series").aligned, 1);
}

/// **`Every` counts the pair.** Every account without a grant reads as
/// `Every`, so a filter that tightened the count here would take the `⇄` mark
/// off every library in the world.
#[test]
fn access_every_counts_the_alignment_as_it_always_did() {
    let (library, _en_id, _raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let detail = work(&conn, &Access::Every, 1, "series-v01")
        .expect("reads the work")
        .expect("the work");
    assert!(detail.card.aligned, "unrestricted sees both sides");
    assert_eq!(detail.alignments.len(), 1);

    let cards = series(&conn, &Access::Every, 1, None).expect("lists series");
    assert_eq!(cards.first().expect("one series").aligned, 1);
}

/// The raw directory moved to a library of its own by hand, not derived
/// again: one work keeps an edition under each library (O191's shape).
fn raw_in_a_library_of_its_own(library: &Library, raw_root: i64) -> i64 {
    let conn = library.conn();
    conn.execute("INSERT INTO library (name) VALUES ('Originals')", [])
        .expect("a second library");
    let originals = conn.last_insert_rowid();
    conn.execute(
        "UPDATE library_root SET library_id = ?1 WHERE root_id = ?2",
        [originals, raw_root],
    )
    .expect("files the raw directory under it");
    originals
}

/// **A library narrowing reaches the `aligned` count, not only `works`,
/// `editions` and `unread`.**
///
/// With the raw directory in `Originals` ([`raw_in_a_library_of_its_own`]), the
/// one work holds its `en` edition in the English directory's library and its
/// `raw` edition in `Originals`. Narrowed to the English directory's library,
/// the work survives on its English edition and the `en`↔`raw` pair, whose
/// other side is in `Originals`, is counted by nobody: a tile drawing `⇄ 1`
/// beside `editions: 1` would claim a pair it shows half of. The `None` call is
/// the contrast: nothing changes between the two but that argument.
#[test]
fn a_library_narrows_the_aligned_count_and_not_only_the_other_three() {
    let (library, en_id, raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");
    raw_in_a_library_of_its_own(&library, raw_id);

    let conn = library.conn();
    let english_library: i64 = crate::test_support::library_of_root(&conn, en_id);
    assert!(
        ![en_id, raw_id].contains(&english_library),
        "library {english_library} shares a directory's id"
    );
    let all = series(&conn, &Access::Every, 1, None).expect("lists series");
    let whole = all.first().expect("one series");
    assert_eq!(whole.editions, 2, "unnarrowed, both editions are visible");
    assert_eq!(whole.aligned, 1, "and the pair they form is counted");

    let english = series(&conn, &Access::Every, 1, Some(english_library)).expect("lists series");
    let card = english.first().expect("one series");
    assert_eq!(card.works, 1, "the work survives on its English edition");
    assert_eq!(card.editions, 1, "which is the only one in this library");
    assert_eq!(
        card.aligned, 0,
        "so the pair, whose other side is in another library, is counted by nobody"
    );
}

/// **The positive half**, without which the test above passes on a filter
/// that answers false for every alignment there is — the hole
/// `an_alignment_wholly_inside_the_grant_is_counted_by_both` fills for the
/// grant.
///
/// Both directories are in Manga and the grant names both, so the narrowing reads
/// two directories and the pair survives with both its editions.
#[test]
fn a_library_keeps_a_pair_whose_two_editions_are_both_in_it() {
    let (library, en_id, raw_id, _en_dir, _raw_dir) = two_root_library();
    let ids = work_ids(&library);
    align(&library, ids[0], "en", "raw");

    let conn = library.conn();
    let manga: i64 = crate::test_support::library_of_root(&conn, en_id);
    let grant = Access::Only {
        roots: vec![en_id, raw_id],
        libraries: vec![manga],
    };
    let cards = series(&conn, &grant, 1, Some(manga)).expect("lists series");
    let card = cards.first().expect("one series");
    assert_eq!(
        card.editions, 2,
        "both editions are in the library asked for"
    );
    assert_eq!(
        card.aligned, 1,
        "so the pair they form survives the narrowing as well as the grant"
    );
}

#[test]
fn status_lists_each_library_once_by_name_with_case_folded() {
    let s = two_library_store();
    let conn = s.library.conn();
    let names: Vec<String> = status(&conn, &Access::Every)
        .expect("reads")
        .libraries
        .into_iter()
        .map(|l| l.name)
        .collect();
    assert_eq!(
        names,
        vec!["comics".to_string(), "Manga".to_string()],
        "two directories make one entry, and lower-case `comics` sorts first"
    );
}

/// The slugs of the works with a member under each library's directories. The
/// raw directory is relabelled into comics with no derive after it, as a move
/// leaves it, so Manga's work is under both libraries' directories.
#[test]
fn held_in_answers_the_slugs_of_the_works_under_a_librarys_directories() {
    let s = two_library_store();
    let conn = s.library.conn();
    let dirs = [s.en_root, s.raw_root, s.comics_root];
    assert!(
        !dirs.contains(&s.manga) && !dirs.contains(&s.comics),
        "libraries {} and {} share a directory's id: {dirs:?}",
        s.manga,
        s.comics
    );
    conn.execute(
        "UPDATE library_root SET library_id = ?1 WHERE root_id = ?2",
        [s.comics, s.raw_root],
    )
    .expect("relabels the raw directory");
    let under = |these: &[i64]| -> HashSet<String> {
        let holes = holes(these.len());
        conn.prepare(&format!(
            "SELECT DISTINCT w.slug FROM work w
               JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE m.root_id IN ({holes})"
        ))
        .expect("prepares")
        .query_map(params_from_iter(these), |r| r.get(0))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads")
    };

    let manga = held_in(&conn, s.manga).expect("reads Manga's");
    let comics = held_in(&conn, s.comics).expect("reads comics'");
    assert_eq!(manga.len(), 1, "Manga's one work: {manga:?}");
    assert_eq!(
        comics.len(),
        3,
        "comics' `Comics Series` and `Other`, and Manga's work: {comics:?}"
    );
    assert_eq!(manga, under(&[s.en_root]));
    assert_eq!(comics, under(&[s.raw_root, s.comics_root]));
    assert!(
        manga.is_subset(&comics),
        "Manga's work is under both: {manga:?} {comics:?}"
    );
}

#[test]
fn status_lists_only_the_libraries_the_grant_names() {
    let s = two_library_store();
    let conn = s.library.conn();
    let grant = Access::Only {
        roots: vec![s.en_root, s.raw_root],
        libraries: vec![s.manga],
    };
    let restricted = status(&conn, &grant).expect("reads");
    let ids: Vec<i64> = restricted.libraries.iter().map(|l| l.id).collect();
    assert_eq!(ids, vec![s.manga]);
}

/// The titles of `cards`, in the order listed.
fn titles(cards: Vec<SeriesCard>) -> Vec<String> {
    cards.into_iter().map(|card| card.title).collect()
}

/// Grants list, reach does not: Manga's account reaches Kids' directory and
/// is not listed Kids, and Kids' account is not listed Manga.
#[test]
fn status_lists_the_libraries_granted_and_not_those_reached() {
    let n = crate::reach::tests::nested_libraries(false);
    let conn = n.library.conn();
    let listed = |reader: i64| -> Vec<i64> {
        let access = crate::account::access_for(&conn, reader).expect("reads");
        status(&conn, &access)
            .expect("lists libraries")
            .libraries
            .into_iter()
            .map(|entry| entry.id)
            .collect()
    };
    assert_eq!(listed(n.manga_reader), vec![n.manga]);
    assert_eq!(listed(n.kids_reader), vec![n.kids]);
    assert_eq!(
        status(&conn, &Access::Every)
            .expect("lists libraries")
            .libraries
            .len(),
        2,
        "every library for an administrator"
    );
}

/// A library opens for an account granted it, and shows the books its
/// directories reach; it does not open for an account that only reaches it,
/// or for one whose grant sits inside it.
#[test]
fn a_library_opens_only_where_granted_and_shows_what_it_reaches() {
    let n = crate::reach::tests::nested_libraries(false);
    let conn = n.library.conn();
    let manga = crate::account::access_for(&conn, n.manga_reader).expect("reads");
    let kids = crate::account::access_for(&conn, n.kids_reader).expect("reads");

    assert_eq!(
        library_scope(&conn, &manga, n.kids).expect("reads"),
        None,
        "Manga's account reaches Kids' directory and is not granted Kids"
    );
    let scope = library_scope(&conn, &manga, n.manga)
        .expect("reads")
        .expect("Manga opens for its account");
    assert_eq!(scope.dirs, vec![n.m, n.m_kids]);
    assert_eq!(
        titles(series(&conn, &manga, n.manga_reader, Some(n.manga)).expect("lists")),
        ["Kids Book", "Manga Book"]
    );

    assert_eq!(
        library_scope(&conn, &kids, n.manga).expect("reads"),
        None,
        "Kids' account is not granted Manga"
    );
    assert!(
        series(&conn, &kids, n.kids_reader, Some(n.manga))
            .expect("lists")
            .is_empty()
    );
}

/// An outer directory's pattern takes the nested directory out of the outer
/// library's page, at once, and leaves the nested library's own page alone.
#[test]
fn a_directory_the_outer_excludes_leaves_its_page_and_stays_on_its_own() {
    let n = crate::reach::tests::nested_libraries(false);
    let conn = n.library.conn();
    conn.execute(
        "UPDATE root SET exclude_globs = 'kids/' WHERE id = ?1",
        [n.m],
    )
    .expect("excludes kids/ from Manga's directory");
    let manga = crate::account::access_for(&conn, n.manga_reader).expect("reads");
    let kids = crate::account::access_for(&conn, n.kids_reader).expect("reads");

    assert_eq!(
        titles(series(&conn, &Access::Every, 1, Some(n.manga)).expect("lists")),
        ["Manga Book"]
    );
    assert_eq!(
        titles(series(&conn, &manga, n.manga_reader, Some(n.manga)).expect("lists")),
        ["Manga Book"]
    );
    assert_eq!(
        titles(series(&conn, &kids, n.kids_reader, Some(n.kids)).expect("lists")),
        ["Kids Book"]
    );
    assert_eq!(
        titles(series(&conn, &kids, n.kids_reader, None).expect("lists")),
        ["Kids Book"]
    );
}

/// Two deep, `m` excluding `kids/tiny`: Manga's page shows Kids' book and not
/// Tiny's, though Kids reaches Tiny. The page reads the scope's directories
/// as they are; reaching again from them would add Tiny through Kids.
#[test]
fn a_library_page_reads_its_reach_and_does_not_reach_again_from_it() {
    let n = crate::reach::tests::nested_libraries(true);
    let tiny = n.m_kids_tiny.expect("the third directory");
    let conn = n.library.conn();
    conn.execute(
        "UPDATE root SET exclude_globs = 'kids/tiny' WHERE id = ?1",
        [n.m],
    )
    .expect("excludes kids/tiny from Manga's directory");

    let scope = library_scope(&conn, &Access::Every, n.manga)
        .expect("reads")
        .expect("Manga opens");
    assert_eq!(scope.dirs, vec![n.m, n.m_kids]);
    assert_eq!(
        titles(series(&conn, &Access::Every, 1, Some(n.manga)).expect("lists")),
        ["Kids Book", "Manga Book"]
    );
    let manga = crate::account::access_for(&conn, n.manga_reader).expect("reads");
    assert_eq!(
        titles(series(&conn, &manga, n.manga_reader, Some(n.manga)).expect("lists")),
        ["Kids Book", "Manga Book"]
    );
    assert_eq!(
        library_scope(&conn, &Access::Every, n.kids)
            .expect("reads")
            .expect("Kids opens")
            .dirs,
        vec![n.m_kids, tiny],
        "Kids reaches Tiny by its own patterns"
    );
}

/// Spec §4's N: the works held in Manga are those under the directories it
/// reaches, Kids' among them; Kids holds its own alone.
#[test]
fn held_in_names_the_works_under_the_directories_a_library_reaches() {
    let n = crate::reach::tests::nested_libraries(false);
    let conn = n.library.conn();
    // Each directory holds one work, its own book's.
    let slug_under = |dir: i64| -> String {
        conn.query_row(
            "SELECT w.slug FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id WHERE m.root_id = ?1",
            [dir],
            |r| r.get(0),
        )
        .expect("the work under the directory")
    };

    assert_eq!(
        held_in(&conn, n.manga).expect("reads Manga's"),
        HashSet::from([slug_under(n.m), slug_under(n.m_kids)])
    );
    assert_eq!(
        held_in(&conn, n.kids).expect("reads Kids'"),
        HashSet::from([slug_under(n.m_kids)])
    );
}

/// Per library: a scan of one library's directory says nothing of another's.
///
/// **The libraries are numbered 70 and 80**, apart from their directories, so a
/// status that read a library id as a directory id (`d.root_id = l.id`, with no
/// `JOIN root`) cannot find the walked directory's rows under a library of the
/// same number and pass.
#[test]
fn scanned_is_true_only_for_a_library_one_of_whose_dirs_was_walked() {
    let walked = crate::tests::tempdir("browse-walked");
    write_pages(&walked.path().join("Series").join("Series - v01"), 1);
    let unwalked = crate::tests::tempdir("browse-unwalked");
    write_pages(&unwalked.path().join("Other").join("Other - v01"), 1);
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute(
        "INSERT INTO library (id, name) VALUES (70, 'Walked'), (80, 'Unwalked')",
        [],
    )
    .expect("two libraries, numbered apart from their directories");
    let a =
        scan::add_root_in(&conn, walked.path(), scan::InLibrary::Named("Walked")).expect("adds");
    let b = scan::add_root_in(&conn, unwalked.path(), scan::InLibrary::Named("Unwalked"))
        .expect("adds");
    let filed: Vec<(i64, i64)> = conn
        .prepare("SELECT root_id, library_id FROM library_root ORDER BY root_id")
        .expect("prepares")
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads");
    assert_eq!(
        filed,
        vec![(a.id, 70), (b.id, 80)],
        "each directory in its library"
    );
    assert!(
        filed
            .iter()
            .all(|(_, library)| filed.iter().all(|(dir, _)| dir != library)),
        "no library's id is a directory's: {filed:?}"
    );
    let before = status(&conn, &Access::Every).expect("reads");
    assert!(
        before.libraries.iter().all(|l| !l.scanned),
        "nothing walked yet"
    );
    scan::scan_root(&conn, &a).expect("scans one");
    let after = status(&conn, &Access::Every).expect("reads");
    let flags: Vec<(String, bool)> = after
        .libraries
        .into_iter()
        .map(|l| (l.name, l.scanned))
        .collect();
    assert_eq!(
        flags,
        vec![
            ("Unwalked".to_string(), false),
            ("Walked".to_string(), true)
        ]
    );
}

/// A first scan cancelled while hashing leaves the walk's rows and no last
/// scan, and its library has no works yet: a reader is told "Not read yet",
/// not "nothing here" (spec §7, "A paused, never-scanned library").
#[test]
fn a_library_whose_cancelled_first_scan_committed_its_walk_reads_not_scanned() {
    let walked = crate::tests::tempdir("browse-cancelled-first-scan");
    write_pages(&walked.path().join("Series").join("Series - v01"), 1);
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let root = scan::add_root(&conn, walked.path()).expect("adds");
    let roots = std::slice::from_ref(&root);
    let scanned = |conn: &Connection| -> Vec<bool> {
        let listed = status(conn, &Access::Every).expect("reads").libraries;
        listed.into_iter().map(|l| l.scanned).collect()
    };

    let held = scan::last_scans(&conn, roots).expect("reads the last scan");
    scan::scan_root(&conn, &root).expect("walks");
    let walked_reads = scanned(&conn);
    scan::mark_cancelled(&conn, &held).expect("marks it cancelled");

    let rows: i64 = conn
        .query_row(
            "SELECT count(*) FROM dir_state WHERE root_id = ?1",
            [root.id],
            |r| r.get(0),
        )
        .expect("counts the walk's rows");
    assert!(rows > 0, "sanity: the walk's rows stay");
    assert_eq!(
        (walked_reads, scanned(&conn)),
        (vec![true], vec![false]),
        "(walked, cancelled)"
    );
}

/// A two-character Japanese query is a real word, and trigram answers it with
/// silence — so `search` answers it with `LIKE`.
///
/// `花嫁` is the second half of `五等分の花嫁` and two characters long: below
/// trigram's window, above nothing.
#[test]
fn a_query_too_short_for_trigram_is_answered_by_like() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO series_title (series_id, title, kind, is_primary)
         SELECT id, '五等分の花嫁', 'native', 0 FROM series LIMIT 1",
        [],
    )
    .expect("gives the series its native title");

    let hits = search(&conn, &Access::Every, 1, "花嫁", None).expect("searches");
    assert_eq!(
        hits.series.len(),
        1,
        "two characters must still find the shelf"
    );

    let long = search(&conn, &Access::Every, 1, "分の花嫁", None).expect("searches");
    assert_eq!(
        long.series.len(),
        1,
        "and four characters go through the index instead"
    );
}

/// An issue's title marks its number (`Batman #N`), which a reader types
/// without the mark, or with the zeros of the file's name.
#[test]
fn search_finds_an_issue_by_its_number_however_it_is_typed() {
    let library = Library::open_in_memory().expect("in-memory");
    import_a_work(&library, "Placeholder", "/issue/taiyaku.json");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO series (id, sort_title) VALUES (1, 'Zeta');
         UPDATE work SET series_id = 1;",
    )
    .expect("files the work under a name no query holds");

    for (title, query, found) in [
        ("Batman #236", "Batman 236", true),
        ("Batman #236", "batman236", true),
        ("Batman #236", "Batman 23", true),
        ("Batman #236", "Batman #236", true),
        ("Batman #236", "#236", true),
        ("Batman #236", "236", true),
        ("Batman #236", "Batman 36", false),
        ("Batman #236", "Batman 237", false),
        ("Batman #236", "Superman 236", false),
        // Only a number typed with zeros is matched with zeros.
        ("Earth 1 #5", "100", false),
        ("Blueberry #10 - General Golden Mane", "Blueberry 10", true),
        (
            "Blueberry #10 - General Golden Mane",
            "blueberry 10 general",
            true,
        ),
        ("Superman #-1", "Superman -1", true),
        ("Batman #24A", "Batman 024a", true),
        ("Animal Man #0.5", "Animal Man 0.5", true),
        // The zeros of the file's name.
        ("Aquaman #12", "Aquaman 012", true),
        ("Aquaman #12", "Aquaman #012", true),
        ("Aquaman #12", "Aquaman 0012", true),
        ("Aquaman #12", "aquaman012", true),
        ("Aquaman #12", "012", true),
        ("Aquaman #12", "#012", true),
        ("Aquaman #120", "Aquaman 012", false),
        ("Aquaman #17", "007", false),
        ("Aquaman #12", "Aquaman 0000000012", false),
        // One number of several is the issue's.
        ("Area 51 #12", "Area 51 12", true),
        ("Agent 007 #12", "Agent 007 12", true),
        ("Agent 007 #12", "Agent 007 012", true),
        ("Agent 007 #12", "Agent 007 #012", true),
        // A number without a mark is found as it is written.
        ("Batman 236 (1971)", "Batman 236", true),
        ("Batman 236 (1971)", "#236", false),
        ("Batman 236 (1971)", "Batman #236", false),
        ("Batman 12", "Batman 012", false),
        ("Batman 12", "Batman #012", false),
        ("Batman 012", "#012", false),
        // Nor is every `#` a number's.
        ("C# Primer", "C#", true),
        ("C# Primer", "C Primer", false),
        ("C# Primer #7", "C# Primer 7", true),
        ("C# Primer #7", "C Primer 7", false),
    ] {
        conn.execute("UPDATE work SET title = ?1", [title])
            .expect("names the work");
        let hits = search(&conn, &Access::Every, 1, query, None).expect("searches");
        assert_eq!(hits.series.len() == 1, found, "`{query}` for `{title}`");
        assert!(hits.unfiled.is_empty());
    }
}

/// A bare number is inside `#N` as it stands, in the middle of a word. Read as
/// typed it is a whole word, and ranks with the titles that have no mark.
#[test]
fn search_ranks_an_issues_number_typed_bare_as_a_whole_word() {
    let library = Library::open_in_memory().expect("in-memory");
    let titles = ["Batman #236", "Alpha 2360", "Batman 236 Annual"];
    for title in titles {
        import_a_work(&library, title, &format!("/{title}/taiyaku.json"));
    }
    let conn = library.conn();
    let found = |query| -> Vec<String> {
        let hits = search(&conn, &Access::Every, 1, query, None).expect("searches");
        hits.unfiled.into_iter().map(|work| work.title).collect()
    };

    assert_eq!(
        found("236"),
        ["Batman 236 Annual", "Batman #236", "Alpha 2360"],
        "the whole words by title, then the start of one"
    );
    assert_eq!(
        found("Batman 236"),
        ["Batman #236", "Batman 236 Annual"],
        "the whole title, then the start of one"
    );
}

/// Wildcards typed into the search box are literals rather than pattern operators.
#[test]
fn a_wildcard_typed_into_the_search_box_is_a_literal() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();

    for wildcard in ["%", "_"] {
        let hits = search(&conn, &Access::Every, 1, wildcard, None).expect("searches");
        assert!(
            hits.series.is_empty() && hits.unfiled.is_empty(),
            "`{wildcard}` is a character to look for, not an operator"
        );
    }
    drop(conn);

    import_a_work(&library, "100％ Real", "/literal/taiyaku.json");
    let conn = library.conn();
    let hits = search(&conn, &Access::Every, 1, "%", None).expect("searches");
    assert!(hits.series.is_empty());
    assert_eq!(hits.unfiled.len(), 1);
    assert_eq!(hits.unfiled[0].title, "100％ Real");
}

/// A backslash typed into the search box is a literal too — pinned
/// separately from `%` and `_` because an empty-result assertion cannot
/// tell an escaped backslash from an unescaped one.
///
/// Unescaped, `%` and `_` each match *every* row of a fixture, which the
/// "expect nothing" assertion above catches. An unescaped `\` does the
/// opposite — it escapes the query's own trailing `%` in
/// `title LIKE '%' || ? || '%' ESCAPE '\'`, so the pattern becomes "ends with
/// a literal `%`" and matches *nothing*, same as the correctly-escaped form.
/// A fixture with no backslash in any title makes the two behaviours
/// indistinguishable by an empty-result check. The only assertion that tells
/// them apart is a positive one: give a work a title that contains a literal
/// backslash and expect to find it.
#[test]
fn a_backslash_typed_into_the_search_box_is_a_literal() {
    let (library, _, _, _en, _raw) = two_root_library();
    import_a_work(&library, "Placeholder", "/x/taiyaku.json");
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET title = 'back\\slash' WHERE series_id IS NULL",
        [],
    )
    .expect("gives the unfiled work a title with a literal backslash");

    let hits = search(&conn, &Access::Every, 1, "\\", None).expect("searches");
    assert_eq!(
        hits.unfiled.len(),
        1,
        "a literal backslash in the query must still find the work that has one"
    );
}

/// An unfiled work is reachable by a short query too — the `LIKE` path has to
/// cover both indexes, not only the series one.
#[test]
fn a_short_query_finds_an_unfiled_work_by_its_own_title() {
    let (library, _, _, _en, _raw) = two_root_library();
    // `two_root_library` files its one work into a series; an unfiled work
    // needs an import, same as `search_finds_an_unfiled_work_by_its_own_title`
    // above. Without this, the `UPDATE` below renames zero rows.
    import_a_work(&library, "Placeholder", "/x/taiyaku.json");
    let conn = library.conn();
    conn.execute("UPDATE work SET title = '花嫁' WHERE series_id IS NULL", [])
        .expect("renames the unfiled work");

    let hits = search(&conn, &Access::Every, 1, "花嫁", None).expect("searches");
    assert_eq!(
        hits.unfiled.len(),
        1,
        "the unfiled index needs the same fallback"
    );
}

/// A query below the trigram minimum still finds a series by its work's title.
#[test]
fn a_short_query_matching_a_works_title_drags_its_series_in() {
    let (library, _, _, _en, _raw) = two_root_library();
    let conn = library.conn();
    conn.execute(
        "UPDATE work SET title = '花嫁' WHERE series_id IS NOT NULL",
        [],
    )
    .expect("gives the work a title its series does not carry");

    let hits = search(&conn, &Access::Every, 1, "花嫁", None).expect("searches");
    assert_eq!(
        hits.series.len(),
        1,
        "a work's own short title must still surface the series it belongs to"
    );
}

/// A series alias never makes a series outside the grant visible.
#[test]
fn a_short_query_is_filtered_by_the_grant_like_a_long_one() {
    let (library, _en_root, raw_root, _en, _raw) = two_root_library();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO series_title (series_id, title, kind, is_primary)
         SELECT id, '五等分の花嫁', 'native', 0 FROM series LIMIT 1",
        [],
    )
    .expect("native title");

    let unrestricted = search(&conn, &Access::Every, 1, "花嫁", None).expect("searches");
    assert_eq!(unrestricted.series.len(), 1, "`Every` sees it");

    let granted = search(&conn, &Access::roots(vec![raw_root]), 1, "花嫁", None).expect("searches");
    assert_eq!(
        granted.series.len(),
        1,
        "a grant covering an edition of it still sees it"
    );

    let elsewhere = search(&conn, &Access::roots(vec![9999]), 1, "花嫁", None).expect("searches");
    assert!(
        elsewhere.series.is_empty(),
        "a grant covering nothing sees nothing, however the query was answered"
    );
}

/// With no library asked for, search reads the whole grant: a series whose
/// two editions are under two granted directories is found with both of them.
/// `search_narrowed_to_a_library_finds_only_its_series` is the narrowed half.
#[test]
fn search_with_no_library_spans_the_whole_grant() {
    let (library, en_root, raw_root, _en, _raw) = two_root_library();
    let conn = library.conn();

    let both = search(
        &conn,
        &Access::roots(vec![en_root, raw_root]),
        1,
        "Series",
        None,
    )
    .expect("searches");
    assert_eq!(
        both.series.len(),
        1,
        "the series is found through the grant covering both its roots"
    );
    let card = both.series.first().expect("one series");
    assert_eq!(
        card.editions, 2,
        "and it carries both editions, one under each granted directory"
    );
}

/// O62. `scan::forget_unseen` deletes a `scan_entry` row for a file it no
/// longer meets while the `member` row survives, so the difference between
/// the two tables is the whole fact — no new column, no new state machine.
///
/// **Discriminates rather than degenerates.** `here.cbz` keeps its
/// `scan_entry` and must NOT be counted; `gone.cbz` has none and must be. A
/// query that counted every member (2), counted none (0), or whose
/// `ltrim`/`substr` arithmetic failed to match `here.cbz` back to its
/// `scan_entry` at all (which would also misfire as `here.cbz` being
/// "missing", making the total 2) all disagree with the answer this asserts.
///
/// `scan_entry`'s `kind`, `size` and `mtime` are `NOT NULL` with no default.
#[test]
fn an_edition_whose_file_has_left_the_disk_reports_it_missing() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 'w', 'W', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES (1, 1, 'en', 'en');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/here.cbz', 'a', 10, 1),
                (2, 1, 1, '/library/gone.cbz', 'b', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, size, mtime)
         VALUES (1, 'here.cbz', 'file', 100, 0);",
    )
    .expect("seeding");

    let missing = missing_for(&conn, &Access::Every, 1);

    assert_eq!(
        missing, 1,
        "the scanner deletes `scan_entry` rows for files it no longer meets \
         while `member` rows survive — that difference is the whole fact"
    );
}

/// **O73: `missing_by_edition` must take the caller's grant.**
/// `member_clause`'s own doc records that a merged edition — two roots with no
/// `edition_key`, reachable in the default configuration rather than in a
/// corner — is exactly the shape that leaks when a count ignores the grant.
///
/// `merged_edition_library` gives one edition two members, one under each
/// root. Both are made to look gone from disk the way
/// `one_series_returns_the_series_and_its_works` simulates
/// `scan::forget_unseen`: delete the `scan_entry` row, leave `member` alone.
///
/// **A grant test, not a count test.** A caller granted only root `a` must be
/// told about **one** missing file — its own — never root `b`'s, which it
/// cannot see at all. `Every` is unrestricted and must still see both:
/// `member_clause` returns an empty string for that case, so the query is
/// unchanged, and asserting only the restricted half would not notice that
/// path breaking.
#[test]
fn a_restricted_grant_counts_only_the_missing_members_it_may_see() {
    let (library, a_id, b_id, _a, _b) = merged_edition_library();
    let conn = library.conn();
    let edition_id: i64 = conn
        .query_row("SELECT id FROM edition LIMIT 1", [], |row| row.get(0))
        .expect("the merged edition");

    conn.execute("DELETE FROM scan_entry WHERE root_id = ?1", [a_id])
        .expect("simulates forget_unseen dropping root a's file");
    conn.execute("DELETE FROM scan_entry WHERE root_id = ?1", [b_id])
        .expect("simulates forget_unseen dropping root b's file");

    let unrestricted = missing_for(&conn, &Access::Every, edition_id);
    assert_eq!(
        unrestricted, 2,
        "`Every` still sees both roots' missing members"
    );

    let restricted = missing_for(&conn, &Access::roots(vec![a_id]), edition_id);
    assert_eq!(
        restricted, 1,
        "a grant naming only root a is told about its one missing member, \
         not root b's, which it cannot see at all"
    );
}

/// One edition of each kind, and a third whose file no scan recorded, which
/// is no book: a query that matched every member, or matched by path alone,
/// would name more than the one.
#[test]
fn an_edition_walked_as_a_reflowable_epub_is_a_book() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k', 'w', 'W', 'ltr', 'en');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'ko', 'ko'), (2, 1, 'en', 'en'), (3, 1, 'fr', 'fr');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/ko.cbz', 'b', 120, 1),
                (2, 2, 0, '/library/en.epub', 'a', 3248, 1),
                (3, 3, 0, '/library/fr.epub', 'c', 900, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'en.epub', 'file', 'epub-reflow', 100, 0),
                (1, 'ko.cbz', 'file', 'zip', 100, 0);",
    )
    .expect("seeding");

    let books = books_among(&conn, &[1, 2, 3]).expect("lists");

    assert_eq!(books, HashSet::from([2]));
}

/// One edition's missing count, as [`missing_by_edition`] answers it.
///
/// It answers a map (O85) in which an edition with nothing missing has no row
/// at all — so absence reads as zero here, at the one place these tests ask.
fn missing_for(conn: &Connection, access: &Access, edition_id: i64) -> usize {
    missing_by_edition(conn, access, &[edition_id])
        .expect("counts")
        .get(&edition_id)
        .copied()
        .unwrap_or(0)
}

/// Two roots (`en`, `raw`), one series, `volumes` volumes in each.
///
/// O85's check needs two libraries whose *only* difference is how many works
/// the series holds, so the count it compares can be attributed to that and
/// nothing else. Each root names its own edition key, so every work carries
/// two editions and the per-edition half of the N+1 is reachable.
fn library_with_volumes(volumes: usize) -> (Library, crate::tests::TempDir, crate::tests::TempDir) {
    let library = Library::open_in_memory().expect("in-memory");
    let (en, raw) = scan_two_editions(&library, volumes);
    (library, en, raw)
}

fn scan_two_editions(
    library: &Library,
    volumes: usize,
) -> (crate::tests::TempDir, crate::tests::TempDir) {
    let en = crate::tests::tempdir("browse-count-en");
    let raw = crate::tests::tempdir("browse-count-raw");
    for v in 1..=volumes {
        let name = format!("Series - v{v:02}");
        write_pages(&en.path().join("Series").join(&name), 2);
        write_pages(&raw.path().join("Series").join(&name), 2);
    }

    {
        let conn = library.conn();
        // Directories of one library, as `two_root_library`'s are and for its
        // reason.
        let en_root =
            scan::add_root_in(&conn, en.path(), scan::InLibrary::Named("Manga")).expect("adds en");
        let raw_root = scan::add_root_in(&conn, raw.path(), scan::InLibrary::Named("Manga"))
            .expect("adds raw");
        conn.execute(
            "UPDATE root SET edition_key = 'en' WHERE id = ?1",
            [en_root.id],
        )
        .expect("names the English root's edition");
        conn.execute(
            "UPDATE root SET edition_key = 'raw' WHERE id = ?1",
            [raw_root.id],
        )
        .expect("names the raw root's edition");
        for id in [en_root.id, raw_root.id] {
            let root = scan::roots(&conn)
                .expect("re-reads the roots")
                .into_iter()
                .find(|r| r.id == id)
                .expect("the root just added");
            scan::scan_root(&conn, &root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
    }
    (en, raw)
}

/// How many SQL statements one `one_series` listing issues.
fn statements_listing_series(library: &Library) -> (usize, usize) {
    let conn = library.conn();
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("reads the series");

    STATEMENTS.with(|c| c.set(0));
    let (_card, works) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads")
        .expect("the series is visible");
    (STATEMENTS.with(std::cell::Cell::get), works.len())
}

/// **O85.** Listing a series must not issue one query per work for its
/// editions, and one per edition for what is missing: that is an N+1 nested
/// inside an N+1.
///
/// Scale invariance rather than a constant: the number itself is an
/// implementation detail that a later join may legitimately move, while "the
/// cost does not grow with the set" is the property O85 is about. A test
/// asserting a literal would have to be edited by the very change that breaks
/// it.
#[test]
fn listing_a_series_costs_the_same_number_of_statements_however_many_works_it_holds() {
    let (small_lib, _sen, _sraw) = library_with_volumes(2);
    let (large_lib, _len, _lraw) = library_with_volumes(6);

    let (small, small_works) = statements_listing_series(&small_lib);
    let (large, large_works) = statements_listing_series(&large_lib);

    assert_eq!(small_works, 2, "the small fixture's works");
    assert_eq!(large_works, 6, "the large fixture's works");
    assert_eq!(
        small, large,
        "a {small_works}-work series cost {small} statements and a \
         {large_works}-work one cost {large}: the listing's cost must not \
         grow with the number of works or editions in it",
    );
}

/// **The batched edition listing under a restricted grant, across more than one
/// work.**
///
/// [`editions_by_work`] binds its roots twice and then a generated
/// `IN (?,?,…)` of work ids, so both the placeholder count and the binding
/// order scale with the set. Every other grant test in this module asks about a
/// **single** work — `two_root_library` holds one volume — and an `IN` list of
/// one cannot show a mis-sized list or an off-by-one in the order the
/// parameters are pushed.
///
/// **The grant is on `raw`, the root added *second*, and that is the whole
/// point of the fixture.** Granting `en` — root id 1, against work ids 1, 2 and
/// 3 — cannot distinguish the correct binding from one that pushes the work ids
/// before the second root group: the swapped parameters read `{w2, w3, r}` for
/// the `IN` list, which is `{2, 3, 1}`, *the same set* as `{1, 2, 3}`, and the
/// misplaced root id is `w1`, which is `1`, the granted root. Right and wrong
/// render identically.
#[test]
fn a_restricted_grant_hides_its_edition_in_every_work_of_a_series() {
    let (library, _en, _raw) = library_with_volumes(3);
    let conn = library.conn();
    let raw_id: i64 = conn
        .query_row("SELECT id FROM root WHERE edition_key = 'raw'", [], |row| {
            row.get(0)
        })
        .expect("the raw root");
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("the series");

    let (_card, unrestricted) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads")
        .expect("visible");
    assert_eq!(unrestricted.len(), 3, "three volumes");
    for work in &unrestricted {
        assert_eq!(
            work.editions.len(),
            2,
            "`Every` is unrestricted, so every work keeps both editions"
        );
    }

    let (_card, restricted) = one_series(&conn, &Access::roots(vec![raw_id]), 1, series_id, None)
        .expect("reads")
        .expect("visible");
    assert_eq!(restricted.len(), 3, "the works themselves all survive");
    for work in &restricted {
        let keys: Vec<&str> = work.editions.iter().map(|e| e.key.as_str()).collect();
        assert_eq!(
            keys,
            vec!["raw"],
            "work {:?} must keep only the granted root's edition — the en one \
             is hidden in every work of the set, not just the first",
            work.slug
        );
    }
}

/// **O84: `opens` is the edition the reader will actually open, not the hub.**
///
/// `startup.ts` calls `reading::restore(progress, hub, resolver)`, which takes
/// the stored position's edition when the resolver knows it and the hub
/// otherwise, and `api.ts::getProgress` hands it the head of a newest-first
/// list. This is that rule, server-side, and the three cases are the three
/// branches of it.
///
/// The hub is read out of the row rather than written here as `"en"`: which
/// edition derivation picks is `derive`'s business, and a test asserting the
/// letter of it would fail for the wrong reason the day that changes.
#[test]
fn opens_names_the_stored_position_and_falls_back_to_the_hub() {
    let (library, _en, _raw) = library_with_volumes(1);
    let conn = library.conn();
    let work_id: i64 = conn
        .query_row("SELECT id FROM work LIMIT 1", [], |row| row.get(0))
        .expect("the work");
    let hub: String = conn
        .query_row("SELECT hub FROM work LIMIT 1", [], |row| row.get(0))
        .expect("its hub");
    let other = if hub == "en" { "raw" } else { "en" };
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("the series");
    let read = |access: &Access| {
        one_series(&conn, access, 1, series_id, None)
            .expect("reads")
            .expect("visible")
            .1
            .remove(0)
            .opens
    };

    assert_eq!(
        read(&Access::Every),
        hub,
        "no position at all opens the hub"
    );

    state::put_progress(
        &conn,
        work_id,
        1,
        &Progress {
            edition: other.into(),
            slot: 0,
        },
    )
    .expect("a position in the non-hub edition");
    assert_eq!(
        read(&Access::Every),
        other,
        "a stored position opens its own edition, not the hub — this is the \
         whole of O84, and the case a hub-only field cannot express"
    );

    // The grant that hides the edition the position names. `restore` answers
    // the hub there because `resolver.slotCount` answers `undefined`, and this
    // must agree with it.
    let hub_root: i64 = conn
        .query_row(
            "SELECT id FROM root WHERE edition_key = ?1",
            [&hub],
            |row| row.get(0),
        )
        .expect("the hub's root");
    assert_eq!(
        read(&Access::roots(vec![hub_root])),
        hub,
        "a position naming an edition this grant hides falls back to the hub, \
         exactly as `restore` does when the resolver does not know it"
    );
}

/// **A grant that hides the hub substitutes, and `opens` has to substitute the
/// same way.**
///
/// `routes::filter_sidecar_editions` replaces a hidden hub with the first
/// surviving edition in key order before the reader ever sees the document —
/// its own doc says so, and `browse::cover_target` names the same trap for a
/// series cover. So the reader opens that substitute, and an `opens` still
/// naming the hidden hub would point `library.ts`'s `unreadable` at an edition
/// that is neither on the screen nor ever opened: `find` answers `undefined`,
/// the guard answers "readable", and whatever the substitute has actually lost
/// goes unasked.
#[test]
fn opens_substitutes_the_first_visible_edition_when_the_grant_hides_the_hub() {
    let (library, _en, _raw) = library_with_volumes(1);
    let conn = library.conn();
    let hub: String = conn
        .query_row("SELECT hub FROM work LIMIT 1", [], |row| row.get(0))
        .expect("its hub");
    let other = if hub == "en" { "raw" } else { "en" };
    let other_root: i64 = conn
        .query_row(
            "SELECT id FROM root WHERE edition_key = ?1",
            [other],
            |row| row.get(0),
        )
        .expect("the non-hub root");
    let series_id: i64 = conn
        .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
        .expect("the series");

    let card = one_series(&conn, &Access::roots(vec![other_root]), 1, series_id, None)
        .expect("reads")
        .expect("visible")
        .1
        .remove(0);

    assert_eq!(
        card.editions
            .iter()
            .map(|e| e.key.as_str())
            .collect::<Vec<_>>(),
        vec![other],
        "the grant leaves only the non-hub edition"
    );
    assert_eq!(
        card.opens, other,
        "`opens` must name an edition this caller can actually see — the hub \
         is hidden here, and `filter_sidecar_editions` will hand the reader \
         this one instead"
    );
}

/// **O114.** `PATCH /api/library/series/{id}` accepts a title list with no
/// entry marked primary. `sort_title` is the scan's key and a correction does
/// not move it, so the grid falls back to the first title the series holds
/// before the scanned name — text the correction may have removed.
#[test]
fn a_series_with_no_primary_title_is_shown_by_its_first_title_not_its_scanned_name() {
    let tree = crate::scan::tests::fixture();
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, tree.path()).expect("add");
    scan::scan_root(&conn, &root).expect("scan");
    derive::derive(&conn).expect("derive");
    let series_id: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'Go-Toubun no Hanayome'",
            [],
            |r| r.get(0),
        )
        .expect("the scanned series");
    crate::librarydoc::set_series_titles(
        &conn,
        series_id,
        &[
            crate::librarydoc::SeriesTitle {
                title: "五等分の花嫁".to_string(),
                kind: crate::librarydoc::TitleKind::Native,
                primary: false,
            },
            crate::librarydoc::SeriesTitle {
                title: "The Quintessential Quintuplets".to_string(),
                kind: crate::librarydoc::TitleKind::English,
                primary: false,
            },
        ],
    )
    .expect("corrects the titles");

    let cards = series(&conn, &Access::Every, 1, None).expect("lists");
    let card = cards
        .iter()
        .find(|card| card.id == series_id)
        .unwrap_or_else(|| panic!("series {series_id} is on the grid: {cards:?}"));
    assert_eq!(
        card.title, "五等分の花嫁",
        "the first title written — not `The Quintessential Quintuplets`, which \
         sorts first, nor `Go-Toubun no Hanayome`, which the series no longer holds"
    );
}

/// One series in one directory whose volume 2 was scanned and derived before
/// volume 1 was written, so volume 1 holds the lower `volume` and the higher
/// `work.id`.
fn a_lower_volume_added_after() -> (Library, crate::tests::TempDir) {
    let dir = crate::tests::tempdir("browse-lower-volume-after");
    write_pages(&dir.path().join("Series").join("Series - v02"), 2);
    let library = Library::open_in_memory().expect("in-memory");
    {
        let conn = library.conn();
        let root = scan::add_root(&conn, dir.path()).expect("adds the root");
        scan::scan_root(&conn, &root).expect("scans volume 2");
        derive::derive(&conn).expect("derives volume 2");
        write_pages(&dir.path().join("Series").join("Series - v01"), 3);
        scan::scan_root(&conn, &root).expect("scans volume 1");
        derive::derive(&conn).expect("derives volume 1");
    }
    (library, dir)
}

/// One series of two volumes in one library, volume 1 under one directory and
/// volume 2 under another, so a grant on either directory hides the other
/// volume whole. Both directories take the default edition key.
fn two_volumes_across_two_roots() -> (
    Library,
    i64,
    i64,
    crate::tests::TempDir,
    crate::tests::TempDir,
) {
    let first = crate::tests::tempdir("browse-across-v01");
    write_pages(&first.path().join("Series").join("Series - v01"), 2);
    let second = crate::tests::tempdir("browse-across-v02");
    write_pages(&second.path().join("Series").join("Series - v02"), 3);
    let library = Library::open_in_memory().expect("in-memory");
    let (first_id, second_id) = {
        let conn = library.conn();
        let a = scan::add_root_in(&conn, first.path(), scan::InLibrary::Named("Manga"))
            .expect("adds volume 1's directory");
        let b = scan::add_root_in(&conn, second.path(), scan::InLibrary::Named("Manga"))
            .expect("adds volume 2's directory");
        scan::scan_root(&conn, &a).expect("scans volume 1");
        scan::scan_root(&conn, &b).expect("scans volume 2");
        derive::derive(&conn).expect("derives");
        (a.id, b.id)
    };
    (library, first_id, second_id, first, second)
}

/// The work holding `volume`.
fn work_of_volume(conn: &Connection, volume: f64) -> i64 {
    conn.query_row("SELECT id FROM work WHERE volume = ?1", [volume], |row| {
        row.get(0)
    })
    .unwrap_or_else(|e| panic!("the work of volume {volume}: {e}"))
}

/// The one series a fixture holds.
fn the_series(conn: &Connection) -> i64 {
    conn.query_row("SELECT id FROM series", [], |row| row.get(0))
        .expect("the fixture's one series")
}

fn hand_set_cover(conn: &Connection, series_id: i64, work_id: i64) {
    conn.execute(
        "UPDATE series SET cover_work_id = ?1 WHERE id = ?2",
        [work_id, series_id],
    )
    .expect("hand-sets the cover");
}

/// The grid lists `want`'s series in its order, each with the cover work and
/// edition `want` names, and each cover is the one `cover_work` gives the `307`
/// for the same caller.
///
/// Both, because the grid and the `307` read one fragment: agreeing with
/// `cover_work` alone passes when the fragment itself chooses wrongly, and the
/// expected pair alone passes when the two read different rules that happen to
/// meet on a fixture.
fn assert_grid_covers(conn: &Connection, access: &Access, want: &[(i64, Option<(i64, &str)>)]) {
    let grid = series(conn, access, 1, None).expect("lists series");
    assert_eq!(
        grid.iter().map(|card| card.id).collect::<Vec<_>>(),
        want.iter().map(|(id, _)| *id).collect::<Vec<_>>(),
        "{access:?}: the series listed"
    );
    for (card, (id, expected)) in grid.iter().zip(want) {
        let chosen = card
            .cover
            .as_ref()
            .map(|cover| (cover.work_id, cover.edition.as_str()));
        assert_eq!(
            chosen, *expected,
            "series {id}, {access:?}: the grid's cover"
        );
        let redirect = cover_work(conn, access, *id).expect("reads the 307's cover");
        assert_eq!(
            card.cover, redirect,
            "series {id}, {access:?}: the grid and the 307 choose one cover"
        );
    }
}

/// A hand-set cover on volume 2 is the grid's cover and the `307`'s, where
/// the order alone would choose volume 1.
#[test]
fn a_hand_set_cover_is_the_grids_cover_as_it_is_the_307s() {
    let (library, root_id, _dir) = two_volume_library();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));

    for access in [Access::Every, Access::roots(vec![root_id])] {
        assert_grid_covers(&conn, &access, &[(series_id, Some((v1, "raw")))]);
    }
    hand_set_cover(&conn, series_id, v2);
    for access in [Access::Every, Access::roots(vec![root_id])] {
        assert_grid_covers(&conn, &access, &[(series_id, Some((v2, "raw")))]);
    }
}

/// A hand-set cover whose work the grant hides gives way to the lowest volume
/// the grant shows, in the grid as in the `307`.
#[test]
fn a_hand_set_cover_the_grant_hides_gives_way_in_the_grid_as_in_the_307() {
    let (library, first, second, _a, _b) = two_volumes_across_two_roots();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));

    assert_grid_covers(&conn, &Access::Every, &[(series_id, Some((v1, "raw")))]);
    assert_grid_covers(
        &conn,
        &Access::roots(vec![second]),
        &[(series_id, Some((v2, "raw")))],
    );
    hand_set_cover(&conn, series_id, v2);
    assert_grid_covers(&conn, &Access::Every, &[(series_id, Some((v2, "raw")))]);
    assert_grid_covers(
        &conn,
        &Access::roots(vec![first]),
        &[(series_id, Some((v1, "raw")))],
    );
    assert_grid_covers(
        &conn,
        &Access::roots(vec![second]),
        &[(series_id, Some((v2, "raw")))],
    );
}

/// A volume 1 scanned after volume 2 holds the higher `work.id` and is still
/// the cover, in the grid as in the `307`: the order is by `volume` first.
#[test]
fn a_lower_volume_added_after_is_the_cover_in_the_grid_as_in_the_307() {
    let (library, _dir) = a_lower_volume_added_after();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    assert!(
        v1 > v2,
        "the fixture's premise: volume 1, added after, holds the higher id ({v1} against {v2})"
    );

    assert_grid_covers(&conn, &Access::Every, &[(series_id, Some((v1, "raw")))]);
}

/// Of a work's several editions the grid takes the first by key that the
/// grant shows, as the `307` does, with a hand-set cover or without one.
#[test]
fn the_grid_takes_the_edition_the_307_takes_of_a_work_with_several() {
    let (library, _en, _raw) = library_with_volumes(2);
    let conn = library.conn();
    let root = |key: &str| -> i64 {
        conn.query_row("SELECT id FROM root WHERE edition_key = ?1", [key], |row| {
            row.get(0)
        })
        .expect("the directory of that edition")
    };
    let (en, raw) = (root("en"), root("raw"));
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));

    for (access, key) in [
        (Access::Every, "en"),
        (Access::roots(vec![en]), "en"),
        (Access::roots(vec![raw]), "raw"),
    ] {
        assert_grid_covers(&conn, &access, &[(series_id, Some((v1, key)))]);
    }
    hand_set_cover(&conn, series_id, v2);
    for (access, key) in [
        (Access::Every, "en"),
        (Access::roots(vec![en]), "en"),
        (Access::roots(vec![raw]), "raw"),
    ] {
        assert_grid_covers(&conn, &access, &[(series_id, Some((v2, key)))]);
    }
}

/// A series with no edition holding a member the caller may see has no cover:
/// not listed under a grant that hides it, and listed with none where every
/// edition it holds has lost its members, and the `307` answers none for both.
#[test]
fn a_series_with_no_visible_cover_has_none_in_the_grid_as_in_the_307() {
    let store = two_library_store();
    let manga = series_of(&store.library, store.manga);
    let comics = series_of(&store.library, store.comics);
    let conn = store.library.conn();
    assert_eq!(manga.len(), 1, "Manga holds one series");
    let shown = Access::roots(vec![store.en_root]);
    let grid = series(&conn, &shown, 1, None).expect("lists series");
    assert_eq!(
        grid.iter().map(|card| card.id).collect::<Vec<_>>(),
        manga,
        "only Manga's series is listed"
    );
    assert!(grid[0].cover.is_some(), "the listed series has a cover");
    for id in comics {
        assert_eq!(
            cover_work(&conn, &shown, id).expect("reads"),
            None,
            "series {id} is hidden, and so is its cover"
        );
    }

    let (library, _root, _dir) = two_volume_library();
    let conn = library.conn();
    let series_id = the_series(&conn);
    conn.execute("DELETE FROM member", [])
        .expect("every edition loses its members");
    assert_grid_covers(&conn, &Access::Every, &[(series_id, None)]);
}

/// The members of the fixture's one edition, by `ordinal`: id, root, sha256.
fn members_by_ordinal(conn: &Connection) -> Vec<(i64, i64, String)> {
    conn.prepare("SELECT id, root_id, sha256 FROM member ORDER BY ordinal")
        .expect("prepares")
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .expect("reads")
        .collect::<rusqlite::Result<_>>()
        .expect("reads")
}

/// The sha256 of the member the page routes read edition `key`'s page 0 from:
/// `Edition::locate` over the projected sidecar, which is what the served
/// registry holds.
fn page_zero_as_located(conn: &Connection, work_id: i64, key: &str) -> Option<String> {
    let sidecar = crate::project::sidecar(conn, work_id).expect("projects the work");
    let edition = &sidecar.editions[key];
    edition
        .locate(0)
        .map(|(position, _)| edition.members[position].sha256.clone())
}

/// Every place an answer reads page 0's member from, for the fixture's one
/// series, one work and one edition: the edition card, the grid's cover and
/// the `307`'s.
fn page_zero_read(conn: &Connection, access: &Access) -> [Option<String>; 3] {
    let slug: String = conn
        .query_row("SELECT slug FROM work", [], |row| row.get(0))
        .expect("the one work");
    let detail = work(conn, access, 1, &slug)
        .expect("reads the work")
        .expect("the work is visible");
    assert_eq!(detail.card.editions.len(), 1, "one edition");
    let grid = series(conn, access, 1, None).expect("lists series");
    assert_eq!(grid.len(), 1, "one series");
    let cover = cover_work(conn, access, grid[0].id)
        .expect("reads the cover")
        .expect("a cover");
    [
        detail.card.editions[0].page_zero_sha256.clone(),
        grid[0]
            .cover
            .as_ref()
            .expect("the grid's cover")
            .page_zero_sha256
            .clone(),
        cover.page_zero_sha256,
    ]
}

/// An edition whose first member holds no pages takes page 0, and so its
/// cover's version, from the next member, as `Edition::locate` does; and one
/// none of whose members holds a page has no page 0 at all.
#[test]
fn an_edition_whose_first_member_has_no_pages_takes_page_zero_from_the_next() {
    let (library, _a, _b, _da, _db) = merged_edition_library();
    let conn = library.conn();
    let members = members_by_ordinal(&conn);
    assert_eq!(members.len(), 2, "the merged edition's two members");
    conn.execute("UPDATE member SET pages = 0 WHERE id = ?1", [members[0].0])
        .expect("the first member holds no pages");
    let (work_id, key): (i64, String) = conn
        .query_row("SELECT work_id, key FROM edition", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("the one edition");
    let located = page_zero_as_located(&conn, work_id, &key);
    assert_eq!(
        located.as_deref(),
        Some(members[1].2.as_str()),
        "the fixture's premise: the page routes read page 0 from the second member"
    );

    assert_eq!(
        page_zero_read(&conn, &Access::Every),
        [located.clone(), located.clone(), located],
        "the edition card, the grid's cover and the 307's"
    );

    conn.execute("UPDATE member SET pages = 0", [])
        .expect("no member holds a page");
    assert_eq!(page_zero_as_located(&conn, work_id, &key), None);
    assert_eq!(page_zero_read(&conn, &Access::Every), [None, None, None]);
}

/// Page 0 is read from the members the grant shows, as the page routes
/// narrow a merged edition to them (spec §3.8), so a reader granted only the
/// directory of its second member is handed the version of that member's
/// first page: the bytes the thumbnail route serves them.
#[test]
fn page_zero_is_read_from_the_members_the_grant_shows() {
    let (library, _a, _b, _da, _db) = merged_edition_library();
    let conn = library.conn();
    let members = members_by_ordinal(&conn);
    assert_eq!(members.len(), 2, "the merged edition's two members");
    assert_ne!(members[0].1, members[1].1, "under two directories");
    assert_ne!(members[0].2, members[1].2, "holding different bytes");
    let (work_id, key): (i64, String) = conn
        .query_row("SELECT work_id, key FROM edition", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("the one edition");
    let located = page_zero_as_located(&conn, work_id, &key);
    assert_eq!(located.as_deref(), Some(members[0].2.as_str()));

    for (access, member) in [
        (Access::Every, 0),
        (Access::roots(vec![members[0].1]), 0),
        (Access::roots(vec![members[1].1]), 1),
    ] {
        let seen = Some(members[member].2.clone());
        assert_eq!(
            page_zero_read(&conn, &access),
            [seen.clone(), seen.clone(), seen],
            "{access:?}: the edition card, the grid's cover and the 307's"
        );
    }
}

/// A listing narrowed to a library reads page 0 through the account's grant,
/// not through that library's directories: the thumbnail route narrows by the
/// grant alone, so an account that sees the whole edition is served its first
/// member's page 0 whichever listing it came from.
#[test]
fn a_listing_narrowed_to_a_library_reads_page_zero_through_the_accounts_grant() {
    let (library, a_id, b_id, _da, _db) = merged_edition_library();
    let second = raw_in_a_library_of_its_own(&library, b_id);
    let conn = library.conn();
    let members = members_by_ordinal(&conn);
    assert_eq!(
        members.iter().map(|m| m.1).collect::<Vec<_>>(),
        [a_id, b_id],
        "the fixture: the second member alone is in the library listed"
    );
    let series_id = the_series(&conn);
    let first = Some(members[0].2.clone());
    let manga: i64 = crate::test_support::library_of_root(&conn, a_id);
    let both = Access::Only {
        roots: vec![a_id, b_id],
        libraries: vec![manga, second],
    };
    for access in [Access::Every, both] {
        let grid = series(&conn, &access, 1, Some(second)).expect("lists series");
        let (row, works) = one_series(&conn, &access, 1, series_id, Some(second))
            .expect("reads the series")
            .expect("the series is in the library");
        let added = home(&conn, &access, 1, Some(second))
            .expect("reads home")
            .added;
        let hits = search(&conn, &access, 1, "Series", Some(second)).expect("searches");
        let cover = |card: &SeriesCard| {
            card.cover
                .as_ref()
                .expect("a cover")
                .page_zero_sha256
                .clone()
        };
        assert_eq!(
            [
                cover(&grid[0]),
                cover(&row),
                cover(&hits.series[0]),
                works[0].editions[0].page_zero_sha256.clone(),
                added[0].editions[0].page_zero_sha256.clone(),
            ],
            [
                first.clone(),
                first.clone(),
                first.clone(),
                first.clone(),
                first.clone()
            ],
            "{access:?}: the grid's row, the series page's row, the search hit, \
             and the edition cards of the series page and home's added"
        );
    }
}

/// Each edition card of each work names the member its page 0 is located in:
/// over two works of two editions each, so a hash read from another edition
/// or work is a different one, and over an edition of two members, so one read
/// from the wrong member is too.
#[test]
fn every_edition_card_names_the_member_its_page_zero_is_located_in() {
    let (library, _en, _raw) = library_with_volumes(2);
    assert_each_edition_card_names_its_page_zero(&library, 2, 2);
    let (merged, _a, _b, _da, _db) = merged_edition_library();
    assert_each_edition_card_names_its_page_zero(&merged, 1, 1);
    let conn = merged.conn();
    assert_eq!(
        members_by_ordinal(&conn).len(),
        2,
        "the merged edition's two members"
    );
}

fn assert_each_edition_card_names_its_page_zero(library: &Library, works: usize, editions: usize) {
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (_card, cards) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads")
        .expect("the series is visible");
    assert_eq!(cards.len(), works, "the works");
    for card in &cards {
        assert_eq!(
            card.editions.len(),
            editions,
            "the editions of {}",
            card.slug
        );
        for edition in &card.editions {
            let located = page_zero_as_located(&conn, card.id, &edition.key);
            assert!(
                located.is_some(),
                "{} {} has a page 0",
                card.slug,
                edition.key
            );
            assert_eq!(
                edition.page_zero_sha256, located,
                "{} {}: the member page 0 is located in",
                card.slug, edition.key
            );
        }
    }
}

/// A grid narrowed to a library takes its cover from what that library's
/// directories show, as `cover_work` chooses it for an account granted only
/// them: the narrowing's rule for every count on the row.
///
/// The one work keeps `en` under the English directory's library and `raw`
/// under `Originals`, so the unnarrowed grid's cover is `en`, by key, and the
/// one narrowed to `Originals` is `raw`.
#[test]
fn a_grid_narrowed_to_a_library_takes_the_cover_its_directories_show() {
    let (library, _en_id, raw_id, _en, _raw) = two_root_library();
    let originals = raw_in_a_library_of_its_own(&library, raw_id);
    let conn = library.conn();
    let series_id = the_series(&conn);
    let work_id = work_of_volume(&conn, 1.0);

    assert_grid_covers(&conn, &Access::Every, &[(series_id, Some((work_id, "en")))]);
    let narrowed = series(&conn, &Access::Every, 1, Some(originals)).expect("lists series");
    assert_eq!(narrowed.len(), 1, "the series is in Originals too");
    assert_eq!(
        narrowed[0].cover,
        cover_work(&conn, &Access::roots(vec![raw_id]), series_id).expect("reads the cover"),
        "the cover an account granted only Originals' directory is given"
    );
    assert_eq!(
        narrowed[0]
            .cover
            .as_ref()
            .map(|cover| cover.edition.as_str()),
        Some("raw")
    );
}

/// Two works of one series sharing a volume, or both without one, are ordered
/// by `work.id` before their editions' keys, in the grid as in the `307`.
///
/// The lower id's only edition is keyed `raw` and the higher's `en`, so an
/// order that consulted the key first, or never reached the id, would choose
/// the other work.
#[test]
fn works_sharing_a_volume_take_the_cover_by_id_before_key() {
    let (library, _root, _dir) = two_volume_library();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (first, second) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    assert!(
        first < second,
        "the fixture's premise: volume 1 has the lower id"
    );
    conn.execute("UPDATE edition SET key = 'en' WHERE work_id = ?1", [second])
        .expect("keys the higher id's edition before the lower's");

    for volume in [Some(1.0), None] {
        conn.execute("UPDATE work SET volume = ?1", [volume])
            .expect("gives both works one volume");
        assert_grid_covers(&conn, &Access::Every, &[(series_id, Some((first, "raw")))]);
    }
}

/// One work whose edition `en` is under `Kids`' directory and whose edition
/// `raw` is under `Manga`'s, and a series `Other` under a third library's
/// directory, scanned and derived. The libraries are numbered 70, 80 and 90,
/// apart from the directories.
struct KidsAndManga {
    library: Library,
    kids: i64,
    manga: i64,
    other: i64,
    slug: String,
    _dirs: [crate::tests::TempDir; 3],
}

fn kids_and_manga() -> KidsAndManga {
    let kids = crate::tests::tempdir("browse-kids");
    write_pages(&kids.path().join("Series").join("Series - v01"), 2);
    let manga = crate::tests::tempdir("browse-manga");
    write_pages(&manga.path().join("Series").join("Series - v01"), 2);
    let other = crate::tests::tempdir("browse-other");
    write_pages(&other.path().join("Other").join("Other - v01"), 3);

    let library = Library::open_in_memory().expect("in-memory");
    let (kids_root, manga_root, other_root, slug) = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (id, name) VALUES (70, 'Kids'), (80, 'Manga'), (90, 'Other')",
            [],
        )
        .expect("three libraries, numbered apart from their directories");
        let add = |dir: &crate::tests::TempDir, name: &str, edition: &str| -> i64 {
            let id = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named(name))
                .expect("adds the directory")
                .id;
            conn.execute(
                "UPDATE root SET edition_key = ?1 WHERE id = ?2",
                rusqlite::params![edition, id],
            )
            .expect("names the directory's edition");
            id
        };
        let k = add(&kids, "Kids", "en");
        let m = add(&manga, "Manga", "raw");
        let o = add(&other, "Other", "raw");
        for root in scan::roots(&conn).expect("re-reads the roots") {
            scan::scan_root(&conn, &root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        let slug: String = conn
            .query_row(
                "SELECT w.slug FROM work w JOIN series s ON s.id = w.series_id
                  WHERE s.sort_title = 'Series'",
                [],
                |r| r.get(0),
            )
            .expect("the fixture: one work of `Series`, holding both editions");
        (k, m, o, slug)
    };
    KidsAndManga {
        library,
        kids: kids_root,
        manga: manga_root,
        other: other_root,
        slug,
        _dirs: [kids, manga, other],
    }
}

/// Spec §7, "Access": an account granted one of two libraries holding a
/// work's editions is listed the work with that library's edition alone, and
/// is refused the other edition's pages.
#[test]
fn an_account_granted_one_library_sees_the_work_with_that_librarys_edition_alone() {
    let s = kids_and_manga();
    let conn = s.library.conn();
    for (root, granted, withheld) in [(s.kids, "en", "raw"), (s.manga, "raw", "en")] {
        let access = Access::roots(vec![root]);
        let titles: Vec<String> = series(&conn, &access, 1, None)
            .expect("lists")
            .into_iter()
            .map(|card| {
                assert_eq!(
                    (card.works, card.editions),
                    (1, 1),
                    "{granted}: the work, counted with one edition"
                );
                card.title
            })
            .collect();
        assert_eq!(
            titles,
            ["Series"],
            "{granted}: the series of the work alone"
        );
        let keys: Vec<String> = work(&conn, &access, 1, &s.slug)
            .expect("reads")
            .expect("the work is listed")
            .card
            .editions
            .into_iter()
            .map(|e| e.key)
            .collect();
        assert_eq!(keys, [granted], "the granted library's edition alone");
        assert!(sees_edition(&conn, &access, &s.slug, granted));
        assert!(
            !sees_edition(&conn, &access, &s.slug, withheld),
            "{granted}: the other library's edition's pages are refused"
        );
    }
}

/// And an account granted neither library sees nothing of the work.
#[test]
fn an_account_granted_neither_library_sees_nothing_of_the_work() {
    let s = kids_and_manga();
    let conn = s.library.conn();
    let access = Access::roots(vec![s.other]);
    let titles: Vec<String> = series(&conn, &access, 1, None)
        .expect("lists")
        .into_iter()
        .map(|card| card.title)
        .collect();
    assert_eq!(titles, ["Other"], "the granted library's own series alone");
    assert!(work(&conn, &access, 1, &s.slug).expect("reads").is_none());
    for key in ["en", "raw"] {
        assert!(!sees_edition(&conn, &access, &s.slug, key), "{key}");
    }
    assert!(
        !visible_editions(&conn, &access)
            .expect("lists")
            .contains_key(&s.slug)
    );
}

/// Spec §7, "Access": a copy held under two libraries' directories is one
/// member, read through either library's grant alone, counted there with its
/// member and its pages, and filed in both.
#[test]
fn a_copy_held_in_two_libraries_is_visible_through_either_grant_alone() {
    let copy = crate::tests::a_volume_copied_into_two_libraries();
    let conn = copy.conn();
    let slug: String = conn
        .query_row("SELECT slug FROM work", [], |r| r.get(0))
        .expect("the one work");
    for (root, label) in [(copy.a.id, "a"), (copy.b.id, "b")] {
        let access = Access::roots(vec![root]);
        let cards = series(&conn, &access, 1, None).expect("lists");
        assert_eq!(
            cards
                .iter()
                .map(|c| (c.works, c.editions))
                .collect::<Vec<_>>(),
            [(1, 1)],
            "{label}: the work's series, counting the work and its edition"
        );
        let editions = work(&conn, &access, 1, &slug)
            .expect("reads")
            .expect("the work is listed")
            .card
            .editions;
        assert_eq!(
            editions
                .iter()
                .map(|e| (e.key.as_str(), e.members, e.pages))
                .collect::<Vec<_>>(),
            [("raw", 1, 3)],
            "{label}: the edition, counted with its one member and its pages"
        );
        assert!(
            sees_edition(&conn, &access, &slug, "raw"),
            "{label}: its pages are served"
        );
    }
    for library in [70, 80] {
        assert_eq!(
            held_in(&conn, library).expect("reads"),
            HashSet::from([slug.clone()]),
            "held in library {library}"
        );
    }
}

/// Series `Foo`, volumes 1 to 4 under `Manga`'s directory and volume 5 under
/// `Kids`', and a series `Bar` under `Manga`'s alone, scanned and derived:
/// spec §3.6's case. The libraries are numbered 70 and 80, apart from the
/// directories.
struct FooAcrossTwoLibraries {
    library: Library,
    manga: i64,
    kids: i64,
    manga_root: i64,
    kids_root: i64,
    foo: i64,
    bar: i64,
    _dirs: [crate::tests::TempDir; 2],
}

fn foo_across_two_libraries() -> FooAcrossTwoLibraries {
    let manga = crate::tests::tempdir("browse-foo-manga");
    for volume in 1..=4 {
        write_pages(
            &manga.path().join("Foo").join(format!("Foo - v{volume:02}")),
            2,
        );
    }
    write_pages(&manga.path().join("Bar").join("Bar - v01"), 2);
    let kids = crate::tests::tempdir("browse-foo-kids");
    write_pages(&kids.path().join("Foo").join("Foo - v05"), 2);

    let library = Library::open_in_memory().expect("in-memory");
    let (manga_root, kids_root, foo, bar) = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (id, name) VALUES (70, 'Manga'), (80, 'Kids')",
            [],
        )
        .expect("two libraries, numbered apart from their directories");
        let manga_root = scan::add_root_in(&conn, manga.path(), scan::InLibrary::Named("Manga"))
            .expect("adds Manga's directory")
            .id;
        let kids_root = scan::add_root_in(&conn, kids.path(), scan::InLibrary::Named("Kids"))
            .expect("adds Kids' directory")
            .id;
        for root in scan::roots(&conn).expect("re-reads the roots") {
            scan::scan_root(&conn, &root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        let titled = |title: &str| -> i64 {
            conn.query_row(
                "SELECT id FROM series WHERE sort_title = ?1",
                [title],
                |r| r.get(0),
            )
            .unwrap_or_else(|e| panic!("the series {title}: {e}"))
        };
        (manga_root, kids_root, titled("Foo"), titled("Bar"))
    };
    FooAcrossTwoLibraries {
        library,
        manga: 70,
        kids: 80,
        manga_root,
        kids_root,
        foo,
        bar,
        _dirs: [manga, kids],
    }
}

/// The volumes of `works`, in the order listed.
fn volumes(works: &[WorkCard]) -> Vec<Option<f64>> {
    works.iter().map(|w| w.volume).collect()
}

/// Spec §3.6: for an account granted both libraries, the series page opened
/// from `Kids`' grid counts and lists the one volume `Kids`' directory holds,
/// as the tile it was opened from does, and the page asked with no library
/// lists all five.
#[test]
fn a_series_opened_from_a_library_holds_what_that_librarys_directories_hold() {
    let s = foo_across_two_libraries();
    let conn = s.library.conn();
    let both = Access::Only {
        roots: vec![s.manga_root, s.kids_root],
        libraries: vec![s.manga, s.kids],
    };

    let tile = series(&conn, &both, 1, Some(s.kids))
        .expect("lists Kids' grid")
        .into_iter()
        .find(|c| c.id == s.foo)
        .expect("Foo is in Kids' grid");
    assert_eq!(tile.works, 1, "Kids' tile counts the volume Kids holds");

    for (library, works, listed) in [
        (Some(s.kids), 1, vec![Some(5.0)]),
        (
            Some(s.manga),
            4,
            vec![Some(1.0), Some(2.0), Some(3.0), Some(4.0)],
        ),
        (
            None,
            5,
            vec![Some(1.0), Some(2.0), Some(3.0), Some(4.0), Some(5.0)],
        ),
    ] {
        let (card, cards) = one_series(&conn, &both, 1, s.foo, library)
            .expect("reads the series")
            .unwrap_or_else(|| panic!("Foo is found in {library:?}"));
        assert_eq!(card.works, works, "the card's count in {library:?}");
        assert_eq!(volumes(&cards), listed, "the works listed in {library:?}");
    }
    let (card, _) = one_series(&conn, &both, 1, s.foo, Some(s.kids))
        .expect("reads the series")
        .expect("Foo is in Kids");
    assert_eq!(card, tile, "the page's card is the tile it was opened from");
}

/// A library outside the grant, a library holding nothing of the series and a
/// library that does not exist each answer as a series that does not exist,
/// while the same series asked with a library that holds it, or with none, is
/// found.
#[test]
fn a_series_asked_for_in_a_library_that_holds_none_of_it_is_not_found() {
    let s = foo_across_two_libraries();
    let conn = s.library.conn();
    let manga_only = Access::Only {
        roots: vec![s.manga_root],
        libraries: vec![s.manga],
    };
    let both = Access::Only {
        roots: vec![s.manga_root, s.kids_root],
        libraries: vec![s.manga, s.kids],
    };
    let found = |access: &Access, id: i64, library: Option<i64>| {
        one_series(&conn, access, 1, id, library)
            .expect("reads the series")
            .is_some()
    };

    assert!(found(&manga_only, s.foo, Some(s.manga)), "Manga, granted");
    assert!(
        !found(&manga_only, s.foo, Some(s.kids)),
        "Kids, outside the grant"
    );
    assert!(found(&both, s.bar, None), "Bar, with no library");
    assert!(!found(&both, s.bar, Some(s.kids)), "Bar, in Kids");
    assert!(
        !found(&both, s.foo, Some(999)),
        "a library that does not exist"
    );
}

// --- A missing work is in no listing (pre-deploy spec §5) --------------------

/// Marks work `work_id` missing, as a derive does once no directory holds any
/// of its members.
fn mark_missing_by_hand(conn: &Connection, work_id: i64) {
    conn.execute(
        "UPDATE work SET missing_since = datetime('now') WHERE id = ?1",
        [work_id],
    )
    .expect("marks the work missing");
}

/// The ids of `works`, in the order listed.
fn card_ids(works: &[WorkCard]) -> Vec<i64> {
    works.iter().map(|w| w.id).collect()
}

/// A position on `work_id`'s `raw` edition for reader 1: on its end when
/// `finished`, on its first slot otherwise. Every caller's volumes are two
/// pages with no spread, so the end is slot 1.
fn position_on(conn: &Connection, work_id: i64, finished: bool) {
    position_at(conn, work_id, finished, "2026-08-19T00:00:00Z");
}

/// One directory holding `Series` in two volumes and `Other` in one.
fn series_and_other() -> (Library, crate::tests::TempDir) {
    let dir = crate::tests::tempdir("browse-missing-two-series");
    write_pages(&dir.path().join("Series").join("Series - v01"), 2);
    write_pages(&dir.path().join("Series").join("Series - v02"), 2);
    write_pages(&dir.path().join("Other").join("Other - v01"), 2);
    let library = Library::open_in_memory().expect("in-memory");
    {
        let conn = library.conn();
        let root = scan::add_root(&conn, dir.path()).expect("adds the root");
        scan::scan_root(&conn, &root).expect("scans");
        derive::derive(&conn).expect("derives");
    }
    (library, dir)
}

/// A series' card counts only its present works, and a series whose one
/// volume is missing is not listed, while the series beside it is.
#[test]
fn the_grid_counts_no_missing_work_and_lists_no_series_of_missing_works_only() {
    let (library, _dir) = series_and_other();
    let conn = library.conn();
    let in_series = |sort_title: &str, volume: f64| -> i64 {
        conn.query_row(
            "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
              WHERE s.sort_title = ?1 AND w.volume = ?2",
            rusqlite::params![sort_title, volume],
            |row| row.get(0),
        )
        .expect("the volume's work")
    };
    mark_missing_by_hand(&conn, in_series("Series", 2.0));
    mark_missing_by_hand(&conn, in_series("Other", 1.0));

    let grid: Vec<(String, i64)> = series(&conn, &Access::Every, 1, None)
        .expect("lists series")
        .into_iter()
        .map(|card| (card.title, card.works))
        .collect();

    assert_eq!(
        grid,
        [("Series".to_string(), 1)],
        "Series with its one present volume; Other, whose only volume is missing, is gone"
    );
}

/// A hand-set cover on a missing work gives way to the series' present
/// volume, in the grid as in the `307`.
#[test]
fn a_hand_set_cover_on_a_missing_work_gives_way_to_a_present_one() {
    let (library, root_id, _dir) = two_volume_library();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    hand_set_cover(&conn, series_id, v2);
    mark_missing_by_hand(&conn, v2);

    for access in [Access::Every, Access::roots(vec![root_id])] {
        assert_grid_covers(&conn, &access, &[(series_id, Some((v1, "raw")))]);
    }
}

/// A series page lists its present volume and not its missing one.
#[test]
fn a_series_page_lists_no_missing_work() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    mark_missing_by_hand(&conn, v2);

    let (_card, works) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads the series")
        .expect("the series is listed");

    assert_eq!(card_ids(&works), [v1], "volume 1 only");
}

/// The range written before volume 1, so its id is the smaller: it is still
/// listed after volume 1 and before volume 2, each card carrying its end, and
/// volume 1, not the range, is the series' cover.
#[test]
fn a_range_is_listed_after_its_first_volume() {
    let dir = crate::tests::tempdir("browse-range-order");
    let series = dir.path().join("Oshinoko");
    write_archive(&series.join("Oshinoko v01-03.cbz"), 2);
    write_archive(&series.join("Oshinoko v02.cbz"), 2);
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adds the root");
    scan::scan_root(&conn, &root).expect("scans");
    derive::derive(&conn).expect("derives the range and volume 2");
    write_archive(&series.join("Oshinoko v01.cbz"), 2);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives volume 1");
    let id_of = |title: &str| -> i64 {
        conn.query_row("SELECT id FROM work WHERE title = ?1", [title], |row| {
            row.get(0)
        })
        .unwrap_or_else(|e| panic!("the work titled {title}: {e}"))
    };
    let (first, range, second) = (
        id_of("Oshinoko v01"),
        id_of("Volumes 1–3"),
        id_of("Oshinoko v02"),
    );
    assert!(range < first, "the fixture: the range written first");
    let series_id = the_series(&conn);

    let (_card, works) = one_series(&conn, &Access::Every, 1, series_id, None)
        .expect("reads the series")
        .expect("the series is listed");

    assert_eq!(
        works
            .iter()
            .map(|w| (w.id, w.volume, w.volume_end))
            .collect::<Vec<_>>(),
        [
            (first, Some(1.0), None),
            (range, Some(1.0), Some(3.0)),
            (second, Some(2.0), None)
        ],
        "volume 1, the range, volume 2"
    );
    assert_eq!(
        cover_work(&conn, &Access::Every, series_id)
            .expect("reads the cover")
            .map(|cover| cover.work_id),
        Some(first),
        "volume 1 is the cover"
    );
}

/// A series whose every work is missing has no page: `one_series` answers
/// `None`, as for a series that does not exist, while the series beside it
/// still has one. Before the mark, both have a page.
#[test]
fn a_series_of_missing_works_only_has_no_page() {
    let (library, _dir) = series_and_other();
    let conn = library.conn();
    let id_of = |sort_title: &str| -> i64 {
        conn.query_row(
            "SELECT id FROM series WHERE sort_title = ?1",
            [sort_title],
            |row| row.get(0),
        )
        .expect("the series")
    };
    let (series_id, other_id) = (id_of("Series"), id_of("Other"));
    let has_page = |id: i64| {
        one_series(&conn, &Access::Every, 1, id, None)
            .expect("reads the series")
            .is_some()
    };
    assert_eq!(
        (has_page(series_id), has_page(other_id)),
        (true, true),
        "the fixture"
    );
    let other_work: i64 = conn
        .query_row(
            "SELECT id FROM work WHERE series_id = ?1",
            [other_id],
            |row| row.get(0),
        )
        .expect("Other's one work");

    mark_missing_by_hand(&conn, other_work);

    assert_eq!(
        (has_page(series_id), has_page(other_id)),
        (true, false),
        "Series keeps its page; Other, whose only work is missing, has none"
    );
}

/// The unfiled works leave a missing one out. No derive marks an imported
/// work, so the mark here is by hand (the lane plan's Spec gaps, 3).
#[test]
fn the_unfiled_works_list_no_missing_work() {
    let library = Library::open_in_memory().expect("in-memory");
    import_a_work(&library, "Kept", "/kept/taiyaku.json");
    import_a_work(&library, "Gone", "/gone/taiyaku.json");
    let conn = library.conn();
    let gone: i64 = conn
        .query_row("SELECT id FROM work WHERE title = 'Gone'", [], |row| {
            row.get(0)
        })
        .expect("the work to mark");
    mark_missing_by_hand(&conn, gone);

    let titles: Vec<String> = unfiled(&conn, &Access::Every, 1, None)
        .expect("lists the unfiled works")
        .into_iter()
        .map(|w| w.title)
        .collect();

    assert_eq!(titles, ["Kept"], "the present work only");
}

/// A missing work with an open position is not in `continuing`.
#[test]
fn continuing_lists_no_missing_work() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    position_on(&conn, v1, false);
    position_on(&conn, v2, false);
    mark_missing_by_hand(&conn, v2);

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");

    assert_eq!(card_ids(&home.continuing), [v1], "volume 1 only");
}

/// A missing work with a finished position is not in `read`.
#[test]
fn read_lists_no_missing_work() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    position_on(&conn, v1, true);
    position_on(&conn, v2, true);
    mark_missing_by_hand(&conn, v2);

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");

    assert_eq!(card_ids(&home.read), [v1], "volume 1 only");
}

/// A missing work, however new, is not in `added`.
#[test]
fn added_lists_no_missing_work() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    mark_missing_by_hand(&conn, v2);

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");

    assert_eq!(card_ids(&home.added), [v1], "volume 1 only");
}

/// A missing work's title finds no series, by the index or by `LIKE`, while
/// the present work's still finds its own. Before the mark, both queries
/// find the series, so neither empty answer is the fixture's.
#[test]
fn a_missing_works_title_finds_no_series() {
    let (library, _, _dir) = two_volume_library();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    for (id, title) in [(v1, "Alpha"), (v2, "Zebra")] {
        conn.execute(
            "UPDATE work SET title = ?1 WHERE id = ?2",
            rusqlite::params![title, id],
        )
        .expect("titles the work");
    }
    let found = |q: &str| -> Vec<i64> {
        search(&conn, &Access::Every, 1, q, None)
            .expect("searches")
            .series
            .into_iter()
            .map(|card| card.id)
            .collect()
    };
    assert_eq!(
        (found("Zebra"), found("Ze")),
        (vec![series_id], vec![series_id]),
        "the fixture: before the mark, both queries find the series"
    );

    mark_missing_by_hand(&conn, v2);

    assert_eq!(found("Zebra"), Vec::<i64>::new(), "by the index");
    assert_eq!(found("Ze"), Vec::<i64>::new(), "by `LIKE`");
    assert_eq!(found("Alpha"), [series_id], "the present work's title");
}

/// `visible_editions` names no missing work, for every access, while it names
/// the present one.
#[test]
fn visible_editions_names_no_missing_work() {
    let (library, root_id, _dir) = two_volume_library();
    let conn = library.conn();
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));
    let slug = |id: i64| -> String {
        conn.query_row("SELECT slug FROM work WHERE id = ?1", [id], |row| {
            row.get(0)
        })
        .expect("the work's slug")
    };
    mark_missing_by_hand(&conn, v2);

    let named: Vec<Vec<String>> = [Access::Every, Access::roots(vec![root_id])]
        .iter()
        .map(|access| {
            let mut slugs: Vec<String> = visible_editions(&conn, access)
                .expect("lists editions")
                .into_keys()
                .collect();
            slugs.sort();
            slugs
        })
        .collect();

    assert_eq!(
        named,
        [[slug(v1)], [slug(v1)]],
        "volume 1 only, for every access and for a grant"
    );
}

/// Every work's arrival unless a test moves it: before every read here, so a
/// next volume's `since` is its series' last read.
const ARRIVED: &str = "2026-08-01 00:00:00";

/// Libraries of one directory each, numbered 70, 80, … apart from their
/// directories, holding the `(series, volume)`s their slices name, two pages
/// each, so a volume's end is slot 1. Every edition is `raw`, and every work
/// arrived at [`ARRIVED`].
struct Shelves {
    library: Library,
    /// Each slice's library id, in order.
    libraries: Vec<i64>,
    dirs: Vec<crate::tests::TempDir>,
}

fn shelves(libraries: &[&[(&str, u32)]]) -> Shelves {
    let dirs: Vec<_> = libraries
        .iter()
        .enumerate()
        .map(|(i, volumes)| {
            let dir = crate::tests::tempdir(&format!("browse-shelf-{i}"));
            for (series, volume) in *volumes {
                write_pages(
                    &dir.path()
                        .join(series)
                        .join(format!("{series} - v{volume:02}")),
                    2,
                );
            }
            dir
        })
        .collect();

    let library = Library::open_in_memory().expect("in-memory");
    let ids = {
        let conn = library.conn();
        let ids = (70..)
            .step_by(10)
            .zip(&dirs)
            .map(|(id, dir): (i64, _)| {
                let name = format!("Library {id}");
                conn.execute(
                    "INSERT INTO library (id, name) VALUES (?1, ?2)",
                    rusqlite::params![id, name],
                )
                .expect("a library, numbered apart from its directory");
                let root = scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named(&name))
                    .expect("adds a directory");
                scan::scan_root(&conn, &root).expect("scans");
                id
            })
            .collect();
        derive::derive(&conn).expect("derives");
        conn.execute("UPDATE work SET imported = ?1", [ARRIVED])
            .expect("dates every arrival");
        ids
    };
    Shelves {
        library,
        libraries: ids,
        dirs,
    }
}

/// Volume `volume`'s work in the series titled `series`.
fn work_in(conn: &Connection, series: &str, volume: u32) -> i64 {
    conn.query_row(
        "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
          WHERE s.sort_title = ?1 AND w.volume = ?2",
        rusqlite::params![series, f64::from(volume)],
        |row| row.get(0),
    )
    .unwrap_or_else(|e| panic!("{series} volume {volume}: {e}"))
}

/// Reader 1's position on `work`'s `raw` edition, saved at `at`: on its
/// end when `to_end`, on its first slot otherwise.
fn position_at(conn: &Connection, work: i64, to_end: bool, at: &str) {
    if to_end {
        comic_position(conn, work, "raw", 1, at);
        return;
    }
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, ?1, 'raw', 0, ?2)",
        rusqlite::params![work, at],
    )
    .expect("a position");
}

/// Sets when `work` arrived.
fn arrived(conn: &Connection, work: i64, at: &str) {
    conn.execute(
        "UPDATE work SET imported = ?1 WHERE id = ?2",
        rusqlite::params![at, work],
    )
    .expect("dates the arrival");
}

/// Volume 1 finished brings volume 2 into Continue, as the card any listing
/// of volume 2 holds, and volume 3 waits behind it.
#[test]
fn a_finished_volume_brings_the_next_into_continue() {
    let s = shelves(&[&[("Series", 1), ("Series", 2), ("Series", 3)]]);
    let conn = s.library.conn();
    let (v1, v2) = (work_in(&conn, "Series", 1), work_in(&conn, "Series", 2));
    position_at(&conn, v1, true, "2026-08-02 09:00:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(card_ids(&home.continuing), [v2], "volume 2, and not 3");
    assert_eq!(card_ids(&home.read), [v1], "volume 1 is read");

    let listed = works_of(
        &conn,
        &Access::Every,
        &Access::Every,
        1,
        WorkQuery {
            predicate: "w.id = ?",
            extra: &[&v2],
            order: "w.id",
        },
        None,
    )
    .expect("lists volume 2");
    let (card, want) = (&home.continuing[0], &listed[0]);
    assert_eq!(card.id, want.id, "id");
    assert_eq!(card.slug, want.slug, "slug");
    assert_eq!(card.title, want.title, "title");
    assert_eq!(card.volume, want.volume, "volume");
    assert_eq!(card.volume_end, want.volume_end, "volume_end");
    assert_eq!(card.editions, want.editions, "editions");
    assert_eq!(card.aligned, want.aligned, "aligned");
    assert_eq!(card.pages, want.pages, "pages");
    assert_eq!(card.opens, want.opens, "opens");
    assert_eq!(card.unread, want.unread, "unread");
    assert_eq!(card.finished, want.finished, "finished");
}

/// Continue's part-read card carries its place; the finished volume, in Read,
/// and the next volume Continue suggests after it carry none. A series
/// listing, which reads its own positions, sends the same.
#[test]
fn home_sends_a_place_for_part_read_works_only() {
    let s = shelves(&[&[("Series", 1), ("Series", 2), ("Other", 1)]]);
    let conn = s.library.conn();
    let (v1, v2, other) = (
        work_in(&conn, "Series", 1),
        work_in(&conn, "Series", 2),
        work_in(&conn, "Other", 1),
    );
    position_at(&conn, v1, true, "2026-08-02 09:00:00");
    position_at(&conn, other, false, "2026-08-02 10:00:00");
    let part_read = Some(Place {
        page: 1,
        percent: 50,
    });
    let place_in = |cards: &[WorkCard], work| {
        cards
            .iter()
            .find(|card| card.id == work)
            .map(|card| card.place)
    };

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        place_in(&home.continuing, other),
        Some(part_read),
        "the part-read volume, on its first of two pages"
    );
    assert_eq!(
        place_in(&home.continuing, v2),
        Some(None),
        "the next volume"
    );
    assert_eq!(place_in(&home.read, v1), Some(None), "the finished volume");

    let series_of = |title: &str| -> i64 {
        conn.query_row(
            "SELECT id FROM series WHERE sort_title = ?1",
            [title],
            |row| row.get(0),
        )
        .expect("the series")
    };
    let listed = |title| {
        one_series(&conn, &Access::Every, 1, series_of(title), None)
            .expect("lists the series")
            .expect("the series is visible")
            .1
    };
    let series = listed("Series");
    assert_eq!(
        (place_in(&series, v1), place_in(&series, v2)),
        (Some(None), Some(None)),
        "the finished volume and the next, listed in their series"
    );
    assert_eq!(
        place_in(&listed("Other"), other),
        Some(part_read),
        "the part-read volume, listed in its series"
    );
}

/// A search listing a series and unfiled works hands the unfiled cards their
/// places as Home does: the part-read hit carries one, the finished hit none.
#[test]
fn search_sends_a_place_for_part_read_unfiled_hits_only() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Alpha Shelf');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'Alpha Shelf', 'romaji', 1);
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
         VALUES (1, 1, 'ck-1', 'alpha-v1', 'Alpha Vol 1', 'ltr', 'raw'),
                (2, NULL, 'ck-2', 'solo-alpha', 'Alpha Solo', 'ltr', 'raw'),
                (3, NULL, 'ck-3', 'done-alpha', 'Alpha Done', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'raw', 'Raw'), (2, 2, 'raw', 'Raw'), (3, 3, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/a1.cbz', 'msha-1', 10, 1),
                (2, 2, 0, '/library/solo.cbz', 'msha-2', 10, 1),
                (3, 3, 0, '/library/done.cbz', 'msha-3', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'solo.cbz', 'file', 'zip', 100, 0),
                (1, 'done.cbz', 'file', 'zip', 100, 0);
         INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, 2, 'raw', 3, '2026-12-14 10:00:00');",
    )
    .expect("seeding");
    comic_position(&conn, 3, "raw", 9, "2026-12-14 09:00:00");

    let found = search(&conn, &Access::Every, 1, "Alpha", None).expect("searches");
    assert_eq!(
        found.series.len(),
        1,
        "the fixture: a series hit, so the unfiled cards share its positions"
    );
    let mut unfiled: Vec<(&str, bool, Option<Place>)> = found
        .unfiled
        .iter()
        .map(|card| (card.slug.as_str(), card.finished, card.place))
        .collect();
    unfiled.sort_by_key(|(slug, ..)| *slug);
    assert_eq!(
        unfiled,
        [
            ("done-alpha", true, None),
            (
                "solo-alpha",
                false,
                Some(Place {
                    page: 4,
                    percent: 40
                })
            ),
        ],
        "slot 3 of 10, and the finished volume"
    );
}

/// 5 finished and read last, 6 never opened, 7 half-read: the furthest read
/// is 7, unfinished, so Continue holds 7 and not 6.
#[test]
fn an_unfinished_furthest_read_shows_only_itself() {
    let s = shelves(&[&[("Series", 5), ("Series", 6), ("Series", 7)]]);
    let conn = s.library.conn();
    let (v5, v7) = (work_in(&conn, "Series", 5), work_in(&conn, "Series", 7));
    position_at(&conn, v7, false, "2026-08-02 09:00:00");
    position_at(&conn, v5, true, "2026-08-02 10:00:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&home.continuing),
        [v7],
        "7 alone: 6 is no next while 7 is unfinished"
    );
    assert_eq!(card_ids(&home.read), [v5], "5 is read");
}

/// One series over two libraries, 1–3 and 5 in the first and 4 in the
/// second, 3 finished, the account granted both. The furthest read and the
/// next are the account's, so 4 is next; a page decides only whether it shows.
#[test]
fn a_next_volume_shows_only_on_a_page_that_holds_it() {
    let s = shelves(&[
        &[("Series", 1), ("Series", 2), ("Series", 3), ("Series", 5)],
        &[("Series", 4)],
    ]);
    let conn = s.library.conn();
    let series: i64 = conn
        .query_row("SELECT COUNT(DISTINCT series_id) FROM work", [], |row| {
            row.get(0)
        })
        .expect("counts the series");
    assert_eq!(series, 1, "the fixture: one series over both libraries");
    let (v3, v4) = (work_in(&conn, "Series", 3), work_in(&conn, "Series", 4));
    position_at(&conn, v3, true, "2026-08-02 09:00:00");

    let continuing = |library: Option<i64>| {
        card_ids(
            &home(&conn, &Access::Every, 1, library)
                .expect("reads home")
                .continuing,
        )
    };
    assert_eq!(
        continuing(Some(s.libraries[1])),
        [v4],
        "the library holding 4"
    );
    assert_eq!(
        continuing(Some(s.libraries[0])),
        Vec::<i64>::new(),
        "the library holding 1–3 and 5, and not 4"
    );
    assert_eq!(continuing(None), [v4], "every library");
}

/// The last volume leaves Continue when finished, and a volume that arrives
/// later comes back by its arrival: after Other's read, which was itself after
/// the finish, so the series' last read alone would sort it behind Other.
#[test]
fn the_last_volume_leaves_and_a_new_one_comes_back_by_its_arrival() {
    let s = shelves(&[&[("Series", 1), ("Series", 2), ("Series", 3), ("Other", 1)]]);
    let conn = s.library.conn();
    let (v3, other) = (work_in(&conn, "Series", 3), work_in(&conn, "Other", 1));
    position_at(&conn, v3, true, "2026-08-02 08:00:00");
    position_at(&conn, other, false, "2026-08-02 09:00:00");

    let before = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&before.continuing),
        [other],
        "nothing from the series"
    );
    assert_eq!(card_ids(&before.read), [v3], "3 is read");

    write_pages(&s.dirs[0].path().join("Series").join("Series - v04"), 2);
    for root in scan::roots(&conn).expect("re-reads the roots") {
        scan::scan_root(&conn, &root).expect("scans volume 4");
    }
    derive::derive(&conn).expect("derives volume 4");
    let v4 = work_in(&conn, "Series", 4);
    arrived(&conn, v4, "2026-08-02 10:00:00");

    let after = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&after.continuing),
        [v4, other],
        "4 arrived at 10:00, after Other's read at 09:00"
    );
}

/// Next volumes merge with the continuing works by time, and the cap comes
/// after. Ongoing's twenty volumes are read an hour apart, 01:00 to 20:00.
/// Alpha 2 arrived at 07:30, after its series' last read at 05:30; Beta 2 at
/// 12:30, before its series' last read at 14:30. Continuing works fall between
/// each pair of times, so either time alone moves the card.
#[test]
fn continue_merges_next_volumes_by_time_before_its_cap() {
    let mut volumes: Vec<(&str, u32)> = (1..=20).map(|v| ("Ongoing", v)).collect();
    volumes.extend([("Alpha", 1), ("Alpha", 2), ("Beta", 1), ("Beta", 2)]);
    let s = shelves(&[volumes.as_slice()]);
    let conn = s.library.conn();
    let ongoing: Vec<i64> = (1..=20).map(|v| work_in(&conn, "Ongoing", v)).collect();
    for (hour, work) in (1..).zip(&ongoing) {
        position_at(&conn, *work, false, &format!("2026-08-02 {hour:02}:00:00"));
    }
    let (alpha, beta) = (work_in(&conn, "Alpha", 2), work_in(&conn, "Beta", 2));
    position_at(
        &conn,
        work_in(&conn, "Alpha", 1),
        true,
        "2026-08-02 05:30:00",
    );
    arrived(&conn, alpha, "2026-08-02 07:30:00");
    position_at(
        &conn,
        work_in(&conn, "Beta", 1),
        true,
        "2026-08-02 14:30:00",
    );
    arrived(&conn, beta, "2026-08-02 12:30:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    // Ongoing 20 to 15, Beta 2, Ongoing 14 to 8, Alpha 2, Ongoing 7 to 3.
    let mut want: Vec<i64> = ongoing[14..].iter().rev().copied().collect();
    want.push(beta);
    want.extend(ongoing[7..14].iter().rev());
    want.push(alpha);
    want.extend(ongoing[2..7].iter().rev());
    assert_eq!(
        card_ids(&home.continuing),
        want,
        "Beta 2 by 14:30, Alpha 2 by 07:30, and Ongoing 1 and 2 past the cap"
    );
    let mut retained = ongoing[2..].to_vec();
    retained.sort_unstable();
    assert_eq!(
        home.continuing_times.keys().copied().collect::<Vec<_>>(),
        retained,
        "only the 18 retained started works have times"
    );
}

/// The cards' dates are the ones the list is merged by, on the fixture of
/// `continue_merges_next_volumes_by_time_before_its_cap`: a next volume's is
/// the later of its arrival and its series' last read.
#[test]
fn continued_dates_each_card_by_what_sorts_it() {
    let mut volumes: Vec<(&str, u32)> = (1..=20).map(|v| ("Ongoing", v)).collect();
    volumes.extend([("Alpha", 1), ("Alpha", 2), ("Beta", 1), ("Beta", 2)]);
    let s = shelves(&[volumes.as_slice()]);
    let conn = s.library.conn();
    for hour in 1..=20 {
        let work = work_in(&conn, "Ongoing", hour);
        position_at(&conn, work, false, &format!("2026-08-02 {hour:02}:00:00"));
    }
    let (alpha, beta) = (work_in(&conn, "Alpha", 2), work_in(&conn, "Beta", 2));
    let alpha_1 = work_in(&conn, "Alpha", 1);
    position_at(&conn, alpha_1, true, "2026-08-02 05:30:00");
    arrived(&conn, alpha, "2026-08-02 07:30:00");
    let beta_1 = work_in(&conn, "Beta", 1);
    position_at(&conn, beta_1, true, "2026-08-02 14:30:00");
    arrived(&conn, beta, "2026-08-02 12:30:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    let listed = card_ids(&home.continuing);
    let mut dated: Vec<i64> = home.continued.keys().copied().collect();
    let mut wanted = listed.clone();
    dated.sort_unstable();
    wanted.sort_unstable();
    assert_eq!(dated, wanted, "one for each card, and none past the cap");
    let at = |work: i64| home.continued[&work].at.as_str();
    assert_eq!(at(beta), "2026-08-02 14:30:00", "the series' last read");
    assert_eq!(at(alpha), "2026-08-02 07:30:00", "the arrival");
    assert_eq!(at(work_in(&conn, "Ongoing", 20)), "2026-08-02 20:00:00");
    assert!(
        listed.windows(2).all(|pair| at(pair[0]) >= at(pair[1])),
        "the dates never rise down the list"
    );
    let series: i64 = conn
        .query_row("SELECT series_id FROM work WHERE id = ?1", [alpha], |row| {
            row.get(0)
        })
        .expect("Alpha 2's series");
    assert_eq!(home.continued[&alpha].series_id, Some(series));
}

#[test]
fn continued_has_no_series_for_an_unfiled_work() {
    let library = Library::open_in_memory().expect("in-memory");
    import_a_work(&library, "Imported", "/x/taiyaku.json");
    let conn = library.conn();
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |row| row.get(0))
        .expect("the imported work");
    position_at(&conn, work, false, "2026-08-02 09:00:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(card_ids(&home.continuing), [work]);
    assert_eq!(home.continued[&work].series_id, None);
}

/// A progress document's `updated` is kept as written. Where `datetime()`
/// reads no time from it the card is still listed, with no date.
#[test]
fn continued_has_no_date_where_no_time_can_be_read() {
    let s = shelves(&[&[("Series", 1)]]);
    let conn = s.library.conn();
    let work = work_in(&conn, "Series", 1);
    position_at(&conn, work, false, "not a date");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(card_ids(&home.continuing), [work]);
    assert_eq!(home.continued[&work].at, "");
}

/// A history longer than either cap: Done's twenty-four volumes finished an
/// hour apart on the 2nd, Ongoing's twenty-two part read an hour apart on the
/// 3rd, 01:00 to 22:00, Alpha 1 finished at 05:30 before Alpha 2 arrived at
/// 07:30, and Beta 1 at 14:30 after Beta 2 arrived at 12:30. Read and
/// Continue are what listing every position and cutting afterwards gives,
/// each card is the one a listing of its work gives, and the editions of the
/// ten works past a cap are never read.
#[test]
fn home_caps_a_history_longer_than_its_lists_without_making_the_cards_past_a_cap() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let mut volumes: Vec<(&str, u32)> = (1..=24).map(|v| ("Done", v)).collect();
    volumes.extend((1..=22).map(|v| ("Ongoing", v)));
    volumes.extend([("Alpha", 1), ("Alpha", 2), ("Beta", 1), ("Beta", 2)]);
    let s = shelves(&[volumes.as_slice()]);
    let mut conn = s.library.conn();
    let done: Vec<i64> = (1..=24).map(|v| work_in(&conn, "Done", v)).collect();
    for (hour, work) in (0..).zip(&done) {
        position_at(&conn, *work, true, &format!("2026-08-02 {hour:02}:00:00"));
    }
    let ongoing: Vec<i64> = (1..=22).map(|v| work_in(&conn, "Ongoing", v)).collect();
    for (hour, work) in (1..).zip(&ongoing) {
        position_at(&conn, *work, false, &format!("2026-08-03 {hour:02}:00:00"));
    }
    let (alpha_1, alpha_2) = (work_in(&conn, "Alpha", 1), work_in(&conn, "Alpha", 2));
    let (beta_1, beta_2) = (work_in(&conn, "Beta", 1), work_in(&conn, "Beta", 2));
    position_at(&conn, alpha_1, true, "2026-08-03 05:30:00");
    arrived(&conn, alpha_2, "2026-08-03 07:30:00");
    position_at(&conn, beta_1, true, "2026-08-03 14:30:00");
    arrived(&conn, beta_2, "2026-08-03 12:30:00");

    let edition_rows = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&edition_rows);
    conn.trace_v2(
        TraceEventCodes::SQLITE_TRACE_ROW,
        Some(move |event: TraceEvent<'_>| {
            if let TraceEvent::Row(stmt) = event
                && stmt.sql().contains("FROM edition e")
                && stmt.sql().contains("GROUP BY e.id")
            {
                counted.fetch_add(1, Ordering::Relaxed);
            }
        }),
    )
    .expect("counts the rows of the edition listing");
    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears the trace");

    // Beta 1, Alpha 1, then Done 24 to 7.
    let mut read = vec![beta_1, alpha_1];
    read.extend(done[6..].iter().rev());
    assert_eq!(
        card_ids(&home.read),
        read,
        "the twenty newest finished, and Done 6 to 1 past the cap"
    );
    // Ongoing 22 to 15, Beta 2, Ongoing 14 to 8, Alpha 2, Ongoing 7 to 5.
    let mut continuing: Vec<i64> = ongoing[14..].iter().rev().copied().collect();
    continuing.push(beta_2);
    continuing.extend(ongoing[7..14].iter().rev());
    continuing.push(alpha_2);
    continuing.extend(ongoing[4..7].iter().rev());
    assert_eq!(
        card_ids(&home.continuing),
        continuing,
        "Beta 2 by 14:30, Alpha 2 by 07:30, and Ongoing 4 to 1 past the cap"
    );

    let listed: Vec<i64> = read.iter().chain(&continuing).copied().collect();
    let wanted = serde_json::to_string(&listed).expect("encodes the ids");
    let cards: HashMap<i64, WorkCard> = works_of(
        &conn,
        &Access::Every,
        &Access::Every,
        1,
        WorkQuery {
            predicate: "w.id IN (SELECT value FROM json_each(?))",
            extra: &[&wanted],
            order: "w.id",
        },
        None,
    )
    .expect("lists the forty works")
    .into_iter()
    .map(|card| (card.id, card))
    .collect();
    for card in home.read.iter().chain(&home.continuing) {
        assert_eq!(Some(card), cards.get(&card.id), "work {}'s card", card.id);
    }
    assert_eq!(
        edition_rows.load(Ordering::Relaxed),
        60,
        "the fixture gives each work one edition, so one row for each card \
         of Read, Continue and Added, twenty apiece, and none for the ten \
         works past a cap; the listing above is not traced"
    );
}

/// Alpha 1 finished at 05:30, and Alpha's entry, whose c002 was first seen at
/// 12:30, after c001 and the read: the entry merges with Ongoing's twenty
/// volumes, read an hour apart from 01:00 to 20:00, by c002's arrival, and
/// the cap comes after. Dated by the read, by c001 or by the entry's work
/// arriving at the derive, it would land elsewhere.
#[test]
fn home_lists_the_next_entry_by_its_arrival_before_the_cap() {
    let mut volumes: Vec<(&str, u32)> = (1..=20).map(|v| ("Ongoing", v)).collect();
    volumes.push(("Alpha", 1));
    let s = shelves(&[volumes.as_slice()]);
    let conn = s.library.conn();
    let alpha = s.dirs[0].path().join("Alpha");
    write_pages(&alpha.join("Alpha - c001"), 2);
    write_pages(&alpha.join("Alpha - c002"), 2);
    for root in scan::roots(&conn).expect("re-reads the roots") {
        scan::scan_root(&conn, &root).expect("scans Alpha's chapters");
    }
    derive::derive(&conn).expect("derives Alpha's entry");
    let entry = the_entry(&conn);
    for (chapter, at) in [("c001", ARRIVED), ("c002", "2026-08-02 12:30:00")] {
        let dated = conn
            .execute(
                "UPDATE scan_entry SET first_seen = ?1 WHERE rel_path = ?2",
                rusqlite::params![at, format!("Alpha/Alpha - {chapter}")],
            )
            .expect("dates the chapter's file");
        assert_eq!(dated, 1, "the fixture: {chapter}'s scan row");
    }
    let ongoing: Vec<i64> = (1..=20).map(|v| work_in(&conn, "Ongoing", v)).collect();
    for (hour, work) in (1..).zip(&ongoing) {
        position_at(&conn, *work, false, &format!("2026-08-02 {hour:02}:00:00"));
    }
    position_at(
        &conn,
        work_in(&conn, "Alpha", 1),
        true,
        "2026-08-02 05:30:00",
    );

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    // Ongoing 20 to 13, the entry, Ongoing 12 to 2.
    let mut want: Vec<i64> = ongoing[12..].iter().rev().copied().collect();
    want.push(entry);
    want.extend(ongoing[1..12].iter().rev());
    assert_eq!(
        card_ids(&home.continuing),
        want,
        "the entry by 12:30, and Ongoing 1 past the cap"
    );
}

/// One library's directories `raw` and `more`, keyed `raw`, and `en`,
/// keyed `en`: `raw` holds Series' c001 and the `(series, volume)`s named,
/// `more` its c002 and `en` its own c001, two pages each, every file first
/// seen at [`ARRIVED`]. So Series' chapter entry reads [c001, c002] in `raw`,
/// ending on slot 3, which a grant of `raw` without `more` does not show,
/// and holds `en` beside it.
struct EntryShelf {
    library: Library,
    /// `raw`, `more` and `en`'s directory ids.
    roots: [i64; 3],
    entry: i64,
    dirs: [crate::tests::TempDir; 3],
}

fn entry_shelf(volumes: &[(&str, u32)]) -> EntryShelf {
    let dirs =
        ["raw", "more", "en"].map(|name| crate::tests::tempdir(&format!("browse-grown-{name}")));
    write_pages(&dirs[0].path().join("Series").join("Series - c001"), 2);
    write_pages(&dirs[1].path().join("Series").join("Series - c002"), 2);
    write_pages(&dirs[2].path().join("Series").join("Series - c001"), 2);
    for (series, volume) in volumes {
        write_pages(
            &dirs[0]
                .path()
                .join(series)
                .join(format!("{series} - v{volume:02}")),
            2,
        );
    }

    let library = Library::open_in_memory().expect("in-memory");
    let (roots, entry) = {
        let conn = library.conn();
        let roots = dirs.each_ref().map(|dir| {
            scan::add_root_in(&conn, dir.path(), scan::InLibrary::Named("Manga"))
                .expect("adds a directory")
                .id
        });
        conn.execute(
            "UPDATE root SET edition_key = 'en' WHERE id = ?1",
            [roots[2]],
        )
        .expect("keys the en directory");
        for root in scan::roots(&conn).expect("re-reads the roots") {
            scan::scan_root(&conn, &root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        conn.execute("UPDATE scan_entry SET first_seen = ?1", [ARRIVED])
            .expect("dates every file's arrival");
        let entry = the_entry(&conn);
        let held: Vec<(String, i64)> = conn
            .prepare(
                "SELECT e.key, COUNT(*) FROM edition e JOIN member m ON m.edition_id = e.id
                  WHERE e.work_id = ?1 GROUP BY e.key ORDER BY e.key",
            )
            .and_then(|mut stmt| {
                stmt.query_map([entry], |row| Ok((row.get(0)?, row.get(1)?)))?
                    .collect()
            })
            .expect("reads the entry's editions");
        assert_eq!(
            held,
            [("en".to_owned(), 1), ("raw".to_owned(), 2)],
            "the fixture: the entry holds en's c001 and raw's c001 and c002"
        );
        (roots, entry)
    };
    EntryShelf {
        library,
        roots,
        entry,
        dirs,
    }
}

/// Dates the file at `rel_path` in directory `root` as first seen at `at`.
fn first_seen(conn: &Connection, root: i64, rel_path: &str, at: &str) {
    let dated = conn
        .execute(
            "UPDATE scan_entry SET first_seen = ?1 WHERE root_id = ?2 AND rel_path = ?3",
            rusqlite::params![at, root, rel_path],
        )
        .expect("dates the file");
    assert_eq!(dated, 1, "the fixture: {rel_path}'s scan row");
}

/// Series' c003 arrives in `raw`, first seen at `at`, and joins the entry
/// on a scan and a derive.
fn grow(conn: &Connection, s: &EntryShelf, at: &str) {
    write_pages(&s.dirs[0].path().join("Series").join("Series - c003"), 2);
    for root in scan::roots(conn).expect("re-reads the roots") {
        scan::scan_root(conn, &root).expect("scans c003");
    }
    derive::derive(conn).expect("derives c003");
    first_seen(conn, s.roots[0], "Series/Series - c003", at);
    assert_eq!(
        the_entry(conn),
        s.entry,
        "the fixture: c003 joins the entry that stands"
    );
}

/// The entry finished at 09:00 on c002's last page, and Other read at 10:00;
/// then c003 arrives. The entry is unfinished again and comes back by c003's
/// arrival where that is after Other's read, and by Other's read otherwise.
#[test]
fn an_entry_grown_past_a_finished_reader_comes_back_first() {
    for (c003, entry_first) in [
        ("2026-08-02 11:00:00", true),
        ("2026-08-02 09:30:00", false),
    ] {
        let s = entry_shelf(&[("Other", 1)]);
        let conn = s.library.conn();
        let other = work_in(&conn, "Other", 1);
        comic_position(&conn, s.entry, "raw", 3, "2026-08-02 09:00:00");
        position_at(&conn, other, false, "2026-08-02 10:00:00");

        let before = home(&conn, &Access::Every, 1, None).expect("reads home");
        assert_eq!(
            card_ids(&before.read),
            [s.entry],
            "the fixture: finished on c002's last page"
        );
        assert_eq!(card_ids(&before.continuing), [other], "the fixture: Other");

        grow(&conn, &s, c003);
        let after = home(&conn, &Access::Every, 1, None).expect("reads home");
        let want = if entry_first {
            [s.entry, other]
        } else {
            [other, s.entry]
        };
        assert_eq!(
            card_ids(&after.continuing),
            want,
            "c003 first seen at {c003}, Other read at 10:00"
        );
        assert_eq!(
            after.continuing_times.get(&s.entry).map(String::as_str),
            Some("2026-08-02T09:00:00Z"),
            "the arrival at {c003} does not change when the entry was read"
        );
        assert_eq!(
            card_ids(&after.read),
            Vec::<i64>::new(),
            "c003 first seen at {c003}: the entry is unfinished"
        );
    }
}

/// The entry read at 09:00 on c001's first page, with no end evidence, and
/// Other at 10:00: c003's arrival dates no reading, before Other's read or
/// after it.
#[test]
fn a_work_read_without_evidence_keeps_its_read_time_when_it_grows() {
    for c003 in ["2026-08-02 11:00:00", "2026-08-02 09:30:00"] {
        let s = entry_shelf(&[("Other", 1)]);
        let conn = s.library.conn();
        let other = work_in(&conn, "Other", 1);
        state::put_progress_at(
            &conn,
            s.entry,
            1,
            &Progress {
                edition: "raw".into(),
                slot: 0,
            },
            Some("2026-08-02 09:00:00"),
            state::Numbering::Store,
        )
        .expect("a position on c001's first page");
        position_at(&conn, other, false, "2026-08-02 10:00:00");

        grow(&conn, &s, c003);
        let home = home(&conn, &Access::Every, 1, None).expect("reads home");
        assert_eq!(
            card_ids(&home.continuing),
            [other, s.entry],
            "c003 first seen at {c003}: the entry by its read at 09:00"
        );
    }
}

/// The entry finished at 09:00 on c002's last page, Before read at 08:00 and
/// After at 10:00. A grant of `raw` and `en` without `more` ends `raw` on
/// c001, so the evidence proves no end: the entry is continuing, and no file
/// of `raw` the grant shows arrived after the read, so it sorts by the read.
/// en's c001, first seen at 11:00, is another edition's file.
#[test]
fn an_end_the_grant_no_longer_shows_keeps_its_read_time() {
    let s = entry_shelf(&[("Before", 1), ("After", 1)]);
    let conn = s.library.conn();
    let (before, after) = (work_in(&conn, "Before", 1), work_in(&conn, "After", 1));
    comic_position(&conn, s.entry, "raw", 3, "2026-08-02 09:00:00");
    position_at(&conn, before, false, "2026-08-02 08:00:00");
    position_at(&conn, after, false, "2026-08-02 10:00:00");
    first_seen(
        &conn,
        s.roots[2],
        "Series/Series - c001",
        "2026-08-02 11:00:00",
    );

    let every = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(
        card_ids(&every.read),
        [s.entry],
        "the fixture: the whole library shows the end"
    );

    let granted =
        home(&conn, &Access::roots(vec![s.roots[0], s.roots[2]]), 1, None).expect("reads home");
    assert_eq!(
        card_ids(&granted.continuing),
        [after, s.entry, before],
        "the entry by its read at 09:00, not raw's c001 at its arrival nor en's c001 at 11:00"
    );
    assert_eq!(
        card_ids(&granted.read),
        Vec::<i64>::new(),
        "the end is not shown"
    );
}

/// Ongoing's twenty volumes read an hour apart, 01:00 to 20:00, and the
/// entry finished at 00:30, before all of them; c003 first seen at 21:00.
/// The grown entry is newest by c003's arrival, so it is listed first and
/// Ongoing 1, the oldest read, is past the cap.
#[test]
fn a_grown_entry_takes_a_place_under_the_cap() {
    let volumes: Vec<(&str, u32)> = (1..=20).map(|v| ("Ongoing", v)).collect();
    let s = entry_shelf(&volumes);
    let conn = s.library.conn();
    let ongoing: Vec<i64> = (1..=20).map(|v| work_in(&conn, "Ongoing", v)).collect();
    for (hour, work) in (1..).zip(&ongoing) {
        position_at(&conn, *work, false, &format!("2026-08-02 {hour:02}:00:00"));
    }
    comic_position(&conn, s.entry, "raw", 3, "2026-08-02 00:30:00");

    grow(&conn, &s, "2026-08-02 21:00:00");
    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    let mut want = vec![s.entry];
    want.extend(ongoing[1..].iter().rev());
    assert_eq!(
        card_ids(&home.continuing),
        want,
        "the entry by c003 at 21:00, then Ongoing 20 to 2, and Ongoing 1 past the cap"
    );
}

/// A next volume opens its hub and is unread, whichever edition its series
/// was read in: volume 1 was finished in `en`, and `raw` is the hub.
#[test]
fn a_next_volume_opens_its_hub_and_is_unread() {
    let (library, _en, _raw) = library_with_two_works();
    let ids = work_ids(&library);
    let conn = library.conn();
    conn.execute("UPDATE work SET hub = 'raw'", [])
        .expect("makes raw the hub");
    comic_position(&conn, ids[0], "en", 1, "2026-08-02 09:00:00");

    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    assert_eq!(card_ids(&home.continuing), [ids[1]], "volume 2 is next");
    let next = &home.continuing[0];
    assert_eq!(
        next.opens, "raw",
        "the hub, not the edition volume 1 was read in"
    );
    assert!(next.unread, "nothing of volume 2 is read");
}

#[test]
fn home_uses_one_snapshot_when_progress_on_a_successor_arrives() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    thread_local! {
        static WRITER: std::cell::RefCell<Option<(Library, i64)>> =
            const { std::cell::RefCell::new(None) };
        static WRITTEN: std::cell::RefCell<Option<Result<(), String>>> =
            const { std::cell::RefCell::new(None) };
    }

    fn save_at_first_row(event: TraceEvent<'_>) {
        if let TraceEvent::Row(_) = event
            && let Some((writer, v2)) = WRITER.with(|writer| writer.borrow_mut().take())
        {
            let saved = state::put_progress(
                &writer.conn(),
                v2,
                1,
                &Progress {
                    edition: "en".into(),
                    slot: 0,
                },
            );
            WRITTEN.with(|written| *written.borrow_mut() = Some(saved));
        }
    }

    let dir = crate::tests::tempdir("browse-home-one-snapshot");
    let db = dir.path().join("library.db");
    let reader = Library::open(&db).expect("opens the reader's store");
    let (_en, _raw) = scan_two_editions(&reader, 2);
    let mut conn = reader.conn();
    let (v1, v2) = (work_in(&conn, "Series", 1), work_in(&conn, "Series", 2));
    position_at(&conn, v1, true, "2026-08-02 09:00:00");
    conn.execute("UPDATE work SET hub = 'raw' WHERE id = ?1", [v2])
        .expect("makes the hub differ from the saved edition");

    let writer = Library::open(&db).expect("opens a separate writer on the same file");
    WRITER.with(|pending| *pending.borrow_mut() = Some((writer, v2)));
    conn.trace_v2(TraceEventCodes::SQLITE_TRACE_ROW, Some(save_at_first_row))
        .expect("installs the trace");
    // Without a library filter the first row comes from the positions query.
    let in_flight = home(&conn, &Access::Every, 1, None);
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears the trace");

    WRITTEN.with(|written| {
        written
            .borrow_mut()
            .take()
            .expect("the first position row triggered the save")
            .expect("the separate writer committed volume 2's position");
    });
    let in_flight = in_flight.expect("reads home during the save");
    assert_eq!(card_ids(&in_flight.read), [v1], "volume 1 is finished");
    assert_eq!(
        card_ids(&in_flight.continuing),
        [v2],
        "volume 2 appears only once"
    );
    assert!(
        in_flight.continuing[0].unread,
        "volume 2 is an unread suggestion"
    );
    assert_eq!(
        in_flight.continuing[0].opens, "raw",
        "the suggestion opens the hub"
    );

    let after = home(&conn, &Access::Every, 1, None).expect("reads home after the save");
    assert_eq!(card_ids(&after.read), [v1], "volume 1 stays finished");
    assert_eq!(
        card_ids(&after.continuing),
        [v2],
        "volume 2 is still listed once"
    );
    assert!(!after.continuing[0].unread, "volume 2 now has a position");
    assert_eq!(after.continuing[0].opens, "en", "opens the saved edition");
}

/// Times sort as times, though a document writes `…T…Z` and SQLite `… …`,
/// and a same-day `…T…Z` sorts after every `… …` as a string. Each case
/// puts the `…T…Z` time on the earlier side, so comparing strings flips it:
/// Other's read, then Series' last read, then Series 2's arrival. `read` is
/// held to the same, with Done 1 finished either side of Series 1.
#[test]
fn times_from_a_document_and_from_sqlite_sort_as_times() {
    let s = shelves(&[&[("Series", 1), ("Series", 2), ("Other", 1), ("Done", 1)]]);
    let conn = s.library.conn();
    let (v1, v2) = (work_in(&conn, "Series", 1), work_in(&conn, "Series", 2));
    let (other, done) = (work_in(&conn, "Other", 1), work_in(&conn, "Done", 1));
    let dated = |other_read: &str, v1_read: &str, v2_arrived: &str, done_read: &str| {
        conn.execute("DELETE FROM progress", [])
            .expect("clears the positions");
        position_at(&conn, other, false, other_read);
        position_at(&conn, v1, true, v1_read);
        position_at(&conn, done, true, done_read);
        arrived(&conn, v2, v2_arrived);
        home(&conn, &Access::Every, 1, None).expect("reads home")
    };

    let other_document = dated(
        "2026-08-02T08:30:00Z",
        "2026-08-02 08:00:00",
        "2026-08-02 09:00:00",
        "2026-08-02T07:30:00Z",
    );
    assert_eq!(
        card_ids(&other_document.continuing),
        [v2, other],
        "Series 2 arrived at 09:00, after Other's read at 08:30"
    );
    assert_eq!(
        card_ids(&other_document.read),
        [v1, done],
        "Series 1 read at 08:00, after Done 1 at 07:30"
    );

    let series_document = dated(
        "2026-08-02 08:30:00",
        "2026-08-02T08:00:00Z",
        "2026-08-02 07:00:00",
        "2026-08-02 08:15:00",
    );
    assert_eq!(
        card_ids(&series_document.continuing),
        [other, v2],
        "Other read at 08:30, after Series' last read at 08:00"
    );
    assert_eq!(
        card_ids(&series_document.read),
        [done, v1],
        "Done 1 read at 08:15, after Series 1 at 08:00"
    );

    let arrival_document = dated(
        "2026-08-02 08:00:00",
        "2026-08-02 06:00:00",
        "2026-08-02T07:00:00Z",
        "2026-08-02T05:00:00Z",
    );
    assert_eq!(
        card_ids(&arrival_document.continuing),
        [other, v2],
        "Other read at 08:00, after Series 2 arrived at 07:00"
    );
    assert_eq!(
        card_ids(&arrival_document.read),
        [v1, done],
        "Series 1 read at 06:00, after Done 1 at 05:00"
    );
}

/// `names`, each in volumes 1 and 2, with volume 1 of every other one
/// finished, which brings its volume 2, and of the rest half-read. Each name
/// also has a series `{name} Loose` of volume 1 and chapters c001 and c002.
/// Where the name's volume 1 is finished, so is Loose's, which brings Loose's
/// chapter entry; elsewhere Loose's entry is finished and then grown by c003.
fn read_shelves(names: &[&str]) -> Shelves {
    let loose: Vec<String> = names.iter().map(|name| format!("{name} Loose")).collect();
    let volumes: Vec<(&str, u32)> = names
        .iter()
        .flat_map(|name| [(*name, 1), (*name, 2)])
        .chain(loose.iter().map(|series| (series.as_str(), 1)))
        .collect();
    let s = shelves(&[volumes.as_slice()]);
    let chapters = |series: &str, chapters: &[u32]| {
        for chapter in chapters {
            write_pages(
                &s.dirs[0]
                    .path()
                    .join(series)
                    .join(format!("{series} - c{chapter:03}")),
                2,
            );
        }
        let conn = s.library.conn();
        for root in scan::roots(&conn).expect("re-reads the roots") {
            scan::scan_root(&conn, &root).expect("scans the chapters");
        }
        derive::derive(&conn).expect("derives the chapters");
    };
    for series in &loose {
        chapters(series, &[1, 2]);
    }
    let mut growing = Vec::new();
    {
        let conn = s.library.conn();
        for (i, (name, series)) in names.iter().zip(&loose).enumerate() {
            position_at(
                &conn,
                work_in(&conn, name, 1),
                i % 2 == 0,
                "2026-08-02 09:00:00",
            );
            if i % 2 == 0 {
                position_at(
                    &conn,
                    work_in(&conn, series, 1),
                    true,
                    "2026-08-02 09:00:00",
                );
            } else {
                comic_position(
                    &conn,
                    entry_of(&conn, series),
                    "raw",
                    3,
                    "2026-08-02 09:00:00",
                );
                growing.push(series.as_str());
            }
        }
    }
    for series in growing {
        chapters(series, &[3]);
    }
    s
}

/// The chapter entry of the series titled `series`.
fn entry_of(conn: &Connection, series: &str) -> i64 {
    conn.query_row(
        "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
          WHERE s.sort_title = ?1 AND w.chapter_entry = 1",
        [series],
        |row| row.get(0),
    )
    .unwrap_or_else(|e| panic!("{series}'s chapter entry: {e}"))
}

/// How many statements one `home` issues, and how many cards its
/// `continuing` and `read` list.
fn statements_reading_home(library: &Library) -> (usize, (usize, usize)) {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    thread_local! {
        static HOME_STATEMENTS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    }
    fn count(event: TraceEvent<'_>) {
        if let TraceEvent::Stmt(..) = event {
            HOME_STATEMENTS.with(|statements| statements.set(statements.get() + 1));
        }
    }

    let mut conn = library.conn();
    HOME_STATEMENTS.with(|statements| statements.set(0));
    conn.trace_v2(TraceEventCodes::SQLITE_TRACE_STMT, Some(count))
        .expect("traces all SQLite statements");
    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears the trace");
    (
        HOME_STATEMENTS.with(std::cell::Cell::get),
        (home.continuing.len(), home.read.len()),
    )
}

/// **O85.** `home` costs the same number of statements however many
/// positions, finished works, next items and grown works its reader has.
#[test]
fn home_costs_the_same_number_of_statements_however_many_works_it_lists() {
    let small = read_shelves(&["Alpha", "Beta"]);
    let large = read_shelves(&["Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta"]);

    let (small_cost, small_lists) = statements_reading_home(&small.library);
    let (large_cost, large_lists) = statements_reading_home(&large.library);

    assert_eq!(
        small_lists,
        (4, 2),
        "the small fixture: Alpha 2, Beta 1, Alpha Loose's entry next and Beta \
         Loose's grown continuing, Alpha 1 and Alpha Loose 1 read"
    );
    assert_eq!(
        large_lists,
        (12, 6),
        "the large fixture: three next volumes, three half-read, three next \
         entries and three grown continuing, six read"
    );
    assert!(small_cost > 0, "the trace counted Home's statements");
    assert_eq!(
        small_cost, large_cost,
        "home cost {small_cost} statements over {small_lists:?} cards and \
         {large_cost} over {large_lists:?}: its cost must not grow with the \
         positions, finished works, next items or grown works it reads",
    );
}

#[test]
fn only_home_aggregates_display_times_in_its_position_query() {
    use rusqlite::trace::{TraceEvent, TraceEventCodes};

    thread_local! {
        static POSITION_QUERIES: std::cell::RefCell<Vec<bool>> = const { std::cell::RefCell::new(Vec::new()) };
    }
    fn trace_positions(event: TraceEvent<'_>) {
        if let TraceEvent::Stmt(_, sql) = event
            && sql.contains("MAX(datetime(p.updated)) OVER")
        {
            POSITION_QUERIES.with_borrow_mut(|queries| {
                queries.push(sql.contains("date(substr(p.updated, 1, 10)"));
            });
        }
    }

    let shelf = read_shelves(&["Alpha", "Beta"]);
    let mut conn = shelf.library.conn();
    conn.trace_v2(TraceEventCodes::SQLITE_TRACE_STMT, Some(trace_positions))
        .expect("traces the position query");
    let home = home(&conn, &Access::Every, 1, None).expect("reads home");
    let home_queries = POSITION_QUERIES.take();
    let series = series(&conn, &Access::Every, 1, None).expect("lists series");
    let series_queries = POSITION_QUERIES.take();
    let hits = search(&conn, &Access::Every, 1, "Alpha", None).expect("searches");
    let search_queries = POSITION_QUERIES.take();
    conn.trace_v2(TraceEventCodes::empty(), None::<fn(TraceEvent<'_>)>)
        .expect("clears the trace");

    assert!(!home.continuing_times.is_empty());
    assert!(!series.is_empty() && !hits.series.is_empty());
    assert_eq!(home_queries, [true], "Home queries the display time once");
    assert_eq!(
        [series_queries, search_queries],
        [vec![false], vec![false]],
        "series and search each query positions without display times"
    );
}

/// One series whose two loose chapters were scanned and derived before its
/// volumes 1 to 3 were written, so its chapter entry holds the lowest
/// `work.id`, as it carries no `volume`: either alone would put it first.
fn an_entry_written_before_three_volumes() -> (Library, crate::tests::TempDir) {
    let dir = crate::tests::tempdir("browse-entry-first");
    let series = dir.path().join("Series");
    write_archive(&series.join("Series - c001.cbz"), 2);
    write_archive(&series.join("Series - c002.cbz"), 2);
    let library = Library::open_in_memory().expect("in-memory");
    {
        let conn = library.conn();
        let root = scan::add_root(&conn, dir.path()).expect("adds the root");
        scan::scan_root(&conn, &root).expect("scans the chapters");
        derive::derive(&conn).expect("derives the entry");
        for volume in 1..=3 {
            write_archive(&series.join(format!("Series - v{volume:02}.cbz")), 2);
        }
        scan::scan_root(&conn, &root).expect("scans the volumes");
        derive::derive(&conn).expect("derives the volumes");
    }
    (library, dir)
}

/// Every chapter entry a fixture holds, oldest row first.
fn entry_ids(conn: &Connection) -> Vec<i64> {
    conn.prepare("SELECT id FROM work WHERE chapter_entry = 1 ORDER BY id")
        .and_then(|mut stmt| stmt.query_map([], |row| row.get(0))?.collect())
        .expect("reads the chapter entries")
}

/// The one chapter entry a fixture holds: the index on `chapter_entry` is
/// partial, not unique, so a second entry row would otherwise go unseen.
fn the_entry(conn: &Connection) -> i64 {
    let entries = entry_ids(conn);
    let [entry] = entries.as_slice() else {
        panic!("the fixture holds one chapter entry: {entries:?}");
    };
    *entry
}

/// The fixture's volumes 1 to 3, each checked to hold a higher id than the
/// entry, which is what makes the id no reason for the entry to list last.
fn volumes_after(conn: &Connection, entry: i64) -> [i64; 3] {
    let volumes = [1.0, 2.0, 3.0].map(|volume| work_of_volume(conn, volume));
    assert!(
        volumes.iter().all(|&volume| entry < volume),
        "the fixture: the entry {entry} written before the volumes {volumes:?}"
    );
    volumes
}

/// The chapter entry lists after the last volume.
#[test]
fn the_entry_lists_after_the_last_volume() {
    let (library, _dir) = an_entry_written_before_three_volumes();
    let conn = library.conn();
    let entry = the_entry(&conn);
    let [v1, v2, v3] = volumes_after(&conn, entry);

    let (_card, works) = one_series(&conn, &Access::Every, 1, the_series(&conn), None)
        .expect("reads the series")
        .expect("the series is listed");

    assert_eq!(
        card_ids(&works),
        [v1, v2, v3, entry],
        "volumes 1 to 3, then the entry"
    );
}

/// A volume-less work that is no entry, a one-shot, still lists before
/// volume 1, where its missing `volume` sorts it; only the entry moves to the
/// end.
#[test]
fn a_one_shot_still_lists_before_volume_1() {
    let dir = crate::tests::tempdir("browse-one-shot-and-entry");
    let series = dir.path().join("Series");
    for name in [
        "Series - c001.cbz",
        "Series - c002.cbz",
        "Series (Oneshot).cbz",
        "Series - v01.cbz",
        "Series - v02.cbz",
    ] {
        write_archive(&series.join(name), 2);
    }
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adds the root");
    scan::scan_root(&conn, &root).expect("scans");
    derive::derive(&conn).expect("derives");
    let entry = the_entry(&conn);
    let one_shot: i64 = conn
        .query_row(
            "SELECT id FROM work WHERE volume IS NULL AND chapter_entry = 0",
            [],
            |row| row.get(0),
        )
        .expect("the one-shot");
    let (v1, v2) = (work_of_volume(&conn, 1.0), work_of_volume(&conn, 2.0));

    let (_card, works) = one_series(&conn, &Access::Every, 1, the_series(&conn), None)
        .expect("reads the series")
        .expect("the series is listed");

    assert_eq!(
        card_ids(&works),
        [one_shot, v1, v2, entry],
        "the one-shot, volumes 1 and 2, then the entry"
    );
}

/// Volume 1 is the cover in the grid as in the `307`, though the entry holds
/// the lowest id and carries no `volume`.
#[test]
fn the_entry_is_no_cover_while_a_volume_can_be() {
    let (library, _dir) = an_entry_written_before_three_volumes();
    let conn = library.conn();
    let [v1, _, _] = volumes_after(&conn, the_entry(&conn));

    assert_grid_covers(
        &conn,
        &Access::Every,
        &[(the_series(&conn), Some((v1, "raw")))],
    );
}

/// A series of loose chapters and nothing else is on the grid, its entry the
/// cover in the grid as in the `307`: the entry gives way to another work,
/// and is still a candidate where there is none.
#[test]
fn a_series_of_chapters_alone_is_on_the_grid_with_its_entry_as_cover() {
    let dir = crate::tests::tempdir("browse-chapters-alone");
    let series = dir.path().join("Solo");
    write_archive(&series.join("Solo - c001.cbz"), 2);
    write_archive(&series.join("Solo - c002.cbz"), 2);
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adds the root");
    scan::scan_root(&conn, &root).expect("scans");
    derive::derive(&conn).expect("derives");

    assert_grid_covers(
        &conn,
        &Access::Every,
        &[(the_series(&conn), Some((the_entry(&conn), "raw")))],
    );
}

/// A cover hand-set on the entry stands over volume 1: the hand-set work
/// ranks before the entry gives way.
#[test]
fn a_hand_set_cover_on_the_entry_stands() {
    let (library, _dir) = an_entry_written_before_three_volumes();
    let conn = library.conn();
    let series_id = the_series(&conn);
    let entry = the_entry(&conn);
    hand_set_cover(&conn, series_id, entry);

    assert_grid_covers(&conn, &Access::Every, &[(series_id, Some((entry, "raw")))]);
}

/// Series `S` in library `A` (70), chapters 1 to 3 and volumes 1 and 2, and
/// in library `B` (80), chapters 10 to 12 and volume 3, one directory each.
/// The chapters were derived before the volumes were written, so both entries
/// hold lower ids than every volume. The libraries are numbered apart from
/// the directories.
struct ChaptersInTwoLibraries {
    library: Library,
    a: i64,
    b: i64,
    b_root: i64,
    _dirs: [crate::tests::TempDir; 2],
}

fn chapters_in_two_libraries() -> ChaptersInTwoLibraries {
    let a = crate::tests::tempdir("browse-entries-a");
    let b = crate::tests::tempdir("browse-entries-b");
    let write = |files: &[(&crate::tests::TempDir, &str)]| {
        for (dir, name) in files {
            write_archive(&dir.path().join("S").join(name), 2);
        }
    };
    write(&[
        (&a, "S - c001.cbz"),
        (&a, "S - c002.cbz"),
        (&a, "S - c003.cbz"),
        (&b, "S - c010.cbz"),
        (&b, "S - c011.cbz"),
        (&b, "S - c012.cbz"),
    ]);
    let library = Library::open_in_memory().expect("in-memory");
    let b_root = {
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (id, name) VALUES (70, 'A'), (80, 'B')",
            [],
        )
        .expect("two libraries, numbered apart from their directories");
        scan::add_root_in(&conn, a.path(), scan::InLibrary::Named("A"))
            .expect("adds A's directory");
        let b_root = scan::add_root_in(&conn, b.path(), scan::InLibrary::Named("B"))
            .expect("adds B's directory")
            .id;
        let scan_and_derive = || {
            for root in scan::roots(&conn).expect("reads the roots") {
                scan::scan_root(&conn, &root).expect("scans");
            }
            derive::derive(&conn).expect("derives");
        };
        scan_and_derive();
        write(&[
            (&a, "S - v01.cbz"),
            (&a, "S - v02.cbz"),
            (&b, "S - v03.cbz"),
        ]);
        scan_and_derive();
        b_root
    };
    ChaptersInTwoLibraries {
        library,
        a: 70,
        b: 80,
        b_root,
        _dirs: [a, b],
    }
}

/// Each listed work's title, with the names of the libraries its row is
/// addressed by ([`crate::tests::libraries_named`]): `None` off a chapter
/// entry.
fn titled_and_addressed(conn: &Connection, works: &[WorkCard]) -> Vec<(String, Option<String>)> {
    works
        .iter()
        .map(|work| {
            let address: Option<String> = conn
                .query_row(
                    "SELECT entry_libraries FROM work WHERE id = ?1",
                    [work.id],
                    |row| row.get(0),
                )
                .expect("reads the work's address");
            let libraries = crate::tests::libraries_named(conn, address.as_deref());
            (work.title.clone(), libraries)
        })
        .collect()
}

fn listed(works: &[(&str, Option<&str>)]) -> Vec<(String, Option<String>)> {
    works
        .iter()
        .map(|(title, library)| ((*title).to_string(), library.map(str::to_string)))
        .collect()
}

/// O837's ruling at a grant's edge, where no directory is shared by, or nested
/// across, the two libraries: an account granted `B` alone sees `B`'s chapter
/// entry, titled by `B`'s chapters, and no title naming `A`'s.
#[test]
fn an_account_granted_one_library_sees_only_its_entry_titled_by_its_chapters() {
    let s = chapters_in_two_libraries();
    let conn = s.library.conn();
    let b_only = Access::Only {
        roots: vec![s.b_root],
        libraries: vec![s.b],
    };

    let (_card, works) = one_series(&conn, &b_only, 1, the_series(&conn), None)
        .expect("reads the series")
        .expect("B's grant sees S");

    assert_eq!(
        titled_and_addressed(&conn, &works),
        listed(&[("S - v03", None), ("Chapters 10–12", Some("B"))]),
        "volume 3, then B's entry, titled by chapters 10 to 12 alone"
    );
}

/// O837's ruling on a library's page, where no directory is shared by, or
/// nested across, the two libraries: an admin narrowed to one library sees
/// that library's entry alone, titled by its own chapters.
#[test]
fn a_library_page_lists_only_that_librarys_entry() {
    let s = chapters_in_two_libraries();
    let conn = s.library.conn();
    let series = the_series(&conn);

    for (library, want) in [
        (
            s.a,
            listed(&[
                ("S - v01", None),
                ("S - v02", None),
                ("Chapters 1–3", Some("A")),
            ]),
        ),
        (
            s.b,
            listed(&[("S - v03", None), ("Chapters 10–12", Some("B"))]),
        ),
    ] {
        let (_card, works) = one_series(&conn, &Access::Every, 1, series, Some(library))
            .expect("reads the series")
            .unwrap_or_else(|| panic!("S is in library {library}"));
        assert_eq!(
            titled_and_addressed(&conn, &works),
            want,
            "library {library}'s page: its volumes, then its own entry"
        );
    }
}

/// A visible series must not match a volume title from outside the listing.
#[test]
fn a_volume_title_matches_its_series_only_where_the_volume_is_visible() {
    let s = chapters_in_two_libraries();
    let conn = s.library.conn();
    conn.execute(
        "UPDATE work SET title = '五等分の花嫁' WHERE volume = 1",
        [],
    )
    .expect("gives A's first volume a distinct title");
    let b_only = Access::Only {
        roots: vec![s.b_root],
        libraries: vec![s.b],
    };
    let series = the_series(&conn);

    let hits = |access: &Access, library, query| {
        search(&conn, access, 1, query, library)
            .expect("searches")
            .series
            .into_iter()
            .map(|card| card.id)
            .collect::<Vec<_>>()
    };
    let results = ["花嫁", "分の花嫁", "分・の　花 嫁"].map(|query| {
        (
            hits(&Access::Every, None, query),
            hits(&Access::Every, Some(s.a), query),
            hits(&Access::Every, Some(s.b), query),
            hits(&b_only, None, query),
        )
    });
    let expected = || (vec![series], vec![series], vec![], vec![]);
    assert_eq!(
        results,
        [expected(), expected(), expected()],
        "LIKE, FTS and normalized: (all, library A, library B, an account with only B)"
    );
    assert_eq!(hits(&b_only, None, "S - v03"), [series]);
}

#[test]
fn an_author_matches_its_series_only_where_the_author_is_visible() {
    let s = chapters_in_two_libraries();
    let conn = s.library.conn();
    let series = the_series(&conn);
    conn.execute(
        "UPDATE scan_entry SET author = 'L. Élodie' WHERE rel_path = 'S/S - v02.cbz'",
        [],
    )
    .expect("credits an author only on A's second volume");
    let b_only = Access::Only {
        roots: vec![s.b_root],
        libraries: vec![s.b],
    };
    for (access, library, want) in [
        (&Access::Every, None, Some(series)),
        (&Access::Every, Some(s.a), Some(series)),
        (&Access::Every, Some(s.b), None),
        (&b_only, None, None),
    ] {
        let hits = search(&conn, access, 1, "lelodie", library).expect("searches");
        assert_eq!(
            hits.series.iter().map(|card| card.id).collect::<Vec<_>>(),
            want.into_iter().collect::<Vec<_>>(),
            "{access:?}, library {library:?}"
        );
    }
}

#[test]
fn an_author_in_a_hidden_edition_cannot_match_a_visible_standalone_work() {
    let (library, en, raw, _en, _raw) = two_root_library();
    let conn = library.conn();
    conn.execute_batch(
        "UPDATE work SET series_id = NULL;
         INSERT INTO library (id, name) VALUES (80, 'Raw');",
    )
    .expect("unfiles and creates another library");
    conn.execute(
        "UPDATE library_root SET library_id = 80 WHERE root_id = ?",
        [raw],
    )
    .expect("moves the raw edition outside the English library");
    conn.execute(
        "UPDATE scan_entry SET author = 'ガラス・の森' WHERE root_id = ?",
        [en],
    )
    .expect("credits only the English edition");
    for (access, library, want) in [
        (Access::roots(vec![en]), None, 1),
        (Access::roots(vec![raw]), None, 0),
        (Access::Every, Some(70), 1),
        (Access::Every, Some(80), 0),
    ] {
        let hits = search(&conn, &access, 1, "ｶﾞﾗｽ の森", library).expect("searches");
        assert_eq!(hits.unfiled.len(), want, "{access:?}, library {library:?}");
    }
}

/// O837's ruling of 2026-12-10: a directory linked to A and B files its
/// chapters under one entry for both, so A's page, B's page and a grant of
/// either list it whole, titled by that directory's chapters alone, beside
/// the library's own entry where it holds chapters elsewhere.
#[test]
fn a_shared_directorys_entry_is_listed_whole_on_each_sharing_librarys_page() {
    for a_elsewhere in [false, true] {
        let d = crate::tests::tempdir("browse-shared-d");
        let f = crate::tests::tempdir("browse-shared-f");
        let e = crate::tests::tempdir("browse-shared-e");
        for (dir, name) in [
            (&d, "S - c001.cbz"),
            (&d, "S - c002.cbz"),
            (&f, "S - c010.cbz"),
            (&e, "S - c020.cbz"),
        ] {
            write_archive(&dir.path().join("S").join(name), 2);
        }
        let library = Library::open_in_memory().expect("in-memory");
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (id, name) VALUES (70, 'A'), (80, 'B')",
            [],
        )
        .expect("two libraries, numbered apart from their directories");
        scan::add_root_checked_in(&conn, d.path(), scan::InLibrary::Named("A"))
            .expect("adds d to A");
        scan::add_root_checked_in(&conn, d.path(), scan::InLibrary::Named("B"))
            .expect("links d to B");
        scan::add_root_checked_in(&conn, f.path(), scan::InLibrary::Named("B"))
            .expect("adds f to B");
        if a_elsewhere {
            scan::add_root_checked_in(&conn, e.path(), scan::InLibrary::Named("A"))
                .expect("adds e to A");
        }
        let roots = scan::roots(&conn).expect("reads the roots");
        for root in &roots {
            scan::scan_root(&conn, root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        let series = the_series(&conn);
        let seen = |access: &Access, library: Option<i64>| {
            let (_card, works) = one_series(&conn, access, 1, series, library)
                .expect("reads the series")
                .expect("S is listed");
            titled_and_addressed(&conn, &works)
        };
        let granted = |library: i64| Access::Only {
            roots: crate::reach::of_libraries(&roots, &[library]),
            libraries: vec![library],
        };
        let shared = ("Chapters 1–2", Some("A+B"));
        let mut on_a = Vec::new();
        if a_elsewhere {
            on_a.push(("Chapter 20", Some("A")));
        }
        on_a.push(shared);
        let on_b = [shared, ("Chapter 10", Some("B"))];

        assert_eq!(
            (
                seen(&Access::Every, Some(70)),
                seen(&granted(70), None),
                seen(&Access::Every, Some(80)),
                seen(&granted(80), None),
            ),
            (listed(&on_a), listed(&on_a), listed(&on_b), listed(&on_b)),
            "A holds a chapter elsewhere: {a_elsewhere}: A's page and grant, then B's page \
             and grant, each listing d's entry whole beside the library's own"
        );
    }
}

/// O837's ruling of 2026-12-10 through a nested library: B's directory nested
/// in A's is reached by both, so its chapters form one entry that A's page,
/// B's page and a grant of either list whole, titled by that directory's
/// chapters alone, beside the library's own entry where it holds chapters
/// elsewhere.
#[test]
fn a_nested_directorys_entry_is_listed_whole_on_the_outer_and_nested_librarys_pages() {
    for b_elsewhere in [false, true] {
        let a = crate::tests::tempdir("browse-nested-a");
        let e = crate::tests::tempdir("browse-nested-e");
        for path in [
            a.path().join("S").join("S - c001.cbz"),
            a.path().join("n").join("S").join("S - c002.cbz"),
            e.path().join("S").join("S - c020.cbz"),
        ] {
            write_archive(&path, 2);
        }
        let library = Library::open_in_memory().expect("in-memory");
        let conn = library.conn();
        conn.execute(
            "INSERT INTO library (id, name) VALUES (70, 'A'), (80, 'B')",
            [],
        )
        .expect("two libraries, numbered apart from their directories");
        scan::add_root_checked_in(&conn, a.path(), scan::InLibrary::Named("A"))
            .expect("adds a to A");
        scan::add_root_checked_in(&conn, &a.path().join("n"), scan::InLibrary::Named("B"))
            .expect("adds a/n to B");
        if b_elsewhere {
            scan::add_root_checked_in(&conn, e.path(), scan::InLibrary::Named("B"))
                .expect("adds e to B");
        }
        let roots = scan::roots(&conn).expect("reads the roots");
        for root in &roots {
            scan::scan_root(&conn, root).expect("scans");
        }
        derive::derive(&conn).expect("derives");
        let series = the_series(&conn);
        let seen = |access: &Access, library: Option<i64>| {
            let (_card, works) = one_series(&conn, access, 1, series, library)
                .expect("reads the series")
                .expect("S is listed");
            titled_and_addressed(&conn, &works)
        };
        let granted = |library: i64| Access::Only {
            roots: crate::reach::of_libraries(&roots, &[library]),
            libraries: vec![library],
        };
        let nested = ("Chapter 2", Some("A+B"));
        let on_a = [("Chapter 1", Some("A")), nested];
        let mut on_b = vec![nested];
        if b_elsewhere {
            on_b.push(("Chapter 20", Some("B")));
        }

        assert_eq!(
            (
                seen(&Access::Every, Some(70)),
                seen(&granted(70), None),
                seen(&Access::Every, Some(80)),
                seen(&granted(80), None),
            ),
            (listed(&on_a), listed(&on_a), listed(&on_b), listed(&on_b)),
            "B holds a chapter outside A: {b_elsewhere}: A's page and grant, then B's page \
             and grant, each listing a/n's entry whole beside the library's own"
        );
    }
}

/// Both entries list after every volume, oldest row first, and neither is the
/// cover while a volume can be, though both hold lower ids than every volume.
#[test]
fn two_entries_list_after_every_volume_and_neither_is_the_cover() {
    let s = chapters_in_two_libraries();
    let conn = s.library.conn();
    let series = the_series(&conn);
    let entries = entry_ids(&conn);
    let &[first, second] = entries.as_slice() else {
        panic!("the fixture holds one entry in each library: {entries:?}");
    };
    let [v1, v2, v3] = volumes_after(&conn, second);

    let (_card, works) = one_series(&conn, &Access::Every, 1, series, None)
        .expect("reads the series")
        .expect("the series is listed");

    assert_eq!(
        card_ids(&works),
        [v1, v2, v3, first, second],
        "volumes 1 to 3, then both entries"
    );
    assert_grid_covers(&conn, &Access::Every, &[(series, Some((v1, "raw")))]);
}

/// Write a minimal EPUB 3 archive with optional raster cover image and `dc:creator`.
fn write_test_epub(
    path: &std::path::Path,
    title: &str,
    author: Option<&str>,
    cover_href: Option<&str>,
    paragraphs: &[&str],
) {
    use std::fmt::Write as _;
    use std::io::Write as _;

    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("creates epub parent dir");
    }
    let creator = author
        .map(|a| format!("<dc:creator>{a}</dc:creator>"))
        .unwrap_or_default();
    let cover_item = cover_href
        .map(|href| {
            format!(
                r#"<item id="cov" href="{href}" media-type="image/jpeg" properties="cover-image"/>"#
            )
        })
        .unwrap_or_default();
    let opf = format!(
        r#"<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>{title}</dc:title>
    {creator}
  </metadata>
  <manifest>
    {cover_item}
    <item id="ch1" href="xhtml/ch1.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine><itemref idref="ch1"/></spine>
</package>"#
    );
    let container = r#"<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>"#;
    let body = paragraphs.iter().fold(String::new(), |mut acc, p| {
        let _ = write!(acc, "<p>{p}</p>");
        acc
    });
    let ch1 = format!(r#"<html xmlns="http://www.w3.org/1999/xhtml"><body>{body}</body></html>"#);

    let options =
        zip::write::SimpleFileOptions::default().last_modified_time(zip::DateTime::default());
    let mut zip = zip::ZipWriter::new(std::fs::File::create(path).expect("creates epub"));
    let mut put = |name: &str, bytes: &[u8]| {
        zip.start_file(name, options).expect("starts epub entry");
        zip.write_all(bytes).expect("writes epub entry");
    };
    put("mimetype", b"application/epub+zip");
    put("META-INF/container.xml", container.as_bytes());
    put("OEBPS/content.opf", opf.as_bytes());
    if let Some(href) = cover_href {
        put(
            &format!("OEBPS/{href}"),
            format!("cover:{title}:{href}").as_bytes(),
        );
    }
    put("OEBPS/xhtml/ch1.xhtml", ch1.as_bytes());
    zip.finish().expect("finishes epub");
}

#[test]
fn coverless_epub_omits_cover_and_exposes_author() {
    let dir = crate::tests::tempdir("browse-coverless-epub");
    let coverless_path = dir.path().join("Coverless Story.epub");
    let covered_path = dir.path().join("Covered Story.epub");
    let prerecount_path = dir.path().join("Prerecount Story.epub");
    let comic_path = dir.path().join("Comic Story.cbz");
    write_test_epub(
        &coverless_path,
        "Coverless Story",
        Some("Marcel Proust"),
        None,
        &["One.", "Two."],
    );
    write_test_epub(
        &covered_path,
        "Covered Story",
        Some("Marcel Proust"),
        Some("images/cover.jpg"),
        &["One.", "Two."],
    );
    write_test_epub(
        &prerecount_path,
        "Prerecount Story",
        Some("Old Author"),
        None,
        &["One.", "Two."],
    );
    write_archive(&comic_path, 2);

    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adds root");
    scan::scan_root(&conn, &root).expect("scans");
    derive::derive(&conn).expect("derives");

    // Simulate pre-recount EPUB (counted_by = NULL, cover_entry = NULL) between
    // Migration 046 and the first post-migration scan completing.
    conn.execute(
        "UPDATE scan_entry SET counted_by = NULL, cover_entry = NULL, author = NULL
          WHERE root_id = ?1 AND rel_path = 'Prerecount Story.epub'",
        [root.id],
    )
    .expect("clears recount fields");

    // Add an imported non-EPUB comic work (root_id = NULL) with no scan_entry.
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (999, 'imp-ck', 'imported-comic', 'Imported Comic', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (999, 999, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (999, 999, 0, '/imported/comic.cbz', 'imp-sha', 10, NULL);",
    )
    .expect("seeds imported work");

    let unfiled_list = unfiled(&conn, &Access::Every, 1, None).expect("lists unfiled");
    let by_title = |title: &str| {
        unfiled_list
            .iter()
            .find(|w| w.title == title)
            .unwrap_or_else(|| panic!("missing unfiled work {title}"))
            .clone()
    };

    let coverless = by_title("Coverless Story");
    assert!(coverless.editions[0].book);
    assert_eq!(coverless.editions[0].page_zero_sha256, None);
    assert_eq!(coverless.editions[0].page_zero_path, None);
    assert_eq!(
        coverless.editions[0].author.as_deref(),
        Some("Marcel Proust")
    );
    assert_eq!(coverless.author.as_deref(), Some("Marcel Proust"));

    // Verify `work`, `search`, and `home` also populate `WorkCard.author`.
    let detail = work(&conn, &Access::Every, 1, &coverless.slug)
        .expect("reads work")
        .expect("work exists");
    assert_eq!(detail.card.author.as_deref(), Some("Marcel Proust"));
    assert_eq!(detail.card.editions[0].page_zero_sha256, None);
    let hits = search(&conn, &Access::Every, 1, "Coverless", None).expect("searches");
    assert_eq!(hits.unfiled[0].author.as_deref(), Some("Marcel Proust"));
    let home_cards = home(&conn, &Access::Every, 1, None).expect("reads home");
    let home_coverless = home_cards
        .added
        .iter()
        .find(|w| w.id == coverless.id)
        .expect("in home.added");
    assert_eq!(home_coverless.author.as_deref(), Some("Marcel Proust"));

    let covered = by_title("Covered Story");
    assert!(covered.editions[0].page_zero_sha256.is_some());
    assert!(covered.editions[0].page_zero_path.is_some());
    assert_eq!(covered.editions[0].author.as_deref(), Some("Marcel Proust"));
    assert_eq!(covered.author.as_deref(), Some("Marcel Proust"));

    let prerecount = by_title("Prerecount Story");
    assert!(
        prerecount.editions[0].page_zero_sha256.is_some(),
        "pre-recount EPUB keeps cover during zero-flash upgrade window"
    );
    assert!(prerecount.editions[0].page_zero_path.is_some());

    let comic = by_title("Comic Story");
    assert!(comic.editions[0].page_zero_sha256.is_some());
    assert_eq!(comic.editions[0].author, None);
    assert_eq!(comic.author, None);

    let imported = by_title("Imported Comic");
    assert_eq!(
        imported.editions[0].page_zero_sha256.as_deref(),
        Some("imp-sha")
    );
    assert_eq!(imported.editions[0].author, None);
    assert_eq!(imported.author, None);

    // WorkCard.author uses `opens` edition's author, falling back to first edition with author.
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1000, 'multi-ck', 'multi-ed', 'Multi Edition', 'ltr', 'cbz');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1001, 1000, 'cbz', 'cbz'),
                (1002, 1000, 'en', 'en'),
                (1003, 1000, 'fr', 'fr');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1001, 1001, 0, '/multi/a.cbz', 'sha-cbz', 10, NULL),
                (1002, 1002, 0, '/multi/en.epub', 'sha-en', 10, NULL),
                (1003, 1003, 0, '/multi/fr.epub', 'sha-fr', 10, NULL);",
    )
    .expect("seeds multi-edition work");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (50, '/multi');
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry, author)
         VALUES (50, 'a.cbz', 'file', 'zip', 10, 0, NULL, NULL, NULL),
                (50, 'en.epub', 'file', 'epub-reflow', 10, 0, 'epub-reflow:v1', NULL, 'EN Author'),
                (50, 'fr.epub', 'file', 'epub-reflow', 10, 0, 'epub-reflow:v1', NULL, 'FR Author');
         UPDATE member SET root_id = 50 WHERE id IN (1001, 1002, 1003);",
    )
    .expect("attaches multi-edition scan entries");
    // Hub `cbz` has no author -> falls back to first edition with author (`en`).
    let multi = work(&conn, &Access::Every, 1, "multi-ed")
        .expect("reads multi")
        .expect("multi exists");
    assert_eq!(multi.card.opens, "cbz");
    assert_eq!(multi.card.author.as_deref(), Some("EN Author"));
    // Progress on `fr` changes `opens` to `fr` -> picks `fr`'s author.
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, 1000, 'fr', 1, '2026-12-14 10:00:00')",
        [],
    )
    .expect("saves progress on fr");
    let multi_fr = work(&conn, &Access::Every, 1, "multi-ed")
        .expect("reads multi")
        .expect("multi exists");
    assert_eq!(multi_fr.card.opens, "fr");
    assert_eq!(multi_fr.card.author.as_deref(), Some("FR Author"));

    // Grant leak & visibility: a merged edition whose hidden first member is a
    // coverless EPUB and whose visible second member is a covered EPUB resolves
    // page 0 and author strictly from the caller's visible members.
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (51, '/secret'), (52, '/public');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1001, 'merged-ck', 'merged-ed', 'Merged Edition', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1004, 1001, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1004, 1004, 0, '/secret/part1.epub', 'sha-secret', 10, 51),
                (1005, 1004, 1, '/public/part2.epub', 'sha-public', 10, 52);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry, author)
         VALUES (51, 'part1.epub', 'file', 'epub-reflow', 10, 0, 'epub-reflow:v1', NULL, 'Secret Author'),
                (52, 'part2.epub', 'file', 'epub-reflow', 10, 0, 'epub-reflow:v1', 'OEBPS/c.jpg', 'Public Author');",
    )
    .expect("seeds merged grant test");
    let public_only = Access::roots(vec![52]);
    let merged_public = work(&conn, &public_only, 1, "merged-ed")
        .expect("reads merged under public grant")
        .expect("visible");
    assert_eq!(
        merged_public.card.editions[0].page_zero_sha256.as_deref(),
        Some("sha-public")
    );
    assert_eq!(merged_public.card.author.as_deref(), Some("Public Author"));
}

#[test]
fn series_cover_prefers_covered_volume_and_all_coverless_keeps_author() {
    let dir_mixed = crate::tests::tempdir("browse-series-mixed");
    let series_mixed = dir_mixed.path().join("Mixed Series");
    write_test_epub(
        &series_mixed.join("Mixed Series - v01.epub"),
        "Mixed Series",
        Some("Author One"),
        None,
        &["Vol 1."],
    );
    write_test_epub(
        &series_mixed.join("Mixed Series - v02.epub"),
        "Mixed Series",
        Some("Author Two"),
        Some("images/cover.jpg"),
        &["Vol 2."],
    );

    let dir_all = crate::tests::tempdir("browse-series-all-coverless");
    let series_all = dir_all.path().join("Proust Series");
    write_test_epub(
        &series_all.join("Proust Series - v01.epub"),
        "Proust Series",
        Some("Marcel Proust"),
        None,
        &["Vol 1."],
    );
    write_test_epub(
        &series_all.join("Proust Series - v02.epub"),
        "Proust Series",
        Some("Other Author"),
        None,
        &["Vol 2."],
    );

    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    let r1 = scan::add_root(&conn, dir_mixed.path()).expect("adds mixed root");
    let r2 = scan::add_root(&conn, dir_all.path()).expect("adds all-coverless root");
    scan::scan_root(&conn, &r1).expect("scans r1");
    scan::scan_root(&conn, &r2).expect("scans r2");
    derive::derive(&conn).expect("derives");

    let mixed_id: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'Mixed Series'",
            [],
            |r| r.get(0),
        )
        .expect("mixed series id");
    let all_id: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'Proust Series'",
            [],
            |r| r.get(0),
        )
        .expect("all-coverless series id");
    let work_id_of = |series_id: i64, vol: f64| -> i64 {
        conn.query_row(
            "SELECT id FROM work WHERE series_id = ?1 AND volume = ?2",
            rusqlite::params![series_id, vol],
            |r| r.get(0),
        )
        .expect("work id")
    };
    let (mixed_v1, mixed_v2) = (work_id_of(mixed_id, 1.0), work_id_of(mixed_id, 2.0));
    let all_v1 = work_id_of(all_id, 1.0);

    let grid = series(&conn, &Access::Every, 1, None).expect("lists series");
    let card_for = |id: i64| {
        grid.iter()
            .find(|c| c.id == id)
            .unwrap_or_else(|| panic!("missing series {id}"))
            .clone()
    };

    // Mixed series: Vol 1 is coverless, Vol 2 is covered -> picks Vol 2.
    let mixed_card = card_for(mixed_id);
    let mixed_cover = mixed_card.cover.as_ref().expect("mixed cover target");
    assert_eq!(mixed_cover.work_id, mixed_v2);
    assert!(mixed_cover.page_zero_sha256.is_some());
    assert_eq!(mixed_card.author.as_deref(), Some("Author Two"));
    assert_eq!(
        mixed_card.cover,
        cover_work(&conn, &Access::Every, mixed_id).expect("cover_work")
    );

    // All-coverless series: picks Vol 1 as cover edition, clears page_zero, keeps author.
    let all_card = card_for(all_id);
    let all_cover = all_card.cover.as_ref().expect("all-coverless target");
    assert_eq!(all_cover.work_id, all_v1);
    assert_eq!(all_cover.page_zero_sha256, None);
    assert_eq!(all_cover.page_zero_path, None);
    assert_eq!(all_card.author.as_deref(), Some("Marcel Proust"));
    assert_eq!(
        all_card.cover,
        cover_work(&conn, &Access::Every, all_id).expect("cover_work")
    );

    // Also verify `one_series` and `search` return identical `SeriesCard` cover and author.
    let (one_all, _) = one_series(&conn, &Access::Every, 1, all_id, None)
        .expect("one_series")
        .expect("exists");
    assert_eq!(one_all, all_card);
    let hits = search(&conn, &Access::Every, 1, "Proust", None).expect("search");
    assert_eq!(hits.series[0], all_card);

    // Explicit `cover_work_id` pinning Vol 1 overrides covered-volume preference.
    hand_set_cover(&conn, mixed_id, mixed_v1);
    let pinned_card = one_series(&conn, &Access::Every, 1, mixed_id, None)
        .expect("one_series")
        .expect("exists")
        .0;
    let pinned_cover = pinned_card.cover.as_ref().expect("pinned target");
    assert_eq!(pinned_cover.work_id, mixed_v1);
    assert_eq!(pinned_cover.page_zero_sha256, None);
    assert_eq!(pinned_cover.page_zero_path, None);
    assert_eq!(pinned_card.author.as_deref(), Some("Author One"));
    assert_eq!(
        pinned_card.cover,
        cover_work(&conn, &Access::Every, mixed_id).expect("cover_work")
    );

    // Series with Vol 1 covered and Vol 2 coverless keeps Vol 1.
    let dir_v1_covered = crate::tests::tempdir("browse-series-v1-covered");
    let series_v1_cov = dir_v1_covered.path().join("V1 Covered");
    write_test_epub(
        &series_v1_cov.join("V1 Covered - v01.epub"),
        "V1 Covered",
        Some("First Author"),
        Some("images/cover.jpg"),
        &["Vol 1."],
    );
    write_test_epub(
        &series_v1_cov.join("V1 Covered - v02.epub"),
        "V1 Covered",
        Some("Second Author"),
        None,
        &["Vol 2."],
    );
    let r3 = scan::add_root(&conn, dir_v1_covered.path()).expect("adds v1-covered root");
    scan::scan_root(&conn, &r3).expect("scans r3");
    derive::derive(&conn).expect("derives");
    let v1_cov_series_id: i64 = conn
        .query_row(
            "SELECT id FROM series WHERE sort_title = 'V1 Covered'",
            [],
            |r| r.get(0),
        )
        .expect("v1 covered series id");
    let v1_cov_v1 = work_id_of(v1_cov_series_id, 1.0);
    let (v1_cov_card, _) = one_series(&conn, &Access::Every, 1, v1_cov_series_id, None)
        .expect("one_series")
        .expect("exists");
    let v1_cov_target = v1_cov_card.cover.as_ref().expect("v1 covered target");
    assert_eq!(v1_cov_target.work_id, v1_cov_v1);
    assert!(v1_cov_target.page_zero_sha256.is_some());
    assert_eq!(v1_cov_card.author.as_deref(), Some("First Author"));

    // Verify restricted `Access::Only` parameter binding on `series`, `one_series`, and `cover_work`.
    let r2_only = Access::roots(vec![r2.id]);
    let restricted_grid = series(&conn, &r2_only, 1, None).expect("restricted series");
    assert_eq!(restricted_grid, vec![all_card.clone()]);
    assert_eq!(
        cover_work(&conn, &r2_only, all_id).expect("restricted cover_work"),
        all_card.cover
    );
    let (restricted_one, _) = one_series(&conn, &Access::roots(vec![r1.id]), 1, mixed_id, None)
        .expect("restricted one_series")
        .expect("mixed exists");
    assert_eq!(restricted_one, pinned_card);
}

#[test]
fn coverless_book_keys_returns_only_recounted_coverless_editions() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'k1', 'w1', 'Work 1', 'ltr', 'coverless'),
                (2, 'k2', 'w2', 'Work 2', 'ltr', 'other');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'coverless', 'coverless'),
                (2, 1, 'covered', 'covered'),
                (3, 1, 'pre_recount', 'pre_recount'),
                (4, 1, 'comic', 'comic'),
                (5, 1, 'imported', 'imported'),
                (6, 2, 'other', 'other');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/coverless.epub', 's1', 10, 1),
                (2, 2, 0, '/library/covered.epub', 's2', 10, 1),
                (3, 3, 0, '/library/pre.epub', 's3', 10, 1),
                (4, 4, 0, '/library/comic.cbz', 's4', 10, 1),
                (5, 5, 0, '/imported/imp.epub', 's5', 10, NULL),
                (6, 6, 0, '/library/other.epub', 's6', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry)
         VALUES (1, 'coverless.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'covered.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', 'OEBPS/cover.jpg'),
                (1, 'pre.epub', 'file', 'epub-reflow', 100, 0, NULL, NULL),
                (1, 'comic.cbz', 'file', 'zip', 100, 0, NULL, NULL),
                (1, 'other.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL);",
    )
    .expect("seeding");

    assert_eq!(
        coverless_book_keys(&conn, 1).expect("reads coverless keys"),
        HashSet::from(["coverless".to_string()])
    );
    assert_eq!(
        coverless_book_keys(&conn, 2).expect("reads work 2"),
        HashSet::from(["other".to_string()])
    );
    assert_eq!(
        coverless_book_keys(&conn, 999).expect("reads unknown work"),
        HashSet::new()
    );
}

#[test]
fn leading_zero_page_member_is_skipped_when_resolving_coverless() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Zero Page Test');
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
         VALUES (1, 1, 'ck-1', 'work-1', 'Work 1', 'ltr', 'raw'),
                (2, 1, 'ck-2', 'work-2', 'Work 2', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'raw', 'raw'),
                (2, 2, 'raw', 'raw');
         -- Work 1: leading 0-page covered EPUB followed by paged coverless EPUB.
         -- Work 2: leading 0-page coverless EPUB followed by paged covered EPUB.
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/w1_empty.epub', 'sha-w1-0', 0, 1),
                (2, 1, 1, '/library/w1_coverless.epub', 'sha-w1-1', 10, 1),
                (3, 2, 0, '/library/w2_empty.epub', 'sha-w2-0', 0, 1),
                (4, 2, 1, '/library/w2_covered.epub', 'sha-w2-1', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry)
         VALUES (1, 'w1_empty.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', 'OEBPS/c.jpg'),
                (1, 'w1_coverless.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'w2_empty.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'w2_covered.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', 'OEBPS/c.jpg');",
    )
    .expect("seeding");

    // `cover_edition` must skip Work 1's 0-page covered member (its page 0 is coverless)
    // and pick Work 2 whose first paged member is covered.
    let target = cover_work(&conn, &Access::Every, 1)
        .expect("cover_work")
        .expect("series has cover");
    assert_eq!(target.work_id, 2);
    assert_eq!(target.page_zero_sha256.as_deref(), Some("sha-w2-1"));

    // `editions_by_work` / `work` must skip Work 2's leading 0-page coverless member
    // and preserve `page_zero_sha256` from Work 2's first paged member.
    let w2 = work(&conn, &Access::Every, 1, "work-2")
        .expect("reads work 2")
        .expect("work 2 exists");
    assert_eq!(
        w2.card.editions[0].page_zero_sha256.as_deref(),
        Some("sha-w2-1")
    );
    let w1 = work(&conn, &Access::Every, 1, "work-1")
        .expect("reads work 1")
        .expect("work 1 exists");
    assert_eq!(w1.card.editions[0].page_zero_sha256, None);

    assert_eq!(
        coverless_book_keys(&conn, 1).expect("work 1 keys"),
        HashSet::from(["raw".to_string()])
    );
    assert_eq!(
        coverless_book_keys(&conn, 2).expect("work 2 keys"),
        HashSet::new()
    );
}

fn sha(fill: char) -> String {
    std::iter::repeat_n(fill, 64).collect()
}

fn count_statements<T>(f: impl FnOnce() -> T) -> (usize, T) {
    STATEMENTS.with(|c| c.set(0));
    let out = f();
    (STATEMENTS.with(std::cell::Cell::get), out)
}

#[test]
fn custom_cover_fields_populate_across_browse_queries_without_extra_statements() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Alpha Shelf');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'Alpha Shelf', 'romaji', 1);
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub)
         VALUES (1, 1, 'ck-1', 'alpha-v1', 'Alpha Vol 1', 'ltr', 'en'),
                (2, NULL, 'ck-2', 'solo-alpha', 'Alpha Solo', 'ltr', 'raw'),
                (3, NULL, 'ck-3', 'done-alpha', 'Alpha Done', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'en', 'English'),
                (2, 1, 'raw', 'Raw'),
                (3, 2, 'raw', 'Raw'),
                (4, 3, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/a1-en.cbz', 'msha-1', 10, 1),
                (2, 2, 0, '/library/a1-raw.cbz', 'msha-2', 10, 1),
                (3, 3, 0, '/library/solo.cbz', 'msha-3', 10, 1),
                (4, 4, 0, '/library/done.cbz', 'msha-4', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'done.cbz', 'file', 'zip', 100, 0);
         INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, 2, 'raw', 3, '2026-12-14 10:00:00');",
    )
    .expect("seeding");
    comic_position(&conn, 3, "raw", 9, "2026-12-14 09:00:00");

    let baseline = (
        count_statements(|| series(&conn, &Access::Every, 1, None).expect("series")).0,
        count_statements(|| one_series(&conn, &Access::Every, 1, 1, None).expect("one_series")).0,
        count_statements(|| cover_work(&conn, &Access::Every, 1).expect("cover_work")).0,
        count_statements(|| unfiled(&conn, &Access::Every, 1, None).expect("unfiled")).0,
        count_statements(|| work(&conn, &Access::Every, 1, "alpha-v1").expect("work")).0,
        count_statements(|| search(&conn, &Access::Every, 1, "Alpha", None).expect("search")).0,
        count_statements(|| home(&conn, &Access::Every, 1, None).expect("home")).0,
    );

    let s_sha = sha('a');
    let w1_sha = sha('b');
    let e1_en_sha = sha('c');
    let w2_sha = sha('d');
    let e2_sha = sha('e');
    let w3_sha = sha('f');
    crate::custom_cover::set_series_cover(&conn, 1, Some(&s_sha)).expect("sets series cover");
    crate::custom_cover::set_work_cover(&conn, "alpha-v1", Some(&w1_sha)).expect("sets w1 cover");
    crate::custom_cover::set_edition_cover(&conn, "alpha-v1", "en", Some(&e1_en_sha))
        .expect("sets e1 cover");
    crate::custom_cover::set_work_cover(&conn, "solo-alpha", Some(&w2_sha)).expect("sets w2 cover");
    crate::custom_cover::set_edition_cover(&conn, "solo-alpha", "raw", Some(&e2_sha))
        .expect("sets e2 cover");
    crate::custom_cover::set_work_cover(&conn, "done-alpha", Some(&w3_sha)).expect("sets w3 cover");

    let (c_series, series_list) =
        count_statements(|| series(&conn, &Access::Every, 1, None).expect("series"));
    let (c_one, one) =
        count_statements(|| one_series(&conn, &Access::Every, 1, 1, None).expect("one_series"));
    let (c_cover, target) =
        count_statements(|| cover_work(&conn, &Access::Every, 1).expect("cover_work"));
    let (c_unfiled, unfiled_list) =
        count_statements(|| unfiled(&conn, &Access::Every, 1, None).expect("unfiled"));
    let (c_work, detail) =
        count_statements(|| work(&conn, &Access::Every, 1, "alpha-v1").expect("work"));
    let (c_search, found) =
        count_statements(|| search(&conn, &Access::Every, 1, "Alpha", None).expect("search"));
    let (c_home, home_lists) =
        count_statements(|| home(&conn, &Access::Every, 1, None).expect("home"));

    assert_eq!(
        (
            c_series, c_one, c_cover, c_unfiled, c_work, c_search, c_home
        ),
        baseline,
        "custom cover columns must not increase browse statement counts"
    );

    let sc = &series_list[0];
    assert_eq!(sc.custom_cover_sha256.as_deref(), Some(s_sha.as_str()));
    let ct = sc.cover.as_ref().expect("series has cover target");
    assert_eq!(ct.edition, "en");
    assert_eq!(
        ct.work_custom_cover_sha256.as_deref(),
        Some(w1_sha.as_str())
    );
    assert_eq!(
        ct.edition_custom_cover_sha256.as_deref(),
        Some(e1_en_sha.as_str())
    );
    assert_eq!(target.as_ref(), Some(ct));

    let (one_card, one_works) = one.expect("series exists");
    assert_eq!(one_card, *sc);
    assert_eq!(
        one_works[0].custom_cover_sha256.as_deref(),
        Some(w1_sha.as_str())
    );
    assert_eq!(
        one_works[0].editions[0].custom_cover_sha256.as_deref(),
        Some(e1_en_sha.as_str())
    );
    assert_eq!(one_works[0].editions[1].custom_cover_sha256, None);

    let solo = unfiled_list
        .iter()
        .find(|w| w.slug == "solo-alpha")
        .expect("solo in unfiled");
    assert_eq!(solo.custom_cover_sha256.as_deref(), Some(w2_sha.as_str()));
    assert_eq!(
        solo.editions[0].custom_cover_sha256.as_deref(),
        Some(e2_sha.as_str())
    );

    let detail = detail.expect("work exists");
    assert_eq!(
        detail.card.custom_cover_sha256.as_deref(),
        Some(w1_sha.as_str())
    );
    assert_eq!(
        detail.card.editions[0].custom_cover_sha256.as_deref(),
        Some(e1_en_sha.as_str())
    );
    assert_eq!(detail.card.editions[1].custom_cover_sha256, None);

    assert_eq!(found.series, series_list);
    assert_eq!(found.unfiled, unfiled_list);

    let home_cont = home_lists
        .continuing
        .iter()
        .find(|w| w.slug == "solo-alpha")
        .expect("solo in continuing");
    assert_eq!(home_cont, solo);
    let home_read = home_lists
        .read
        .iter()
        .find(|w| w.slug == "done-alpha")
        .expect("done in read");
    assert_eq!(
        home_read.custom_cover_sha256.as_deref(),
        Some(w3_sha.as_str())
    );
    let home_added = home_lists
        .added
        .iter()
        .find(|w| w.slug == "alpha-v1")
        .expect("v1 in added");
    assert_eq!(home_added, &one_works[0]);
}

#[test]
fn cover_edition_prefers_custom_covered_coverless_epub_and_honors_cover_work_id() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Novel Series');
         INSERT INTO work (id, series_id, volume, content_key, slug, title, reading, hub)
         VALUES (1, 1, 1.0, 'ck-1', 'novel-v1', 'Novel v01', 'ltr', 'raw'),
                (2, 1, 2.0, 'ck-2', 'novel-v2', 'Novel v02', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'raw', 'raw'),
                (2, 2, 'raw', 'raw'),
                (3, 2, 'alt', 'alt');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/v1.epub', 'sha-v1', 10, 1),
                (2, 2, 0, '/library/v2.epub', 'sha-v2', 10, 1),
                (3, 3, 0, '/library/v2-alt.epub', 'sha-v2-alt', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry)
         VALUES (1, 'v1.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'v2.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'v2-alt.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL);",
    )
    .expect("seeding");

    // Both coverless initially -> lowest volume (Vol 1) wins.
    let initial = cover_work(&conn, &Access::Every, 1)
        .expect("cover_work")
        .expect("exists");
    assert_eq!(initial.work_id, 1);
    assert_eq!(initial.page_zero_sha256, None);

    // Work custom cover on Vol 2 beats coverless Vol 1, without fabricating page_zero_sha256.
    let w2_sha = sha('1');
    crate::custom_cover::set_work_cover(&conn, "novel-v2", Some(&w2_sha)).expect("sets w2");
    let by_work = cover_work(&conn, &Access::Every, 1)
        .expect("cover_work")
        .expect("exists");
    assert_eq!(by_work.work_id, 2);
    assert_eq!(by_work.edition, "alt");
    assert_eq!(by_work.page_zero_sha256, None);
    assert_eq!(
        by_work.work_custom_cover_sha256.as_deref(),
        Some(w2_sha.as_str())
    );
    assert_eq!(by_work.edition_custom_cover_sha256, None);

    // Edition custom cover on Vol 2 `raw` beats coverless `alt` and coverless Vol 1.
    crate::custom_cover::set_work_cover(&conn, "novel-v2", None).expect("clears w2");
    let e2_sha = sha('2');
    crate::custom_cover::set_edition_cover(&conn, "novel-v2", "raw", Some(&e2_sha))
        .expect("sets e2");
    let by_edition = cover_work(&conn, &Access::Every, 1)
        .expect("cover_work")
        .expect("exists");
    assert_eq!(by_edition.work_id, 2);
    assert_eq!(by_edition.edition, "raw");
    assert_eq!(by_edition.page_zero_sha256, None);
    assert_eq!(by_edition.work_custom_cover_sha256, None);
    assert_eq!(
        by_edition.edition_custom_cover_sha256.as_deref(),
        Some(e2_sha.as_str())
    );
    assert_eq!(
        series(&conn, &Access::Every, 1, None).expect("series")[0].cover,
        Some(by_edition)
    );

    // Explicit `series.cover_work_id` on Vol 1 overrides covered/custom-covered Vol 2 and Vol 3.
    conn.execute_batch(
        "INSERT INTO work (id, series_id, volume, content_key, slug, title, reading, hub)
         VALUES (3, 1, 3.0, 'ck-3', 'novel-v3', 'Novel v03', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES (4, 3, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (4, 4, 0, '/library/v3.epub', 'sha-v3', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry)
         VALUES (1, 'v3.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', 'OEBPS/cover.jpg');",
    )
    .expect("adds built-in covered vol 3");
    hand_set_cover(&conn, 1, 1);
    let pinned = cover_work(&conn, &Access::Every, 1)
        .expect("cover_work")
        .expect("exists");
    assert_eq!(pinned.work_id, 1);
    assert_eq!(pinned.page_zero_sha256, None);

    // Without `cover_work_id`, custom-covered Vol 1 ranks alongside built-in covered Vol 3,
    // so SERIES_ORDER picks Vol 1.
    conn.execute("UPDATE series SET cover_work_id = NULL WHERE id = 1", [])
        .expect("clears cover_work_id");
    crate::custom_cover::set_edition_cover(&conn, "novel-v2", "raw", None).expect("clears e2");
    let v1_sha = sha('3');
    crate::custom_cover::set_edition_cover(&conn, "novel-v1", "raw", Some(&v1_sha))
        .expect("sets v1");
    let tied_with_builtin = cover_work(&conn, &Access::Every, 1)
        .expect("cover_work")
        .expect("exists");
    assert_eq!(tied_with_builtin.work_id, 1);
    assert_eq!(
        tied_with_builtin.edition_custom_cover_sha256.as_deref(),
        Some(v1_sha.as_str())
    );

    // A hidden custom-covered edition cannot be chosen under a restricted grant.
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (2, '/secret');
         UPDATE member SET root_id = 2, path = '/secret/v1.epub' WHERE id = 1;
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry)
         VALUES (2, 'v1.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL);",
    )
    .expect("moves v1 to secret root");
    let root1_only = Access::roots(vec![1]);
    let visible = cover_work(&conn, &root1_only, 1)
        .expect("restricted cover_work")
        .expect("series still visible via vol 2/3");
    assert_eq!(visible.work_id, 3);
}

#[test]
fn coverless_book_keys_excludes_custom_covered_editions_until_cleared() {
    let conn = Connection::open_in_memory().expect("in-memory database");
    crate::schema::migrate(&conn).expect("migrating");
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (1, 'ck-1', 'book-1', 'Book One', 'ltr', 'ed-a');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'ed-a', 'Edition A'),
                (2, 1, 'ed-b', 'Edition B'),
                (3, 1, 'ed-cov', 'Covered');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/a.epub', 'sha-a', 10, 1),
                (2, 2, 0, '/library/b.epub', 'sha-b', 10, 1),
                (3, 3, 0, '/library/cov.epub', 'sha-cov', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, counted_by, cover_entry)
         VALUES (1, 'a.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'b.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', NULL),
                (1, 'cov.epub', 'file', 'epub-reflow', 100, 0, 'epub-reflow:v1', 'OEBPS/c.jpg');",
    )
    .expect("seeding");

    assert_eq!(
        coverless_book_keys(&conn, 1).expect("initial coverless"),
        HashSet::from(["ed-a".to_string(), "ed-b".to_string()])
    );
    assert_eq!(
        book_keys(&conn, 1).expect("books"),
        HashSet::from(["ed-a".to_string(), "ed-b".to_string(), "ed-cov".to_string()])
    );

    let ed_sha = sha('4');
    crate::custom_cover::set_edition_cover(&conn, "book-1", "ed-a", Some(&ed_sha))
        .expect("sets ed-a cover");
    assert_eq!(
        coverless_book_keys(&conn, 1).expect("ed-a excluded"),
        HashSet::from(["ed-b".to_string()])
    );

    // Built-in page_zero stays None on coverless EPUB even when custom cover is set.
    let detail = work(&conn, &Access::Every, 1, "book-1")
        .expect("reads work")
        .expect("exists");
    assert_eq!(detail.card.editions[0].page_zero_sha256, None);
    assert_eq!(detail.card.editions[0].page_zero_path, None);
    assert_eq!(
        detail.card.editions[0].custom_cover_sha256.as_deref(),
        Some(ed_sha.as_str())
    );

    let work_sha = sha('5');
    crate::custom_cover::set_work_cover(&conn, "book-1", Some(&work_sha)).expect("sets work cover");
    assert_eq!(
        coverless_book_keys(&conn, 1).expect("work cover excludes all editions"),
        HashSet::new()
    );
    assert_eq!(
        book_keys(&conn, 1).expect("books remain books"),
        HashSet::from(["ed-a".to_string(), "ed-b".to_string(), "ed-cov".to_string()])
    );

    crate::custom_cover::set_work_cover(&conn, "book-1", None).expect("clears work cover");
    assert_eq!(
        coverless_book_keys(&conn, 1).expect("ed-b returns"),
        HashSet::from(["ed-b".to_string()])
    );

    crate::custom_cover::set_edition_cover(&conn, "book-1", "ed-a", None)
        .expect("clears ed-a cover");
    assert_eq!(
        coverless_book_keys(&conn, 1).expect("both return"),
        HashSet::from(["ed-a".to_string(), "ed-b".to_string()])
    );
}

#[test]
fn custom_cover_lookups_enforce_access_grants_and_edition_cascade() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/public'), (2, '/secret');
         INSERT INTO series (id, sort_title)
         VALUES (1, 'Shared Series'),
                (2, 'Secret Series'),
                (3, 'Missing Series');
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub, missing_since)
         VALUES (1, 1, 'ck-1', 'w-shared', 'Shared Work', 'ltr', 'pub', NULL),
                (2, 2, 'ck-2', 'w-secret', 'Secret Work', 'ltr', 'sec', NULL),
                (3, 3, 'ck-3', 'w-missing', 'Missing Work', 'ltr', 'pub', '2026-12-01 00:00:00');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'pub', 'Public'),
                (2, 1, 'sec', 'Secret'),
                (3, 2, 'sec', 'Secret'),
                (4, 3, 'pub', 'Public');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/public/w1.cbz', 'm1', 5, 1),
                (2, 2, 0, '/secret/w1.cbz', 'm2', 5, 2),
                (3, 3, 0, '/secret/w2.cbz', 'm3', 5, 2),
                (4, 4, 0, '/public/w3.cbz', 'm4', 5, 1);",
    )
    .expect("seeding");

    let s1_sha = sha('a');
    let s2_sha = sha('b');
    let s3_sha = sha('c');
    let w1_sha = sha('d');
    let w2_sha = sha('e');
    let w3_sha = sha('f');
    let e1_pub_sha = sha('1');
    let e1_sec_sha = sha('2');

    crate::custom_cover::set_series_cover(&conn, 1, Some(&s1_sha)).expect("s1");
    crate::custom_cover::set_series_cover(&conn, 2, Some(&s2_sha)).expect("s2");
    crate::custom_cover::set_series_cover(&conn, 3, Some(&s3_sha)).expect("s3");
    crate::custom_cover::set_work_cover(&conn, "w-shared", Some(&w1_sha)).expect("w1");
    crate::custom_cover::set_work_cover(&conn, "w-secret", Some(&w2_sha)).expect("w2");
    crate::custom_cover::set_work_cover(&conn, "w-missing", Some(&w3_sha)).expect("w3");
    crate::custom_cover::set_edition_cover(&conn, "w-shared", "pub", Some(&e1_pub_sha))
        .expect("e1 pub");
    crate::custom_cover::set_edition_cover(&conn, "w-shared", "sec", Some(&e1_sec_sha))
        .expect("e1 sec");

    let pub_only = Access::roots(vec![1]);
    let empty_grant = Access::Only {
        roots: Vec::new(),
        libraries: Vec::new(),
    };

    // Series lookup: Every sees present series, omits all-missing and nonexistent; grant hides Series 2.
    assert_eq!(
        series_custom_cover(&conn, &Access::Every, 1).expect("every s1"),
        Some(Some(s1_sha.clone()))
    );
    assert_eq!(
        series_custom_cover(&conn, &Access::Every, 2).expect("every s2"),
        Some(Some(s2_sha))
    );
    assert_eq!(
        series_custom_cover(&conn, &Access::Every, 3).expect("every s3"),
        None
    );
    assert_eq!(
        series_custom_cover(&conn, &Access::Every, 9999).expect("every missing id"),
        None
    );
    assert_eq!(
        series_custom_cover(&conn, &pub_only, 1).expect("pub s1"),
        Some(Some(s1_sha))
    );
    assert_eq!(
        series_custom_cover(&conn, &pub_only, 2).expect("pub hides s2"),
        None
    );
    assert_eq!(
        series_custom_cover(&conn, &empty_grant, 1).expect("empty hides s1"),
        None
    );

    // Work lookup: visible works return their digest (including O91 missing work); hidden/unknown -> None.
    assert_eq!(
        work_custom_cover(&conn, &Access::Every, "w-shared").expect("every w1"),
        Some(Some(w1_sha.clone()))
    );
    assert_eq!(
        work_custom_cover(&conn, &Access::Every, "w-missing").expect("every w3"),
        Some(Some(w3_sha))
    );
    assert_eq!(
        work_custom_cover(&conn, &pub_only, "w-shared").expect("pub w1"),
        Some(Some(w1_sha.clone()))
    );
    assert_eq!(
        work_custom_cover(&conn, &pub_only, "w-secret").expect("pub hides w2"),
        None
    );
    assert_eq!(
        work_custom_cover(&conn, &empty_grant, "w-shared").expect("empty hides w1"),
        None
    );
    assert_eq!(
        work_custom_cover(&conn, &Access::Every, "no-such-work").expect("unknown work"),
        None
    );

    // Edition lookup: edition digest overrides work digest, hidden edition returns None,
    // clearing edition digest cascades to work digest, clearing work digest yields Some(None).
    assert_eq!(
        edition_custom_cover(&conn, &pub_only, "w-shared", "pub").expect("pub e1 pub"),
        Some(Some(e1_pub_sha))
    );
    assert_eq!(
        edition_custom_cover(&conn, &pub_only, "w-shared", "sec").expect("pub hides e1 sec"),
        None
    );
    assert_eq!(
        edition_custom_cover(&conn, &Access::Every, "w-shared", "sec").expect("every e1 sec"),
        Some(Some(e1_sec_sha))
    );
    assert_eq!(
        edition_custom_cover(&conn, &empty_grant, "w-shared", "pub").expect("empty hides e1 pub"),
        None
    );
    assert_eq!(
        edition_custom_cover(&conn, &Access::Every, "w-shared", "no-such-ed").expect("unknown ed"),
        None
    );

    crate::custom_cover::set_edition_cover(&conn, "w-shared", "pub", None).expect("clears e1 pub");
    assert_eq!(
        edition_custom_cover(&conn, &pub_only, "w-shared", "pub").expect("cascades to work"),
        Some(Some(w1_sha))
    );

    crate::custom_cover::set_work_cover(&conn, "w-shared", None).expect("clears w1");
    assert_eq!(
        work_custom_cover(&conn, &pub_only, "w-shared").expect("cleared w1"),
        Some(None)
    );
    assert_eq!(
        edition_custom_cover(&conn, &pub_only, "w-shared", "pub").expect("cleared cascade"),
        Some(None)
    );
    assert_eq!(
        series_custom_cover(&conn, &pub_only, 1).expect("series cover untouched"),
        Some(Some(sha('a')))
    );
    crate::custom_cover::set_series_cover(&conn, 1, None).expect("clears s1");
    assert_eq!(
        series_custom_cover(&conn, &pub_only, 1).expect("cleared s1"),
        Some(None)
    );
}

#[test]
fn visible_series_and_standalone_helpers_respect_grants_missing_and_filing() {
    let library = Library::open_in_memory().expect("in-memory library");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (10, '/lib-a'), (20, '/lib-b');
         INSERT INTO series (id, sort_title)
         VALUES (11, 'Visible Series'),
                (12, 'Missing Series'),
                (13, 'Other Root Series');
         INSERT INTO work (id, series_id, content_key, slug, title, reading, hub, missing_since)
         VALUES (101, 11, 'ck-101', 'series-visible', 'Series Visible', 'rtl', 'raw', NULL),
                (102, 12, 'ck-102', 'series-missing', 'Series Missing', 'rtl', 'raw', 1000),
                (103, 13, 'ck-103', 'series-other', 'Series Other', 'rtl', 'raw', NULL),
                (201, NULL, 'ck-201', 'solo-alpha', 'Solo Alpha', 'rtl', 'raw', NULL),
                (202, NULL, 'ck-202', 'solo-missing', 'Solo Missing', 'rtl', 'raw', 1000),
                (203, NULL, 'ck-203', 'solo-other', 'Solo Other', 'rtl', 'raw', NULL);
         INSERT INTO edition (id, work_id, key, label)
         VALUES (101, 101, 'raw', 'raw'),
                (102, 102, 'raw', 'raw'),
                (103, 103, 'raw', 'raw'),
                (201, 201, 'raw', 'raw'),
                (202, 202, 'raw', 'raw'),
                (203, 203, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (101, 101, 0, '/lib-a/s1.cbz', 'sha-101', 10, 10),
                (102, 102, 0, '/lib-a/s2.cbz', 'sha-102', 10, 10),
                (103, 103, 0, '/lib-b/s3.cbz', 'sha-103', 10, 20),
                (201, 201, 0, '/lib-a/w1.cbz', 'sha-201', 10, 10),
                (202, 202, 0, '/lib-a/w2.cbz', 'sha-202', 10, 10),
                (203, 203, 0, '/lib-b/w3.cbz', 'sha-203', 10, 20);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, sha256)
         VALUES (10, 's1.cbz', 'file', 'zip', 100, 0, 'sha-101'),
                (10, 's2.cbz', 'file', 'zip', 100, 0, 'sha-102'),
                (20, 's3.cbz', 'file', 'zip', 100, 0, 'sha-103'),
                (10, 'w1.cbz', 'file', 'zip', 100, 0, 'sha-201'),
                (10, 'w2.cbz', 'file', 'zip', 100, 0, 'sha-202'),
                (20, 'w3.cbz', 'file', 'zip', 100, 0, 'sha-203');",
    )
    .expect("seeding");

    let root_a = Access::roots(vec![10]);
    let root_b = Access::roots(vec![20]);

    // Series visibility: nonmissing work under a granted root only.
    assert!(visible_series_exists(&conn, &Access::Every, 11).expect("series 11 every"));
    assert!(visible_series_exists(&conn, &root_a, 11).expect("series 11 root A"));
    assert!(!visible_series_exists(&conn, &root_b, 11).expect("series 11 root B"));
    assert!(!visible_series_exists(&conn, &Access::Every, 12).expect("missing series 12"));
    assert!(visible_series_exists(&conn, &root_b, 13).expect("series 13 root B"));
    assert!(!visible_series_exists(&conn, &root_a, 13).expect("series 13 root A"));
    assert!(!visible_series_exists(&conn, &Access::Every, 999).expect("unknown series"));

    // Standalone lookup by slug: visible, nonmissing, and outside any series.
    assert_eq!(
        visible_standalone_by_slug(&conn, &Access::Every, "solo-alpha").expect("solo every"),
        Some(201)
    );
    assert_eq!(
        visible_standalone_by_slug(&conn, &root_a, "solo-alpha").expect("solo root A"),
        Some(201)
    );
    assert_eq!(
        visible_standalone_by_slug(&conn, &root_b, "solo-alpha").expect("solo root B"),
        None
    );
    assert_eq!(
        visible_standalone_by_slug(&conn, &Access::Every, "solo-missing").expect("solo missing"),
        None
    );
    assert_eq!(
        visible_standalone_by_slug(&conn, &Access::Every, "series-visible").expect("series work"),
        None
    );
    assert_eq!(
        visible_standalone_by_slug(&conn, &root_b, "solo-other").expect("solo other root B"),
        Some(203)
    );
    assert_eq!(
        visible_standalone_by_slug(&conn, &Access::Every, "no-such-slug").expect("unknown slug"),
        None
    );

    // Standalone slug lookup by work ID: mirrors slug-to-ID visibility rules.
    assert_eq!(
        visible_standalone_slug(&conn, &Access::Every, 201).expect("slug every"),
        Some("solo-alpha".to_string())
    );
    assert_eq!(
        visible_standalone_slug(&conn, &root_a, 201).expect("slug root A"),
        Some("solo-alpha".to_string())
    );
    assert_eq!(
        visible_standalone_slug(&conn, &root_b, 201).expect("slug root B"),
        None
    );
    assert_eq!(
        visible_standalone_slug(&conn, &Access::Every, 202).expect("slug missing"),
        None
    );
    assert_eq!(
        visible_standalone_slug(&conn, &Access::Every, 101).expect("slug of series work"),
        None
    );
    assert_eq!(
        visible_standalone_slug(&conn, &root_b, 203).expect("slug other root B"),
        Some("solo-other".to_string())
    );
    assert_eq!(
        visible_standalone_slug(&conn, &Access::Every, 999).expect("slug unknown"),
        None
    );
}

#[test]
fn work_and_series_cards_report_finished_across_all_browse_views() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Horizon');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'Horizon', 'romaji', 1);
         INSERT INTO work (id, series_id, content_key, slug, title, volume, reading, hub)
         VALUES (1, 1, 'ck-1', 'horizon-v1', 'Horizon Vol 1', 1.0, 'ltr', 'raw'),
                (2, 1, 'ck-2', 'horizon-v2', 'Horizon Vol 2', 2.0, 'ltr', 'raw'),
                (3, 1, 'ck-3', 'horizon-v3', 'Horizon Vol 3', 3.0, 'ltr', 'raw'),
                (4, NULL, 'ck-4', 'horizon-solo-new', 'Horizon Solo New', NULL, 'ltr', 'raw'),
                (5, NULL, 'ck-5', 'horizon-solo-done', 'Horizon Solo Done', NULL, 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'raw', 'Raw'),
                (2, 2, 'raw', 'Raw'),
                (3, 3, 'raw', 'Raw'),
                (4, 4, 'raw', 'Raw'),
                (5, 5, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/h1.cbz', 'sha-1', 10, 1),
                (2, 2, 0, '/library/h2.cbz', 'sha-2', 10, 1),
                (3, 3, 0, '/library/h3.cbz', 'sha-3', 10, 1),
                (4, 4, 0, '/library/h4.cbz', 'sha-4', 10, 1),
                (5, 5, 0, '/library/h5.cbz', 'sha-5', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'h1.cbz', 'file', 'zip', 100, 0),
                (1, 'h2.cbz', 'file', 'zip', 100, 0),
                (1, 'h3.cbz', 'file', 'zip', 100, 0),
                (1, 'h4.cbz', 'file', 'zip', 100, 0),
                (1, 'h5.cbz', 'file', 'zip', 100, 0);
         INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, 2, 'raw', 4, '2026-12-17 09:00:00');",
    )
    .expect("seeding");
    comic_position(&conn, 3, "raw", 9, "2026-12-17 10:00:00");
    comic_position(&conn, 5, "raw", 9, "2026-12-17 11:00:00");

    let all_series = series(&conn, &Access::Every, 1, None).expect("series");
    assert_eq!(all_series.len(), 1);
    assert_eq!(all_series[0].works, 3);
    assert_eq!(all_series[0].unread, 1);
    assert_eq!(all_series[0].finished, 1);

    let (card, works) = one_series(&conn, &Access::Every, 1, 1, None)
        .expect("one_series")
        .expect("visible");
    assert_eq!(card.works, 3);
    assert_eq!(card.unread, 1);
    assert_eq!(card.finished, 1);
    assert_eq!(
        works
            .iter()
            .map(|w| (w.id, w.unread, w.finished))
            .collect::<Vec<_>>(),
        vec![(1, true, false), (2, false, false), (3, false, true)]
    );

    for (slug, want_unread, want_finished) in [
        ("horizon-v1", true, false),
        ("horizon-v2", false, false),
        ("horizon-v3", false, true),
        ("horizon-solo-new", true, false),
        ("horizon-solo-done", false, true),
    ] {
        let detail = work(&conn, &Access::Every, 1, slug)
            .expect("work")
            .expect("visible");
        assert_eq!(detail.card.unread, want_unread, "{slug} unread");
        assert_eq!(detail.card.finished, want_finished, "{slug} finished");
    }

    let solos = unfiled(&conn, &Access::Every, 1, None).expect("unfiled");
    assert_eq!(
        solos
            .iter()
            .map(|w| (w.slug.as_str(), w.unread, w.finished))
            .collect::<Vec<_>>(),
        vec![
            ("horizon-solo-done", false, true),
            ("horizon-solo-new", true, false),
        ]
    );

    let hits = search(&conn, &Access::Every, 1, "Horizon", None).expect("search");
    assert_eq!(hits.series.len(), 1);
    assert_eq!(hits.series[0].unread, 1);
    assert_eq!(hits.series[0].finished, 1);
    assert_eq!(
        hits.unfiled
            .iter()
            .map(|w| (w.slug.as_str(), w.unread, w.finished))
            .collect::<Vec<_>>(),
        vec![
            ("horizon-solo-done", false, true),
            ("horizon-solo-new", true, false),
        ]
    );

    let home_lists = home(&conn, &Access::Every, 1, None).expect("home");
    assert!(
        home_lists.read.iter().all(|w| !w.unread && w.finished),
        "every card in home.read is finished"
    );
    assert!(
        home_lists.continuing.iter().all(|w| !w.finished),
        "no card in home.continuing is finished"
    );
    let added_by_id: HashMap<i64, (bool, bool)> = home_lists
        .added
        .iter()
        .map(|w| (w.id, (w.unread, w.finished)))
        .collect();
    assert_eq!(added_by_id[&1], (true, false));
    assert_eq!(added_by_id[&2], (false, false));
    assert_eq!(added_by_id[&3], (false, true));
    assert_eq!(added_by_id[&4], (true, false));
    assert_eq!(added_by_id[&5], (false, true));
}

#[test]
fn multi_edition_newest_position_decides_finished_on_work_and_series_cards() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Dual');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'Dual', 'romaji', 1);
         INSERT INTO work (id, series_id, content_key, slug, title, volume, reading, hub)
         VALUES (1, 1, 'ck-1', 'dual-v1', 'Dual Vol 1', 1.0, 'ltr', 'en');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'en', 'English'),
                (2, 1, 'raw', 'Raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/library/dual-en.cbz', 'sha-en', 10, 1),
                (2, 2, 0, '/library/dual-raw.cbz', 'sha-raw', 10, 1);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime)
         VALUES (1, 'dual-en.cbz', 'file', 'zip', 100, 0),
                (1, 'dual-raw.cbz', 'file', 'zip', 100, 0);",
    )
    .expect("seeding");

    // Older finished `en` superseded by newer mid-read `raw` must NOT be finished.
    comic_position(&conn, 1, "en", 9, "2026-12-17 09:00:00");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot, updated)
         VALUES (1, 1, 'raw', 3, '2026-12-17 10:00:00')",
        [],
    )
    .expect("inserts newer mid-read raw");

    assert_eq!(
        series(&conn, &Access::Every, 1, None).expect("series")[0].finished,
        0
    );
    let (card, works) = one_series(&conn, &Access::Every, 1, 1, None)
        .expect("one_series")
        .expect("visible");
    assert_eq!(card.finished, 0);
    assert_eq!(card.unread, 0);
    assert_eq!(works[0].opens, "raw");
    assert!(!works[0].unread);
    assert!(!works[0].finished);
    assert!(
        !work(&conn, &Access::Every, 1, "dual-v1")
            .expect("work")
            .expect("visible")
            .card
            .finished
    );
    assert_eq!(
        search(&conn, &Access::Every, 1, "Dual", None)
            .expect("search")
            .series[0]
            .finished,
        0
    );
    let home_mid = home(&conn, &Access::Every, 1, None).expect("home");
    assert!(home_mid.read.is_empty());
    assert_eq!(home_mid.continuing.len(), 1);
    assert!(!home_mid.continuing[0].finished);

    // Newer finished `en` superseding older mid-read `raw` MUST be finished.
    comic_position(&conn, 1, "en", 9, "2026-12-17 11:00:00");

    assert_eq!(
        series(&conn, &Access::Every, 1, None).expect("series")[0].finished,
        1
    );
    let (card, works) = one_series(&conn, &Access::Every, 1, 1, None)
        .expect("one_series")
        .expect("visible");
    assert_eq!(card.finished, 1);
    assert_eq!(card.unread, 0);
    assert_eq!(works[0].opens, "en");
    assert!(!works[0].unread);
    assert!(works[0].finished);
    assert!(
        work(&conn, &Access::Every, 1, "dual-v1")
            .expect("work")
            .expect("visible")
            .card
            .finished
    );
    assert_eq!(
        search(&conn, &Access::Every, 1, "Dual", None)
            .expect("search")
            .series[0]
            .finished,
        1
    );
    let home_done = home(&conn, &Access::Every, 1, None).expect("home");
    assert_eq!(home_done.read.len(), 1);
    assert!(home_done.read[0].finished);
}

#[test]
fn narrowed_grant_and_library_scope_keep_series_and_work_finished_accurate() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (1, 'Lib A'), (2, 'Lib B');
         INSERT INTO root (id, path) VALUES (10, '/lib-a'), (20, '/lib-b');
         INSERT INTO library_root (library_id, root_id) VALUES (1, 10), (2, 20);
         INSERT INTO series (id, sort_title) VALUES (1, 'Scoped');
         INSERT INTO series_title (series_id, title, kind, is_primary)
         VALUES (1, 'Scoped', 'romaji', 1);
         INSERT INTO work (id, series_id, content_key, slug, title, volume, reading, hub, missing_since)
         VALUES (1, 1, 'ck-1', 'scoped-v1', 'Scoped Vol 1', 1.0, 'ltr', 'en', NULL),
                (2, 1, 'ck-2', 'scoped-v2', 'Scoped Vol 2', 2.0, 'ltr', 'raw', NULL),
                (3, 1, 'ck-3', 'scoped-v3', 'Scoped Vol 3', 3.0, 'ltr', 'en', NULL),
                (4, 1, 'ck-4', 'scoped-v4', 'Scoped Vol 4', 4.0, 'ltr', 'en', '2026-12-01 00:00:00');
         INSERT INTO edition (id, work_id, key, label)
         VALUES (1, 1, 'en', 'English'),
                (2, 2, 'raw', 'Raw'),
                (3, 3, 'en', 'English'),
                (4, 3, 'raw', 'Raw'),
                (5, 4, 'en', 'English');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id)
         VALUES (1, 1, 0, '/lib-a/s1.cbz', 'sha-1', 10, 10),
                (2, 2, 0, '/lib-b/s2.cbz', 'sha-2', 10, 20),
                (3, 3, 0, '/lib-a/s3-en.cbz', 'sha-3-en', 10, 10),
                (4, 4, 0, '/lib-b/s3-raw.cbz', 'sha-3-raw', 10, 20),
                (5, 5, 0, '/lib-a/s4.cbz', 'sha-4', 10, 10);
         INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, sha256)
         VALUES (10, 's1.cbz', 'file', 'zip', 100, 0, 'sha-1'),
                (20, 's2.cbz', 'file', 'zip', 100, 0, 'sha-2'),
                (10, 's3-en.cbz', 'file', 'zip', 100, 0, 'sha-3-en'),
                (20, 's3-raw.cbz', 'file', 'zip', 100, 0, 'sha-3-raw'),
                (10, 's4.cbz', 'file', 'zip', 100, 0, 'sha-4');",
    )
    .expect("seeding");
    // Vol 2 (Lib B), Vol 3's `raw` (Lib B), and missing Vol 4 (Lib A) are finished.
    comic_position(&conn, 2, "raw", 9, "2026-12-17 09:00:00");
    comic_position(&conn, 3, "raw", 9, "2026-12-17 10:00:00");
    comic_position(&conn, 4, "en", 9, "2026-12-17 11:00:00");

    // Full grant, all libraries: Vol 1 unstarted, Vol 2 + Vol 3 finished; missing Vol 4 excluded.
    let every_all = series(&conn, &Access::Every, 1, None).expect("series");
    assert_eq!(every_all[0].works, 3);
    assert_eq!(every_all[0].unread, 1);
    assert_eq!(every_all[0].finished, 2);

    // Full grant narrowed to Lib A: Vol 1 and Vol 3 are visible (Vol 2 excluded).
    // Vol 3 is finished under the full account grant via `raw`, so finished == 1.
    let every_a = series(&conn, &Access::Every, 1, Some(1)).expect("series lib A");
    assert_eq!(every_a[0].works, 2);
    assert_eq!(every_a[0].unread, 1);
    assert_eq!(every_a[0].finished, 1);
    let (one_a_card, one_a_works) = one_series(&conn, &Access::Every, 1, 1, Some(1))
        .expect("one_series lib A")
        .expect("visible");
    assert_eq!(one_a_card.works, 2);
    assert_eq!(one_a_card.finished, 1);
    assert_eq!(
        one_a_works
            .iter()
            .map(|w| (w.id, w.unread, w.finished))
            .collect::<Vec<_>>(),
        vec![(1, true, false), (3, false, true)]
    );

    // Restricted account grant to Lib A only: Vol 2 is hidden AND Vol 3's finished
    // `raw` edition is outside the account grant, so finished == 0.
    let only_a = Access::Only {
        roots: vec![10],
        libraries: vec![1],
    };
    let restricted_grid = series(&conn, &only_a, 1, None).expect("restricted series");
    assert_eq!(restricted_grid[0].works, 2);
    assert_eq!(restricted_grid[0].unread, 1);
    assert_eq!(restricted_grid[0].finished, 0);
    let (restricted_card, restricted_works) = one_series(&conn, &only_a, 1, 1, None)
        .expect("restricted one_series")
        .expect("visible");
    assert_eq!(restricted_card.works, 2);
    assert_eq!(restricted_card.finished, 0);
    assert_eq!(
        restricted_works
            .iter()
            .map(|w| (w.id, w.unread, w.finished))
            .collect::<Vec<_>>(),
        vec![(1, true, false), (3, false, false)]
    );
    assert!(
        !work(&conn, &only_a, 1, "scoped-v3")
            .expect("work")
            .expect("visible")
            .card
            .finished
    );
}

#[test]
fn listing_a_series_with_finished_works_is_o85_statement_invariant() {
    let (small_lib, _sen, _sraw) = library_with_volumes(2);
    let (large_lib, _len, _lraw) = library_with_volumes(6);
    for library in [&small_lib, &large_lib] {
        let conn = library.conn();
        let ids: Vec<i64> = conn
            .prepare("SELECT id FROM work ORDER BY id")
            .expect("prep")
            .query_map([], |row| row.get(0))
            .expect("query")
            .collect::<rusqlite::Result<_>>()
            .expect("collect");
        for id in ids {
            comic_position(&conn, id, "en", 1, "2026-12-17 10:00:00");
        }
    }

    let (small_one, small_works) = statements_listing_series(&small_lib);
    let (large_one, large_works) = statements_listing_series(&large_lib);
    assert_eq!(small_works, 2);
    assert_eq!(large_works, 6);
    assert_eq!(
        small_one, large_one,
        "one_series with finished works must not scale statement count with works"
    );

    let (small_grid, small_cards) =
        count_statements(|| series(&small_lib.conn(), &Access::Every, 1, None).expect("series"));
    let (large_grid, large_cards) =
        count_statements(|| series(&large_lib.conn(), &Access::Every, 1, None).expect("series"));
    assert_eq!(small_cards[0].finished, 2);
    assert_eq!(large_cards[0].finished, 6);
    assert_eq!(
        small_grid, large_grid,
        "series grid with finished works must not scale statement count with works"
    );
}

#[test]
fn work_card_cleared_tracks_unread_without_extra_statements() {
    let (library, ..) = two_root_library();
    let conn = library.conn();
    let work_row: (i64, String) = conn
        .query_row("SELECT id, slug FROM work", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("one work");
    let (work_id, slug) = work_row;

    let (before_stmts, before) =
        count_statements(|| work(&conn, &Access::Every, 1, &slug).expect("work"));
    assert_eq!(before.expect("visible").card.cleared, None);

    let prepared = crate::marks::prepare(
        &conn,
        1,
        None,
        &crate::marks::Selection {
            works: vec![work_id],
            series: vec![],
        },
        crate::marks::Action::Unread,
    )
    .expect("prepare unread");
    let clear_id = crate::marks::apply(
        &conn,
        library.progress_order(),
        crate::state::Arrival::next(),
        &prepared,
        |_| unreachable!(),
    )
    .expect("apply unread")
    .expect("unread clear id");

    let (after_stmts, after) =
        count_statements(|| work(&conn, &Access::Every, 1, &slug).expect("work"));
    assert_eq!(after_stmts, before_stmts, "cleared adds no SQL statement");
    assert_eq!(
        after.expect("visible").card.cleared.as_deref(),
        Some(clear_id.as_str())
    );

    crate::state::put_progress(
        &conn,
        work_id,
        1,
        &crate::Progress {
            edition: "en".into(),
            slot: 1,
        },
    )
    .expect("save after clear");
    let reread = work(&conn, &Access::Every, 1, &slug)
        .expect("work")
        .expect("visible");
    assert_eq!(
        reread.card.cleared.as_deref(),
        Some(clear_id.as_str()),
        "progress write preserves WorkCard.cleared"
    );
    assert!(!reread.card.unread);
}

/// The group the group tests plant, numbered apart from libraries 70 and 80
/// and from the directories, so a group id read as either finds nothing.
const GROUP: i64 = 5;

/// The raw directory moved to library 80, `Raw`, by hand and not derived
/// again: the one work keeps its `en` edition under 70 and its `raw` one
/// under 80, so a narrowing to either library lists one edition of it.
///
/// A move updates the link, so 70 keeps the English directory's link and
/// `library_emptied_by_move`'s condition does not hold: 70 stands.
fn raw_in_library_80(conn: &Connection, raw: i64) {
    conn.execute("INSERT INTO library (id, name) VALUES (80, 'Raw')", [])
        .expect("a library for the raw directory");
    conn.execute(
        "UPDATE library_root SET library_id = 80 WHERE root_id = ?1",
        [raw],
    )
    .expect("moves the raw directory to it");
}

/// `owner`'s arrangement: group [`GROUP`] holding `libraries`, alone.
fn plant_group(conn: &Connection, owner: i64, libraries: &[i64]) {
    crate::test_support::plant_arrangement(
        conn,
        owner,
        &serde_json::json!({
            "revision": 1,
            "items": [{"kind": "group", "id": GROUP, "name": "Grouped", "libraries": libraries}],
        }),
    );
}

/// The editions of each series card `scope` lists, in grid order.
fn editions_in(conn: &Connection, access: &Access, scope: Scope) -> Vec<i64> {
    series(conn, access, 1, scope)
        .expect("lists series")
        .iter()
        .map(|card| card.editions)
        .collect()
}

/// **A group lists what its libraries list together**, as one access: the
/// series whose editions are split between 70 and 80 is one card with both,
/// as the unnarrowed grid draws it, where 70 alone counts one.
#[test]
fn a_group_narrows_to_the_union_of_its_libraries() {
    let (library, en, raw, _en, _raw) = two_root_library();
    let conn = library.conn();
    raw_in_library_80(&conn, raw);
    plant_group(&conn, 1, &[70, 80]);

    let scope = group_scope(&conn, &Access::Every, 1, GROUP)
        .expect("reads the group")
        .expect("the group has a scope");
    assert_eq!(scope.libraries, [70, 80]);
    assert_eq!(scope.dirs, [en, raw]);

    let group = Scope::Group {
        owner: 1,
        id: GROUP,
    };
    let whole = editions_in(&conn, &Access::Every, Scope::All);
    assert_eq!(whole, [2], "one series, an edition in each directory");
    assert_eq!(editions_in(&conn, &Access::Every, group), whole);
    assert_eq!(editions_in(&conn, &Access::Every, Scope::Library(70)), [1]);
}

/// **A group narrows only to the libraries the account was granted** (the
/// overlapping-libraries ruling: grants decide what an account opens, reach
/// which books). This grant reaches the raw directory, as a granted
/// library's directory holding another's would, but grants 70 alone: the
/// group's 80 adds nothing, and the card is 70's.
#[test]
fn a_group_narrows_only_to_its_granted_libraries() {
    let (library, en, raw, _en, _raw) = two_root_library();
    let conn = library.conn();
    raw_in_library_80(&conn, raw);
    plant_group(&conn, 1, &[70, 80]);
    let grant = Access::Only {
        roots: vec![en, raw],
        libraries: vec![70],
    };

    let scope = group_scope(&conn, &grant, 1, GROUP)
        .expect("reads the group")
        .expect("the group has a scope");
    assert_eq!(scope.libraries, [70]);
    assert_eq!(scope.dirs, [en]);

    assert_eq!(
        editions_in(&conn, &grant, Scope::All),
        [2],
        "the grant reaches both editions"
    );
    let group = Scope::Group {
        owner: 1,
        id: GROUP,
    };
    let only_70 = editions_in(&conn, &grant, Scope::Library(70));
    assert_eq!(only_70, [1]);
    assert_eq!(editions_in(&conn, &grant, group), only_70);
}

/// **Another account's group narrows to nothing**, as a group no one has
/// does (spec, "Anti-goals"): account 1 asking for group [`GROUP`], which
/// account 8 has and it does not, lists nothing, where account 8 asking for
/// its own lists the series.
#[test]
fn another_accounts_group_narrows_to_nothing() {
    let (library, ..) = two_root_library();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (8, 'other', '!', 'user')",
        [],
    )
    .expect("account 8");
    plant_group(&conn, 8, &[70]);
    let series_id: i64 = conn
        .query_row("SELECT id FROM series", [], |row| row.get(0))
        .expect("the one series");
    let mine = Scope::Group {
        owner: 1,
        id: GROUP,
    };
    let theirs = Scope::Group {
        owner: 8,
        id: GROUP,
    };

    assert_eq!(group_scope(&conn, &Access::Every, 1, GROUP), Ok(None));
    assert!(
        series(&conn, &Access::Every, 1, mine)
            .expect("lists")
            .is_empty()
    );
    assert_eq!(
        series(&conn, &Access::Every, 8, theirs)
            .expect("lists")
            .len(),
        1
    );
    assert!(
        one_series(&conn, &Access::Every, 1, series_id, mine)
            .expect("reads")
            .is_none()
    );
    assert!(
        one_series(&conn, &Access::Every, 8, series_id, theirs)
            .expect("reads")
            .is_some()
    );
    let hits = search(&conn, &Access::Every, 1, "Series", mine).expect("searches");
    assert!(hits.series.is_empty() && hits.unfiled.is_empty());
    let hits = search(&conn, &Access::Every, 8, "Series", theirs).expect("searches");
    assert_eq!(hits.series.len(), 1);

    conn.execute("UPDATE work SET series_id = NULL", [])
        .expect("unfiles the work, so there is one to list");
    assert!(
        unfiled(&conn, &Access::Every, 1, mine)
            .expect("lists")
            .is_empty()
    );
    assert_eq!(
        unfiled(&conn, &Access::Every, 8, theirs)
            .expect("lists")
            .len(),
        1
    );
}

/// **A group with nothing this account can list has no scope**, never one
/// with no directories, so "nothing to list" keeps one answer
/// ([`library_scope`]): an empty group, and a group of 80 read through a
/// grant of 70 alone.
#[test]
fn a_group_with_no_visible_library_narrows_to_nothing() {
    let (library, en, raw, _en, _raw) = two_root_library();
    let conn = library.conn();
    raw_in_library_80(&conn, raw);
    crate::test_support::plant_arrangement(
        &conn,
        1,
        &serde_json::json!({
            "revision": 1,
            "items": [
                {"kind": "group", "id": GROUP, "name": "Originals", "libraries": [80]},
                {"kind": "group", "id": 6, "name": "Empty", "libraries": []},
                {"kind": "library", "id": 70},
            ],
        }),
    );
    let grant = Access::Only {
        roots: vec![en],
        libraries: vec![70],
    };

    assert_eq!(group_scope(&conn, &Access::Every, 1, 6), Ok(None));
    assert_eq!(group_scope(&conn, &grant, 1, GROUP), Ok(None));
    assert!(
        group_scope(&conn, &Access::Every, 1, GROUP)
            .expect("reads the group")
            .is_some(),
        "the group of 80 has a scope for an account that sees 80"
    );
}

#[test]
fn one_series_orders_between_volume_extras_and_ranges_around_real_half_volumes() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Ordered Series');
         INSERT INTO work (
             id, series_id, volume, chapter_entry,
             between_volume, between_side, between_order, between_extra, between_end,
             content_key, slug, title, reading, hub
         ) VALUES
             (1, 1, NULL, 1, NULL, NULL, NULL, 0, NULL, 'ck-entry', 's-entry', 'Chapter entry', 'ltr', 'raw'),
             (2, 1, 2.0,  0, NULL, NULL, NULL, 0, NULL, 'ck-v2',    's-v2',    'Vol 2',         'ltr', 'raw'),
             (3, 1, 1.5,  0, NULL, NULL, NULL, 0, NULL, 'ck-v15',   's-v15',   'Vol 1.5',       'ltr', 'raw'),
             (4, 1, NULL, 0, 1.0,  1,    8.0,  0, 10.0, 'ck-ch8',   's-ch8',   'Chapters 8-10', 'ltr', 'raw'),
             (5, 1, NULL, 0, 1.0,  1,    7.5,  1, NULL, 'ck-e75',   's-e75',   'Extra 7.5',     'ltr', 'raw'),
             (6, 1, 1.0,  0, NULL, NULL, NULL, 0, NULL, 'ck-v1',    's-v1',    'Vol 1',         'ltr', 'raw'),
             (7, 1, NULL, 0, 1.0, -1,    0.1,  1, NULL, 'ck-e01',   's-e01',   'Extra 0.1',     'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES
             (1, 1, 'raw', 'raw'),
             (2, 2, 'raw', 'raw'),
             (3, 3, 'raw', 'raw'),
             (4, 4, 'raw', 'raw'),
             (5, 5, 'raw', 'raw'),
             (6, 6, 'raw', 'raw'),
             (7, 7, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
             (1, 1, 0, '/library/entry.cbz', 'sha-1', 2, 1),
             (2, 2, 0, '/library/v2.cbz',    'sha-2', 2, 1),
             (3, 3, 0, '/library/v15.cbz',   'sha-3', 2, 1),
             (4, 4, 0, '/library/ch8.cbz',   'sha-4', 2, 1),
             (5, 5, 0, '/library/e75.cbz',   'sha-5', 2, 1),
             (6, 6, 0, '/library/v1.cbz',    'sha-6', 2, 1),
             (7, 7, 0, '/library/e01.cbz',   'sha-7', 2, 1);",
    )
    .expect("seeding");

    let (_, works) = one_series(&conn, &Access::Every, 1, 1, None)
        .expect("one_series")
        .expect("series exists");
    let titles: Vec<&str> = works.iter().map(|w| w.title.as_str()).collect();
    assert_eq!(
        titles,
        [
            "Extra 0.1",
            "Vol 1",
            "Extra 7.5",
            "Chapters 8-10",
            "Vol 1.5",
            "Vol 2",
            "Chapter entry",
        ]
    );
}

#[test]
fn series_cover_never_picks_before_v1_or_between_volume_extra_while_volume_can() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/extras'), (2, '/volumes');
         INSERT INTO series (id, sort_title) VALUES (1, 'Cover Series');
         INSERT INTO work (
             id, series_id, volume, chapter_entry,
             between_volume, between_side, between_order, between_extra, between_end,
             content_key, slug, title, reading, hub
         ) VALUES
             (1, 1, NULL, 0, 1.0, -1, 0.1, 1, NULL, 'ck-e01', 'c-e01', 'Extra 0.1', 'ltr', 'raw'),
             (2, 1, NULL, 0, 1.0,  1, 7.5, 1, NULL, 'ck-e75', 'c-e75', 'Extra 7.5', 'ltr', 'raw'),
             (3, 1, 1.0,  0, NULL, NULL, NULL, 0, NULL, 'ck-v1', 'c-v1', 'Vol 1', 'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES
             (1, 1, 'raw', 'raw'),
             (2, 2, 'raw', 'raw'),
             (3, 3, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
             (1, 1, 0, '/extras/e01.cbz',  'sha-e01', 2, 1),
             (2, 2, 0, '/extras/e75.cbz',  'sha-e75', 2, 1),
             (3, 3, 0, '/volumes/v1.cbz',  'sha-v1',  2, 2);",
    )
    .expect("seeding");

    assert_grid_covers(&conn, &Access::Every, &[(1, Some((3, "raw")))]);
    assert_grid_covers(&conn, &Access::roots(vec![1]), &[(1, Some((1, "raw")))]);

    conn.execute(
        "UPDATE work SET missing_since = datetime('now') WHERE id = 3",
        [],
    )
    .expect("marks Vol 1 missing");
    assert_grid_covers(&conn, &Access::Every, &[(1, Some((1, "raw")))]);

    conn.execute("UPDATE work SET missing_since = NULL WHERE id = 3", [])
        .expect("restores Vol 1");
    hand_set_cover(&conn, 1, 1);
    assert_grid_covers(&conn, &Access::Every, &[(1, Some((1, "raw")))]);
}

#[test]
fn one_series_breaks_equal_between_order_ties_by_extra_then_end() {
    let library = Library::open_in_memory().expect("in-memory");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO root (id, path) VALUES (1, '/library');
         INSERT INTO series (id, sort_title) VALUES (1, 'Tie Series');
         INSERT INTO work (
             id, series_id, volume, chapter_entry,
             between_volume, between_side, between_order, between_extra, between_end,
             content_key, slug, title, reading, hub
         ) VALUES
             (1, 1, NULL, 0, 1.0, 1, 8.0, 1, NULL, 'ck-extra', 't-extra', 'Extra 8',        'ltr', 'raw'),
             (2, 1, NULL, 0, 1.0, 1, 8.0, 0, 12.0, 'ck-r12',   't-r12',   'Chapters 8-12',  'ltr', 'raw'),
             (3, 1, NULL, 0, 1.0, 1, 8.0, 0, 10.0, 'ck-r10',   't-r10',   'Chapters 8-10',  'ltr', 'raw');
         INSERT INTO edition (id, work_id, key, label) VALUES
             (1, 1, 'raw', 'raw'),
             (2, 2, 'raw', 'raw'),
             (3, 3, 'raw', 'raw');
         INSERT INTO member (id, edition_id, ordinal, path, sha256, pages, root_id) VALUES
             (1, 1, 0, '/library/extra.cbz', 'sha-e',  2, 1),
             (2, 2, 0, '/library/r12.cbz',   'sha-12', 2, 1),
             (3, 3, 0, '/library/r10.cbz',   'sha-10', 2, 1);",
    )
    .expect("seeding");

    let (_, works) = one_series(&conn, &Access::Every, 1, 1, None)
        .expect("one_series")
        .expect("series exists");
    let titles: Vec<&str> = works.iter().map(|w| w.title.as_str()).collect();
    assert_eq!(titles, ["Chapters 8-10", "Chapters 8-12", "Extra 8"]);
}

/// A store of the archives named, two pages each, scanned and derived, with each work of
/// the series `Batgirl` in its order.
fn batgirl(files: &[&str]) -> (Library, crate::tests::TempDir, Vec<WorkCard>) {
    let tree = crate::tests::tempdir("browse-batgirl");
    for file in files {
        write_archive(&tree.path().join("Batgirl").join(format!("{file}.cbz")), 2);
    }
    let library = Library::open_in_memory().expect("in-memory");
    let cards = {
        let conn = library.conn();
        let root = scan::add_root(&conn, tree.path()).expect("adds the directory");
        scan::scan_root(&conn, &root).expect("scans");
        derive::derive(&conn).expect("derives");
        let series = the_series(&conn);
        one_series(&conn, &Access::Every, 1, series, None)
            .expect("reads the series")
            .expect("shows a book")
            .1
    };
    (library, tree, cards)
}

/// A book with no volume is first, as ever: only an issue in the series puts it after.
#[test]
fn a_series_with_no_issue_is_listed_as_before() {
    let (library, _tree, cards) = batgirl(&[
        "Batgirl v10",
        "Batgirl v02",
        "Batgirl Sketchbook",
        "Batgirl c101",
    ]);
    let titles: Vec<&str> = cards.iter().map(|card| card.title.as_str()).collect();
    assert_eq!(
        titles,
        [
            "Batgirl Sketchbook",
            "Batgirl v02",
            "Batgirl v10",
            "Chapter 101"
        ]
    );
    assert!(cards.iter().all(|card| card.issue.is_none()));
    let ordered: i64 = (library.conn())
        .query_row(
            "SELECT count(*) FROM work
              WHERE issue_track IS NOT NULL OR issue_order IS NOT NULL OR issue_tag IS NOT NULL",
            [],
            |row| row.get(0),
        )
        .expect("counts the ordered");
    assert_eq!(ordered, 0);
}

#[test]
fn a_card_says_which_issue_its_work_is() {
    let issue = |number: &str, title: &str, track, tag: Option<&str>| IssueCard {
        number: number.to_string(),
        title: title.to_string(),
        track: Some(track),
        tag: tag.map(str::to_string),
    };

    let (library, _tree, cards) = batgirl(&["Batgirl 001", "Batgirl 023.1", "Batgirl Sketchbook"]);
    let issues: Vec<Option<IssueCard>> = cards.into_iter().map(|card| card.issue).collect();
    assert_eq!(
        issues,
        [
            Some(issue("1", "Batgirl", 0, Some("#1"))),
            Some(issue("23.1", "Batgirl", 0, Some("#23.1"))),
            None
        ]
    );
    // One a person gave a volume is named by that.
    let conn = library.conn();
    conn.execute("UPDATE work SET volume = 3 WHERE issue_label = '1'", [])
        .expect("gives it a volume");
    let volume = one_series(&conn, &Access::Every, 1, the_series(&conn), None)
        .expect("reads the series")
        .expect("shows a book")
        .1
        .into_iter()
        .find(|card| card.volume.is_some());
    assert_eq!(volume.expect("the volume").issue, None);

    let (_library, _tree, cards) = batgirl(&["Batgirl 001", "Batgirl 002", "Batgirl Annual 001"]);
    let issues: Vec<Option<IssueCard>> = cards.into_iter().map(|card| card.issue).collect();
    assert_eq!(
        issues,
        [
            Some(issue("1", "Batgirl", 0, None)),
            Some(issue("2", "Batgirl", 0, None)),
            Some(issue("1", "Batgirl Annual", 1, None)),
        ],
        "the number alone names none of them where there are two titles"
    );
}

/// A reading order has a book with no number in its place too, and Continue offers it
/// there, so its card has to say what it runs on with.
#[test]
fn a_card_says_what_a_book_with_no_number_runs_on_with() {
    let (_library, _tree, cards) = batgirl(&[
        "1 Batgirl 057",
        "2 Robin 057",
        "3 Epilogue",
        "Batgirl Sketchbook",
    ]);
    let runs: Vec<_> = (cards.iter())
        .map(|card| {
            let issue = card.issue.as_ref().map(|issue| issue.track);
            (card.title.as_str(), issue, card.issue_track)
        })
        .collect();
    assert_eq!(
        runs,
        [
            ("Batgirl #57", Some(Some(0)), None),
            ("Robin #57", Some(Some(0)), None),
            ("3 Epilogue", None, Some(0)),
            ("Batgirl Sketchbook", None, None),
        ]
    );
}
