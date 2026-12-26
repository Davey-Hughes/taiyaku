use super::*;
use crate::Library;
use crate::derive::derive;
use crate::fingerprints::{self, Unit};
use crate::scan::tests::{SHORT_FOLDER, write_pages};
use crate::scan::{InLibrary, add_root, add_root_checked_in, scan_root};

/// `root` as the store holds it once its patterns are `patterns`.
fn excluding(conn: &Connection, root: &Root, patterns: &str) -> Root {
    conn.execute(
        "UPDATE root SET exclude_globs = ?1 WHERE id = ?2",
        rusqlite::params![patterns, root.id],
    )
    .expect("sets the patterns");
    (scan::roots(conn).expect("lists the directories"))
        .into_iter()
        .find(|held| held.id == root.id)
        .expect("the directory")
}

/// The digest the member at `path` was written with.
fn member_digest(conn: &Connection, path: &Path) -> String {
    conn.query_row(
        "SELECT sha256 FROM member WHERE path = ?1",
        [path.to_string_lossy()],
        |r| r.get(0),
    )
    .expect("the book's member")
}

/// The pages of the book at `path`, read as the store says to read a member of
/// the digest `sha256`.
fn pages_of(conn: &Connection, path: &Path, sha256: &str) -> Vec<String> {
    let Taken::By(left_out) = of_member(conn, path, sha256).expect("asks what is left out") else {
        panic!("{sha256} is no digest the store holds");
    };
    taiyaku_read::member_page_names(taiyaku_read::MemberAt::new(path, left_out.as_ref()))
        .expect("lists the pages")
}

/// [`pages_of`], as the server reads the book: by its member's digest.
fn pages(conn: &Connection, path: &Path) -> Vec<String> {
    pages_of(conn, path, &member_digest(conn, path))
}

/// `SHORT_FOLDER` under `tree`: a page of its own and two in `extras`.
fn book_with_extras(tree: &Path) {
    write_pages(&tree.join(SHORT_FOLDER), 1);
    write_pages(&tree.join(SHORT_FOLDER).join("extras"), 2);
}

/// The unit a fingerprint pass lists for the book in `root`.
fn unit(conn: &Connection, root: &Root) -> Unit {
    conn.query_row(
        "SELECT size, mtime, sha256 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
        rusqlite::params![root.id, SHORT_FOLDER],
        |r| {
            Ok(Unit {
                root_id: root.id,
                path: root.path.join(SHORT_FOLDER),
                rel_path: SHORT_FOLDER.to_string(),
                folder: true,
                size: r.get(0)?,
                mtime: r.get(1)?,
                sha256: r.get(2)?,
                left_out: of_entry(conn, root.id, SHORT_FOLDER).expect("reads the rule"),
            })
        },
    )
    .expect("the book's row")
}

/// A pattern naming a path from the library directory's top is matched against
/// that path, not one from the book's own. An edited one reaches the book when a
/// derive has written it under the digest of the pages left: until then, a scan
/// cancelled before the hash included, its count and digest are of the pages
/// before the edit, and so is every page kept under that digest.
#[test]
fn a_book_is_read_by_the_patterns_its_digest_was_taken_by() {
    let tree = crate::tests::tempdir("left-out-patterns");
    book_with_extras(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    let book = root.path.join(SHORT_FOLDER);
    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book).len(), 3, "no pattern");

    let edited = excluding(&conn, &root, "/extras");
    scan_root(&conn, &edited).expect("walks it");
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book).len(), 3, "a path from the top");

    let edited = excluding(&conn, &root, &format!("/{SHORT_FOLDER}/extras"));
    assert_eq!(pages(&conn, &book).len(), 3, "not walked by yet");
    scan_root(&conn, &edited).expect("walks it");
    assert_eq!(
        pages(&conn, &book).len(),
        3,
        "walked by, and not hashed yet"
    );
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book), ["000.jpg"]);

    let undone = excluding(&conn, &root, "");
    scan_root(&conn, &undone).expect("walks it");
    assert_eq!(
        pages(&conn, &book),
        ["000.jpg"],
        "undone, and not hashed yet"
    );
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book).len(), 3);
}

