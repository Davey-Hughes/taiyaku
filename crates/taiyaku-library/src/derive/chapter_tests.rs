//! Loose chapters in their series' chapter entry: design §1 and §6
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`).
//! Each fixture keeps a series' files in one directory, since each directory
//! holding books names a series.

use std::path::Path;

use rusqlite::Connection;

use super::tests::{commits_during, pause, recorded, scalar, scanned_root, standing};
use crate::follow::tests::{a_mark, column, moved, table};
use crate::scan::tests::{write_archive, write_pages};
use crate::state::{put_notes, put_progress};
use crate::{Library, NOTES_VERSION, Note, Notes, Progress, derive, scan};

/// `tree` as a library of its own, scanned and derived once.
pub(super) fn derived(tree: &Path) -> (Library, scan::Root) {
    let library = Library::open_in_memory().expect("open");
    let root = {
        let conn = library.conn();
        let root = scanned_root(&conn, tree, None);
        derive::derive(&conn).expect("derives");
        root
    };
    (library, root)
}

/// `rel_paths` written as archives under `tree`, each of `pages` pages.
pub(super) fn archives(tree: &Path, rel_paths: &[&str], pages: usize) {
    for rel_path in rel_paths {
        write_archive(&tree.join(rel_path), pages);
    }
}

pub(super) fn file_name(path: &str) -> String {
    Path::new(path)
        .file_name()
        .map_or_else(String::new, |name| name.to_string_lossy().into_owned())
}

/// The file names of `series`' chapter entry's members, by edition key and
/// then ordinal.
pub(super) fn entry_of(conn: &Connection, series: &str) -> Vec<String> {
    conn.prepare(
        "SELECT m.path FROM member m
           JOIN edition e ON e.id = m.edition_id
           JOIN work w ON w.id = e.work_id
           JOIN series s ON s.id = w.series_id
          WHERE w.chapter_entry = 1 AND s.sort_title = ?1
          ORDER BY e.key, m.ordinal",
    )
    .expect("prepares")
    .query_map([series], |r| r.get::<_, String>(0))
    .expect("reads")
    .map(|path| file_name(&path.expect("a path")))
    .collect()
}

/// `series`' chapter entry's id, of which there is one.
pub(super) fn entry_id(conn: &Connection, series: &str) -> i64 {
    let ids: Vec<i64> = conn
        .prepare(
            "SELECT w.id FROM work w JOIN series s ON s.id = w.series_id
              WHERE w.chapter_entry = 1 AND s.sort_title = ?1 ORDER BY w.id",
        )
        .expect("prepares")
        .query_map([series], |r| r.get(0))
        .expect("reads")
        .collect::<Result<_, _>>()
        .expect("collects");
    assert_eq!(ids.len(), 1, "one entry for {series}: {ids:?}");
    ids[0]
}

/// Each work's series, volume and whether it is an entry, by id.
pub(super) fn works(conn: &Connection) -> Vec<(Option<String>, Option<f64>, bool)> {
    conn.prepare(
        "SELECT s.sort_title, w.volume, w.chapter_entry FROM work w
           LEFT JOIN series s ON s.id = w.series_id ORDER BY w.id",
    )
    .expect("prepares")
    .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
    .expect("reads")
    .collect::<Result<_, _>>()
    .expect("collects")
}

/// A work's series, title and hand title, volume and hand volume, and the
/// series an admin gave it by hand.
pub(super) type Hands = (
    Option<String>,
    String,
    Option<String>,
    Option<f64>,
    Option<f64>,
    Option<String>,
);

/// Every work's [`Hands`], by series and title.
pub(super) fn hands(conn: &Connection) -> Vec<Hands> {
    conn.prepare(
        "SELECT s.sort_title, w.title, w.title_hand, w.volume, w.volume_hand, h.sort_title
           FROM work w
           LEFT JOIN series s ON s.id = w.series_id
           LEFT JOIN series h ON h.id = w.series_id_hand
          ORDER BY 1, 2",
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
    .expect("reads each work's hand values")
}

/// A work of `series` titled `title` at `volume`, holding no hand value.
pub(super) fn unhanded(series: &str, title: &str, volume: f64) -> Hands {
    (
        Some(series.to_owned()),
        title.to_owned(),
        None,
        Some(volume),
        None,
        None,
    )
}

/// The chapter number and its source on the member whose file is `name`.
pub(super) fn chapter_of(conn: &Connection, name: &str) -> (Option<f64>, Option<String>) {
    conn.query_row(
        "SELECT chapter_declared, chapter_source FROM member WHERE path LIKE '%/' || ?1",
        [name],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect(name)
}

/// The digest `root`'s row at `rel_path` holds.
pub(super) fn digest_at(conn: &Connection, root: &scan::Root, rel_path: &str) -> Option<String> {
    conn.query_row(
        "SELECT sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root.id, rel_path],
        |r| r.get(0),
    )
    .unwrap_or_else(|e| panic!("{rel_path} has a row: {e}"))
}

pub(super) fn digest_of(conn: &Connection, name: &str) -> String {
    conn.query_row(
        "SELECT sha256 FROM member WHERE path LIKE '%/' || ?1",
        [name],
        |r| r.get(0),
    )
    .expect(name)
}

/// `(title, title_derived, slug)` of work `id`.
fn titles_of(conn: &Connection, id: i64) -> (String, Option<String>, String) {
    conn.query_row(
        "SELECT title, title_derived, slug FROM work WHERE id = ?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )
    .expect("the work")
}

/// The member of `work` whose file is `name` set to `chapter` by hand,
/// through the work's document as a metadata edit writes it.
fn hand_chapter(conn: &Connection, work: i64, name: &str, chapter: f64) {
    let sha256 = digest_of(conn, name);
    let mut doc = crate::librarydoc::of(conn, work).expect("projects");
    doc.members.retain(|member| member.sha256 != sha256);
    doc.members.push(crate::librarydoc::MemberMeta {
        sha256,
        chapter: Some(chapter),
        chapter_source: Some(crate::librarydoc::ChapterSource::Hand),
    });
    crate::librarydoc::apply(conn, work, &doc).expect("applies the hand number");
}

/// The scanner spec's §7 directory of chapters, beside a volume of its series.
#[test]
fn a_directory_of_loose_chapters_makes_its_series_chapter_entry() {
    let tree = crate::tests::tempdir("chapters-entry");
    let series = tree.path().join("Series");
    for name in ["Series - c001", "Series - c002", "Series - c003"] {
        write_pages(&series.join(name), 2);
    }
    write_pages(&series.join("Series - v01"), 3);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    let mut held = works(&conn);
    held.sort_by_key(|work| work.2);
    assert_eq!(
        held,
        [
            (Some("Series".to_string()), Some(1.0), false),
            (Some("Series".to_string()), None, true),
        ],
        "the volume, and one entry for the three chapters"
    );
    assert_eq!(
        entry_of(&conn, "Series"),
        ["Series - c001", "Series - c002", "Series - c003"]
    );
}

#[test]
fn a_series_of_chapters_alone_is_one_entry() {
    let tree = crate::tests::tempdir("chapters-alone");
    archives(
        tree.path(),
        &["Solo/Solo - c001.cbz", "Solo/Solo - c002.cbz"],
        2,
    );

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(works(&conn), [(Some("Solo".to_string()), None, true)]);
    assert_eq!(
        entry_of(&conn, "Solo"),
        ["Solo - c001.cbz", "Solo - c002.cbz"]
    );
}

/// By path the numberless file and the `[A]` files sort before `[B] … c009`;
/// only the places give this order. `C9 Scans_(1v0k)` reads as chapter 9 to
/// `builtin-chapter` and as no number to the entry.
#[test]
fn the_entry_orders_its_members_by_place() {
    let tree = crate::tests::tempdir("chapters-order");
    archives(
        tree.path(),
        &[
            "S/[B] S - c009.cbz",
            "S/[A] S - c010.cbz",
            "S/[A] S - c009.5.cbz",
            "S/[A] S - c008-012.cbz",
            "S/C9 Scans_(1v0k).cbz",
        ],
        2,
    );

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        entry_of(&conn, "S"),
        [
            "[A] S - c008-012.cbz",
            "[B] S - c009.cbz",
            "[A] S - c009.5.cbz",
            "[A] S - c010.cbz",
            "C9 Scans_(1v0k).cbz",
        ]
    );
}

/// `builtin-chapter` reads `c182-228` as 182, which the pack is not.
#[test]
fn a_range_member_carries_no_chapter_number() {
    let tree = crate::tests::tempdir("chapters-range");
    archives(tree.path(), &["S/S - c181.cbz", "S/S - c182-228.cbz"], 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        chapter_of(&conn, "S - c181.cbz"),
        (Some(181.0), Some("filename".to_string()))
    );
    assert_eq!(chapter_of(&conn, "S - c182-228.cbz"), (None, None));
}

/// `builtin-chapter` reads the group's `C9` as chapter 9.
#[test]
fn an_entry_member_carries_its_places_number() {
    let tree = crate::tests::tempdir("chapters-number");
    archives(tree.path(), &["S/C9 Scans_Ch. 12.cbz", "S/S - c013.cbz"], 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        chapter_of(&conn, "C9 Scans_Ch. 12.cbz"),
        (Some(12.0), Some("filename".to_string()))
    );
}

/// A hand number is how a misread name is fixed, so it places the chapter.
#[test]
fn a_hand_number_moves_a_chapter_in_its_entry() {
    let tree = crate::tests::tempdir("chapters-hand");
    archives(
        tree.path(),
        &[
            "S/S - c001.cbz",
            "S/S - c002.cbz",
            "S/S - c003.cbz",
            "S/S - c004.cbz",
        ],
        2,
    );
    let (library, _root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");

    hand_chapter(&conn, entry, "S - c004.cbz", 1.5);
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        entry_of(&conn, "S"),
        [
            "S - c001.cbz",
            "S - c004.cbz",
            "S - c002.cbz",
            "S - c003.cbz"
        ]
    );
    assert_eq!(
        chapter_of(&conn, "S - c004.cbz"),
        (Some(1.5), Some("hand".to_string()))
    );
}

/// Found by its series alone: no path, member or content key of the old
/// entry survives the change.
#[test]
fn the_entry_keeps_its_work_row_when_every_chapter_changes() {
    let tree = crate::tests::tempdir("chapters-renewed");
    archives(tree.path(), &["S/S - c001.cbz", "S/S - c002.cbz"], 2);
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [entry],
    )
    .expect("someone is reading the entry");

    for name in ["S - c001.cbz", "S - c002.cbz"] {
        std::fs::remove_file(tree.path().join("S").join(name)).expect("the old chapter goes");
    }
    archives(tree.path(), &["S/S - c003.cbz", "S/S - c004.cbz"], 3);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives again");

    assert_eq!(entry_id(&conn, "S"), entry, "the same row");
    assert_eq!(entry_of(&conn, "S"), ["S - c003.cbz", "S - c004.cbz"]);
    assert_eq!(
        scalar(&conn, "SELECT work_id FROM progress"),
        entry,
        "the position is still on it"
    );
}

/// Read as the derive tests read a quiet pass: no write transaction commits.
#[test]
fn a_second_derive_writes_nothing() {
    let tree = crate::tests::tempdir("chapters-quiet");
    archives(
        tree.path(),
        &[
            "S/S - c001.cbz",
            "S/S - c002-003.cbz",
            "S/C9 Scans_(1v0k).cbz",
        ],
        2,
    );
    write_pages(&tree.path().join("S").join("S - v01"), 3);
    let (library, _root) = derived(tree.path());
    let mut conn = library.conn();
    assert_eq!(
        entry_of(&conn, "S").len(),
        3,
        "the fixture: an entry of three"
    );

    let changes = conn.total_changes();
    let (commits, quiet) = commits_during(&mut conn, derive::derive);
    let quiet = quiet.expect("derives again");

    assert_eq!((commits, quiet.rekeyed), (0, 0), "{quiet:?}");
    assert_eq!(conn.total_changes(), changes, "and no row changed");
}

/// The entry's title is written each derive, since it moves with what the
/// entry holds: here a hand number moves the last chapter's place and no
/// member, path or ordinal changes with it.
#[test]
fn the_entry_is_titled_from_what_it_holds() {
    let tree = crate::tests::tempdir("chapters-title");
    archives(
        tree.path(),
        &["S/S - c001.cbz", "S/S - c002.cbz", "S/S - c003.cbz"],
        2,
    );
    let (library, _root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let (title, derived_title, _) = titles_of(&conn, entry);
    assert_eq!(
        (title.as_str(), derived_title.as_deref()),
        ("Chapters 1–3", Some("Chapters 1–3"))
    );

    hand_chapter(&conn, entry, "S - c003.cbz", 3.5);
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        entry_of(&conn, "S"),
        ["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"],
        "the fixture: no member moves"
    );
    let (title, derived_title, _) = titles_of(&conn, entry);
    assert_eq!(
        (title.as_str(), derived_title.as_deref()),
        ("Chapters 1–3.5", Some("Chapters 1–3.5"))
    );
}

#[test]
fn a_hand_title_on_the_entry_survives_a_new_chapter() {
    let tree = crate::tests::tempdir("chapters-hand-title");
    archives(tree.path(), &["S/S - c001.cbz", "S/S - c002.cbz"], 2);
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
    doc.title = Some("Webcomic run".to_string());
    crate::librarydoc::apply(&conn, entry, &doc).expect("applies the hand title");

    archives(tree.path(), &["S/S - c003.cbz"], 2);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives again");

    let (title, derived_title, _) = titles_of(&conn, entry_id(&conn, "S"));
    assert_eq!(
        (title.as_str(), derived_title.as_deref()),
        ("Webcomic run", Some("Chapters 1–3"))
    );
}

/// The slug is the URL bookmarks hold, so it is made once.
#[test]
fn the_entrys_slug_names_its_series() {
    let tree = crate::tests::tempdir("chapters-slug");
    archives(
        tree.path(),
        &[
            "Ruridragon/Ruridragon - c001.cbz",
            "Ruridragon/Ruridragon - c002.cbz",
        ],
        2,
    );
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "Ruridragon");
    assert_eq!(titles_of(&conn, entry).2, "ruridragon-chapters");

    archives(tree.path(), &["Ruridragon/Ruridragon - c003.cbz"], 2);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives again");

    let (title, _, slug) = titles_of(&conn, entry);
    assert_eq!(
        (title.as_str(), slug.as_str()),
        ("Chapters 1–3", "ruridragon-chapters"),
        "retitled, and the slug kept"
    );
}

#[test]
fn an_entry_address_yields_to_another_series_claim_on_its_bytes() {
    let tree = crate::tests::tempdir("chapters-foreign-claim");
    archives(tree.path(), &["A/A - c001.cbz"], 2);
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    let old = entry_id(&conn, "A");
    let old_slug = titles_of(&conn, old).2;
    let place = Progress {
        edition: "raw".into(),
        slot: 1,
    };
    put_progress(&conn, old, 1, &place).expect("saves the reader's place");

    std::fs::create_dir(tree.path().join("B")).expect("creates B");
    std::fs::rename(
        tree.path().join("A/A - c001.cbz"),
        tree.path().join("B/B - c001.cbz"),
    )
    .expect("moves the original bytes to B");
    archives(tree.path(), &["A/A - c002.cbz"], 3);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives both entries");

    let a = entry_id(&conn, "A");
    let b = entry_id(&conn, "B");
    assert_ne!(a, old, "A is written first but B claims the old bytes");
    assert_eq!((b, titles_of(&conn, b).2), (old, old_slug));
    assert_eq!(entry_of(&conn, "A"), ["A - c002.cbz"]);
    assert_eq!(entry_of(&conn, "B"), ["B - c001.cbz"]);
    let positions = crate::state::progress(&conn, b, 1).expect("reads the reader's place");
    let [position] = positions.as_slice() else {
        panic!("expected one position on B: {positions:?}");
    };
    assert_eq!(
        (&position.edition, position.slot),
        (&place.edition, place.slot)
    );
}

/// No pair links the copies, so the entry's edition is one copy and no file
/// of it is set aside or measured.
#[test]
fn copies_of_one_number_and_a_range_stay_one_reading_sequence() {
    let tree = crate::tests::tempdir("chapters-copies");
    let s = tree.path().join("S");
    write_archive(&s.join("S - c005 [GroupA].cbz"), 3);
    write_archive(&s.join("S - c005 [GroupB].cbz"), 4);
    write_archive(&s.join("S - c004-006.cbz"), 5);
    write_archive(&s.join("C9 Scans_(1v0k).cbz"), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        entry_of(&conn, "S"),
        [
            "S - c004-006.cbz",
            "S - c005 [GroupA].cbz",
            "S - c005 [GroupB].cbz",
            "C9 Scans_(1v0k).cbz",
        ],
        "one edition of all four"
    );
    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM spare"),
            scalar(
                &conn,
                "SELECT count(*) FROM page_height
                  WHERE sha256 IN (SELECT sha256 FROM member)"
            ),
        ),
        (0, 0)
    );
}

/// Rolled back with the rest of the preview, so the move it shows is never
/// written. The entry's content finds its row, so it keeps its slug in the
/// series it moves to, as a volume does.
#[test]
fn the_rule_preview_places_a_loose_chapter_in_its_entry_without_keeping_it() {
    let tree = crate::tests::tempdir("chapters-preview");
    archives(tree.path(), &["S/S - c001.cbz", "S/S - c002.cbz"], 2);
    let (library, _root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let slug = titles_of(&conn, entry).2;
    assert_eq!(slug, "s-chapters", "the fixture");
    let mut proposed = crate::rules::read(&conn).expect("reads the rules").0;
    let added = proposed.len();
    proposed.push(crate::rules::Rule {
        id: 0,
        ordinal: 500,
        enabled: true,
        root_id: None,
        kind: crate::rules::RuleKind::Regex,
        pattern: "^S/".to_string(),
        match_on: crate::rules::MatchOn::Path,
        set_edition_key: None,
        set_kind: None,
        set_language: None,
        set_series: Some("Other".to_string()),
        note: None,
    });

    let (_impact, rows) =
        crate::preview::preview_with_rows(&conn, &proposed, Some(added), 200).expect("previews");

    let after: Vec<(String, Option<String>, String)> = rows
        .rows
        .iter()
        .filter_map(|row| {
            let after = row.after.as_ref()?;
            Some((
                row.rel_path.clone(),
                after.series.clone(),
                after.work.clone(),
            ))
        })
        .collect();
    assert_eq!(
        after,
        [
            (
                "S/S - c001.cbz".to_string(),
                Some("Other".to_string()),
                slug.clone()
            ),
            (
                "S/S - c002.cbz".to_string(),
                Some("Other".to_string()),
                slug
            ),
        ],
        "both chapters in the one entry, in the series the rule names"
    );
    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM work"),
            entry_id(&conn, "S"),
            scalar(
                &conn,
                "SELECT count(*) FROM series WHERE sort_title = 'Other'"
            ),
        ),
        (1, entry, 0),
        "nothing of the preview is kept"
    );
}

/// A page directory is a chapter as an archive is.
#[test]
fn a_chapter_directory_of_images_is_one_member_of_the_entry() {
    let tree = crate::tests::tempdir("chapters-images");
    write_pages(&tree.path().join("S").join("S - c001"), 3);
    write_archive(&tree.path().join("S").join("S - c002.cbz"), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(entry_of(&conn, "S"), ["S - c001", "S - c002.cbz"]);
    assert_eq!(
        scalar(
            &conn,
            "SELECT pages FROM member WHERE path LIKE '%/S - c001'"
        ),
        3
    );
}

/// A marked chapter speaks for its subtree as a marked volume does, so the
/// chapters inside it are its pages, not members of their own.
#[test]
fn a_chapter_directory_holding_image_directories_is_one_member() {
    let tree = crate::tests::tempdir("chapters-nested");
    let chapter = tree.path().join("S").join("S - c003");
    write_pages(&chapter.join("c003 - 1"), 2);
    write_pages(&chapter.join("c003 - 2"), 2);
    write_archive(&tree.path().join("S").join("S - c004.cbz"), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(entry_of(&conn, "S"), ["S - c003", "S - c004.cbz"]);
    assert_eq!(
        (
            scalar(&conn, "SELECT count(*) FROM member"),
            scalar(
                &conn,
                "SELECT pages FROM member WHERE path LIKE '%/S - c003'"
            ),
        ),
        (2, 4),
        "the inner chapters are the outer one's pages"
    );
}

/// The directory holds no pages of its own, so it claims nothing.
#[test]
fn a_directory_of_chapter_archives_is_no_member_and_its_archives_are() {
    let tree = crate::tests::tempdir("chapters-archived");
    let pack = tree.path().join("S").join("S - c001-002");
    write_archive(&pack.join("S - c001.cbz"), 2);
    write_archive(&pack.join("S - c002.cbz"), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    let members: Vec<String> = conn
        .prepare(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
              WHERE w.chapter_entry = 1 ORDER BY m.ordinal",
        )
        .expect("prepares")
        .query_map([], |r| r.get::<_, String>(0))
        .expect("reads")
        .map(|path| file_name(&path.expect("a path")))
        .collect();
    assert_eq!(members, ["S - c001.cbz", "S - c002.cbz"]);
    assert_eq!(scalar(&conn, "SELECT count(*) FROM member"), 2);
}

/// A chapter at a root's top is in no series, so it stands alone as any book
/// in none does, carrying its place's number.
#[test]
fn a_chapter_in_no_series_stands_alone() {
    let tree = crate::tests::tempdir("chapters-lone");
    archives(tree.path(), &["Lone - c005.cbz", "Lone - c007-009.cbz"], 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(works(&conn), [(None, None, false), (None, None, false)]);
    assert_eq!(
        chapter_of(&conn, "Lone - c005.cbz"),
        (Some(5.0), Some("filename".to_string()))
    );
    assert_eq!(chapter_of(&conn, "Lone - c007-009.cbz"), (None, None));
}

/// A paused directory's chapters stay in their entry by the readings its
/// works hold, and no file under it is opened (O320): a chapter rewritten
/// under the pause keeps its member's bytes, and one added under it waits for
/// the Scan, which hashes it into the same entry.
#[test]
fn a_paused_directorys_chapters_keep_their_entry_and_a_new_one_waits_for_its_scan() {
    let tree = crate::tests::tempdir("chapters-paused");
    archives(tree.path(), &["S/S - c001.cbz", "S/S - c002.cbz"], 2);
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let before = standing(&conn);
    let (changed, added) = ("S/S - c002.cbz", "S/S - c003.cbz");
    write_archive(&tree.path().join(changed), 3);
    write_archive(&tree.path().join(added), 2);
    scan::scan_root(&conn, &root).expect("walks the change");
    pause(&conn, &root);
    assert_eq!(
        (
            digest_at(&conn, &root, changed),
            scan::tests::held_reading(&conn, root.id, changed)
                .0
                .is_some(),
            digest_at(&conn, &root, added),
        ),
        (None, true, None),
        "the fixture: c002's old digest held, and c003 never hashed"
    );
    let opened = |rel_path: &str| recorded(&derive::DIGEST_OPENS, rel_path);
    let opens = (opened(changed), opened(added));

    derive::derive(&conn).expect("derives under the pause");

    assert_eq!(
        standing(&conn),
        before,
        "the entry stands as its works hold it: c002 at its old bytes, and no c003"
    );
    assert_eq!(
        (
            (opened(changed), opened(added)),
            digest_at(&conn, &root, changed),
            digest_at(&conn, &root, added),
        ),
        (opens, None, None),
        "neither file is opened"
    );

    scan::unpause(&conn, std::slice::from_ref(&root)).expect("Scan is pressed");
    scan::scan_root(&conn, &root).expect("the Scan walks");
    derive::derive(&conn).expect("derives after the Scan");

    assert_eq!(entry_id(&conn, "S"), entry, "the same entry");
    assert_eq!(
        (
            entry_of(&conn, "S"),
            scalar(
                &conn,
                "SELECT pages FROM member WHERE path LIKE '%/S - c002.cbz'"
            ),
        ),
        (
            ["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"]
                .map(String::from)
                .to_vec(),
            3
        ),
        "c003 joins the entry, and c002 is read at its new bytes"
    );
}

/// A held chapter stays in its entry beneath a directory that waits for the
/// Scan: a page added to `S - v01` under the pause makes it a volume whose
/// new reading waits, and until it passes it claims nothing, so c001 is read
/// by its digest as c002 is and the entry stands.
#[test]
fn a_paused_directorys_chapter_keeps_its_entry_beneath_a_volume_that_waits() {
    let tree = crate::tests::tempdir("chapters-paused-beneath");
    archives(
        tree.path(),
        &["S/S - v01/S - c001.cbz", "S/S - c002.cbz"],
        2,
    );
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    assert_eq!(
        entry_of(&conn, "S"),
        ["S - c001.cbz", "S - c002.cbz"],
        "the fixture: S - v01 holds no page, so it claims nothing"
    );
    let before = standing(&conn);
    write_pages(&tree.path().join("S").join("S - v01"), 1);
    scan::scan_root(&conn, &root).expect("walks the page");
    pause(&conn, &root);
    assert_eq!(
        conn.query_row(
            "SELECT pages, sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = 'S/S - v01'",
            [root.id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        ),
        Ok((Some(1), None::<String>)),
        "the fixture: a page makes S - v01 a volume, with no reading held for it"
    );

    derive::derive(&conn).expect("derives under the pause");

    assert_eq!(standing(&conn), before, "the entry keeps c001");
}

/// The page `slot` names in `work`'s `edition`, as (file name, page within
/// it). Slot n is the edition's page n where no spread flag stands, which is
/// every edition a derive writes that holds no PDF.
pub(super) fn page_at(
    conn: &Connection,
    work: i64,
    edition: &str,
    slot: i64,
) -> Option<(String, i64)> {
    let members: Vec<(String, i64)> = conn
        .prepare(
            "SELECT m.path, m.pages FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2 ORDER BY m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map(rusqlite::params![work, edition], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?
            .collect()
        })
        .expect("reads the members");
    let mut page = slot;
    for (path, pages) in members {
        if page < pages {
            return Some((file_name(&path), page));
        }
        page -= pages;
    }
    None
}

/// A reader's place or note, as (table, work, the page its slot names).
type ReadersRow = (&'static str, i64, Option<(String, i64)>);

/// Every reader's place and note.
pub(super) fn readers_rows(conn: &Connection) -> Vec<ReadersRow> {
    let mut rows = Vec::new();
    for table in ["note", "progress"] {
        let read: Vec<(i64, String, i64)> = conn
            .prepare(&format!("SELECT work_id, edition, slot FROM {table}"))
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .expect("reads the rows");
        rows.extend(
            read.into_iter()
                .map(|(work, edition, slot)| (table, work, page_at(conn, work, &edition, slot))),
        );
    }
    rows
}

/// A rule giving every chapter under `A/` to series B.
fn rule_giving_a_to_b(conn: &Connection) {
    crate::rules::create(
        conn,
        &crate::rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: crate::rules::RuleKind::Prefix,
            pattern: "A/".to_string(),
            match_on: crate::rules::MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: Some("B".to_string()),
            note: None,
        },
    )
    .expect("a rule giving A's chapters to B");
}

/// A place and a note on the entry's last page follow its chapters into B, on
/// the page they named. Where B holds no entry, the derive finds A's entry by
/// its content and gives that row B's series. Where B holds one, A's chapters
/// join it after B's own c001, and A's entry folds into it: each row moves
/// onto B's entry, its slot placed member by member, and A's entry goes.
#[test]
fn a_rule_moving_every_chapter_to_another_series_takes_its_readers_rows_to_that_series_entry() {
    for b_holds_an_entry in [false, true] {
        let tree = crate::tests::tempdir("chapters-moved");
        archives(tree.path(), &["A/A - c002.cbz", "A/A - c003.cbz"], 2);
        if b_holds_an_entry {
            archives(tree.path(), &["B/B - c001.cbz"], 3);
        }
        let (library, _root) = derived(tree.path());
        let conn = library.conn();
        let a = entry_id(&conn, "A");
        let hub: String = conn
            .query_row("SELECT hub FROM work WHERE id = ?1", [a], |r| r.get(0))
            .expect("A's entry");
        put_progress(
            &conn,
            a,
            1,
            &Progress {
                edition: hub.clone(),
                slot: 3,
            },
        )
        .expect("a reader's place");
        put_notes(
            &conn,
            a,
            1,
            &Notes {
                taiyaku_notes: NOTES_VERSION,
                work: "ignored".to_string(),
                notes: vec![Note {
                    text: None,
                    id: "01JEXAMPLE0000000000000000".to_string(),
                    edition: hub.clone(),
                    slot: 3,
                    region: None,
                    color: None,
                    body: "the last page".to_string(),
                    created: "2026-12-06T09:00:00Z".to_string(),
                    updated: "2026-12-06T09:00:00Z".to_string(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("a reader's note");
        let page = Some(("A - c003.cbz".to_string(), 1));
        assert_eq!(
            page_at(&conn, a, &hub, 3),
            page,
            "the fixture: slot 3 is c003's second page"
        );
        rule_giving_a_to_b(&conn);

        derive::derive(&conn).expect("derives");

        let b = entry_id(&conn, "B");
        let expected: &[&str] = if b_holds_an_entry {
            &["B - c001.cbz", "A - c002.cbz", "A - c003.cbz"]
        } else {
            &["A - c002.cbz", "A - c003.cbz"]
        };
        assert_eq!(
            (b == a, entry_of(&conn, "B"), works(&conn).len()),
            (
                !b_holds_an_entry,
                expected.iter().map(|name| (*name).to_string()).collect(),
                1
            ),
            "B holds an entry: {b_holds_an_entry}; A's row is B's entry, or folds into it, and B's \
             entry is the only work"
        );
        assert_eq!(
            readers_rows(&conn),
            [("note", b, page.clone()), ("progress", b, page)],
            "B holds an entry: {b_holds_an_entry}; the place and the note on B's entry, at the \
             page they named"
        );
    }
}

/// After the fold no chapter is a member of two works, whether B's chapter
/// sits under A's edition key or another: under another, A's edition is the
/// one B's entry holds for that key, its twin; under the same, a superset.
#[test]
fn a_fold_leaves_no_chapter_in_two_works() {
    for b_key in [None, Some("en")] {
        let tree = crate::tests::tempdir("chapters-fold");
        archives(tree.path(), &["a/A/A - c002.cbz", "a/A/A - c003.cbz"], 2);
        archives(tree.path(), &["b/B/B - c001.cbz"], 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        // One library, so A's chapters join B's entry (O837's ruling).
        shelved_in(&conn, tree.path(), "a", &["Manga"], None);
        shelved_in(&conn, tree.path(), "b", &["Manga"], b_key);
        derive::derive(&conn).expect("derives");
        assert_eq!(works(&conn).len(), 2, "the fixture: A's entry and B's");
        rule_giving_a_to_b(&conn);

        let report = derive::derive(&conn).expect("derives");

        let in_two: Vec<String> = conn
            .prepare(
                "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                  GROUP BY m.path HAVING count(DISTINCT e.work_id) > 1",
            )
            .and_then(|mut stmt| stmt.query_map([], |r| r.get(0))?.collect())
            .expect("reads the members");
        assert_eq!(
            (
                works(&conn),
                in_two,
                report.emptied_works,
                report.unfolded_works
            ),
            (vec![(Some("B".to_string()), None, true)], vec![], 1, 0),
            "B's chapter under {b_key:?}: one entry, no chapter in two works, A's folded"
        );
        assert_eq!(
            entry_of(&conn, "B").len(),
            3,
            "B's chapter under {b_key:?}: all three in B's entry"
        );
    }
}

/// The match pass reads loose chapters by the derive's own walk
/// (`derive::loose_chapters`), so it lists the entries' members, each shape of
/// chapter on disk among them, and a chapter placed in a volume's work, which
/// is a chapter by its own reading there (`copy_chapter`), not that volume's
/// bytes; and none of the chapters a volume's directory or a marked chapter
/// holds. Every file is hashed first, so only the walk keeps a chapter out;
/// one chapter read in part is left out on both sides.
#[test]
fn the_match_pass_lists_the_entries_chapters_and_those_placed_in_volumes() {
    const VERSION: u32 = 3;
    let tree = crate::tests::tempdir("chapters-match-pass");
    let s = tree.path().join("S");
    write_archive(&s.join("S - c001.cbz"), 2);
    write_pages(&s.join("S - c002"), 2);
    write_pages(&s.join("S - c003").join("c003 - 1"), 2);
    write_pages(&s.join("S - c003").join("c003 - 2"), 2);
    write_archive(&s.join("S - c004-005").join("S - c004.cbz"), 2);
    write_archive(&s.join("S - c004-005").join("S - c005.cbz"), 2);
    write_archive(&s.join("S - c006.cbz"), 2);
    write_pages(&s.join("S - v01").join("S - c007"), 2);
    write_pages(&s.join("S - v01").join("S - c008"), 2);
    write_archive(&s.join("S - v02.cbz"), 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    let paged: Vec<String> = conn
        .prepare("SELECT rel_path FROM scan_entry WHERE root_id = ?1 AND pages > 0")
        .and_then(|mut stmt| stmt.query_map([root.id], |r| r.get(0))?.collect())
        .expect("reads the paged entries");
    for rel_path in &paged {
        let digest = taiyaku_read::member_digest(&root.path.join(rel_path))
            .unwrap_or_else(|e| panic!("{rel_path} hashes: {e}"));
        conn.execute(
            "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3",
            rusqlite::params![digest, root.id, rel_path],
        )
        .expect("writes the digest");
        let outcome = if rel_path.ends_with("S - c002") {
            crate::fingerprints::Outcome::Partial
        } else {
            crate::fingerprints::Outcome::Whole
        };
        crate::fingerprints::store(
            &conn,
            &crate::fingerprints::Row {
                sha256: digest.clone(),
                version: VERSION,
                outcome,
                reason: None,
                build: None,
                pages: 2,
                prints: digest.into_bytes(),
            },
        )
        .expect("stores the prints");
    }
    derive::derive(&conn).expect("derives");
    let prefix = format!("{}/", root.path.to_string_lossy());
    // A placement by pages writes the chapter's member alone in an edition of
    // the volume's work, a chapter by its own reading.
    let volume_work: i64 = conn
        .query_row(
            "SELECT e.work_id FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE m.path = ?1",
            [format!("{prefix}S/S - v02.cbz")],
            |r| r.get(0),
        )
        .expect("the fixture: v02 is a member");
    conn.execute(
        "INSERT INTO edition (work_id, key, label, kind) VALUES (?1, 'fan', 'fan', 'fan')",
        [volume_work],
    )
    .expect("adds an edition to v02's work");
    let fan = conn.last_insert_rowid();
    assert_eq!(
        conn.execute(
            "UPDATE member SET edition_id = ?1, ordinal = 0, copy_chapter = 1 WHERE path = ?2",
            rusqlite::params![fan, format!("{prefix}S/S - c006.cbz")],
        ),
        Ok(1),
        "places c006 in v02's work"
    );
    let in_entries: Vec<String> = conn
        .prepare(
            "SELECT m.path FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w ON w.id = e.work_id
               JOIN fingerprint f ON f.sha256 = m.sha256
              WHERE w.chapter_entry = 1 AND f.outcome = 'whole' AND f.version = ?1
              ORDER BY m.path",
        )
        .and_then(|mut stmt| {
            stmt.query_map([VERSION], |r| r.get::<_, String>(0))?
                .collect()
        })
        .map(|paths: Vec<String>| {
            paths
                .into_iter()
                .map(|path| path.strip_prefix(&prefix).unwrap_or(&path).to_owned())
                .collect()
        })
        .expect("reads the entries' members");

    let mut listed: Vec<String> = crate::chapter_matches::chapters(&conn, VERSION)
        .expect("lists the chapters")
        .into_iter()
        .map(|chapter| chapter.rel_path)
        .collect();
    listed.sort();

    let in_entry = [
        "S/S - c001.cbz",
        "S/S - c003",
        "S/S - c004-005/S - c004.cbz",
        "S/S - c004-005/S - c005.cbz",
    ];
    let mut expected = in_entry.map(String::from).to_vec();
    expected.push("S/S - c006.cbz".to_owned());
    assert_eq!(
        (listed, in_entries),
        (expected, in_entry.map(String::from).to_vec()),
        "the match pass's chapters, c006 placed in v02's work among them, then the entries' members read whole"
    );
}

/// `tree`'s directory `name` in each library of `libraries`, made where
/// there is none, keyed `key` where one is given, and walked.
pub(crate) fn shelved_in(
    conn: &Connection,
    tree: &Path,
    name: &str,
    libraries: &[&str],
    key: Option<&str>,
) -> scan::Root {
    let root = crate::derive::copy_sets::tests::shelved(conn, tree, name, libraries, None);
    if let Some(key) = key {
        conn.execute(
            "UPDATE root SET edition_key = ?2 WHERE id = ?1",
            rusqlite::params![root.id, key],
        )
        .expect("keys the directory");
    }
    root
}

/// Library `name`'s matching by content switched off.
pub(crate) fn matching_off(conn: &Connection, name: &str) {
    let id: i64 = conn
        .query_row("SELECT id FROM library WHERE name = ?1", [name], |r| {
            r.get(0)
        })
        .expect(name);
    crate::libraries::set_match_by_content(conn, id, false).expect("switches matching off");
}

/// A file a work holds, as (file name, `member` or `spare`, its edition's
/// key, its work's volume, whether its work is an entry).
type Held = (String, String, String, Option<f64>, bool);

/// Every file the works hold, by path.
fn held_files(conn: &Connection) -> Vec<Held> {
    conn.prepare(
        "SELECT m.path, 'member', e.key, w.volume, w.chapter_entry FROM member m
           JOIN edition e ON e.id = m.edition_id JOIN work w ON w.id = e.work_id
         UNION ALL
         SELECT s.path, 'spare', e.key, w.volume, w.chapter_entry FROM spare s
           JOIN edition e ON e.id = s.edition_id JOIN work w ON w.id = e.work_id
         ORDER BY 1",
    )
    .and_then(|mut stmt| {
        stmt.query_map([], |r| {
            Ok((
                file_name(&r.get::<_, String>(0)?),
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
            ))
        })?
        .collect()
    })
    .expect("reads the files the works hold")
}

/// One file of `held_files`.
fn held(name: &str, how: &str, key: &str, volume: Option<f64>, entry: bool) -> Held {
    (
        name.to_string(),
        how.to_string(),
        key.to_string(),
        volume,
        entry,
    )
}

/// A new library matches by content: a file naming a volume and a chapter is
/// a chapter, its volume only a hint, so chapters of a volume no file of its
/// own holds are one entry and no volume.
#[test]
fn with_matching_on_a_volume_and_chapter_file_goes_to_the_entry() {
    let series = "Kaguya-sama wo Kataritai";
    let tree = crate::tests::tempdir("chapters-vc-on");
    let names = [
        "Kaguya-sama wo Kataritai - v01 c001.cbz",
        "Kaguya-sama wo Kataritai - v01 c002.cbz",
    ];
    let rel_paths = names.map(|name| format!("{series}/{name}"));
    archives(tree.path(), &rel_paths.each_ref().map(String::as_str), 2);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        works(&conn),
        [(Some(series.to_string()), None, true)],
        "one entry, and no volume 1"
    );
    assert_eq!(entry_of(&conn, series), names);
}

/// Where its volume holds a file of its own, the chapter still goes to the
/// entry, at the number its name reads: volume 18 holds only its own file.
#[test]
fn with_matching_on_it_goes_to_the_entry_even_where_its_volume_is_held() {
    let tree = crate::tests::tempdir("chapters-vc-on-held");
    archives(tree.path(), &["Series/Series - v18.cbz"], 4);
    archives(tree.path(), &["Series/Series - v18 c170.cbz"], 3);

    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c170.cbz", "member", "raw", None, true),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false),
        ]
    );
    assert_eq!(
        chapter_of(&conn, "Series - v18 c170.cbz"),
        (Some(170.0), Some("filename".to_string()))
    );
}

/// With the library's matching off the chapter joins volume 18 by its name:
/// under the volume file's key a spare of the volume's copy, under a key of
/// its own an edition of its own. No entry is made, and the volume's own file
/// is the hub that titles the work and opens it, whichever key sorts first.
#[test]
fn with_matching_off_it_joins_its_held_volume_by_name() {
    for chapter_key in [None, Some("en")] {
        let tree = crate::tests::tempdir("chapters-vc-off");
        let chapters = if chapter_key.is_some() { "en" } else { "raw" };
        archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
        archives(
            tree.path(),
            &[&format!("{chapters}/Series/Series - v18 c170.cbz")],
            3,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        if chapter_key.is_some() {
            shelved_in(&conn, tree.path(), "en", &["Manga"], chapter_key);
        }
        matching_off(&conn, "Manga");

        derive::derive(&conn).expect("derives");

        let chapter = match chapter_key {
            None => held("Series - v18 c170.cbz", "spare", "raw", Some(18.0), false),
            Some(key) => held("Series - v18 c170.cbz", "member", key, Some(18.0), false),
        };
        assert_eq!(
            held_files(&conn),
            [
                chapter,
                held("Series - v18.cbz", "member", "raw", Some(18.0), false)
            ],
            "the chapter under {chapter_key:?}: volume 18 holds both"
        );
        assert_eq!(works(&conn).len(), 1, "no entry");
        assert_eq!(
            conn.query_row("SELECT hub, title FROM work", [], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })
            .expect("volume 18"),
            ("raw".to_string(), "Series - v18".to_string()),
            "the chapter under {chapter_key:?}: the volume's own file is its hub"
        );
        let series = scalar(&conn, "SELECT id FROM series WHERE sort_title = 'Series'");
        let every = crate::account::Access::Every;
        let (_, cards) = crate::browse::one_series(&conn, &every, 1, series, None)
            .expect("opens the series")
            .expect("the series is visible");
        assert_eq!(
            cards
                .iter()
                .map(|card| card.opens.as_str())
                .collect::<Vec<_>>(),
            ["raw"],
            "the chapter under {chapter_key:?}: a new reader opens the volume's file"
        );
    }
}

/// With the library's matching off, chapters joined to volume 18 by name under
/// a key of their own, which sorts before the volume file's, leave the
/// series' cover on the volume's own file, in the grid as in the `307`.
#[test]
fn with_matching_off_the_cover_is_the_volumes_own_file() {
    let tree = crate::tests::tempdir("chapters-vc-off-cover");
    archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
    archives(
        tree.path(),
        &[
            "en/Series/Series - v18 c170.cbz",
            "en/Series/Series - v18 c171.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    matching_off(&conn, "Manga");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c170.cbz", "member", "en", Some(18.0), false),
            held("Series - v18 c171.cbz", "member", "en", Some(18.0), false),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false),
        ],
        "volume 18 holds the chapters as an edition of their own"
    );
    let volume = scalar(&conn, "SELECT id FROM work WHERE volume = 18");
    let series = scalar(&conn, "SELECT id FROM series WHERE sort_title = 'Series'");
    let every = crate::account::Access::Every;
    let cover = crate::browse::cover_work(&conn, &every, series).expect("reads the cover");
    assert_eq!(
        cover
            .as_ref()
            .map(|cover| (cover.work_id, cover.edition.as_str())),
        Some((volume, "raw")),
        "the `307`'s cover is the volume's own file"
    );
    let grid = crate::browse::series(&conn, &every, 1, None).expect("lists series");
    assert_eq!(
        grid.iter()
            .map(|card| (card.id, card.cover.clone()))
            .collect::<Vec<_>>(),
        [(series, cover)],
        "the grid's cover is the `307`'s"
    );
}

/// With the library's matching off, once the directory holding volume 18's
/// hub is removed the hub chosen again, which the work's key is hashed over,
/// is the volume's other file, though the chapter joined to it by name sorts
/// before it under a key of its own.
#[test]
fn with_matching_off_a_hub_chosen_again_is_the_volumes_own_file() {
    let tree = crate::tests::tempdir("chapters-vc-off-rehub");
    archives(tree.path(), &["de/Series/Series - v18.cbz"], 5);
    archives(tree.path(), &["en/Series/Series - v18 c170.cbz"], 3);
    archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let de = shelved_in(&conn, tree.path(), "de", &["Manga"], Some("de"));
    shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives");
    let hub: String = conn
        .query_row("SELECT hub FROM work", [], |r| r.get(0))
        .expect("volume 18, the one work");
    assert_eq!(hub, "de", "the fixture: the de file is the hub");

    scan::remove_root(&conn, de.id).expect("removes the de directory");
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c170.cbz", "member", "en", Some(18.0), false),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false),
        ],
        "the fixture: volume 18 holds the chapter and its raw file"
    );
    let key_of = |file: &str| crate::identity::key_over([digest_of(&conn, file).as_str()]);
    let key: String = conn
        .query_row("SELECT content_key FROM work", [], |r| r.get(0))
        .expect("volume 18, the one work");
    assert_eq!(
        (
            key == key_of("Series - v18.cbz"),
            key == key_of("Series - v18 c170.cbz")
        ),
        (true, false),
        "the work's key is the volume's own file's"
    );
}

#[test]
fn the_report_counts_chapters_in_entries_and_joined_by_name() {
    let tree = crate::tests::tempdir("chapters-report");
    archives(
        tree.path(),
        &[
            "S/S - v18.cbz",
            "S/S - v18 c170.cbz",
            "S/S - v19 c180.cbz",
            "S/S - c181.cbz",
            "S/S - c182.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    crate::libraries::set_match_by_content(&conn, root.libraries[0], false)
        .expect("switches matching off");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (report.chapters_in_entries, report.chapters_by_name),
        (3, 1),
        "v19 does not hold a volume to join"
    );
}

#[test]
fn the_report_counts_chapter_placements_once_across_byte_copies_and_spares() {
    let tree = crate::tests::tempdir("chapters-report-copies");
    for (path, bytes) in [
        ("raw/S/S - c181.cbz", "chapter only"),
        ("raw/S/S - c182.cbz", "chapter only"),
        ("backup/S/S - c183.cbz", "chapter only"),
        ("raw/S/S - v18 c170.cbz", "named join"),
        ("raw/S/S - v18 c171.cbz", "named join"),
        ("backup/S/S - v18 c172.cbz", "named join"),
    ] {
        crate::scan::tests::write_archive_labelled(&tree.path().join(path), 2, "jpg", bytes);
    }
    archives(tree.path(), &["raw/S/S - v18.cbz"], 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "backup", &["Manga"], None);
    matching_off(&conn, "Manga");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(entry_of(&conn, "S"), ["S - c181.cbz"]);
    assert!(held_files(&conn).contains(&held(
        "S - v18 c170.cbz",
        "spare",
        "raw",
        Some(18.0),
        false
    )));
    assert_eq!(
        (report.chapters_in_entries, report.chapters_by_name),
        (1, 1)
    );
}

#[test]
fn with_matching_off_extras_and_ranges_stay_in_the_entry_beside_their_held_volume() {
    let tree = crate::tests::tempdir("chapters-vc-off-extras");
    let names = [
        "Series - v18 c169.5.cbz",
        "Series - v18 c170_extra.cbz",
        "Series - v18 c170-171.cbz",
    ];
    archives(
        tree.path(),
        &names
            .map(|name| format!("Series/{name}"))
            .each_ref()
            .map(String::as_str),
        2,
    );
    archives(tree.path(), &["Series/Series - v18.cbz"], 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    crate::libraries::set_match_by_content(&conn, root.libraries[0], false)
        .expect("switches matching off");

    let report = derive::derive(&conn).expect("derives");

    assert_eq!(
        (report.chapters_in_entries, report.chapters_by_name),
        (3, 0),
        "extras and ranges count once per file in the entry"
    );
    assert_eq!(entry_of(&conn, "Series"), names);
    assert_eq!(chapter_of(&conn, names[2]), (None, None));
    assert_eq!(
        held_files(&conn)
            .into_iter()
            .filter(|file| file.3 == Some(18.0))
            .collect::<Vec<_>>(),
        [held("Series - v18.cbz", "member", "raw", Some(18.0), false)]
    );
}

#[test]
fn a_volume_alias_holds_only_the_group_of_its_digest_primary() {
    for held_eighteen in [true, false] {
        let tree = crate::tests::tempdir("chapters-vc-volume-alias");
        let (first, second) = ("Series/Series - v17.cbz", "Series/Series - v18.cbz");
        archives(tree.path(), &[second], 4);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        crate::libraries::set_match_by_content(&conn, root.libraries[0], false)
            .expect("switches matching off");
        if held_eighteen {
            derive::derive(&conn).expect("volume 18 already holds the digest");
        }
        std::fs::copy(tree.path().join(second), tree.path().join(first)).expect("adds the alias");
        archives(tree.path(), &["Series/Series - v18 c171.cbz"], 2);
        scan::scan_root(&conn, &root).expect("walks the aliases and chapter");

        derive::derive(&conn).expect("derives");

        let chapter = held_files(&conn)
            .into_iter()
            .find(|file| file.0 == "Series - v18 c171.cbz")
            .expect("chapter held");
        let expected = if held_eighteen {
            held("Series - v18 c171.cbz", "spare", "raw", Some(18.0), false)
        } else {
            held("Series - v18 c171.cbz", "member", "raw", None, true)
        };
        assert_eq!(chapter, expected, "volume 18 already held: {held_eighteen}");
        assert_eq!(
            works(&conn)
                .into_iter()
                .filter_map(|(_, volume, _)| volume)
                .collect::<Vec<_>>(),
            [if held_eighteen { 18.0 } else { 17.0 }]
        );
    }
}

#[test]
fn a_paused_volume_keeps_its_primary_when_a_byte_alias_arrives_in_an_earlier_directory() {
    let tree = crate::tests::tempdir("chapters-vc-paused-volume-alias");
    let volume = "held/Series/Series - v18.cbz";
    let alias = "active/Series/Series - v17.cbz";
    archives(tree.path(), &[volume], 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let active = shelved_in(&conn, tree.path(), "active", &["Manga"], None);
    let original = shelved_in(&conn, tree.path(), "held", &["Manga"], None);
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives the volume");
    let volume_id = scalar(&conn, "SELECT id FROM work WHERE volume = 18");
    pause(&conn, &original);
    archives(tree.path(), &["active/Series/Series - v18 c171.cbz"], 2);
    std::fs::copy(tree.path().join(volume), tree.path().join(alias)).expect("adds the alias");
    scan::scan_root(&conn, &active).expect("walks the active directory");

    derive::derive(&conn).expect("derives beside the pause");

    assert_eq!(
        works(&conn),
        [(Some("Series".to_string()), Some(18.0), false)]
    );
    assert_eq!(
        scalar(&conn, "SELECT id FROM work WHERE volume = 18"),
        volume_id
    );
    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c171.cbz", "spare", "raw", Some(18.0), false),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false),
        ]
    );

    let added = "Series/Series - v18 c172.cbz";
    write_archive(&active.path.join(added), 2);
    scan::scan_root(&conn, &active).expect("walks the new chapter");
    pause(&conn, &active);

    let report = derive::derive(&conn).expect("derives with both directories paused");

    assert_eq!(
        (report.chapters_in_entries, report.chapters_by_name),
        (0, 1),
        "the held named spare counts and the new chapter waits"
    );
    assert_eq!(digest_at(&conn, &active, added), None);
}

/// With matching off and no file of volume 18's own, its chapters are no
/// volume: they go to the entry, and volume 19 holds its own file.
#[test]
fn with_matching_off_it_goes_to_the_entry_where_its_volume_is_not_held() {
    let tree = crate::tests::tempdir("chapters-vc-off-unheld");
    archives(
        tree.path(),
        &[
            "Series/Series - v18 c170.5.cbz",
            "Series/Series - v18 c171.cbz",
        ],
        2,
    );
    archives(tree.path(), &["Series/Series - v19.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    crate::libraries::set_match_by_content(&conn, root.libraries[0], false)
        .expect("switches matching off");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c170.5.cbz", "member", "raw", None, true),
            held("Series - v18 c171.cbz", "member", "raw", None, true),
            held("Series - v19.cbz", "member", "raw", Some(19.0), false),
        ]
    );
}

/// With matching off, an entry an admin gave a series or a title by hand,
/// whose only chapter joins S's v01 by name once that volume arrives, folds
/// into it and leaves it as it was, derive after derive: the hand values name
/// the entry, so S's v01 stays in S under its own title with none of them, and
/// no document is written for it.
#[test]
fn with_matching_off_an_entrys_hand_values_stay_off_the_volume_its_chapter_joins() {
    let (mut found, mut expected) = (Vec::new(), Vec::new());
    for hand in ["series", "title"] {
        let tree = crate::tests::tempdir("chapters-vc-off-hand-entry");
        archives(tree.path(), &["S/S - v01 c001.cbz"], 2);
        archives(tree.path(), &["U/U v01.cbz"], 3);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        conn.execute(
            "UPDATE root SET keeps_documents = 1 WHERE id = ?1",
            [root.id],
        )
        .expect("the root keeps documents");
        crate::libraries::set_match_by_content(&conn, root.libraries[0], false)
            .expect("switches matching off");
        derive::derive(&conn).expect("derives");
        let entry = entry_id(&conn, "S");
        if hand == "series" {
            conn.execute(
                "UPDATE work SET series_id_hand = s.id, series_id = s.id
                   FROM (SELECT id FROM series WHERE sort_title = 'U') s
                  WHERE work.id = ?1",
                [entry],
            )
            .expect("an admin's series U on S's entry");
        } else {
            let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
            doc.title = Some("By Hand".to_owned());
            crate::librarydoc::apply(&conn, entry, &doc).expect("a person titles the entry");
            crate::hand::save(&conn, entry).expect("saves the entry's document");
        }
        archives(tree.path(), &["S/S v01.cbz"], 3);
        scan::scan_root(&conn, &root).expect("rescans");

        let derives: Vec<_> = (0..2)
            .map(|_| {
                let report = derive::derive(&conn).expect("derives");
                let volume = scalar(
                    &conn,
                    "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
                      WHERE m.path LIKE '%/S v01.cbz'",
                );
                let document = crate::hand::path_for(&conn, volume)
                    .expect("addresses")
                    .and_then(|path| std::fs::read_to_string(path).ok())
                    .map(|json| {
                        crate::librarydoc::LibraryDoc::from_json(&json)
                            .expect("parses the volume's document")
                            .title
                    });
                (report.emptied_works, hands(&conn), document)
            })
            .collect();
        found.push((hand, derives));
        let left = vec![unhanded("S", "S v01", 1.0), unhanded("U", "U v01", 1.0)];
        expected.push((hand, vec![(1, left.clone(), None), (0, left, None)]));
    }
    assert_eq!(
        found, expected,
        "S's v01 folds in the entry and keeps its own values"
    );
}

/// With matching off, an entry an admin titled by hand never clashes with the
/// title an admin gave the volume its only chapter joins by name: the entry
/// folds into S's v01, which keeps "Vol One", and the reader's place and note
/// on the entry's chapter end on S's v01, derive after derive.
#[test]
fn with_matching_off_an_entrys_hand_title_never_clashes_with_the_volume_its_chapter_joins() {
    let tree = crate::tests::tempdir("chapters-vc-off-hand-titles");
    archives(tree.path(), &["raw/S/S v01.cbz"], 3);
    archives(tree.path(), &["en/S/S - v01 c001.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    derive::derive(&conn).expect("derives");
    let entry = entry_id(&conn, "S");
    conn.execute(
        "UPDATE work SET title_hand = 'By Hand', title = 'By Hand' WHERE id = ?1",
        [entry],
    )
    .expect("an admin's title on the entry");
    conn.execute(
        "UPDATE work SET title_hand = 'Vol One', title = 'Vol One' WHERE volume = 1",
        [],
    )
    .expect("an admin's title on S's v01");
    let page = Some(("S - v01 c001.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, entry, "en", 1),
        page,
        "the fixture: slot 1 is c001's second page"
    );
    let place = Progress {
        edition: "en".to_string(),
        slot: 1,
    };
    put_progress(&conn, entry, 1, &place).expect("a reader's place");
    put_notes(
        &conn,
        entry,
        1,
        &Notes {
            taiyaku_notes: NOTES_VERSION,
            work: "ignored".to_string(),
            notes: vec![Note {
                text: None,
                id: "01JEXAMPLE0000000000000000".to_string(),
                edition: "en".to_string(),
                slot: 1,
                region: None,
                color: None,
                body: "c001's second page".to_string(),
                created: "2026-12-13T09:00:00Z".to_string(),
                updated: "2026-12-13T09:00:00Z".to_string(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a reader's note");
    matching_off(&conn, "Manga");

    let derives: Vec<_> = (0..2)
        .map(|_| {
            let report = derive::derive(&conn).expect("derives");
            (
                (report.emptied_works, report.unfolded_works),
                hands(&conn),
                readers_rows(&conn),
            )
        })
        .collect();

    let volume = scalar(&conn, "SELECT id FROM work WHERE volume = 1");
    let joined = |folded| {
        (
            folded,
            vec![(
                Some("S".to_string()),
                "Vol One".to_string(),
                Some("Vol One".to_string()),
                Some(1.0),
                None,
                None,
            )],
            vec![
                ("note", volume, page.clone()),
                ("progress", volume, page.clone()),
            ],
        )
    };
    assert_eq!(
        derives,
        [joined((1, 0)), joined((0, 0))],
        "the entry folds into S's v01 once, which keeps its title and takes the rows"
    );
}

/// A series title with a chapter phrase of its own (O836).
const NGNL: &str = "No Game No Life Chapter 2 - Eastern Union Arc";

/// The chapter phrase in its title is no chapter, so its volumes are volumes
/// whether matching by content is on or off.
#[test]
fn the_volumes_of_a_series_with_a_chapter_in_its_title_are_volumes() {
    let names = ["v01 (2024)", "v02 (2024)", "v03 (2026)"].map(|v| format!("{NGNL} - {v}.cbz"));
    let paths = names.each_ref().map(|name| format!("{NGNL}/{name}"));
    for matching in [true, false] {
        let tree = crate::tests::tempdir("chapters-titled-volumes");
        archives(tree.path(), &paths.each_ref().map(String::as_str), 2);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        crate::libraries::set_match_by_content(&conn, root.libraries[0], matching)
            .expect("switches matching");

        derive::derive(&conn).expect("derives");

        assert_eq!(
            held_files(&conn),
            [
                held(&names[0], "member", "raw", Some(1.0), false),
                held(&names[1], "member", "raw", Some(2.0), false),
                held(&names[2], "member", "raw", Some(3.0), false),
            ],
            "matching {matching}"
        );
        assert!(entry_of(&conn, NGNL).is_empty(), "matching {matching}");
    }
}

/// A loose chapter of that series is placed by the number after its title,
/// not by the chapter phrase in it.
#[test]
fn a_loose_chapter_of_a_series_with_a_chapter_in_its_title_is_placed_by_its_own_number() {
    let names = ["c004", "c005"].map(|c| format!("{NGNL} - {c}.cbz"));
    let paths = names.each_ref().map(|name| format!("{NGNL}/{name}"));
    let tree = crate::tests::tempdir("chapters-titled-loose");
    archives(tree.path(), &paths.each_ref().map(String::as_str), 2);
    let (library, _root) = derived(tree.path());
    let conn = library.conn();

    assert_eq!(entry_of(&conn, NGNL), names);
    assert_eq!(
        chapter_of(&conn, &names[0]),
        (Some(4.0), Some("filename".to_string()))
    );
    assert_eq!(
        chapter_of(&conn, &names[1]),
        (Some(5.0), Some("filename".to_string()))
    );
}

/// Seeded rule 4 captures a series stopping at the ` vs`, and with no volume
/// after that title the rules keep the whole name's chapter 61; placing takes
/// the same reading, not the numberless one after the title. Both files are
/// loose in an entry, matching being on.
#[test]
fn a_captured_title_that_declines_the_skip_places_by_the_whole_name() {
    const DIRECTORY: &str = "The Apothecary Diaries_ Maomao's Notes from the Inner Palace";
    let names = [
        "Bivu Bivu Scans_Vol.15 Ch.61 - Fox vs Raccoon Dog_ A Game of Wits.cbz",
        "Bivu Bivu Scans_Vol.15 Ch.60 - The Maomao Hunt.cbz",
    ];
    let paths = names.map(|name| format!("{DIRECTORY}/{name}"));
    let tree = crate::tests::tempdir("chapters-captured-title");
    archives(tree.path(), &paths.each_ref().map(String::as_str), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scanned_root(&conn, tree.path(), None);
    crate::libraries::set_match_by_content(&conn, root.libraries[0], true)
        .expect("switches matching on");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held_files(&conn),
        [
            held(names[1], "member", "raw", None, true),
            held(names[0], "member", "raw", None, true),
        ]
    );
    assert_eq!(
        chapter_of(&conn, names[0]),
        (Some(61.0), Some("filename".to_string()))
    );
    assert_eq!(
        chapter_of(&conn, names[1]),
        (Some(60.0), Some("filename".to_string()))
    );
}

/// A title ending in a chapter word holds no chapter phrase of its own, so its
/// chapters are read and placed by the whole name, matching on or off.
#[test]
fn a_title_ending_in_a_chapter_word_reads_as_before() {
    const SERIES: &str = "Foo The Last Chapter";
    let names = ["01", "02"].map(|n| format!("{SERIES} {n}.cbz"));
    let paths = names.each_ref().map(|name| format!("{SERIES}/{name}"));
    for matching in [true, false] {
        let tree = crate::tests::tempdir("chapters-title-chapter-word");
        archives(tree.path(), &paths.each_ref().map(String::as_str), 2);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = scanned_root(&conn, tree.path(), None);
        crate::libraries::set_match_by_content(&conn, root.libraries[0], matching)
            .expect("switches matching");

        derive::derive(&conn).expect("derives");

        assert_eq!(entry_of(&conn, SERIES), names, "matching {matching}");
        for (name, chapter) in names.iter().zip([1.0, 2.0]) {
            assert_eq!(
                chapter_of(&conn, name),
                (Some(chapter), Some("filename".to_string())),
                "{name}, matching {matching}"
            );
        }
    }
}

/// A directory Manga, matching by content, and Off, not, both reach: matching
/// applies, so its file naming a volume and a chapter goes to the entry though
/// its volume holds a file of its own.
#[test]
fn a_chapter_any_matching_library_reaches_goes_to_the_entry() {
    let tree = crate::tests::tempdir("chapters-vc-two-libraries");
    archives(tree.path(), &["shelf/Series/Series - v18.cbz"], 4);
    archives(tree.path(), &["shelf/Series/Series - v18 c170.cbz"], 3);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "shelf", &["Manga", "Off"], None);
    matching_off(&conn, "Off");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c170.cbz", "member", "raw", None, true),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false),
        ]
    );
}

/// Matching on, volume 18's chapters are its series' entry. Switched off, each
/// joins volume 18 by its name: under the volume file's key as the spares of
/// its copy, under a key of their own as an edition of it. The entry folds
/// into volume 18 and leaves the series page, and the reader's place and note
/// on it move with it rather than being deleted: under a key of their own onto
/// the page they named; under the volume file's key onto the same slot of the
/// volume's copy, which a spare copy's pages stand for (copies design §6).
#[test]
fn an_entry_whose_chapters_all_join_one_volume_folds_into_it_with_its_readers_rows() {
    for chapter_key in [None, Some("en")] {
        let tree = crate::tests::tempdir("chapters-vc-entry-joins");
        let chapters = if chapter_key.is_some() { "en" } else { "raw" };
        archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
        archives(
            tree.path(),
            &[
                &format!("{chapters}/Series/Series - v18 c170.cbz"),
                &format!("{chapters}/Series/Series - v18 c171.cbz"),
            ],
            2,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        if chapter_key.is_some() {
            shelved_in(&conn, tree.path(), "en", &["Manga"], chapter_key);
        }
        derive::derive(&conn).expect("derives");
        let entry = entry_id(&conn, "Series");
        let key = chapter_key.unwrap_or("raw");
        let page = Some(("Series - v18 c171.cbz".to_string(), 1));
        assert_eq!(
            page_at(&conn, entry, key, 3),
            page,
            "the fixture: slot 3 is c171's second page"
        );
        put_progress(
            &conn,
            entry,
            1,
            &Progress {
                edition: key.to_string(),
                slot: 3,
            },
        )
        .expect("a reader's place");
        put_notes(
            &conn,
            entry,
            1,
            &Notes {
                taiyaku_notes: NOTES_VERSION,
                work: "ignored".to_string(),
                notes: vec![Note {
                    text: None,
                    id: "01JEXAMPLE0000000000000000".to_string(),
                    edition: key.to_string(),
                    slot: 3,
                    region: None,
                    color: None,
                    body: "c171's second page".to_string(),
                    created: "2026-12-06T09:00:00Z".to_string(),
                    updated: "2026-12-06T09:00:00Z".to_string(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("a reader's note");
        matching_off(&conn, "Manga");

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            (works(&conn), report.emptied_works, report.unfolded_works),
            (vec![(Some("Series".to_string()), Some(18.0), false)], 1, 0),
            "chapters under {chapter_key:?}: volume 18 alone, the entry folded into it"
        );
        let volume: i64 = conn
            .query_row("SELECT id FROM work", [], |r| r.get(0))
            .expect("volume 18");
        let at = if chapter_key.is_some() {
            page
        } else {
            Some(("Series - v18.cbz".to_string(), 3))
        };
        assert_eq!(
            readers_rows(&conn),
            [("note", volume, at.clone()), ("progress", volume, at)],
            "chapters under {chapter_key:?}: the place and the note on volume 18"
        );
    }
}

#[test]
fn competing_progress_stays_on_both_works_when_an_entry_empties_into_a_volume() {
    // An existing position can name a key that the volume gets when the
    // entry joins it, as well as the key of an already shown volume copy.
    for key in ["raw", "en"] {
        let tree = crate::tests::tempdir("chapters-vc-competing-progress");
        archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
        let chapter_dir = if key == "en" { "en" } else { "raw" };
        archives(
            tree.path(),
            &[&format!("{chapter_dir}/Series/Series - v18 c171.cbz")],
            4,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        if key == "en" {
            shelved_in(&conn, tree.path(), "en", &["Manga"], Some(key));
        }
        derive::derive(&conn).expect("derives");
        let entry = entry_id(&conn, "Series");
        let (volume, series): (i64, i64) = conn
            .query_row(
                "SELECT id, series_id FROM work WHERE volume = 18",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("volume 18");
        for (work, slot, updated, read_count) in [(entry, 1, 200, 3), (volume, 2, 100, 5)] {
            put_progress(
                &conn,
                work,
                1,
                &Progress {
                    edition: key.to_string(),
                    slot,
                },
            )
            .expect("saves the reader's position");
            conn.execute(
                "UPDATE progress SET updated = ?2, completed_at = ?2, read_count = ?3 WHERE work_id = ?1",
                rusqlite::params![work, updated, read_count],
            ).expect("sets distinct reading history");
        }
        put_notes(
            &conn,
            entry,
            1,
            &Notes {
                taiyaku_notes: NOTES_VERSION,
                work: "ignored".to_string(),
                notes: vec![Note {
                    text: None,
                    id: "01JEXAMPLE0000000000000000".to_string(),
                    edition: key.to_string(),
                    slot: 3,
                    region: None,
                    color: None,
                    body: "c171's last page".to_string(),
                    created: "2026-12-06T09:00:00Z".to_string(),
                    updated: "2026-12-06T09:00:00Z".to_string(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("a reader's note");
        let notes = table(&conn, "note");
        let positions = || {
            conn.prepare("SELECT * FROM progress ORDER BY work_id")
                .and_then(|mut stmt| {
                    stmt.query_map([], |row| {
                        (0..row.as_ref().column_count())
                            .map(|index| row.get::<_, rusqlite::types::Value>(index))
                            .collect::<rusqlite::Result<Vec<_>>>()
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()
                })
                .expect("reads both full progress rows")
        };
        let before = positions();
        assert_eq!(before.len(), 2);
        matching_off(&conn, "Manga");

        let report = derive::derive(&conn).expect("derives");

        assert_eq!(
            positions(),
            before,
            "{key}: both saved positions and their history"
        );
        assert_eq!(
            (
                report.emptied_works,
                report.unfolded_works,
                report.lost_positions
            ),
            (0, 1, 0)
        );
        assert_eq!(
            table(&conn, "note"),
            vec![moved(&notes[0], volume, 3)],
            "{key}: the note follows c171 to volume 18"
        );
        assert_eq!(
            (
                report.moved_positions,
                report.moved_notes,
                report.waiting_rows
            ),
            (0, 1, 1),
            "{key}: the entry's position waits, as the reader holds one on volume 18's `{key}`"
        );
        let again = derive::derive(&conn).expect("derives again");
        assert_eq!(
            (
                positions(),
                table(&conn, "note"),
                again.moved_positions,
                again.moved_notes,
                again.waiting_rows
            ),
            (before, vec![moved(&notes[0], volume, 3)], 0, 0, 1),
            "{key}: a second derive moves nothing and finds the position waiting again"
        );
        let (_, cards) =
            crate::browse::one_series(&conn, &crate::account::Access::Every, 1, series, None)
                .expect("opens the series")
                .expect("series is visible");
        assert_eq!(
            cards.iter().map(|card| card.id).collect::<Vec<_>>(),
            [volume]
        );
    }
}

/// Chapters joining different volumes have no single fold target. The entry
/// leaves the series page, and the place and the note on c180's second page
/// follow it to volume 19, each as it was but its work and slot: where c180 is
/// v19's copy aside under `raw`, to the page of v19's file it opens on; where
/// it makes v19's `en`, to its own page there. Volume 18, whose c170 the place
/// lay past, is read under the same key, to the last page that key shows.
#[test]
fn an_entry_whose_chapters_all_join_their_volumes_leaves_the_series_page_and_its_readers_rows_follow_their_pages()
 {
    for chapter_key in [None, Some("en")] {
        let tree = crate::tests::tempdir("chapters-vc-entry-joins-two");
        let key = chapter_key.unwrap_or("raw");
        archives(
            tree.path(),
            &["raw/Series/Series - v18.cbz", "raw/Series/Series - v19.cbz"],
            4,
        );
        archives(
            tree.path(),
            &[
                &format!("{key}/Series/Series - v18 c170.cbz"),
                &format!("{key}/Series/Series - v19 c180.cbz"),
            ],
            2,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        if chapter_key.is_some() {
            shelved_in(&conn, tree.path(), "en", &["Manga"], chapter_key);
        }
        derive::derive(&conn).expect("derives");
        let entry = entry_id(&conn, "Series");
        assert_eq!(
            page_at(&conn, entry, key, 3),
            Some(("Series - v19 c180.cbz".to_string(), 1)),
            "the fixture: slot 3 is c180's second page"
        );
        put_progress(
            &conn,
            entry,
            1,
            &Progress {
                edition: key.to_string(),
                slot: 3,
            },
        )
        .expect("a reader's place");
        put_notes(
            &conn,
            entry,
            1,
            &Notes {
                taiyaku_notes: NOTES_VERSION,
                work: "ignored".to_string(),
                notes: vec![Note {
                    text: None,
                    id: "01JEXAMPLE0000000000000000".to_string(),
                    edition: key.to_string(),
                    slot: 3,
                    region: None,
                    color: None,
                    body: "c180's second page".to_string(),
                    created: "2026-12-06T09:00:00Z".to_string(),
                    updated: "2026-12-06T09:00:00Z".to_string(),
                    stale: false,
                    at: None,
                }],
            },
        )
        .expect("a reader's note");
        let rows = (table(&conn, "progress"), table(&conn, "note"));
        matching_off(&conn, "Manga");

        let report = derive::derive(&conn).expect("derives");

        let series: i64 = conn
            .query_row(
                "SELECT id FROM series WHERE sort_title = 'Series'",
                [],
                |r| r.get(0),
            )
            .expect("the series");
        let (_, cards) =
            crate::browse::one_series(&conn, &crate::account::Access::Every, 1, series, None)
                .expect("opens the series")
                .expect("series is visible");
        assert_eq!(
            cards.iter().map(|card| card.volume).collect::<Vec<_>>(),
            [Some(18.0), Some(19.0)],
            "chapters under {chapter_key:?}: only the two volumes appear on the series page"
        );
        let v19: i64 = conn
            .query_row("SELECT id FROM work WHERE volume = 19", [], |r| r.get(0))
            .expect("volume 19");
        let v18: i64 = conn
            .query_row("SELECT id FROM work WHERE volume = 18", [], |r| r.get(0))
            .expect("volume 18");
        let (page, read_to) = if chapter_key.is_some() {
            (
                Some(("Series - v19 c180.cbz".to_string(), 1)),
                ("Series - v18 c170.cbz", 1),
            )
        } else {
            (
                Some(("Series - v19.cbz".to_string(), 1)),
                ("Series - v18.cbz", 3),
            )
        };
        assert_eq!(
            readers_rows(&conn),
            [
                ("note", v19, page.clone()),
                ("progress", v18, Some((read_to.0.to_string(), read_to.1))),
                ("progress", v19, page)
            ],
            "chapters under {chapter_key:?}: the place and the note on volume 19, volume 18 \
             read"
        );
        let rusqlite::types::Value::Text(updated) = column(&rows.0[0], "updated") else {
            panic!("the place's time");
        };
        let read_at = taiyaku_core::MemberPage {
            sha256: digest_of(&conn, read_to.0),
            nth: 0,
            page: u32::try_from(read_to.1).expect("a page"),
            half: None,
        };
        assert_eq!(
            (table(&conn, "progress"), table(&conn, "note")),
            (
                vec![
                    a_mark(
                        1,
                        v18,
                        key,
                        read_to.1,
                        &read_at,
                        updated,
                        &crate::test_support::save_id(&conn, 1, v18, key).expect("an id")
                    ),
                    moved(&rows.0[0], v19, 1)
                ],
                vec![moved(&rows.1[0], v19, 1)]
            ),
            "chapters under {chapter_key:?}: each row as it was but its work and slot, its \
             anchor untouched; volume 18 read when the place was"
        );
        assert_eq!(
            (
                report.moved_positions,
                report.moved_notes,
                report.waiting_rows,
                report.read_through
            ),
            (1, 1, 0, 1),
            "chapters under {chapter_key:?}"
        );
    }
}

/// A hand volume number on the entry says where it sits in its series, not
/// which book it is: the volume of that number arriving later is a book of
/// its own, so it takes a new row and the entry keeps its row, its chapters
/// and its reader's place.
#[test]
fn a_volume_arriving_at_a_hand_numbered_entrys_number_takes_a_row_of_its_own() {
    let tree = crate::tests::tempdir("chapters-hand-volume");
    archives(
        tree.path(),
        &["S/S - v01.cbz", "S/S - c010.cbz", "S/S - c011.cbz"],
        2,
    );
    let (library, root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
    doc.volume = Some(2.0);
    crate::librarydoc::apply(&conn, entry, &doc).expect("applies the hand number");
    let place = Progress {
        edition: "raw".into(),
        slot: 3,
    };
    put_progress(&conn, entry, 1, &place).expect("saves the reader's place");

    archives(tree.path(), &["S/S - v02.cbz"], 5);
    scan::scan_root(&conn, &root).expect("rescans");
    for pass in ["first", "second"] {
        derive::derive(&conn).expect("derives");

        assert_eq!(
            (entry_id(&conn, "S"), entry_of(&conn, "S")),
            (
                entry,
                vec!["S - c010.cbz".to_string(), "S - c011.cbz".to_string()]
            ),
            "{pass} derive: the entry keeps its row and its chapters"
        );
        let s = Some("S".to_string());
        assert_eq!(
            works(&conn),
            [
                (s.clone(), Some(2.0), true),
                (s.clone(), Some(1.0), false),
                (s, Some(2.0), false)
            ],
            "{pass} derive: volume 2 is a third work"
        );
        assert_eq!(
            scalar(&conn, "SELECT work_id FROM progress"),
            entry,
            "{pass} derive: the reader's place stays on the entry"
        );
    }
}

/// The built-in chapter rule off, and a rule reading a chapter from
/// `S - c010` alone, so every other file is read as no chapter.
fn only_c010_is_a_chapter(conn: &Connection) {
    let builtin = scalar(conn, "SELECT id FROM rule WHERE kind = 'builtin-chapter'");
    let off = crate::rules::RulePatch {
        enabled: Some(false),
        ..Default::default()
    };
    crate::rules::update(conn, builtin, &off).expect("turns the chapter rule off");
    crate::rules::create(
        conn,
        &crate::rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: crate::rules::RuleKind::Regex,
            pattern: "^S - c(?<chapter>010)".to_string(),
            match_on: crate::rules::MatchOn::Name,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .expect("a rule for c010 alone");
}

/// A file a rule stops reading as a chapter leaves the entry as a book with
/// no volume, found by its path where it has no row: never the entry's,
/// which keeps its row, its other chapter and its reader's place.
#[test]
fn a_book_leaving_the_entry_takes_a_row_of_its_own() {
    let tree = crate::tests::tempdir("chapters-unmade");
    archives(tree.path(), &["S/S - c010.cbz", "S/S - c011.cbz"], 2);
    let (library, _root) = derived(tree.path());
    let conn = library.conn();
    let entry = entry_id(&conn, "S");
    let place = Progress {
        edition: "raw".into(),
        slot: 1,
    };
    put_progress(&conn, entry, 1, &place).expect("saves the reader's place");
    only_c010_is_a_chapter(&conn);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        (entry_id(&conn, "S"), entry_of(&conn, "S")),
        (entry, vec!["S - c010.cbz".to_string()]),
        "the entry keeps its row and its chapter"
    );
    let s = Some("S".to_string());
    assert_eq!(
        works(&conn),
        [(s.clone(), None, true), (s, None, false)],
        "c011 is a second work"
    );
    assert_eq!(
        scalar(&conn, "SELECT work_id FROM progress"),
        entry,
        "the reader's place stays on the entry"
    );
}

/// With no entry in its series yet, the entry is found by its files, as a
/// book with no volume is: the row of the book a rule now reads as a chapter
/// becomes the entry, with its reader's place.
#[test]
fn an_entry_with_no_row_takes_the_row_of_a_book_holding_its_chapter() {
    let tree = crate::tests::tempdir("chapters-made");
    archives(tree.path(), &["S/S - c010.cbz", "S/S - c011.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let builtin = scalar(&conn, "SELECT id FROM rule WHERE kind = 'builtin-chapter'");
    let enabled = |on: bool| crate::rules::RulePatch {
        enabled: Some(on),
        ..Default::default()
    };
    crate::rules::update(&conn, builtin, &enabled(false)).expect("turns the chapter rule off");
    let root = scanned_root(&conn, tree.path(), None);
    derive::derive(&conn).expect("derives");
    let s = Some("S".to_string());
    assert_eq!(
        works(&conn),
        [(s.clone(), None, false), (s.clone(), None, false)],
        "the fixture: two books with no volume"
    );
    let book = scalar(
        &conn,
        "SELECT e.work_id FROM edition e JOIN member m ON m.edition_id = e.id
          WHERE m.path LIKE '%/S - c010.cbz'",
    );
    let place = Progress {
        edition: "raw".into(),
        slot: 1,
    };
    put_progress(&conn, book, 1, &place).expect("saves the reader's place");

    crate::rules::update(&conn, builtin, &enabled(true)).expect("turns it back on");
    archives(tree.path(), &["S/S - c012.cbz"], 3);
    scan::scan_root(&conn, &root).expect("rescans");
    derive::derive(&conn).expect("derives");

    assert_eq!(
        (entry_id(&conn, "S"), entry_of(&conn, "S")),
        (
            book,
            ["S - c010.cbz", "S - c011.cbz", "S - c012.cbz"]
                .map(String::from)
                .to_vec()
        ),
        "c010's book is the entry"
    );
    assert_eq!(
        scalar(&conn, "SELECT work_id FROM progress"),
        book,
        "the reader's place stays on that row"
    );
}

/// Found by its path in an edition other than the entry's hub: where every
/// other file the entry held is gone, the book still takes no entry's row.
/// The entry's edition c011 left goes, and the reader's place on c011
/// follows it to the book's row.
#[test]
fn a_book_holding_an_emptied_entrys_last_file_takes_a_row_of_its_own() {
    let tree = crate::tests::tempdir("chapters-unmade");
    archives(tree.path(), &["raw/S/S - c011.cbz"], 2);
    archives(tree.path(), &["en/S/S - c010.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // One library, as an entry holds the chapters one set of libraries reaches (O837).
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    let en_root = shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
    derive::derive(&conn).expect("derives");
    let entry = entry_id(&conn, "S");
    assert_eq!(
        entry_of(&conn, "S"),
        ["S - c010.cbz", "S - c011.cbz"],
        "the fixture: one entry, c010 under its hub `en`"
    );
    let place = Progress {
        edition: "raw".into(),
        slot: 1,
    };
    put_progress(&conn, entry, 1, &place).expect("saves the reader's place");
    let before = table(&conn, "progress");
    std::fs::remove_file(tree.path().join("en/S/S - c010.cbz")).expect("c010 goes");
    scan::scan_root(&conn, &en_root).expect("rescans");
    only_c010_is_a_chapter(&conn);

    derive::derive(&conn).expect("derives");

    let s = Some("S".to_string());
    assert_eq!(
        works(&conn),
        [(s.clone(), None, true), (s, None, false)],
        "the entry's row is still an entry, and c011 a second work"
    );
    let book = scalar(&conn, "SELECT id FROM work WHERE chapter_entry = 0");
    assert_eq!(
        (entry_id(&conn, "S"), table(&conn, "progress")),
        (entry, vec![moved(&before[0], book, 1)]),
        "the entry keeps its row, and the reader's place follows c011 to the book's"
    );
}

/// `S - v01` beside an entry holding `S - c011` alone, with a reader's
/// place on the entry, and a rule reading c010 alone as a chapter, so the
/// next derive reads c011 as a book.
fn a_one_file_entry_read_as_a_book(tree: &Path) -> (Library, i64) {
    archives(tree, &["S/S - v01.cbz"], 3);
    archives(tree, &["S/S - c011.cbz"], 2);
    let (library, _root) = derived(tree);
    let entry = {
        let conn = library.conn();
        let entry = entry_id(&conn, "S");
        assert_eq!(
            titles_of(&conn, entry).0,
            "Chapter 11",
            "the fixture: the entry is titled by its chapter"
        );
        let place = Progress {
            edition: "raw".into(),
            slot: 1,
        };
        put_progress(&conn, entry, 1, &place).expect("saves the reader's place");
        only_c010_is_a_chapter(&conn);
        entry
    };
    (library, entry)
}

/// That entry gives the book its row, by content: the row keeps its slug, as
/// a row the import finds does, and its reader's place, and is titled by its
/// file, since the entry's title named chapters it no longer holds.
#[test]
fn an_entry_whose_one_file_is_now_a_book_is_titled_by_that_file() {
    let tree = crate::tests::tempdir("chapters-one-file-book");
    let (library, entry) = a_one_file_entry_read_as_a_book(tree.path());
    let conn = library.conn();
    let s = Some("S".to_string());
    for pass in ["first", "second"] {
        derive::derive(&conn).expect("derives");

        assert_eq!(
            works(&conn),
            [(s.clone(), None, false), (s.clone(), Some(1.0), false)],
            "{pass} derive: the entry's row is the book"
        );
        assert_eq!(
            titles_of(&conn, entry),
            (
                "S - c011".to_string(),
                Some("S - c011".to_string()),
                "s-chapters".to_string()
            ),
            "{pass} derive: titled by its file, under the slug it had"
        );
        assert_eq!(
            scalar(&conn, "SELECT work_id FROM progress"),
            entry,
            "{pass} derive: the reader's place stays on that row"
        );
    }
}

/// A hand title on that entry stands, over the book's derived title.
#[test]
fn a_hand_title_outlives_its_entry_becoming_a_book() {
    let tree = crate::tests::tempdir("chapters-one-file-book-titled");
    let (library, entry) = a_one_file_entry_read_as_a_book(tree.path());
    let conn = library.conn();
    let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
    doc.title = Some("Side Story".to_string());
    crate::librarydoc::apply(&conn, entry, &doc).expect("a person titles the entry");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        (works(&conn)[0].2, titles_of(&conn, entry)),
        (
            false,
            (
                "Side Story".to_string(),
                Some("S - c011".to_string()),
                "s-chapters".to_string()
            )
        ),
        "the hand title stands over the book's derived title"
    );
}

/// Numbered by hand, that entry's row is titled by its file all the same:
/// its title named its chapters, which a number does not change.
#[test]
fn a_hand_numbered_entry_whose_one_file_is_now_a_book_is_titled_by_it() {
    let tree = crate::tests::tempdir("chapters-one-file-book-numbered");
    let (library, entry) = a_one_file_entry_read_as_a_book(tree.path());
    let conn = library.conn();
    let mut doc = crate::librarydoc::of(&conn, entry).expect("projects");
    doc.volume = Some(2.0);
    crate::librarydoc::apply(&conn, entry, &doc).expect("applies the hand number");

    derive::derive(&conn).expect("derives");

    let s = Some("S".to_string());
    assert_eq!(
        (works(&conn)[0].clone(), titles_of(&conn, entry).0),
        ((s, Some(2.0), false), "S - c011".to_string()),
        "volume 2 is the book, titled by its file"
    );
}

/// A volume whose file was a chapter of the entry, with the entry's other
/// chapter joined to it by name, hashes its files to the entry's key: it is
/// still a book of its own, and the entry keeps its row, while the reader's
/// place on c171's second page follows it to the volume's file.
#[test]
fn a_volume_hashing_to_an_entrys_key_takes_a_row_of_its_own() {
    let tree = crate::tests::tempdir("chapters-renamed-volume");
    archives(tree.path(), &["raw/Series/Series - v18 c170.cbz"], 2);
    archives(tree.path(), &["raw/Series/Series - c171.cbz"], 4);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    matching_off(&conn, "Manga");
    derive::derive(&conn).expect("derives");
    let entry = entry_id(&conn, "Series");
    let place = Progress {
        edition: "raw".into(),
        slot: 3,
    };
    put_progress(&conn, entry, 1, &place).expect("saves the reader's place");
    std::fs::rename(
        tree.path().join("raw/Series/Series - c171.cbz"),
        tree.path().join("raw/Series/Series - v18.cbz"),
    )
    .expect("c171 was volume 18");
    scan::scan_root(&conn, &root).expect("rescans");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held_files(&conn),
        [
            held("Series - v18 c170.cbz", "spare", "raw", Some(18.0), false),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false)
        ],
        "the fixture: volume 18 holds both files, c170 as a spare"
    );
    let s = Some("Series".to_string());
    assert_eq!(
        works(&conn),
        [(s.clone(), None, true), (s, Some(18.0), false)],
        "volume 18 is a second work"
    );
    let volume = scalar(&conn, "SELECT id FROM work WHERE volume = 18");
    assert_eq!(
        (titles_of(&conn, entry).2, titles_of(&conn, volume).2),
        ("series-chapters".to_string(), "series-v18".to_string()),
        "each keeps a slug of its own"
    );
    assert_eq!(
        readers_rows(&conn),
        [(
            "progress",
            volume,
            Some(("Series - v18.cbz".to_string(), 1))
        )],
        "the reader's place on volume 18, at the page it named"
    );
}

/// O243(c) reached by the matching toggle. With matching off, c170 and c171
/// join volume 18 by name under a key of their own, beside an entry holding
/// c169 and c172; switched back on, they join that entry, and the edition
/// they leave on the volume goes, as a Split back will take it (design §7).
/// A place on c171 follows it to the entry, on the page it named. Where the
/// reader already holds a place on the entry's `en`, the volume's waits
/// under its key as it was, found again on every derive.
#[test]
fn switching_matching_back_on_retires_the_chapters_edition_on_its_volume() {
    for reading_the_entry in [false, true] {
        let tree = crate::tests::tempdir("chapters-toggle");
        archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
        archives(
            tree.path(),
            &[
                "en/Series/Series - c169.cbz",
                "en/Series/Series - v18 c170.cbz",
                "en/Series/Series - v18 c171.cbz",
                "en/Series/Series - c172.cbz",
            ],
            3,
        );
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
        shelved_in(&conn, tree.path(), "en", &["Manga"], Some("en"));
        matching_off(&conn, "Manga");
        derive::derive(&conn).expect("derives");
        let sorted = |mut files: Vec<Held>| {
            files.sort_by(|a, b| a.partial_cmp(b).expect("no NaN volume"));
            files
        };
        assert_eq!(
            sorted(held_files(&conn)),
            [
                held("Series - c169.cbz", "member", "en", None, true),
                held("Series - c172.cbz", "member", "en", None, true),
                held("Series - v18 c170.cbz", "member", "en", Some(18.0), false),
                held("Series - v18 c171.cbz", "member", "en", Some(18.0), false),
                held("Series - v18.cbz", "member", "raw", Some(18.0), false),
            ],
            "the fixture: c170 and c171 joined volume 18 by name"
        );
        let entry = entry_id(&conn, "Series");
        let volume = scalar(&conn, "SELECT id FROM work WHERE volume = 18");
        assert_eq!(
            (
                page_at(&conn, volume, "en", 4),
                page_at(&conn, entry, "en", 1)
            ),
            (
                Some(("Series - v18 c171.cbz".to_string(), 1)),
                Some(("Series - c169.cbz".to_string(), 1))
            ),
            "the fixture: slot 4 of volume 18's `en` is c171's second page, slot 1 of the \
             entry's c169's"
        );
        put_progress(
            &conn,
            volume,
            1,
            &Progress {
                edition: "en".to_string(),
                slot: 4,
            },
        )
        .expect("a reader's place on c171");
        if reading_the_entry {
            put_progress(
                &conn,
                entry,
                1,
                &Progress {
                    edition: "en".to_string(),
                    slot: 1,
                },
            )
            .expect("a reader's place on c169");
        }
        let before = table(&conn, "progress");
        let id = scalar(&conn, "SELECT id FROM library WHERE name = 'Manga'");
        crate::libraries::set_match_by_content(&conn, id, true).expect("switches matching on");

        for pass in 1..=3 {
            let report = derive::derive(&conn).expect("derives");

            assert_eq!(
                (
                    sorted(held_files(&conn)),
                    report.retired_editions,
                    report.kept_editions
                ),
                (
                    vec![
                        held("Series - c169.cbz", "member", "en", None, true),
                        held("Series - c172.cbz", "member", "en", None, true),
                        held("Series - v18 c170.cbz", "member", "en", None, true),
                        held("Series - v18 c171.cbz", "member", "en", None, true),
                        held("Series - v18.cbz", "member", "raw", Some(18.0), false),
                    ],
                    usize::from(pass == 1),
                    0
                ),
                "reading the entry: {reading_the_entry}, derive {pass}: the entry holds every \
                 chapter, and volume 18 its own file alone"
            );
            if reading_the_entry {
                assert_eq!(
                    (
                        table(&conn, "progress"),
                        report.moved_positions,
                        report.waiting_rows
                    ),
                    (before.clone(), 0, 1),
                    "derive {pass}: the volume's place waits under `en`, which it holds no \
                     edition of, as the reader holds one on the entry's"
                );
            } else {
                assert_eq!(
                    (
                        table(&conn, "progress"),
                        readers_rows(&conn),
                        report.moved_positions,
                        report.waiting_rows
                    ),
                    (
                        vec![moved(&before[0], entry, 7)],
                        vec![(
                            "progress",
                            entry,
                            Some(("Series - v18 c171.cbz".to_string(), 1))
                        )],
                        usize::from(pass == 1),
                        0
                    ),
                    "derive {pass}: the place on c171 is on the entry's `en`, on the page it \
                     named, its anchor untouched"
                );
            }
        }
    }
}

/// The toggle with the chapters beside volume 18's file, under `raw`. With
/// matching off, c170 and c171 join volume 18 by name as copies aside of its
/// own file, and the place on c171's second page follows onto the volume, at
/// the page of `v18.cbz` it opens; switched back on, they rejoin the entry,
/// and the place follows c171 back to its page there. Another reader's place
/// on the volume's own file stays.
#[test]
fn switching_matching_back_on_takes_a_place_on_a_volumes_chapter_copy_back_to_the_entry() {
    let tree = crate::tests::tempdir("chapters-toggle-aside");
    archives(tree.path(), &["raw/Series/Series - v18.cbz"], 4);
    archives(
        tree.path(),
        &[
            "raw/Series/Series - c169.cbz",
            "raw/Series/Series - v18 c170.cbz",
            "raw/Series/Series - v18 c171.cbz",
            "raw/Series/Series - c172.cbz",
        ],
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "raw", &["Manga"], None);
    derive::derive(&conn).expect("derives");
    let entry = entry_id(&conn, "Series");
    let volume = scalar(&conn, "SELECT id FROM work WHERE volume = 18");
    assert_eq!(
        (
            page_at(&conn, entry, "raw", 7),
            page_at(&conn, volume, "raw", 2)
        ),
        (
            Some(("Series - v18 c171.cbz".to_string(), 1)),
            Some(("Series - v18.cbz".to_string(), 2))
        ),
        "the fixture: slot 7 of the entry's `raw` is c171's second page, slot 2 of volume \
         18's v18.cbz's third"
    );
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
        [],
    )
    .expect("a second reader");
    for (work, user, slot) in [(entry, 1, 7), (volume, 2, 2)] {
        put_progress(
            &conn,
            work,
            user,
            &Progress {
                edition: "raw".to_string(),
                slot,
            },
        )
        .expect("a reader's place");
    }
    let rows = table(&conn, "progress");
    matching_off(&conn, "Manga");

    derive::derive(&conn).expect("derives");

    assert_eq!(
        held_files(&conn),
        [
            held("Series - c169.cbz", "member", "raw", None, true),
            held("Series - c172.cbz", "member", "raw", None, true),
            held("Series - v18 c170.cbz", "spare", "raw", Some(18.0), false),
            held("Series - v18 c171.cbz", "spare", "raw", Some(18.0), false),
            held("Series - v18.cbz", "member", "raw", Some(18.0), false),
        ],
        "the fixture: c170 and c171 joined volume 18 by name, aside"
    );
    assert_eq!(
        table(&conn, "progress"),
        [moved(&rows[0], volume, 3), rows[1].clone()],
        "matching off: the place on c171 is on volume 18, at the page of v18.cbz it opens"
    );
    let id = scalar(&conn, "SELECT id FROM library WHERE name = 'Manga'");
    crate::libraries::set_match_by_content(&conn, id, true).expect("switches matching on");

    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives");

        let mut pages = readers_rows(&conn);
        pages.sort();
        assert_eq!(
            (
                table(&conn, "progress"),
                pages,
                report.moved_positions,
                report.waiting_rows
            ),
            (
                vec![moved(&rows[0], entry, 7), rows[1].clone()],
                vec![
                    (
                        "progress",
                        entry,
                        Some(("Series - v18 c171.cbz".to_string(), 1))
                    ),
                    (
                        "progress",
                        volume,
                        Some(("Series - v18.cbz".to_string(), 2))
                    ),
                ],
                usize::from(pass == 1),
                0
            ),
            "derive {pass}: the place on c171 is back on the entry, on the page it named, its \
             anchor untouched, and the place on v18.cbz stays"
        );
    }
}

/// Library `name`'s id.
fn library_id(conn: &Connection, name: &str) -> i64 {
    crate::libraries::id_of(conn, name)
        .expect("looks the library up")
        .unwrap_or_else(|| panic!("a library {name}"))
}

/// One of a series' chapter entries: the names of the libraries its row is
/// addressed by ([`crate::tests::libraries_named`]), and its members' file
/// names by edition key, then ordinal.
type LibraryEntry = (Option<String>, Vec<String>);

/// `series`' chapter entries, oldest row first, with their ids.
pub(super) fn entries_of(conn: &Connection, series: &str) -> Vec<(i64, LibraryEntry)> {
    let rows: Vec<(i64, Option<String>)> = conn
        .prepare(
            "SELECT w.id, w.entry_libraries FROM work w
               JOIN series s ON s.id = w.series_id
              WHERE w.chapter_entry = 1 AND s.sort_title = ?1 ORDER BY w.id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([series], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .expect("reads the entries");
    rows.into_iter()
        .map(|(id, address)| {
            let library = crate::tests::libraries_named(conn, address.as_deref());
            let paths: Vec<String> = conn
                .prepare(
                    "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
                      WHERE e.work_id = ?1 ORDER BY e.key, m.ordinal",
                )
                .and_then(|mut stmt| stmt.query_map([id], |r| r.get(0))?.collect())
                .expect("reads the members");
            (
                id,
                (library, paths.iter().map(|path| file_name(path)).collect()),
            )
        })
        .collect()
}

/// [`entries_of`] without the ids.
fn entries(conn: &Connection, series: &str) -> Vec<LibraryEntry> {
    entries_of(conn, series)
        .into_iter()
        .map(|(_, entry)| entry)
        .collect()
}

pub(super) fn in_library(library: &str, members: &[&str]) -> LibraryEntry {
    in_libraries(&[library], members)
}

/// An entry keyed by `libraries`, named as [`entries_of`] names them.
fn in_libraries(libraries: &[&str], members: &[&str]) -> LibraryEntry {
    (
        Some(libraries.join("+")),
        members.iter().map(|name| (*name).to_string()).collect(),
    )
}

/// `root` moved from library Source to library Target.
pub(super) fn moved_to_target(conn: &Connection, root: &scan::Root) {
    crate::relocate::move_root(
        conn,
        root.id,
        library_id(conn, "Source"),
        crate::relocate::Target::Library(library_id(conn, "Target")),
    )
    .expect("moves the directory to Target");
}

/// O837's ruling: each library gets its own chapter entry for a series,
/// holding that library's chapters alone and titled by their numbers.
#[test]
fn each_library_gets_its_own_chapter_entry_for_a_series() {
    let tree = crate::tests::tempdir("chapters-per-library");
    archives(
        tree.path(),
        &["a/S/S - c001.cbz", "a/S/S - c002.cbz", "a/S/S - c003.cbz"],
        2,
    );
    archives(
        tree.path(),
        &["b/S/S - c010.cbz", "b/S/S - c011.cbz", "b/S/S - c012.cbz"],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "a", &["A"], None);
    shelved_in(&conn, tree.path(), "b", &["B"], None);

    derive::derive(&conn).expect("derives");

    let held = entries_of(&conn, "S");
    assert_eq!(
        held.iter()
            .map(|(_, entry)| entry.clone())
            .collect::<Vec<_>>(),
        [
            in_library("A", &["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"]),
            in_library("B", &["S - c010.cbz", "S - c011.cbz", "S - c012.cbz"]),
        ],
        "one entry in each library, holding that library's chapters"
    );
    let named: Vec<(String, String)> = held
        .iter()
        .map(|(id, _)| {
            let (title, _, slug) = titles_of(&conn, *id);
            (title, slug)
        })
        .collect();
    assert_eq!(
        named,
        [
            ("Chapters 1–3".to_string(), "s-chapters".to_string()),
            ("Chapters 10–12".to_string(), "s-chapters-2".to_string()),
        ],
        "each titled by its own chapters' numbers"
    );
}

#[test]
fn a_librarys_two_directories_share_one_entry() {
    let tree = crate::tests::tempdir("chapters-library-two-directories");
    archives(
        tree.path(),
        &["one/S/S - c001.cbz", "one/S/S - c002.cbz"],
        2,
    );
    archives(tree.path(), &["two/S/S - c003.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "one", &["A"], None);
    shelved_in(&conn, tree.path(), "two", &["A"], None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        entries(&conn, "S"),
        [in_library(
            "A",
            &["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"]
        )]
    );
}

/// O837's ruling of 2026-12-10: a directory in two libraries files its
/// chapters under one entry for both, so each library's page shows that entry
/// whole, and the younger library's own directory keeps an entry of its own.
#[test]
fn a_shared_directorys_chapters_form_one_entry_for_the_libraries_sharing_it() {
    let tree = crate::tests::tempdir("chapters-shared-directory");
    archives(
        tree.path(),
        &["shared/S/S - c001.cbz", "shared/S/S - c002.cbz"],
        2,
    );
    archives(tree.path(), &["own/S/S - c010.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "shared", &["Manga", "Extra"], None);
    shelved_in(&conn, tree.path(), "own", &["Extra"], None);

    derive::derive(&conn).expect("derives");

    assert_eq!(
        entries(&conn, "S"),
        [
            in_libraries(&["Manga", "Extra"], &["S - c001.cbz", "S - c002.cbz"]),
            in_library("Extra", &["S - c010.cbz"]),
        ]
    );
}

/// Library Outer at `m`, holding `S - c001`, and library Kids at `m/Kids`,
/// holding `S - c010`, each walked, with Outer's patterns excluding `Kids`
/// where `excluded`. Answers Outer's directory.
fn outer_and_kids(excluded: bool) -> (crate::tests::TempDir, Library, scan::Root) {
    let top = crate::tests::tempdir("chapters-nested-library");
    let m = top.path().join("m");
    archives(&m, &["S/S - c001.cbz", "Kids/S/S - c010.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let outer = {
        let conn = library.conn();
        let outer = scan::add_root_checked_in(&conn, &m, scan::InLibrary::Named("Outer"))
            .expect("adds Outer")
            .root;
        scan::scan_root(&conn, &outer).expect("walks m");
        let kids =
            scan::add_root_checked_in(&conn, &m.join("Kids"), scan::InLibrary::Named("Kids"))
                .expect("adds Kids")
                .root;
        scan::scan_root(&conn, &kids).expect("Kids takes its rows over");
        if excluded {
            excludes_kids(&conn, &outer);
        }
        outer
    };
    (top, library, outer)
}

/// Outer's directory made to exclude `Kids`, as a person edits its patterns.
fn excludes_kids(conn: &Connection, outer: &scan::Root) {
    scan::update_root(
        conn,
        outer.id,
        &scan::RootPatch {
            exclude_globs: Some(Some("Kids/".to_string())),
            ..Default::default()
        },
    )
    .expect("Outer excludes Kids");
}

/// O837's ruling of 2026-12-10 through a nested library: every library
/// reaching Kids' directory shares its chapters' entry, so Outer's page shows
/// it whole. Reach is the outer directory's to decide, by its own patterns:
/// where they exclude Kids, the entry is Kids' alone, and an exclude edited
/// later re-keys the entry's row on the next derive.
#[test]
fn a_nested_directorys_chapters_form_one_entry_for_every_library_reaching_it() {
    let (_top, library, outer) = outer_and_kids(false);
    let conn = library.conn();
    derive::derive(&conn).expect("derives");
    let reached = entries_of(&conn, "S");
    assert_eq!(
        reached
            .iter()
            .map(|(_, entry)| entry.clone())
            .collect::<Vec<_>>(),
        [
            in_library("Outer", &["S - c001.cbz"]),
            in_libraries(&["Outer", "Kids"], &["S - c010.cbz"]),
        ],
        "Outer reaches Kids' directory, so Kids' chapter is the entry of both"
    );

    {
        let (_top, library, _) = outer_and_kids(true);
        let conn = library.conn();
        derive::derive(&conn).expect("derives");
        assert_eq!(
            entries(&conn, "S"),
            [
                in_library("Outer", &["S - c001.cbz"]),
                in_library("Kids", &["S - c010.cbz"]),
            ],
            "Outer's patterns exclude Kids' directory, so Kids alone reaches it"
        );
    }

    excludes_kids(&conn, &outer);
    derive::derive(&conn).expect("derives after the exclude");
    assert_eq!(
        entries_of(&conn, "S"),
        [
            (reached[0].0, in_library("Outer", &["S - c001.cbz"])),
            (reached[1].0, in_library("Kids", &["S - c010.cbz"])),
        ],
        "the next derive re-keys Kids' entry on its own row"
    );
}

/// Each library's entry is found at its own address. B's entry is the older
/// row and A, the older library, is written first, so an address blind to the
/// library would hand A's group B's row once no content key names either.
#[test]
fn each_librarys_entry_keeps_its_row_when_every_chapter_changes() {
    let tree = crate::tests::tempdir("chapters-per-library-renewed");
    archives(tree.path(), &["b/S/S - c010.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let a = shelved_in(&conn, tree.path(), "a", &["A"], None);
    let b = shelved_in(&conn, tree.path(), "b", &["B"], None);
    derive::derive(&conn).expect("derives B's chapter");
    archives(tree.path(), &["a/S/S - c001.cbz"], 2);
    scan::scan_root(&conn, &a).expect("rescans a");
    derive::derive(&conn).expect("derives A's chapter");
    let before = entries_of(&conn, "S");
    assert_eq!(
        before
            .iter()
            .map(|(_, entry)| entry.clone())
            .collect::<Vec<_>>(),
        [
            in_library("B", &["S - c010.cbz"]),
            in_library("A", &["S - c001.cbz"]),
        ],
        "the fixture: B's entry is the older row"
    );

    std::fs::remove_file(tree.path().join("a/S/S - c001.cbz")).expect("A's chapter goes");
    std::fs::remove_file(tree.path().join("b/S/S - c010.cbz")).expect("B's chapter goes");
    archives(tree.path(), &["a/S/S - c002.cbz", "b/S/S - c011.cbz"], 3);
    scan::scan_root(&conn, &a).expect("rescans a");
    scan::scan_root(&conn, &b).expect("rescans b");
    derive::derive(&conn).expect("derives again");

    assert_eq!(
        entries_of(&conn, "S"),
        [
            (before[0].0, in_library("B", &["S - c011.cbz"])),
            (before[1].0, in_library("A", &["S - c002.cbz"])),
        ],
        "each library's entry on its own row"
    );
}

/// Moved chapters meet their old entry's row by their files, but Source's
/// group stands at that row's address, so they take a row of their own.
/// Target, the older library, is written first, while the row still holds them.
#[test]
fn an_entry_never_takes_another_librarys_entry_row_by_its_files() {
    let tree = crate::tests::tempdir("chapters-moved-part");
    archives(
        tree.path(),
        &["d/S/S - c001.cbz", "d/S/S - c002.cbz", "e/S/S - c003.cbz"],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "t", &["Target"], None);
    let d = shelved_in(&conn, tree.path(), "d", &["Source"], None);
    shelved_in(&conn, tree.path(), "e", &["Source"], None);
    derive::derive(&conn).expect("derives");
    let row = entry_id(&conn, "S");
    moved_to_target(&conn, &d);

    derive::derive(&conn).expect("derives after the move");

    assert_eq!(
        entries_of(&conn, "S")
            .into_iter()
            .map(|(id, entry)| (id == row, entry))
            .collect::<Vec<_>>(),
        [
            (true, in_library("Source", &["S - c003.cbz"])),
            (
                false,
                in_library("Target", &["S - c001.cbz", "S - c002.cbz"])
            ),
        ],
        "Source keeps its row with e's chapter, and d's chapters are Target's new entry"
    );
}

/// A Move taking every chapter of a library's entry leaves its row to the
/// target library's entry, stamped with that library, whether Source keeps a
/// directory or the move empties Source, which is then deleted. No group
/// stands at the row's address, so where a chapter arriving with the move
/// leaves no content key naming the row, its files find it.
#[test]
fn a_moved_directory_that_held_its_librarys_only_chapters_keeps_its_entrys_row() {
    for (source_stays, change) in [
        (false, "none"),
        (false, "grows"),
        (true, "none"),
        (true, "grows"),
    ] {
        let tree = crate::tests::tempdir("chapters-moved-whole");
        archives(tree.path(), &["d/S/S - c001.cbz", "d/S/S - c002.cbz"], 2);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "t", &["Target"], None);
        let d = shelved_in(&conn, tree.path(), "d", &["Source"], None);
        if source_stays {
            shelved_in(&conn, tree.path(), "kept", &["Source"], None);
        }
        derive::derive(&conn).expect("derives");
        let row = entry_id(&conn, "S");
        let slug = titles_of(&conn, row).2;
        conn.execute(
            "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
            [row],
        )
        .expect("someone is reading the entry");
        moved_to_target(&conn, &d);
        let expected: &[&str] = match change {
            "grows" => {
                archives(tree.path(), &["d/S/S - c003.cbz"], 2);
                &["S - c001.cbz", "S - c002.cbz", "S - c003.cbz"]
            }
            _ => &["S - c001.cbz", "S - c002.cbz"],
        };
        scan::scan_root(&conn, &d).expect("rescans d");
        assert_eq!(
            scalar(&conn, "SELECT count(*) FROM library WHERE name = 'Source'"),
            i64::from(source_stays),
            "the fixture: the move empties Source only where it keeps no directory"
        );

        derive::derive(&conn).expect("derives after the move");

        let slug_now: Option<String> = rusqlite::OptionalExtension::optional(conn.query_row(
            "SELECT slug FROM work WHERE id = ?1",
            [row],
            |r| r.get(0),
        ))
        .expect("reads the row's slug");
        assert_eq!(
            (
                entries_of(&conn, "S"),
                slug_now,
                scalar(&conn, "SELECT work_id FROM progress"),
            ),
            (vec![(row, in_library("Target", expected))], Some(slug), row),
            "Source stays: {source_stays}, chapters {change}: the row, its slug and the \
             reader's place, now Target's entry"
        );
    }
}

/// A row whose library a Move deleted keeps that library's id as its
/// address, and as an id is never reused (015) no group stands there again:
/// the row is found only by its files. Where every chapter it held is
/// replaced, none finds it, so it stays with its slug and its reader's place,
/// and neither X's entry, gaining its first chapter of S in the same derive,
/// nor Target's, holding the directory's new chapters, takes it: each takes a
/// new row.
#[test]
fn an_entry_row_whose_library_was_deleted_is_found_only_by_its_files() {
    let tree = crate::tests::tempdir("chapters-unaddressed-row");
    archives(tree.path(), &["d/S/S - c001.cbz", "d/S/S - c002.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let x = shelved_in(&conn, tree.path(), "x", &["X"], None);
    shelved_in(&conn, tree.path(), "t", &["Target"], None);
    let d = shelved_in(&conn, tree.path(), "d", &["Source"], None);
    let source = library_id(&conn, "Source");
    derive::derive(&conn).expect("derives");
    let row = entry_id(&conn, "S");
    let slug = titles_of(&conn, row).2;
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (1, ?1, 'raw', 2)",
        [row],
    )
    .expect("someone is reading Source's entry");
    moved_to_target(&conn, &d);
    for name in ["S - c001.cbz", "S - c002.cbz"] {
        std::fs::remove_file(tree.path().join("d/S").join(name)).expect("the old chapter goes");
    }
    archives(
        tree.path(),
        &["d/S/S - c003.cbz", "d/S/S - c004.cbz", "x/S/S - c010.cbz"],
        3,
    );
    scan::scan_root(&conn, &d).expect("rescans d");
    scan::scan_root(&conn, &x).expect("rescans x");
    assert_eq!(
        scalar(&conn, "SELECT count(*) FROM library WHERE name = 'Source'"),
        0,
        "the fixture: the move empties Source, which goes"
    );

    derive::derive(&conn).expect("derives after the move");

    let slug_now: Option<String> = rusqlite::OptionalExtension::optional(conn.query_row(
        "SELECT slug FROM work WHERE id = ?1",
        [row],
        |r| r.get(0),
    ))
    .expect("reads the row's slug");
    assert_eq!(
        (
            entries_of(&conn, "S")
                .into_iter()
                .map(|(id, entry)| (id == row, entry))
                .collect::<Vec<_>>(),
            slug_now,
            scalar(&conn, "SELECT work_id FROM progress"),
        ),
        (
            vec![
                (
                    true,
                    in_library(&format!("#{source}"), &["S - c001.cbz", "S - c002.cbz"])
                ),
                (false, in_library("X", &["S - c010.cbz"])),
                (
                    false,
                    in_library("Target", &["S - c003.cbz", "S - c004.cbz"])
                ),
            ],
            Some(slug),
            row
        ),
        "the row keeps Source's address, its slug and the reader's place, and X's and \
         Target's chapters each take a new row"
    );
}

/// Moved chapters join the entry the target library holds, which keeps its
/// row; the emptied entry, the older row, folds into it, and a place on it
/// lands on the page it named.
#[test]
fn moved_chapters_join_the_target_librarys_entry_and_the_emptied_one_folds_into_it() {
    let tree = crate::tests::tempdir("chapters-moved-join");
    archives(tree.path(), &["d/S/S - c001.cbz", "d/S/S - c002.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let d = shelved_in(&conn, tree.path(), "d", &["Source"], None);
    derive::derive(&conn).expect("derives Source's chapters");
    let emptied = entry_id(&conn, "S");
    archives(tree.path(), &["t/S/S - c010.cbz"], 2);
    shelved_in(&conn, tree.path(), "t", &["Target"], None);
    derive::derive(&conn).expect("derives Target's chapter");
    let target = entries_of(&conn, "S")
        .into_iter()
        .find(|(_, (library, _))| library.as_deref() == Some("Target"))
        .map(|(id, _)| id)
        .expect("the fixture: Target's entry");
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [emptied], |r| {
            r.get(0)
        })
        .expect("Source's entry");
    put_progress(
        &conn,
        emptied,
        1,
        &Progress {
            edition: hub.clone(),
            slot: 3,
        },
    )
    .expect("a reader's place");
    let page = Some(("S - c002.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, emptied, &hub, 3),
        page,
        "the fixture: slot 3 is c002's second page"
    );
    moved_to_target(&conn, &d);

    derive::derive(&conn).expect("derives after the move");

    assert_eq!(
        (entries_of(&conn, "S"), readers_rows(&conn)),
        (
            vec![(
                target,
                in_library("Target", &["S - c001.cbz", "S - c002.cbz", "S - c010.cbz"])
            )],
            vec![("progress", target, page)]
        ),
        "Target's entry keeps its row and takes d's chapters, and the place on the emptied \
         entry lands on it"
    );
}

/// `a` relinked to One, the older library, and the series' one entry filed
/// under Two, as migration 42 files a row most of whose chapters are Two's.
fn filed_under_two(conn: &Connection, a: &scan::Root) -> i64 {
    conn.execute(
        "UPDATE library_root SET library_id = ?2 WHERE root_id = ?1",
        rusqlite::params![a.id, library_id(conn, "One")],
    )
    .expect("relinks a to One");
    let row = entry_id(conn, "S");
    conn.execute(
        "UPDATE work SET entry_libraries = ?2 WHERE id = ?1",
        rusqlite::params![
            row,
            crate::chapter_entry::address(&[library_id(conn, "Two")])
        ],
    )
    .expect("files the entry under Two, as migration 42 does");
    row
}

/// A 5c-1 store's entry spanning libraries, as migration 42 files it: one
/// row holding One's `a` chapters c001–c002 and Two's `b` chapters
/// c003–c005, under Two, which holds most of them. Only a derive writes the
/// row's hub, content key and title, and this one files a chapter by its
/// library, so `a` is derived in Two and then relinked to One, the older
/// library. Two's chapters come first, so the hub is Two's edition. The row
/// is filed by the migration's rule rather than that derive's, and titled by
/// hand.
fn spanning_entry(conn: &Connection, tree: &Path, a_key: Option<&str>) -> i64 {
    shelved_in(conn, tree, "one", &["One"], None);
    archives(
        tree,
        &["b/S/S - c003.cbz", "b/S/S - c004.cbz", "b/S/S - c005.cbz"],
        2,
    );
    shelved_in(conn, tree, "b", &["Two"], None);
    derive::derive(conn).expect("derives Two's chapters");
    archives(tree, &["a/S/S - c001.cbz", "a/S/S - c002.cbz"], 2);
    let a = shelved_in(conn, tree, "a", &["Two"], a_key);
    derive::derive(conn).expect("derives the entry whole");
    let row = filed_under_two(conn, &a);
    let mut doc = crate::librarydoc::of(conn, row).expect("projects");
    doc.title = Some("Early run".to_string());
    crate::librarydoc::apply(conn, row, &doc).expect("applies the hand title");
    let hub: String = conn
        .query_row("SELECT hub FROM work WHERE id = ?1", [row], |r| r.get(0))
        .expect("the entry's hub");
    assert_eq!(
        (entries(conn, "S"), hub),
        (
            vec![in_library(
                "Two",
                &[
                    "S - c001.cbz",
                    "S - c002.cbz",
                    "S - c003.cbz",
                    "S - c004.cbz",
                    "S - c005.cbz"
                ]
            )],
            "raw".to_string()
        ),
        "the fixture: one row holding both libraries' chapters under Two, its hub Two's"
    );
    row
}

/// Each reader's place: the user, the work and the digest its page is in.
fn places(conn: &Connection) -> Vec<(i64, i64, String)> {
    conn.prepare("SELECT user_id, work_id, at_sha256 FROM progress ORDER BY user_id")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect()
        })
        .expect("reads the places")
}

/// The ruling's upgrade: the library holding most of a spanning entry keeps
/// its row, slug, hand title and readers, and the other library's chapters
/// take a new entry. One, the older library, is written first, so an address
/// blind to the library would hand it the row. A place on a departed chapter
/// follows it to One's entry.
#[test]
fn a_spanning_entry_splits_on_the_next_derive_and_its_library_keeps_the_row() {
    let tree = crate::tests::tempdir("chapters-spanning-entry");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let row = spanning_entry(&conn, tree.path(), None);
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
        [],
    )
    .expect("a second reader");
    for (user, slot, page) in [(1, 7, "S - c004.cbz"), (2, 3, "S - c002.cbz")] {
        put_progress(
            &conn,
            row,
            user,
            &Progress {
                edition: "raw".to_string(),
                slot,
            },
        )
        .expect("a reader's place");
        assert_eq!(
            page_at(&conn, row, "raw", i64::from(slot)),
            Some((page.to_string(), 1)),
            "the fixture: slot {slot} is {page}'s second page"
        );
    }

    derive::derive(&conn).expect("derives after the upgrade");

    let after = entries_of(&conn, "S");
    assert_eq!(
        after
            .iter()
            .map(|(id, entry)| (*id == row, entry.clone()))
            .collect::<Vec<_>>(),
        [
            (
                true,
                in_library("Two", &["S - c003.cbz", "S - c004.cbz", "S - c005.cbz"])
            ),
            (false, in_library("One", &["S - c001.cbz", "S - c002.cbz"])),
        ],
        "Two keeps the row with its chapters, and One's chapters are a new entry"
    );
    assert_eq!(
        (titles_of(&conn, row), titles_of(&conn, after[1].0)),
        (
            (
                "Early run".to_string(),
                Some("Chapters 3–5".to_string()),
                "s-chapters".to_string()
            ),
            (
                "Chapters 1–2".to_string(),
                Some("Chapters 1–2".to_string()),
                "s-chapters-2".to_string()
            ),
        ),
        "the row keeps its slug and hand title, and One's entry is titled by its chapters"
    );
    let one = after[1].0;
    let at = |work: i64, user: i64| {
        let read = crate::state::progress(&conn, work, user).expect("reads the place");
        let [place] = read.as_slice() else {
            panic!("expected one place for reader {user}: {read:?}");
        };
        page_at(&conn, work, &place.edition, i64::from(place.slot))
    };
    assert_eq!(
        (places(&conn), at(row, 1), at(one, 2)),
        (
            vec![
                (1, row, digest_of(&conn, "S - c004.cbz")),
                (2, one, digest_of(&conn, "S - c002.cbz")),
            ],
            Some(("S - c004.cbz".to_string(), 1)),
            Some(("S - c002.cbz".to_string(), 1))
        ),
        "the place on Two's chapter stays on the row, and the one on One's follows it to One's \
         entry; each names its page"
    );
}

/// The edition keys work `id` holds.
pub(super) fn keys_of(conn: &Connection, id: i64) -> Vec<String> {
    conn.prepare("SELECT key FROM edition WHERE work_id = ?1 ORDER BY key")
        .and_then(|mut stmt| stmt.query_map([id], |r| r.get(0))?.collect())
        .expect("reads the edition keys")
}

/// O243's shape (c) by the upgrade: where One's chapters sit under a key of
/// their own, Two's group writes the row without that edition, which goes
/// once One's new entry holds them: the row keeps Two's `raw`, its hub, a
/// grant of One alone lists One's entry alone, and a place on One's chapter
/// follows it there, on the page it named.
#[test]
fn a_spanning_entry_under_two_edition_keys_retires_the_departed_key() {
    let tree = crate::tests::tempdir("chapters-spanning-entry-keys");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let row = spanning_entry(&conn, tree.path(), Some("en"));
    let page = Some(("S - c002.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, row, "en", 3),
        page,
        "the fixture: slot 3 of the row's `en` is c002's second page"
    );
    put_progress(
        &conn,
        row,
        1,
        &Progress {
            edition: "en".to_string(),
            slot: 3,
        },
    )
    .expect("a reader's place on c002");
    let before = table(&conn, "progress");

    for pass in 1..=3 {
        let report = derive::derive(&conn).expect("derives");

        let entries = entries_of(&conn, "S");
        assert_eq!(
            (
                entries
                    .iter()
                    .map(|(id, entry)| (*id == row, keys_of(&conn, *id), entry.clone()))
                    .collect::<Vec<_>>(),
                hub_and_key(&conn, row).0,
                (
                    report.retired_editions,
                    report.kept_editions,
                    report.moved_positions
                )
            ),
            (
                vec![
                    (
                        true,
                        vec!["raw".to_string()],
                        in_library("Two", &["S - c003.cbz", "S - c004.cbz", "S - c005.cbz"])
                    ),
                    (
                        false,
                        vec!["en".to_string()],
                        in_library("One", &["S - c001.cbz", "S - c002.cbz"])
                    ),
                ],
                "raw".to_string(),
                (usize::from(pass == 1), 0, usize::from(pass == 1))
            ),
            "derive {pass}: Two keeps the row with its own chapters, and One's chapters are a \
             new entry"
        );
        let one = entries[1].0;
        assert_eq!(
            (table(&conn, "progress"), readers_rows(&conn)),
            (
                vec![moved(&before[0], one, 3)],
                vec![("progress", one, page.clone())]
            ),
            "derive {pass}: the place on c002 is on One's entry, on the page it named, its \
             anchor untouched"
        );
    }
    let one_only = crate::account::Access::Only {
        roots: conn
            .prepare("SELECT root_id FROM library_root WHERE library_id = ?1 ORDER BY root_id")
            .and_then(|mut stmt| {
                stmt.query_map([library_id(&conn, "One")], |r| r.get(0))?
                    .collect()
            })
            .expect("reads One's directories"),
        libraries: vec![library_id(&conn, "One")],
    };
    let series = scalar(&conn, "SELECT id FROM series");
    let listed = crate::browse::one_series(&conn, &one_only, 1, series, None)
        .expect("reads the series")
        .map(|(_, works)| {
            works
                .iter()
                .map(|work| (work.id == row, work.title.clone()))
                .collect::<Vec<_>>()
        });
    assert_eq!(
        listed,
        Some(vec![(false, "Chapters 1–2".to_string())]),
        "One's grant lists its own entry alone"
    );
}

/// `work`'s hub and `content_key`.
fn hub_and_key(conn: &Connection, work: i64) -> (String, String) {
    conn.query_row(
        "SELECT hub, content_key FROM work WHERE id = ?1",
        [work],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .expect("the work's hub and key")
}

/// The key a work whose hub holds just `names` hashes to.
fn key_of_files(conn: &Connection, names: &[&str]) -> String {
    let digests: Vec<String> = names.iter().map(|name| digest_of(conn, name)).collect();
    crate::identity::key_over(digests.iter().map(String::as_str))
}

/// The ruling's upgrade where the row's content key names the other library's
/// chapters alone: derived at once, the hub is the first key, One's `en`. The
/// import would find the row by content for One, the older library, written
/// first; One waits for Two, whose group takes the row by its address, so Two
/// keeps its id, slug and the place on its chapter. One's `en` edition, the
/// row's hub, goes once One's entry holds its chapters, and the row's hub is
/// Two's `raw`.
#[test]
fn a_spanning_entry_keeps_its_row_though_its_content_key_is_the_other_librarys() {
    let tree = crate::tests::tempdir("chapters-spanning-entry-hub");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "one", &["One"], None);
    archives(
        tree.path(),
        &[
            "a/S/S - c001.cbz",
            "a/S/S - c002.cbz",
            "b/S/S - c003.cbz",
            "b/S/S - c004.cbz",
            "b/S/S - c005.cbz",
        ],
        2,
    );
    shelved_in(&conn, tree.path(), "b", &["Two"], None);
    let a = shelved_in(&conn, tree.path(), "a", &["Two"], Some("en"));
    derive::derive(&conn).expect("derives the entry whole");
    let row = filed_under_two(&conn, &a);
    let slug = titles_of(&conn, row).2;
    assert_eq!(
        hub_and_key(&conn, row),
        (
            "en".to_string(),
            key_of_files(&conn, &["S - c001.cbz", "S - c002.cbz"])
        ),
        "the fixture: the row's hub is One's edition, and its key One's chapters'"
    );
    put_progress(
        &conn,
        row,
        1,
        &Progress {
            edition: "raw".to_string(),
            slot: 3,
        },
    )
    .expect("a reader's place");
    let page = Some(("S - c004.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, row, "raw", 3),
        page,
        "the fixture: slot 3 is c004's second page"
    );

    for pass in 1..=2 {
        derive::derive(&conn).expect("derives");

        let kept = crate::state::progress(&conn, row, 1).expect("reads the kept place");
        let [kept] = kept.as_slice() else {
            panic!("derive {pass}: expected one place for reader 1: {kept:?}");
        };
        assert_eq!(
            (
                entries_of(&conn, "S")
                    .into_iter()
                    .map(|(id, entry)| (id == row, titles_of(&conn, id).2, entry))
                    .collect::<Vec<_>>(),
                hub_and_key(&conn, row).0,
                places(&conn),
                page_at(&conn, row, &kept.edition, i64::from(kept.slot)),
            ),
            (
                vec![
                    (
                        true,
                        slug.clone(),
                        in_library("Two", &["S - c003.cbz", "S - c004.cbz", "S - c005.cbz"])
                    ),
                    (
                        false,
                        "s-chapters-2".to_string(),
                        in_library("One", &["S - c001.cbz", "S - c002.cbz"])
                    ),
                ],
                "raw".to_string(),
                vec![(1, row, digest_of(&conn, "S - c004.cbz"))],
                page.clone(),
            ),
            "derive {pass}: Two keeps the row with its own chapters, `raw` its hub, its slug \
             and the place on its chapter, and One's chapters are a new entry"
        );
    }
}

/// Source's entry of S over `d`, keyed `en` and holding its hub (c001 and
/// c002), and `e` (c003), derived once beside Target's empty `t`: `t` and `d`.
fn hub_directory_in_source(conn: &Connection, tree: &Path) -> (scan::Root, scan::Root) {
    archives(
        tree,
        &["d/S/S - c001.cbz", "d/S/S - c002.cbz", "e/S/S - c003.cbz"],
        2,
    );
    let t = shelved_in(conn, tree, "t", &["Target"], None);
    let d = shelved_in(conn, tree, "d", &["Source"], Some("en"));
    shelved_in(conn, tree, "e", &["Source"], None);
    derive::derive(conn).expect("derives");
    (t, d)
}

/// A Move of the directory holding an entry's hub edition, which its content
/// key hashes alone: the import would find the row for Target, the older
/// library, written first, but Source's group stands at the row's address
/// and keeps it, with the place on its chapter.
#[test]
fn a_moved_directory_holding_the_hub_edition_leaves_the_row_to_its_library() {
    let tree = crate::tests::tempdir("chapters-moved-hub");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, d) = hub_directory_in_source(&conn, tree.path());
    let row = entry_id(&conn, "S");
    assert_eq!(
        hub_and_key(&conn, row),
        (
            "en".to_string(),
            key_of_files(&conn, &["S - c001.cbz", "S - c002.cbz"])
        ),
        "the fixture: the row's hub is d's edition, and its key d's chapters'"
    );
    put_progress(
        &conn,
        row,
        1,
        &Progress {
            edition: "raw".to_string(),
            slot: 1,
        },
    )
    .expect("a reader's place");
    let page = Some(("S - c003.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, row, "raw", 1),
        page,
        "the fixture: slot 1 is c003's second page"
    );
    moved_to_target(&conn, &d);

    derive::derive(&conn).expect("derives after the move");

    assert_eq!(
        (
            entries_of(&conn, "S")
                .into_iter()
                .map(|(id, (library, _))| (id == row, library))
                .collect::<Vec<_>>(),
            entries(&conn, "S")[1].clone(),
            readers_rows(&conn),
        ),
        (
            vec![
                (true, Some("Source".to_string())),
                (false, Some("Target".to_string()))
            ],
            in_library("Target", &["S - c001.cbz", "S - c002.cbz"]),
            vec![("progress", row, page)],
        ),
        "Source keeps the row and the place on e's chapter, and d's chapters are Target's \
         new entry"
    );
}

/// O243's shape (c) by a Move: `d`'s chapters, under a key of their own, make
/// Target's new entry, and Source's group writes the row without their `en`
/// edition, its hub, which goes: the row's hub is its `raw`, a grant of
/// Target alone lists Target's entry alone, and a place on `d`'s chapter
/// follows it there, on the page it named.
#[test]
fn a_move_under_another_edition_key_retires_the_departed_key() {
    let tree = crate::tests::tempdir("chapters-moved-departed-key");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (t, d) = hub_directory_in_source(&conn, tree.path());
    let row = entry_id(&conn, "S");
    let page = Some(("S - c002.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, row, "en", 3),
        page,
        "the fixture: slot 3 of the row's `en` is c002's second page"
    );
    put_progress(
        &conn,
        row,
        1,
        &Progress {
            edition: "en".to_string(),
            slot: 3,
        },
    )
    .expect("a reader's place on c002");
    let before = table(&conn, "progress");
    moved_to_target(&conn, &d);

    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives after the move");

        let entries = entries_of(&conn, "S");
        assert_eq!(
            (
                entries
                    .iter()
                    .map(|(id, entry)| (*id == row, keys_of(&conn, *id), entry.clone()))
                    .collect::<Vec<_>>(),
                hub_and_key(&conn, row).0,
                (
                    report.retired_editions,
                    report.kept_editions,
                    report.moved_positions
                )
            ),
            (
                vec![
                    (
                        true,
                        vec!["raw".to_string()],
                        in_library("Source", &["S - c003.cbz"])
                    ),
                    (
                        false,
                        vec!["en".to_string()],
                        in_library("Target", &["S - c001.cbz", "S - c002.cbz"])
                    ),
                ],
                "raw".to_string(),
                (usize::from(pass == 1), 0, usize::from(pass == 1))
            ),
            "derive {pass}: Source's row keeps e's chapter alone, its `raw` its hub, beside \
             Target's new entry of d's chapters"
        );
        let target = entries[1].0;
        assert_eq!(
            (table(&conn, "progress"), readers_rows(&conn)),
            (
                vec![moved(&before[0], target, 3)],
                vec![("progress", target, page.clone())]
            ),
            "derive {pass}: the place on c002 is on Target's entry, on the page it named, its \
             anchor untouched"
        );
    }
    let target_only = crate::account::Access::Only {
        roots: vec![t.id, d.id],
        libraries: vec![library_id(&conn, "Target")],
    };
    let series = scalar(&conn, "SELECT id FROM series");
    let listed = crate::browse::one_series(&conn, &target_only, 1, series, None)
        .expect("reads the series")
        .map(|(_, works)| {
            works
                .iter()
                .map(|work| (work.id == row, work.title.clone()))
                .collect::<Vec<_>>()
        });
    assert_eq!(
        listed,
        Some(vec![(false, "Chapters 1–2".to_string())]),
        "Target's grant lists its own entry alone"
    );
}

/// A chapter edition goes once each of its files is on any work under any
/// key: where a rule keys `d`'s c002 `fr` as `d` moves, Target's entry holds
/// c001 under `en` and c002 under `fr`, Source's row keeps e's chapter
/// alone, and the place on each of `d`'s chapters follows it to its key.
#[test]
fn a_chapter_edition_whose_files_left_under_other_keys_is_retired() {
    let tree = crate::tests::tempdir("chapters-moved-two-keys");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (_, d) = hub_directory_in_source(&conn, tree.path());
    let row = entry_id(&conn, "S");
    conn.execute(
        "INSERT INTO user (id, name, password_hash, role) VALUES (2, 'second', '!', 'user')",
        [],
    )
    .expect("a second reader");
    for (user, slot, page) in [(1, 3, "S - c002.cbz"), (2, 1, "S - c001.cbz")] {
        assert_eq!(
            page_at(&conn, row, "en", i64::from(slot)),
            Some((page.to_string(), 1)),
            "the fixture: slot {slot} of the row's `en` is {page}'s second page"
        );
        put_progress(
            &conn,
            row,
            user,
            &Progress {
                edition: "en".to_string(),
                slot,
            },
        )
        .expect("a reader's place");
    }
    crate::rules::create(
        &conn,
        &crate::rules::NewRule {
            ordinal: None,
            enabled: true,
            root_id: Some(d.id),
            kind: crate::rules::RuleKind::Prefix,
            pattern: "S/S - c002".to_string(),
            match_on: crate::rules::MatchOn::Path,
            set_edition_key: Some("fr".to_string()),
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .expect("a rule keying c002 `fr`");
    moved_to_target(&conn, &d);

    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives after the move");

        let entries = entries_of(&conn, "S");
        let target = entries.last().expect("Target's entry").0;
        let placed: Vec<(i64, i64, String, i64)> = conn
            .prepare("SELECT user_id, work_id, edition, slot FROM progress ORDER BY user_id")
            .and_then(|mut stmt| {
                stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                    .collect()
            })
            .expect("reads the places");
        assert_eq!(
            (
                entries
                    .into_iter()
                    .map(|(id, entry)| (id == row, keys_of(&conn, id), entry))
                    .collect::<Vec<_>>(),
                (
                    report.retired_editions,
                    report.kept_editions,
                    report.moved_positions,
                    report.waiting_rows
                ),
                placed,
            ),
            (
                vec![
                    (
                        true,
                        vec!["raw".to_string()],
                        in_library("Source", &["S - c003.cbz"])
                    ),
                    (
                        false,
                        vec!["en".to_string(), "fr".to_string()],
                        in_library("Target", &["S - c001.cbz", "S - c002.cbz"])
                    ),
                ],
                if pass == 1 {
                    (1, 0, 2, 0)
                } else {
                    (0, 0, 0, 0)
                },
                vec![
                    (1, target, "fr".to_string(), 1),
                    (2, target, "en".to_string(), 1)
                ],
            ),
            "derive {pass}: Source's row keeps e's chapter alone beside Target's entry of \
             c001 under `en` and c002 under `fr`, and each place is on its page there"
        );
    }
}

/// `root` linked into library `name` as well, as a person adds a directory
/// another library holds.
fn linked_to(conn: &Connection, root: &scan::Root, name: &str) {
    scan::add_root_checked_in(conn, &root.path, scan::InLibrary::Named(name))
        .unwrap_or_else(|e| panic!("links the directory into {name}: {e}"));
}

/// O837's ruling of 2026-12-10: a link of `d` into Target as well re-keys
/// its chapters to the entry of the libraries now reaching it. Where Source
/// keeps a chapter in `e`, its group stands at the row's address and keeps
/// the row, though the shared entry, Target being the older library, is
/// written first while the row still holds `d`'s chapters. Where `d` was
/// Source's only directory, none stands there, and the row follows `d`'s
/// chapters, by its files where one arriving leaves no content key naming it.
#[test]
fn a_link_to_a_second_library_files_the_directorys_chapters_in_their_shared_entry() {
    for (source_keeps_e, change) in [(true, "none"), (false, "grows"), (false, "none")] {
        let tree = crate::tests::tempdir("chapters-linked");
        archives(tree.path(), &["d/S/S - c001.cbz", "d/S/S - c002.cbz"], 2);
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        shelved_in(&conn, tree.path(), "t", &["Target"], None);
        let d = shelved_in(&conn, tree.path(), "d", &["Source"], None);
        if source_keeps_e {
            archives(tree.path(), &["e/S/S - c003.cbz"], 2);
            shelved_in(&conn, tree.path(), "e", &["Source"], None);
        }
        derive::derive(&conn).expect("derives");
        let row = entry_id(&conn, "S");
        let slug = titles_of(&conn, row).2;
        // A place on a chapter that stays with the row: `e`'s, else `d`'s.
        let (slot, read): (u32, &str) = if source_keeps_e {
            (4, "S - c003.cbz")
        } else {
            (2, "S - c002.cbz")
        };
        assert_eq!(
            page_at(&conn, row, "raw", i64::from(slot)),
            Some((read.to_string(), 0)),
            "the fixture: the place's page"
        );
        put_progress(
            &conn,
            row,
            1,
            &Progress {
                edition: "raw".to_string(),
                slot,
            },
        )
        .expect("a reader's place");
        linked_to(&conn, &d, "Target");
        let moved: &[&str] = match change {
            "grows" => {
                archives(tree.path(), &["d/S/S - c004.cbz"], 2);
                scan::scan_root(&conn, &d).expect("rescans d");
                &["S - c001.cbz", "S - c002.cbz", "S - c004.cbz"]
            }
            _ => &["S - c001.cbz", "S - c002.cbz"],
        };

        derive::derive(&conn).expect("derives after the link");

        let slug_now: Option<String> = rusqlite::OptionalExtension::optional(conn.query_row(
            "SELECT slug FROM work WHERE id = ?1",
            [row],
            |r| r.get(0),
        ))
        .expect("reads the row's slug");
        let shared = in_libraries(&["Target", "Source"], moved);
        let expected = if source_keeps_e {
            vec![
                (true, in_library("Source", &["S - c003.cbz"])),
                (false, shared),
            ]
        } else {
            vec![(true, shared)]
        };
        assert_eq!(
            (
                entries_of(&conn, "S")
                    .into_iter()
                    .map(|(id, entry)| (id == row, entry))
                    .collect::<Vec<_>>(),
                slug_now,
                places(&conn),
            ),
            (expected, Some(slug), vec![(1, row, digest_of(&conn, read))]),
            "Source keeps e: {source_keeps_e}, d's chapters {change}: the row, its slug and \
             the reader's place"
        );
    }
}

/// The address rule (`Placed::left_to_its_address`): where a group still
/// stands at an entry row's address, the row stays with it, though another
/// group holds every file the row holds. `d`, linked into Target as well,
/// grows a chapter, so no content key names the row, and the shared entry,
/// Target being the older library, is written first, while Source's group
/// stands at the address with `e`'s new chapter. So only the row's files lead
/// the shared entry to it.
#[test]
fn an_entry_row_stays_with_the_group_at_its_address_though_another_holds_all_its_files() {
    let tree = crate::tests::tempdir("chapters-standing-address");
    archives(tree.path(), &["d/S/S - c001.cbz", "d/S/S - c002.cbz"], 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    shelved_in(&conn, tree.path(), "t", &["Target"], None);
    let d = shelved_in(&conn, tree.path(), "d", &["Source"], None);
    derive::derive(&conn).expect("derives");
    let row = entry_id(&conn, "S");
    linked_to(&conn, &d, "Target");
    archives(tree.path(), &["d/S/S - c004.cbz", "e/S/S - c003.cbz"], 2);
    scan::scan_root(&conn, &d).expect("rescans d");
    shelved_in(&conn, tree.path(), "e", &["Source"], None);

    derive::derive(&conn).expect("derives after the link");

    assert_eq!(
        entries_of(&conn, "S")
            .into_iter()
            .map(|(id, entry)| (id == row, entry))
            .collect::<Vec<_>>(),
        [
            (true, in_library("Source", &["S - c003.cbz"])),
            (
                false,
                in_libraries(
                    &["Target", "Source"],
                    &["S - c001.cbz", "S - c002.cbz", "S - c004.cbz"]
                )
            ),
        ],
        "the row stays with Source's group, and d's chapters are the shared entry's new row"
    );
}

/// O243's shape (c) by a link: `d` linked into Target as well files its
/// chapters, under a key of their own, in the entry of both libraries, and
/// Source's group writes the row without their `en` edition, its hub, which
/// goes: the row's hub is its `raw`, a grant of Target alone lists the
/// shared entry alone, and a place on `d`'s chapter follows it there, on the
/// page it named.
#[test]
fn a_link_under_another_edition_key_retires_the_departed_key() {
    let tree = crate::tests::tempdir("chapters-linked-departed-key");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (t, d) = hub_directory_in_source(&conn, tree.path());
    let row = entry_id(&conn, "S");
    let page = Some(("S - c002.cbz".to_string(), 1));
    assert_eq!(
        page_at(&conn, row, "en", 3),
        page,
        "the fixture: slot 3 of the row's `en` is c002's second page"
    );
    put_progress(
        &conn,
        row,
        1,
        &Progress {
            edition: "en".to_string(),
            slot: 3,
        },
    )
    .expect("a reader's place on c002");
    let before = table(&conn, "progress");
    linked_to(&conn, &d, "Target");

    for pass in 1..=2 {
        let report = derive::derive(&conn).expect("derives after the link");

        let entries = entries_of(&conn, "S");
        assert_eq!(
            (
                entries
                    .iter()
                    .map(|(id, entry)| (*id == row, keys_of(&conn, *id), entry.clone()))
                    .collect::<Vec<_>>(),
                hub_and_key(&conn, row).0,
                (
                    report.retired_editions,
                    report.kept_editions,
                    report.moved_positions
                )
            ),
            (
                vec![
                    (
                        true,
                        vec!["raw".to_string()],
                        in_library("Source", &["S - c003.cbz"])
                    ),
                    (
                        false,
                        vec!["en".to_string()],
                        in_libraries(&["Target", "Source"], &["S - c001.cbz", "S - c002.cbz"])
                    ),
                ],
                "raw".to_string(),
                (usize::from(pass == 1), 0, usize::from(pass == 1))
            ),
            "derive {pass}: Source's row keeps e's chapter alone, its `raw` its hub, beside \
             the shared entry of d's chapters"
        );
        let shared = entries[1].0;
        assert_eq!(
            (table(&conn, "progress"), readers_rows(&conn)),
            (
                vec![moved(&before[0], shared, 3)],
                vec![("progress", shared, page.clone())]
            ),
            "derive {pass}: the place on c002 is on the shared entry, on the page it named, \
             its anchor untouched"
        );
    }
    let target_only = crate::account::Access::Only {
        roots: vec![t.id, d.id],
        libraries: vec![library_id(&conn, "Target")],
    };
    let series = scalar(&conn, "SELECT id FROM series");
    let listed = crate::browse::one_series(&conn, &target_only, 1, series, None)
        .expect("reads the series")
        .map(|(_, works)| {
            works
                .iter()
                .map(|work| (work.id == row, work.title.clone()))
                .collect::<Vec<_>>()
        });
    assert_eq!(
        listed,
        Some(vec![(false, "Chapters 1–2".to_string())]),
        "Target's grant lists the shared entry alone"
    );
}

/// A watch that asks the derive to stop once it has reported writing more than
/// `bound` times, so write rounds that never end fail the test at once
/// rather than hold it until the mutation harness's timeout.
struct WritingAtMost {
    bound: u64,
    reports: std::cell::Cell<u64>,
}

impl crate::progress::Watch for WritingAtMost {
    fn at(&self, step: crate::progress::Step, _done: u64, _of: Option<u64>) {
        if step == crate::progress::Step::Writing {
            self.reports.set(self.reports.get() + 1);
        }
    }

    fn cancelled(&self) -> bool {
        self.reports.get() > self.bound
    }
}

/// Two entries whose contents swapped libraries each wait for the other, so
/// the derive writes them without waiting, each on the row its content
/// names, rather than never finishing.
#[test]
fn entries_waiting_on_each_other_are_still_written() {
    let tree = crate::tests::tempdir("chapters-swapped-entries");
    archives(
        tree.path(),
        &[
            "a/S/S - c001.cbz",
            "a/S/S - c002.cbz",
            "b/S/S - c003.cbz",
            "b/S/S - c004.cbz",
        ],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // An empty directory each, so neither library is emptied by the swap.
    shelved_in(&conn, tree.path(), "one", &["One"], None);
    shelved_in(&conn, tree.path(), "two", &["Two"], None);
    let a = shelved_in(&conn, tree.path(), "a", &["One"], None);
    let b = shelved_in(&conn, tree.path(), "b", &["Two"], None);
    derive::derive(&conn).expect("derives");
    let before = entries_of(&conn, "S");
    assert_eq!(
        before
            .iter()
            .map(|(_, entry)| entry.clone())
            .collect::<Vec<_>>(),
        [
            in_library("One", &["S - c001.cbz", "S - c002.cbz"]),
            in_library("Two", &["S - c003.cbz", "S - c004.cbz"]),
        ],
        "the fixture: each library's entry"
    );
    for (root, library) in [(&a, "Two"), (&b, "One")] {
        conn.execute(
            "UPDATE library_root SET library_id = ?2 WHERE root_id = ?1",
            rusqlite::params![root.id, library_id(&conn, library)],
        )
        .expect("relinks the directory");
    }

    // A derive that ends reports writing a few times for each of its two
    // groups; one whose rounds never end passes any bound.
    let watch = WritingAtMost {
        bound: 64,
        reports: std::cell::Cell::new(0),
    };
    derive::done(
        derive::derive_watched(&conn, derive::Documents::Reconcile, &[], &watch)
            .expect("derives after the swap"),
    )
    .expect("the derive ends rather than write round after round");

    assert_eq!(
        entries_of(&conn, "S"),
        [
            (
                before[0].0,
                in_library("Two", &["S - c001.cbz", "S - c002.cbz"])
            ),
            (
                before[1].0,
                in_library("One", &["S - c003.cbz", "S - c004.cbz"])
            ),
        ],
        "each row follows its content into the other library"
    );
}

/// Contents moved down a chain of libraries, Three's to Two and Two's to One:
/// One's entry waits for Two's, which waits for Three's. The round that writes
/// Three's entry still holds One's wait, so Two's entry takes its row by
/// address before One's import could take it by content.
#[test]
fn each_library_keeps_its_entry_row_when_contents_move_along_a_chain() {
    let tree = crate::tests::tempdir("chapters-chained-entries");
    archives(
        tree.path(),
        &[
            "a/S/S - c001.cbz",
            "a/S/S - c002.cbz",
            "b/S/S - c003.cbz",
            "b/S/S - c004.cbz",
        ],
        2,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // Made in this order, so One's entry sorts before Two's and Two's before
    // Three's: each waiting entry comes up before the one it waits for. An
    // empty directory in One and Two, so the moves empty neither library.
    shelved_in(&conn, tree.path(), "one", &["One"], None);
    shelved_in(&conn, tree.path(), "two", &["Two"], None);
    let a = shelved_in(&conn, tree.path(), "a", &["Two"], None);
    let b = shelved_in(&conn, tree.path(), "b", &["Three"], None);
    let c = shelved_in(&conn, tree.path(), "c", &["Three"], None);
    derive::derive(&conn).expect("derives");
    let before = entries_of(&conn, "S");
    assert_eq!(
        before
            .iter()
            .map(|(_, entry)| entry.clone())
            .collect::<Vec<_>>(),
        [
            in_library("Two", &["S - c001.cbz", "S - c002.cbz"]),
            in_library("Three", &["S - c003.cbz", "S - c004.cbz"]),
        ],
        "the fixture: Two's and Three's entries"
    );
    for (root, library) in [(&a, "One"), (&b, "Two")] {
        conn.execute(
            "UPDATE library_root SET library_id = ?2 WHERE root_id = ?1",
            rusqlite::params![root.id, library_id(&conn, library)],
        )
        .expect("relinks the directory");
    }
    archives(tree.path(), &["c/S/S - c005.cbz", "c/S/S - c006.cbz"], 2);
    scan::scan_root(&conn, &c).expect("rescans c");

    derive::derive(&conn).expect("derives after the moves");

    let after = entries_of(&conn, "S");
    assert_eq!(
        (
            after.iter().map(|(id, _)| *id).take(2).collect::<Vec<_>>(),
            after
                .into_iter()
                .map(|(_, entry)| entry)
                .collect::<Vec<_>>(),
        ),
        (
            vec![before[0].0, before[1].0],
            vec![
                in_library("Two", &["S - c003.cbz", "S - c004.cbz"]),
                in_library("Three", &["S - c005.cbz", "S - c006.cbz"]),
                in_library("One", &["S - c001.cbz", "S - c002.cbz"]),
            ],
        ),
        "Two's and Three's rows stay with their libraries, and One's entry is a new row"
    );
}