/// A digest taken since a work was written, by a derive cancelled before it
/// wrote the work or by a fingerprint pass, leaves the work's own digest held:
/// the book is still read without what was left out of that one.
#[test]
fn a_book_hashed_again_and_not_written_yet_is_read_without_its_excluded_pages() {
    for by_a_pass in [false, true] {
        let tree = crate::tests::tempdir("left-out-held");
        book_with_extras(tree.path());
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = add_root(&conn, tree.path()).expect("adds the directory");
        let root = excluding(&conn, &root, "extras/");
        let book = root.path.join(SHORT_FOLDER);
        scan_root(&conn, &root).expect("walks it");
        derive(&conn).expect("derives");
        let written = member_digest(&conn, &book);

        if by_a_pass {
            let unit = unit(&conn, &root);
            assert!(
                fingerprints::retake_digest(&conn, &unit, &written, "another").expect("retakes it")
            );
        } else {
            std::fs::write(book.join("001.jpg"), b"a page added").expect("adds a page");
            conn.execute("UPDATE scan_entry SET mtime = 0 WHERE kind = 'dir'", [])
                .expect("a stamp the page moved");
            scan_root(&conn, &root).expect("walks it");
            let unit = unit(&conn, &root);
            assert!(fingerprints::record_digest(&conn, &unit, "another").expect("records it"));
        }

        assert_eq!(member_digest(&conn, &book), written, "not written yet");
        let read = pages(&conn, &book);
        assert!(
            read.iter().all(|page| !page.starts_with("extras")),
            "by a pass: {by_a_pass}, read {read:?}"
        );
    }
}

/// A [`Watch`] that, as the first work is about to be written, walks the
/// directory again by other patterns, as another process's scan may.
struct WalksAgain<'a> {
    conn: &'a Connection,
    root: Root,
    walked: std::cell::Cell<bool>,
}

impl crate::progress::Watch for WalksAgain<'_> {
    fn at(&self, step: crate::progress::Step, _done: u64, _of: Option<u64>) {
        if step == crate::progress::Step::Writing && !self.walked.replace(true) {
            let edited = excluding(self.conn, &self.root, "extras/\n000.jpg");
            scan_root(self.conn, &edited).expect("walks it in between");
        }
    }

    fn cancelled(&self) -> bool {
        false
    }
}

/// A scan another process commits between a book's hash and its work's write
/// holds the digest just taken, and the write leaves it held: the book is read
/// by the rule it was hashed by until a derive has written it again. Where an
/// earlier reading is held, the one just taken is held nowhere and its rule is
/// lost, so the book is read by the rule of the walk in between.
#[test]
fn a_book_walked_again_as_it_is_written_is_read_before_the_next_derive() {
    for held_already in [false, true] {
        let tree = crate::tests::tempdir("left-out-walked-between");
        book_with_extras(tree.path());
        let library = Library::open_in_memory().expect("open");
        let conn = library.conn();
        let root = add_root(&conn, tree.path()).expect("adds the directory");
        let book = root.path.join(SHORT_FOLDER);
        write_pages(&book, 2);
        if held_already {
            scan_root(&conn, &root).expect("walks it");
            derive(&conn).expect("derives");
        }
        let root = excluding(&conn, &root, "extras/");
        scan_root(&conn, &root).expect("walks it by the pattern");
        let watch = WalksAgain {
            conn: &conn,
            root,
            walked: std::cell::Cell::new(false),
        };

        let documents = crate::derive::Documents::Reconcile;
        crate::derive::derive_watched(&conn, documents, &[], &watch).expect("derives");
        assert!(watch.walked.get(), "the fixture: walked in between");
        let before: &[&str] = if held_already {
            &["001.jpg"]
        } else {
            &["000.jpg", "001.jpg"]
        };
        assert_eq!(pages(&conn, &book), before, "held: {held_already}");

        derive(&conn).expect("derives again");
        assert_eq!(pages(&conn, &book), ["001.jpg"], "held: {held_already}");
    }
}

/// A book a pattern now covers whole has no row from the scan on, and an edition
/// may keep it for good: it is read, without what the patterns there are now
/// leave out of it, by its path and through a link in the library directory.
#[test]
fn a_book_with_no_row_is_read_by_the_patterns_there_are() {
    let tree = crate::tests::tempdir("left-out-forgotten");
    book_with_extras(tree.path());
    write_pages(&tree.path().join("Another").join("Another - v01"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    let root = excluding(&conn, &root, "extras/");
    let book = root.path.join(SHORT_FOLDER);
    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book), ["000.jpg"]);

    let edited = excluding(&conn, &root, &format!("extras/\n/{SHORT_FOLDER}/"));
    scan_root(&conn, &edited).expect("walks past it");

    assert_eq!(pages(&conn, &book), ["000.jpg"]);

    #[cfg(unix)]
    {
        let elsewhere = crate::tests::tempdir("left-out-forgotten-linked");
        write_pages(elsewhere.path(), 1);
        write_pages(&elsewhere.path().join("extras"), 2);
        let link = root.path.join("a link");
        std::os::unix::fs::symlink(elsewhere.path(), &link).expect("links it");
        let read_at = |path: &Path| {
            conn.execute("UPDATE member SET path = ?1", [path.to_string_lossy()])
                .expect("the member is there");
            pages(&conn, path)
        };
        conn.execute("UPDATE member SET pages = 9", [])
            .expect("a count of neither reading");
        assert_eq!(read_at(&link), ["000.jpg"], "a link");
        assert_eq!(read_at(elsewhere.path()).len(), 3, "in no directory");
        let name = elsewhere.path().file_name().expect("a name");
        let up = root.path.join("..").join(name);
        assert_eq!(read_at(&up).len(), 3, "nor by going up");
    }
}

/// An excluded directory added after the scan is in no digest, before or after
/// the next scan, so a page of it read in between would be kept under the
/// book's. The rule is there though the walk passed over nothing, and a pattern
/// that covers nothing yet costs no digest.
#[test]
fn an_excluded_directory_added_since_the_scan_is_not_read() {
    let tree = crate::tests::tempdir("left-out-added-since");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    let book = root.path.join(SHORT_FOLDER);
    write_pages(&book, 1);
    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    let written = member_digest(&conn, &book);

    let root = excluding(&conn, &root, "extras/");
    scan_root(&conn, &root).expect("walks it by the pattern");
    assert_eq!(unit(&conn, &root).sha256.as_ref(), Some(&written), "kept");

    write_pages(&book.join("extras"), 2);
    assert_eq!(pages(&conn, &book), ["000.jpg"]);
}

/// The work of the book at `SHORT_FOLDER` with an edition `mine` of it beside
/// the scan's, from a document in `docs` beside the library directory `shelf`,
/// so its path goes up. Both are first read by `patterns`.
fn beside_a_document(conn: &Connection, tree: &Path, patterns: &str) -> (Root, PathBuf) {
    book_with_extras(&tree.join("shelf"));
    std::fs::create_dir_all(tree.join("docs")).expect("mkdir");
    let root = add_root(conn, &tree.join("shelf")).expect("adds the directory");
    let root = excluding(conn, &root, patterns);
    scan_root(conn, &root).expect("walks it");
    derive(conn).expect("derives");
    let work: i64 = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the one work");
    let mut document = crate::project::sidecar(conn, work).expect("projects it");
    let (_, mut edition) = document.editions.pop_first().expect("its edition");
    edition.members[0].path = format!("../shelf/{SHORT_FOLDER}");
    document.editions.insert("mine".to_string(), edition);
    document.hub = "mine".to_string();
    let docs = tree.canonicalize().expect("the tree").join("docs");
    let landed = crate::import::sidecar(conn, &document, &docs.join("taiyaku.json"));
    assert_eq!(landed, Ok(work), "the fixture: on the scan's work");
    (root, docs.join(format!("../shelf/{SHORT_FOLDER}")))
}

/// The digest edition `mine` has.
fn mine(conn: &Connection) -> String {
    conn.query_row(
        "SELECT m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
          WHERE e.key = 'mine'",
        [],
        |r| r.get(0),
    )
    .expect("the document's member")
}

/// A document's path that goes up from it is of the same book as the scan's,
/// and is read by the same rule, before a derive and after.
#[test]
fn a_documents_path_that_goes_up_is_read_as_the_scans() {
    let tree = crate::tests::tempdir("left-out-goes-up");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (root, spelled) = beside_a_document(&conn, tree.path(), "extras/");
    assert_eq!(pages_of(&conn, &spelled, &mine(&conn)), ["000.jpg"]);

    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    assert_eq!(pages_of(&conn, &spelled, &mine(&conn)), ["000.jpg"]);
}

/// A document's edition was numbered over every page beneath the directory, and
/// a pattern set since changes neither its digest nor its page count: it is read
/// whole beside the scan's edition, which leaves the excluded pages out.
#[test]
fn an_edition_numbered_before_a_pattern_is_read_whole() {
    let tree = crate::tests::tempdir("left-out-numbered-before");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (root, spelled) = beside_a_document(&conn, tree.path(), "");

    let root = excluding(&conn, &root, "extras/");
    scan_root(&conn, &root).expect("walks it by the pattern");
    derive(&conn).expect("derives");

    assert_eq!(pages_of(&conn, &spelled, &mine(&conn)).len(), 3);
    assert_eq!(pages(&conn, &root.path.join(SHORT_FOLDER)), ["000.jpg"]);
}

/// A document with a scan's digest, as an export of a library has, is of the
/// pages that scan took in: in another library whose directory has the same
/// patterns it is read without the excluded ones before that one's scan, and
/// before its derive.
#[test]
fn a_document_with_a_scans_digest_is_read_without_the_excluded_pages() {
    let tree = crate::tests::tempdir("left-out-exported");
    book_with_extras(tree.path());
    let scanned = |conn: &Connection| {
        let root = add_root(conn, tree.path()).expect("adds the directory");
        excluding(conn, &root, "extras/")
    };
    let first = Library::open_in_memory().expect("open");
    let conn = first.conn();
    scan_root(&conn, &scanned(&conn)).expect("walks it");
    derive(&conn).expect("derives");
    let work = conn
        .query_row("SELECT id FROM work", [], |r| r.get(0))
        .expect("the one work");
    let document = crate::project::sidecar(&conn, work).expect("projects it");

    let second = Library::open_in_memory().expect("open");
    let conn = second.conn();
    let root = scanned(&conn);
    let book = root.path.join(SHORT_FOLDER);
    crate::import::sidecar(&conn, &document, &root.path.join("taiyaku.json")).expect("imports it");
    assert_eq!(pages(&conn, &book), ["000.jpg"], "not scanned");
    scan_root(&conn, &root).expect("walks it");
    assert_eq!(pages(&conn, &book), ["000.jpg"], "not hashed");
}

/// Of two copies with the same bytes, one loses its digest to a pattern and the
/// other keeps it: nothing is read at the first for the digest it has lost, as
/// that would be kept for the second.
#[test]
fn a_copy_is_not_read_for_the_digest_another_copy_keeps() {
    let tree = crate::tests::tempdir("left-out-copies");
    for at in ["one", "two"] {
        let book = tree.path().join(at).join(SHORT_FOLDER);
        std::fs::create_dir_all(book.join("extras")).expect("mkdir");
        for page in ["000.jpg", "extras/000.jpg"] {
            std::fs::write(book.join(page), page).expect("writes a page");
        }
    }
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    let [one, two] = ["one", "two"].map(|at| root.path.join(at).join(SHORT_FOLDER));
    let shared = taiyaku_read::member_digest(&two).expect("hashes it");

    let root = excluding(&conn, &root, "/one/**/extras/");
    scan_root(&conn, &root).expect("walks it by the pattern");
    derive(&conn).expect("derives");

    assert_eq!(of_member(&conn, &one, &shared), Ok(Taken::Replaced));
    assert_eq!(pages_of(&conn, &two, &shared).len(), 2);

    // One of the two is the spare of the other's edition, and is found there.
    let left: String = conn
        .query_row(
            "SELECT sha256 FROM scan_entry WHERE sha256 IS NOT NULL AND sha256 <> ?1",
            [&shared],
            |r| r.get(0),
        )
        .expect("the first's digest now");
    conn.execute("UPDATE scan_entry SET sha256 = NULL", [])
        .expect("rows made again");
    assert_eq!(pages_of(&conn, &one, &left), ["000.jpg"]);
    assert_eq!(pages_of(&conn, &two, &shared).len(), 2);
}

/// A book gone at one derive and back at the next scan has a row no derive has
/// hashed, and none does while its directory is paused: it is read by that row.
#[test]
fn a_book_that_came_back_is_read_before_it_is_hashed() {
    let tree = crate::tests::tempdir("left-out-came-back");
    book_with_extras(tree.path());
    write_pages(&tree.path().join("Another").join("Another - v01"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    let book = root.path.join(SHORT_FOLDER);
    let root = excluding(&conn, &root, "extras/");
    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    let edited = excluding(&conn, &root, &format!("extras/\n/{SHORT_FOLDER}/"));
    scan_root(&conn, &edited).expect("walks past it");
    derive(&conn).expect("derives without it");

    let undone = excluding(&conn, &root, "extras/");
    scan_root(&conn, &undone).expect("walks it again");

    assert_eq!(pages(&conn, &book), ["000.jpg"]);
}

/// An edition no derive writes again keeps its digest once the book's pages
/// change, and is read as the scan's own edition is, not refused for good.
#[test]
fn an_edition_no_derive_rewrites_is_read_as_its_row_is() {
    let tree = crate::tests::tempdir("left-out-stands");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (root, spelled) = beside_a_document(&conn, tree.path(), "extras/");
    let kept = mine(&conn);

    for page in ["001.jpg", "002.jpg"] {
        std::fs::write(spelled.join(page), page).expect("adds a page");
        conn.execute("UPDATE scan_entry SET mtime = 0 WHERE kind = 'dir'", [])
            .expect("a stamp the page moved");
        scan_root(&conn, &root).expect("walks it");
        derive(&conn).expect("derives");
    }

    assert_eq!(mine(&conn), kept, "the fixture: not written again");
    assert_eq!(
        pages_of(&conn, &spelled, &kept),
        ["000.jpg", "001.jpg", "002.jpg"]
    );
}

/// A digest read by one rule is not written beside another: the row's count and
/// rule are of other pages, and every later scan would find them unchanged.
#[test]
fn a_pass_records_no_digest_read_by_another_rule_than_the_rows() {
    let tree = crate::tests::tempdir("left-out-guard");
    book_with_extras(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    scan_root(&conn, &root).expect("walks it");
    let listed = unit(&conn, &root);

    let root = excluding(&conn, &root, "extras/");
    scan_root(&conn, &root).expect("walks it by the edit");
    let recorded = |unit: &Unit| {
        fingerprints::record_digest(&conn, unit, "read before").expect("asks to record it")
    };
    assert!(!recorded(&listed), "read before the edit");
    let current = unit(&conn, &root);
    assert!(recorded(&current), "read since");

    let retaken = |unit: &Unit| {
        fingerprints::retake_digest(&conn, unit, "read before", "again").expect("asks to retake it")
    };
    assert!(!retaken(&listed), "read before the edit");
    assert!(retaken(&current), "read since");
}

/// A digest no edition has at the book's path is out of date, whoever else has
/// it. One an edition has there is read, though the book's row has another that
/// no edition has: whole where that gives the edition's page count, and by the
/// row otherwise.
#[test]
fn a_digest_no_row_holds_is_read_where_an_edition_has_it() {
    let tree = crate::tests::tempdir("left-out-digest");
    book_with_extras(tree.path());
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    let root = excluding(&conn, &root, "extras/");
    let book = root.path.join(SHORT_FOLDER);
    scan_root(&conn, &root).expect("walks it");
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book), ["000.jpg"]);

    let member = |path: &str, pages: u32| {
        conn.execute(
            "UPDATE member SET sha256 = 'no row''s', path = ?1, pages = ?2",
            rusqlite::params![path, pages],
        )
        .expect("changes the member");
    };
    let asked = || of_member(&conn, &book, "no row's");
    assert_eq!(asked(), Ok(Taken::Replaced), "no edition's");
    member("a copy elsewhere", 1);
    assert_eq!(asked(), Ok(Taken::Replaced), "at another path alone");

    member(&book.to_string_lossy(), 1);
    assert_eq!(pages(&conn, &book), ["000.jpg"]);
    member(&book.to_string_lossy(), 3);
    assert_eq!(pages(&conn, &book).len(), 3);
}

/// A book that comes back with a subdirectory of pages of its own can be left
/// out by every derive since: its row is hashed, and its edition keeps the digest
/// of before. It opens all the same.
#[test]
fn a_book_no_derive_writes_any_more_is_read() {
    let tree = crate::tests::tempdir("left-out-deferred");
    let art = tree.path().join("Art");
    write_pages(&art, 3);
    write_pages(&tree.path().join("Another").join("Another - v01"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = add_root(&conn, tree.path()).expect("adds the directory");
    let book = root.path.join("Art");
    let round = || {
        scan_root(&conn, &root).expect("walks it");
        derive(&conn).expect("derives");
    };
    round();
    let written = member_digest(&conn, &book);
    let away = crate::tests::tempdir("left-out-deferred-away");
    std::fs::rename(&art, away.path().join("Art")).expect("moves it away");
    round();
    std::fs::rename(away.path().join("Art"), &art).expect("moves it back");
    write_pages(&art.join("extras"), 2);
    round();
    round();

    assert_eq!(member_digest(&conn, &book), written, "the fixture");
    let row: Option<String> = conn
        .query_row(
            "SELECT sha256 FROM scan_entry WHERE rel_path = 'Art'",
            [],
            |r| r.get(0),
        )
        .expect("the book's row");
    assert!(row.is_some_and(|row| row != written), "the fixture: hashed");
    assert_eq!(pages(&conn, &book).len(), 5);
}

/// A rule this build cannot read is an error, not a book with nothing left out.
#[test]
fn a_rule_that_cannot_be_read_is_an_error() {
    assert!(recorded(Some("left-out:0123456789abcdef:not a rule")).is_err());
    assert_eq!(recorded(None), Ok(None));
}

/// A library directory inside a book is scanned by its own rules, so the book
/// around it is read without it, by its path and through a link.
#[test]
fn a_book_is_read_without_the_library_directory_nested_in_it() {
    let tree = crate::tests::tempdir("left-out-nested");
    let book = tree.path().join(SHORT_FOLDER);
    write_pages(&book, 1);
    write_pages(&book.join("own"), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let outer = add_root(&conn, tree.path()).expect("adds the directory");
    let book = outer.path.join(SHORT_FOLDER);
    #[cfg(unix)]
    std::os::unix::fs::symlink(book.join("own"), book.join("a link")).expect("links it");
    add_root_checked_in(&conn, &book.join("own"), InLibrary::Named("Own")).expect("adds it");
    scan_root(&conn, &outer).expect("walks the outer directory");
    derive(&conn).expect("derives");

    assert_eq!(pages(&conn, &book), ["000.jpg"]);
}

/// Of two directories holding a book's path, the one whose scan recorded it
/// answers, though the other is deeper or is the book's own. The rule a book was
/// hashed by goes with it to the directory that takes it over.
#[test]
fn the_directory_that_recorded_a_book_answers_for_it() {
    let tree = crate::tests::tempdir("left-out-recorded");
    let shelf = tree.path().join("shelf");
    write_pages(&shelf.join(SHORT_FOLDER), 2);
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let outer = add_root(&conn, tree.path()).expect("adds the outer");
    let outer = excluding(&conn, &outer, "000.jpg");
    scan_root(&conn, &outer).expect("walks the outer");
    derive(&conn).expect("derives");
    let inner = add_root_checked_in(&conn, &outer.path.join("shelf"), InLibrary::Named("Shelf"))
        .expect("adds the inner")
        .root;
    let inner = excluding(&conn, &inner, "001.jpg");
    let book = inner.path.join(SHORT_FOLDER);
    assert_eq!(
        pages(&conn, &book),
        ["001.jpg"],
        "the inner is not scanned yet"
    );

    scan_root(&conn, &inner).expect("walks the inner");
    assert_eq!(
        pages(&conn, &book),
        ["001.jpg"],
        "taken over, not hashed yet"
    );
    derive(&conn).expect("derives");
    assert_eq!(pages(&conn, &book), ["000.jpg"]);
}
