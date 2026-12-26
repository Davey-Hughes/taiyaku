use std::fs::File;
use std::io::Write as _;
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Barrier, TryLockError, mpsc};
use std::time::{Duration, Instant, SystemTime};

use taiyaku_library::fingerprints::{Outcome, Row, Unit, stamp_of};
use taiyaku_library::scan;
use taiyaku_read::test_support::{
    PRINT_FIXTURE, PinnedJoin, STRIP_FIXTURE, TempDir, assert_strip_fixture, jpeg_page,
    print_fixture_cbz, print_fixture_folder, print_fixture_pages, print_page, strip_fixture_cbz,
    strip_fixture_folder, strip_fixture_pages,
};

use super::*;
use crate::fingerprint::tests::pinned;
use crate::fingerprint::{self, Border, LARGE_PAGE_BYTES, PagePrint, border_sample, decode};
use crate::test_support::jxl_fixture;

/// Four workers at once, at the threshold and one byte under it. At it, a
/// closure that sleeps while it counts who else is inside sees itself alone;
/// under it, each waits for the other three and sees them. A lock taken at
/// every size fails the second half, a `>` for `>=` the first.
#[test]
fn large_pages_run_one_at_a_time() {
    let pages = LargePages::new(1000);

    let inside = AtomicUsize::new(0);
    let most = AtomicUsize::new(0);
    let start = Barrier::new(4);
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| {
                start.wait();
                pages.run(1000, || {
                    most.fetch_max(inside.fetch_add(1, SeqCst) + 1, SeqCst);
                    std::thread::sleep(Duration::from_millis(50));
                    inside.fetch_sub(1, SeqCst);
                });
            });
        }
    });
    assert_eq!(
        most.load(SeqCst),
        1,
        "a page at the threshold decodes alone"
    );

    let inside = AtomicUsize::new(0);
    let seen: Vec<usize> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..4)
            .map(|_| {
                scope.spawn(|| {
                    pages.run(999, || {
                        inside.fetch_add(1, SeqCst);
                        let deadline = Instant::now() + Duration::from_secs(2);
                        while inside.load(SeqCst) < 4 && Instant::now() < deadline {
                            std::thread::sleep(Duration::from_millis(1));
                        }
                        inside.load(SeqCst)
                    })
                })
            })
            .collect();
        workers.into_iter().map(|w| w.join().unwrap()).collect()
    });
    assert_eq!(
        seen,
        [4, 4, 4, 4],
        "pages under the threshold decode side by side"
    );
}

/// The server's own threshold, in page sizes rather than in its name: while
/// a page the size of an archival scan's decodes under the lock, a page at the
/// top of the ordinary range decodes beside it. A threshold at or under an
/// ordinary page would hold every page of an ordinary file one at a time,
/// which only slows the pass, so nothing else fails on it.
#[test]
fn the_servers_threshold_lets_an_ordinary_page_pass_while_an_archival_one_holds_the_lock() {
    let pages = &LargePages::new(LARGE_PAGE_BYTES);
    let (held, holding) = mpsc::channel();
    let (release, released) = mpsc::channel::<()>();
    let (done, finished) = mpsc::channel();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            pages.run(430 * 1024 * 1024, move || {
                held.send(()).unwrap();
                let _ = released.recv();
            });
        });
        holding.recv().expect("the archival page holds the lock");
        scope.spawn(move || {
            pages.run(3 * 1024 * 1024, move || {
                let _ = done.send(());
            });
        });
        let passed = finished.recv_timeout(Duration::from_secs(10));
        release.send(()).unwrap();
        assert!(
            passed.is_ok(),
            "a 3 MB page decodes while a 430 MB one holds the lock"
        );
    });
}

/// A decoder that panics on one large page must not close the lock to every
/// large page after it, since the pass goes on past a file that panicked.
#[test]
fn a_panic_under_the_lock_leaves_it_open() {
    let pages = LargePages::new(1000);
    let panicked = std::panic::catch_unwind(|| pages.run(1000, || panic!("a decoder bug")));
    assert!(panicked.is_err());
    assert_eq!(pages.run(1000, || 7), 7);
}

/// A strip run holds the lock across its parts, whose decodes go through
/// `run` on the same thread, so the holding thread passes through its own
/// lock while any other waits for it at the threshold and not a byte under it;
/// a hold that panics leaves its thread to wait like any other. Without the
/// holder check the first part fails; a check that passes any thread while one
/// holds, or a `>` for `>=`, the second; a lock at every size the third; a
/// holder left set once its hold drops, the fourth.
#[test]
fn a_hold_lets_its_own_thread_through_and_no_other() {
    let waiting = Arc::new(AtomicUsize::new(0));
    let shared = Arc::new(LargePages::new(1000).counting(Some(Arc::clone(&waiting))));
    let pages = &*shared;
    let one_waits = || {
        let deadline = Instant::now() + Duration::from_secs(10);
        while waiting.load(SeqCst) == 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        waiting.load(SeqCst)
    };

    // Not scoped: a holder that waits on itself never ends, and a scope would
    // wait for it.
    let (sent, got) = mpsc::channel();
    let through = Arc::clone(&shared);
    std::thread::spawn(move || {
        let _held = through.hold(1000);
        let _ = sent.send(through.run(1000, || through.run(1000, || 7)));
    });
    assert_eq!(
        got.recv_timeout(Duration::from_secs(10)).ok(),
        Some(7),
        "the holding thread runs through its own lock"
    );

    std::thread::scope(|scope| {
        let (held, holding) = mpsc::channel();
        let (release, released) = mpsc::channel::<()>();
        let (ran, has_run) = mpsc::channel();
        scope.spawn(move || {
            let _held = pages.hold(1000);
            held.send(()).unwrap();
            let _ = released.recv();
        });
        holding
            .recv_timeout(Duration::from_secs(10))
            .expect("the first thread holds the lock");
        scope.spawn(move || pages.run(1000, || ran.send(()).unwrap()));
        assert_eq!(one_waits(), 1, "another thread waits for the hold");
        assert!(
            has_run.recv_timeout(Duration::from_millis(300)).is_err(),
            "nor has it run"
        );
        release.send(()).unwrap();
        assert!(
            has_run.recv_timeout(Duration::from_secs(10)).is_ok(),
            "it runs once the hold drops"
        );
    });

    std::thread::scope(|scope| {
        let (held, holding) = mpsc::channel();
        let (release, released) = mpsc::channel::<()>();
        let (ran, has_run) = mpsc::channel();
        scope.spawn(move || {
            let _held = pages.hold(999);
            held.send(()).unwrap();
            let _ = released.recv();
        });
        holding
            .recv_timeout(Duration::from_secs(10))
            .expect("the first thread holds a byte under the threshold");
        scope.spawn(move || pages.run(1000, || ran.send(()).unwrap()));
        let passed = has_run.recv_timeout(Duration::from_secs(10));
        release.send(()).unwrap();
        assert!(
            passed.is_ok(),
            "a hold under the threshold keeps no other thread waiting"
        );
    });

    std::thread::scope(|scope| {
        let (caught, has_caught) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let (sent, got) = mpsc::channel();
        scope.spawn(move || {
            let panicked = std::panic::catch_unwind(|| {
                let _held = pages.hold(1000);
                panic!("a decoder bug");
            });
            caught.send(panicked.is_err()).unwrap();
            if gone.recv().is_ok() {
                let _ = sent.send(pages.run(1000, || 7));
            }
        });
        assert_eq!(
            has_caught.recv_timeout(Duration::from_secs(10)).ok(),
            Some(true),
            "the hold panicked"
        );
        let held = pages.lock.lock().unwrap_or_else(PoisonError::into_inner);
        go.send(()).unwrap();
        assert_eq!(
            one_waits(),
            1,
            "after its panic, the thread waits like any other"
        );
        assert_eq!(got.try_recv().ok(), None, "nor has its run returned");
        drop(held);
        assert_eq!(
            got.recv_timeout(Duration::from_secs(10)).ok(),
            Some(7),
            "it runs once the lock is let go"
        );
    });
}

/// The build the reads below are stamped with.
const BUILD: &str = "a-build";

/// `rel_path` under `tree` as a scan of `tree` records it, the unit a pass
/// is handed, and its digest as the scan's derive takes one.
fn scanned(tree: &Path, rel_path: &str) -> (Unit, String) {
    let library = crate::test_support::library();
    let conn = library.conn();
    let root = scan::add_root(&conn, tree).expect("adds the directory");
    scan::scan_root(&conn, &root).expect("walks it");
    let (size, mtime) = conn
        .query_row(
            "SELECT size, mtime FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2",
            rusqlite::params![root.id, rel_path],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap_or_else(|e| panic!("the walk recorded {rel_path}: {e}"));
    let path = root.path.join(rel_path);
    let digest = taiyaku_read::member_digest(&path).expect("hashes it");
    let unit = Unit {
        root_id: root.id,
        rel_path: rel_path.to_owned(),
        folder: path.is_dir(),
        path,
        sha256: Some(digest.clone()),
        size,
        mtime,
        left_out: None,
    };
    (unit, digest)
}

/// [`read_unit`] stamped [`BUILD`], through a lock no other read holds.
fn read(unit: &Unit, digest: &str, between: &mut dyn FnMut(Phase, usize) -> bool) -> Read {
    read_unit(
        unit,
        digest,
        Some(BUILD),
        &LargePages::new(LARGE_PAGE_BYTES),
        between,
    )
}

/// The row a read stored, or a panic naming what it came to instead.
fn stored(read: Read) -> Row {
    match read {
        Read::Stored(row) => row,
        other => panic!("stored nothing: {other:?}"),
    }
}

/// `entries` as a cbz at `path`, stored rather than compressed, so each
/// entry's bytes can be found in the archive's as they are.
fn cbz_of(path: &Path, entries: impl IntoIterator<Item = (String, Vec<u8>)>) {
    let mut zip = zip::ZipWriter::new(File::create(path).expect("creates the cbz"));
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for (name, bytes) in entries {
        zip.start_file(name, stored).expect("starts an entry");
        zip.write_all(&bytes).expect("writes an entry");
    }
    zip.finish().expect("finishes the cbz");
}

/// The print fixture's pages with page `bad` replaced by bytes the reader
/// lists as a page and no decoder takes.
fn fixture_with_garbage_at(bad: usize) -> Vec<(String, Vec<u8>)> {
    let mut pages = print_fixture_pages();
    pages[bad].1 = b"a png by name only".to_vec();
    pages
}

/// `entries` under `tree` as a cbz, or as a folder of files when `folder`,
/// and the path a scan of `tree` records them under.
fn plant(tree: &Path, folder: bool, entries: Vec<(String, Vec<u8>)>) -> &'static str {
    if !folder {
        cbz_of(&tree.join("pages.cbz"), entries);
        return "pages.cbz";
    }
    let dir = tree.join("pages");
    std::fs::create_dir(&dir).expect("makes the folder");
    for (name, bytes) in entries {
        std::fs::write(dir.join(name), bytes).expect("writes an entry");
    }
    "pages"
}

/// `unit`'s mtime moved a minute past the one its scan recorded.
fn move_mtime_on(unit: &Unit) {
    let later = SystemTime::UNIX_EPOCH
        + Duration::from_secs(u64::try_from(unit.mtime).expect("a recent mtime") + 60);
    File::options()
        .write(true)
        .open(&unit.path)
        .and_then(|file| file.set_modified(later))
        .expect("moves its mtime on");
}

/// `got` is the record `PRINT_FIXTURE` pins for page `i`, field by field.
fn assert_pinned(got: Option<&PagePrint>, i: usize) {
    let got = got.unwrap_or_else(|| panic!("page {i} is hashed"));
    let pinned = &PRINT_FIXTURE[i];
    assert_eq!(got.width, pinned.width, "page {i}'s width");
    assert_eq!(got.height, pinned.height, "page {i}'s height");
    assert_eq!(got.hash.0, pinned.hash, "page {i}'s hash");
    assert_eq!(
        got.halves.map(|(left, right)| (left.0, right.0)),
        pinned.halves,
        "page {i}'s halves"
    );
}

/// The path a scan of the tree records `planted` under, a fixture written
/// directly in it.
fn rel_path_of(planted: &Path) -> &str {
    planted
        .file_name()
        .and_then(|name| name.to_str())
        .expect("a fixture's name")
}

/// A fixture read whole: stored under its digest, stamped with the build and
/// this layout's version, and each record the one `PRINT_FIXTURE` pins,
/// spanning one entry: the fixture holds no run, so no continuation follows
/// any record, and the blob is the one the layout before the join wrote.
fn assert_read_as_pinned(tree: &Path, rel_path: &str) {
    let (unit, digest) = scanned(tree, rel_path);
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.sha256, digest, "keyed by its digest");
    assert_eq!(row.version, fingerprint::VERSION, "this layout");
    assert_eq!(row.outcome, Outcome::Whole, "every page hashed");
    assert_eq!(row.reason, None, "nothing to explain");
    assert_eq!(row.build.as_deref(), Some(BUILD), "the build that read it");
    assert_eq!(row.pages, 26, "one per page");
    let prints = decode(&row.prints).expect("the prints read back");
    assert_eq!(prints.len(), PRINT_FIXTURE.len(), "one record per page");
    for (i, print) in prints.iter().enumerate() {
        assert_pinned(print.as_ref(), i);
        assert_eq!(
            print.map(|print| print.entries),
            Some(1),
            "page {i} spans one entry: no continuation follows its record"
        );
    }
}

#[test]
fn a_streamed_cbz_matches_the_pinned_fixture() {
    let tree = TempDir::new("read-unit-cbz");
    let _ = print_fixture_cbz(&tree);
    assert_read_as_pinned(&tree, "print-fixture.cbz");
}

#[test]
fn a_streamed_folder_matches_the_pinned_fixture() {
    let tree = TempDir::new("read-unit-folder");
    let _ = print_fixture_folder(&tree);
    assert_read_as_pinned(&tree, "print-fixture");
}

/// The row's pages as [`STRIP_FIXTURE`] pins them: each hashed page with
/// the entries it spans.
fn joins_of(row: &Row) -> Vec<PinnedJoin> {
    let prints = decode(&row.prints).expect("the prints read back");
    (prints.iter().enumerate())
        .map(|(i, print)| {
            let print = print
                .as_ref()
                .unwrap_or_else(|| panic!("page {i} is hashed"));
            PinnedJoin {
                entries: print.entries,
                print: pinned(print),
            }
        })
        .collect()
}

/// A strip fixture read whole: stored under its digest at the version that
/// joins strips, a record per entry, and each page the one `STRIP_FIXTURE`
/// pins, entries included.
fn assert_strip_read_as_pinned(tree: &Path, planted: &Path) {
    let rel_path = rel_path_of(planted);
    let (unit, digest) = scanned(tree, rel_path);
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.sha256, digest, "{rel_path}: keyed by its digest");
    assert_eq!(row.version, 2, "{rel_path}: the version that joins strips");
    assert_eq!(
        row.outcome,
        Outcome::Whole,
        "{rel_path}: every entry hashed: {:?}",
        row.reason
    );
    assert_eq!(row.reason, None, "{rel_path}: nothing to explain");
    assert_eq!(
        row.pages, 24,
        "{rel_path}: one per entry, a joined page's parts included"
    );
    assert_strip_fixture(rel_path, &joins_of(&row));
}

#[test]
fn a_streamed_strip_archive_matches_the_pinned_fixture() {
    let tree = TempDir::new("read-unit-strip-cbz");
    let planted = strip_fixture_cbz(&tree);
    assert_strip_read_as_pinned(&tree, &planted);
}

#[test]
fn a_streamed_strip_folder_matches_the_pinned_fixture() {
    let tree = TempDir::new("read-unit-strip-folder");
    let planted = strip_fixture_folder(&tree);
    assert_strip_read_as_pinned(&tree, &planted);
}

/// Page 5 is never sampled for the border, page 4 is. A page the decoder
/// refuses keeps its place as a record not decoded, every other page reads as
/// pinned, and the file is partial: in an archive, and in a folder, whose
/// digest holds the refused page's bytes as it holds every page's.
#[test]
fn a_page_that_does_not_decode_keeps_its_place() {
    for (folder, bad) in [(false, 5), (false, 4), (true, 5), (true, 4)] {
        let tree = TempDir::new("read-unit-undecoded");
        let rel_path = plant(&tree, folder, fixture_with_garbage_at(bad));
        let (unit, digest) = scanned(&tree, rel_path);
        let row = stored(read(&unit, &digest, &mut |_, _| true));
        assert_eq!(
            row.outcome,
            Outcome::Partial,
            "{rel_path}: page {bad} refused"
        );
        assert_eq!(row.pages, 26, "{rel_path}: page {bad} refused");
        let name = format!("p{bad:02}.png");
        assert!(
            row.reason.as_deref().is_some_and(|why| why.contains(&name)),
            "the reason names {name}: {:?}",
            row.reason
        );
        let prints = decode(&row.prints).expect("the prints read back");
        assert_eq!(prints.len(), 26, "page {bad} refused");
        for (i, print) in prints.iter().enumerate() {
            if i == bad {
                assert_eq!(*print, None, "page {i} is not decoded");
            } else {
                assert_pinned(print.as_ref(), i);
            }
        }
    }
}

/// Five pages, every one sampled: two with bars of 4 a side, two of 8, and
/// one the decoder refuses. Left out, the refused sample leaves the upper
/// middle of 4, 4, 8, 8, so 8 comes off each side; counted as no border, it
/// would make the middle of 0, 4, 4, 8, 8, and 4 would.
#[test]
fn a_sample_that_does_not_decode_is_left_out_of_the_border() {
    let tree = TempDir::new("read-unit-bad-sample");
    let bars = [Some(4), Some(8), None, Some(4), Some(8)];
    let entries = (0u32..).zip(bars).map(|(seed, bar)| {
        let bytes = match bar {
            Some(bar) => print_page(96, 128, [bar; 4], seed),
            None => b"a png by name only".to_vec(),
        };
        (format!("p{seed:02}.png"), bytes)
    });
    cbz_of(&tree.join("bars.cbz"), entries);
    let (unit, digest) = scanned(&tree, "bars.cbz");
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.outcome, Outcome::Partial, "page 2 refused");
    let prints = decode(&row.prints).expect("the prints read back");
    assert_eq!(prints.len(), 5, "one record per page");
    for (i, (print, bar)) in prints.iter().zip(bars).enumerate() {
        match (print, bar) {
            (None, None) => {}
            (Some(print), Some(_)) => assert_eq!(
                (print.width, print.height),
                (96 - 16, 128 - 16),
                "page {i} less 8 a side"
            ),
            _ => panic!("page {i} is {print:?}"),
        }
    }
}

/// An entry the reader does not read leaves the pages' records as they are
/// and makes the file partial, in an archive and in a folder; a file of
/// nothing else holds no page at all.
#[test]
fn an_unread_entry_makes_a_file_partial() {
    for folder in [false, true] {
        let tree = TempDir::new("read-unit-unread");
        let mut entries = print_fixture_pages();
        entries.push((
            "p26.heic".to_owned(),
            b"a page format not read yet".to_vec(),
        ));
        let rel_path = plant(&tree, folder, entries);
        let (unit, digest) = scanned(&tree, rel_path);
        let row = stored(read(&unit, &digest, &mut |_, _| true));
        assert_eq!(
            row.outcome,
            Outcome::Partial,
            "{rel_path}: an entry left unread"
        );
        assert_eq!(row.pages, 26, "{rel_path}: the pages alone");
        assert!(
            row.reason
                .as_deref()
                .is_some_and(|why| why.contains("p26.heic")),
            "{rel_path}: the reason names p26.heic: {:?}",
            row.reason
        );
        let prints = decode(&row.prints).expect("the prints read back");
        assert_eq!(prints.len(), 26, "{rel_path}: the pages alone");
        for (i, print) in prints.iter().enumerate() {
            assert_pinned(print.as_ref(), i);
        }
    }

    let tree = TempDir::new("read-unit-unread-only");
    cbz_of(
        &tree.join("heic.cbz"),
        ["p00.heic", "p01.heic"].map(|name| (name.to_owned(), b"not read yet".to_vec())),
    );
    let (unit, digest) = scanned(&tree, "heic.cbz");
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.outcome, Outcome::Unreadable, "no page");
    assert_eq!(row.pages, 0, "no page");
    assert!(row.prints.is_empty(), "no record");
    for name in ["p00.heic", "p01.heic"] {
        assert!(
            row.reason.as_deref().is_some_and(|why| why.contains(name)),
            "the reason names {name}: {:?}",
            row.reason
        );
    }
}

/// Page 13's bytes in the archive lose their checksum. The walk ends there:
/// the pages before it keep their records, it and every page after it are not
/// hashed, and the reader's words are the reason. Page 13 is never sampled,
/// so the border is the fixture's.
#[test]
fn a_read_error_ends_the_walk_at_its_page() {
    let tree = TempDir::new("read-unit-corrupt");
    let path = tree.join("corrupt.cbz");
    let pages = print_fixture_pages();
    let page = pages[13].1.clone();
    cbz_of(&path, pages);
    let mut archive = std::fs::read(&path).expect("reads the archive");
    let at = archive
        .windows(page.len())
        .position(|bytes| bytes == page.as_slice())
        .expect("page 13's bytes are stored as they are");
    archive[at + page.len() / 2] ^= 0xFF;
    std::fs::write(&path, archive).expect("writes the archive back");

    let (unit, digest) = scanned(&tree, "corrupt.cbz");
    let words = taiyaku_read::for_each_member_page(&unit.path, &mut |_, _| Ok(()))
        .expect_err("page 13 does not read");
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.outcome, Outcome::Partial, "13 pages hashed");
    assert_eq!(row.pages, 26, "every page has its record");
    assert_eq!(row.reason, Some(words), "the reader's words");
    let prints = decode(&row.prints).expect("the prints read back");
    assert_eq!(prints.len(), 26, "every page has its record");
    for (i, print) in prints.iter().enumerate() {
        if i < 13 {
            assert_pinned(print.as_ref(), i);
        } else {
            assert_eq!(*print, None, "page {i} is not hashed");
        }
    }
}

#[test]
fn a_file_that_is_not_an_archive_is_unreadable() {
    let tree = TempDir::new("read-unit-noise");
    std::fs::write(
        tree.join("noise.cbz"),
        b"no archive in these bytes; ".repeat(64),
    )
    .expect("writes the file");
    let (unit, digest) = scanned(&tree, "noise.cbz");
    let words = taiyaku_read::member_page_names(&unit.path).expect_err("the reader refuses it");
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.outcome, Outcome::Unreadable, "nothing listed");
    assert_eq!(row.pages, 0, "nothing listed");
    assert!(row.prints.is_empty(), "no record");
    assert_eq!(row.reason, Some(words), "the reader's words");
}

/// Mid-walk the archive takes other bytes and a later mtime: what was read
/// may be neither content, so nothing is stored under the digest.
#[test]
fn a_file_rewritten_during_its_read_stores_nothing() {
    let tree = TempDir::new("read-unit-rewritten");
    let _ = print_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture.cbz");
    let read = read(&unit, &digest, &mut |phase, i| {
        if (phase, i) == (Phase::Walk, 3) {
            std::fs::write(&unit.path, b"other bytes").expect("rewrites the archive");
            move_mtime_on(&unit);
        }
        true
    });
    assert!(matches!(read, Read::Gone), "{read:?}");
}

/// A folder's own stamp does not move when a page is rewritten in place at
/// the same length, so only the bytes the walk hashed can tell.
#[test]
fn a_folder_whose_page_changes_during_its_read_stores_nothing() {
    let tree = TempDir::new("read-unit-folder-changed");
    let folder = print_fixture_folder(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture");
    let page = folder.join("p10.png");
    let read = read(&unit, &digest, &mut |phase, i| {
        if (phase, i) == (Phase::Walk, 3) {
            let other: Vec<u8> = std::fs::read(&page)
                .expect("reads the page")
                .iter()
                .map(|byte| !byte)
                .collect();
            std::fs::write(&page, other).expect("rewrites the page");
        }
        true
    });
    assert_eq!(
        stamp_of(&unit.path),
        Some((unit.size, unit.mtime)),
        "sanity: the folder's own stamp is as scanned"
    );
    let Read::NotItsDigest(NotIts::Hashed { digest: hashed, .. }) = &read else {
        panic!("not a walk that hashed every page: {read:?}");
    };
    assert_ne!(hashed, &digest, "the fixture: the page moved");
    assert_eq!(
        Ok(hashed),
        taiyaku_read::member_digest(&unit.path).as_ref(),
        "carries the digest of the bytes the walk read"
    );
}

/// A folder's page replaced, after its scan, by a link to nothing, its own
/// stamp put back: the walk ends on the read error, so its pages hash short of
/// the digest, and the read says the error rather than a rewrite.
#[test]
fn a_folder_whose_walk_ends_on_a_read_error_carries_the_error() {
    let tree = TempDir::new("read-unit-folder-read-error");
    let folder = print_fixture_folder(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture");
    let modified = std::fs::metadata(&folder)
        .and_then(|meta| meta.modified())
        .expect("the folder's mtime");
    let page = folder.join("p10.png");
    std::fs::remove_file(&page).expect("removes the page");
    std::os::unix::fs::symlink(folder.join("nowhere"), &page).expect("links the page to nothing");
    File::open(&folder)
        .and_then(|dir| dir.set_modified(modified))
        .expect("puts the folder's mtime back");
    assert_eq!(
        stamp_of(&unit.path),
        Some((unit.size, unit.mtime)),
        "the fixture: the folder's own stamp is as scanned"
    );

    let read = read(&unit, &digest, &mut |_, _| true);

    let Read::NotItsDigest(NotIts::Ended(why)) = &read else {
        panic!("not the read error: {read:?}");
    };
    assert!(why.contains("p10.png"), "names the page: {why}");
}

/// A file removed or touched after the scan is not read at all, and one
/// removed partway through its read stores nothing: each stays due.
#[test]
fn a_file_gone_before_or_during_its_read_stores_nothing() {
    let tree = TempDir::new("read-unit-gone-before");
    let _ = print_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture.cbz");
    std::fs::remove_file(&unit.path).expect("removes the file");
    let mut asked = 0;
    let before = read(&unit, &digest, &mut |_, _| {
        asked += 1;
        true
    });
    assert!(matches!(before, Read::Gone), "removed before: {before:?}");
    assert_eq!(asked, 0, "removed before: no page asked about");

    let tree = TempDir::new("read-unit-touched-before");
    let _ = print_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture.cbz");
    move_mtime_on(&unit);
    let mut asked = 0;
    let touched = read(&unit, &digest, &mut |_, _| {
        asked += 1;
        true
    });
    assert!(matches!(touched, Read::Gone), "touched before: {touched:?}");
    assert_eq!(asked, 0, "touched before: no page asked about");

    let tree = TempDir::new("read-unit-gone-during");
    let _ = print_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture.cbz");
    let during = read(&unit, &digest, &mut |phase, i| {
        if (phase, i) == (Phase::Walk, 3) {
            std::fs::remove_file(&unit.path).expect("removes the file");
        }
        true
    });
    assert!(matches!(during, Read::Gone), "removed during: {during:?}");
}

/// `between` is asked before each sampled page and then before each walked
/// page is read, and a `false` from either ends the read with nothing stored.
#[test]
fn a_stop_between_pages_stores_nothing() {
    let tree = TempDir::new("read-unit-stop");
    let _ = print_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture.cbz");

    let mut asked = Vec::new();
    let walk = read(&unit, &digest, &mut |phase, i| {
        asked.push((phase, i));
        (phase, i) != (Phase::Walk, 7)
    });
    assert!(matches!(walk, Read::Stopped), "stopped at page 7: {walk:?}");
    let expected: Vec<(Phase, usize)> = border_sample(26)
        .map(|i| (Phase::Sample, i))
        .chain((0..=7).map(|i| (Phase::Walk, i)))
        .collect();
    assert_eq!(asked, expected, "the pages asked about, in order");

    // Page 7 goes when page 6 is asked about: a walk that read page 7 before
    // asking about it would fail on the missing file rather than stop.
    let tree = TempDir::new("read-unit-stop-folder");
    let folder = print_fixture_folder(&tree);
    let (unit_of_folder, folder_digest) = scanned(&tree, "print-fixture");
    let mut asked = Vec::new();
    let folder_walk = read(&unit_of_folder, &folder_digest, &mut |phase, i| {
        asked.push((phase, i));
        if (phase, i) == (Phase::Walk, 6) {
            std::fs::remove_file(folder.join("p07.png")).expect("removes page 7");
        }
        (phase, i) != (Phase::Walk, 7)
    });
    assert!(
        matches!(folder_walk, Read::Stopped),
        "a folder stopped at page 7, unread: {folder_walk:?}"
    );
    assert_eq!(asked, expected, "the folder's pages asked about, in order");

    let sample = read(&unit, &digest, &mut |phase, i| {
        (phase, i) != (Phase::Sample, 4)
    });
    assert!(
        matches!(sample, Read::Stopped),
        "stopped at sampled page 4: {sample:?}"
    );
}

/// A page added to a folder after the read listed its pages, sorting after
/// them, is never read: the walk ends at the listed count, so no page past
/// it is read unasked. The addition moves the folder's own stamp, so the
/// read stores nothing. Added as page 0 is asked about, before the walk's
/// own listing, which would otherwise hold it.
#[test]
fn a_folder_that_gains_a_page_during_its_read_is_read_no_further() {
    let tree = TempDir::new("read-unit-gains-a-page");
    let folder = print_fixture_folder(&tree);
    let added = print_page(96, 128, [6, 3, 2, 5], 99);
    let mut asked = Vec::new();
    let walked = walk(
        (&folder).into(),
        26,
        Border::default(),
        &LargePages::new(LARGE_PAGE_BYTES),
        &mut |phase, i| {
            asked.push((phase, i));
            if i == 0 {
                std::fs::write(folder.join("p99.png"), &added).expect("adds a page");
            }
            true
        },
        None,
    )
    .expect("nothing stops the walk");
    let every_page: Vec<(Phase, usize)> = (0..26).map(|i| (Phase::Walk, i)).collect();
    assert_eq!(walked.prints.len(), 26, "only the listed pages are read");
    assert_eq!(walked.failed, None, "the walk ends as a whole one does");
    assert_eq!(asked, every_page, "the pages asked about");

    let tree = TempDir::new("read-unit-gains-a-page-whole");
    let folder = print_fixture_folder(&tree);
    let (unit, digest) = scanned(&tree, "print-fixture");
    let mut asked = Vec::new();
    let read = read(&unit, &digest, &mut |phase, i| {
        asked.push((phase, i));
        if (phase, i) == (Phase::Walk, 0) {
            std::fs::write(folder.join("p99.png"), &added).expect("adds a page");
            let later = SystemTime::UNIX_EPOCH
                + Duration::from_secs(u64::try_from(unit.mtime).expect("a recent mtime") + 60);
            File::open(&folder)
                .and_then(|dir| dir.set_modified(later))
                .expect("moves the folder's mtime on, as a later addition would");
        }
        true
    });
    assert!(matches!(read, Read::Gone), "{read:?}");
    assert!(
        asked.iter().all(|&(_, i)| i < 26),
        "no page past the listing is asked about: {asked:?}"
    );
}

/// A page at the threshold waits for the lock, in the border
/// sample (page 4) and in the walk (page 5, never sampled), while the pages
/// under it before it went on. A read that decoded either outside the lock
/// would ask about the page after it while the lock is held.
#[test]
fn a_large_page_waits_for_the_lock() {
    for (big, phase, next) in [(4, Phase::Sample, 6), (5, Phase::Walk, 6)] {
        let tree = TempDir::new("read-unit-large");
        let mut pages = print_fixture_pages();
        pages[big].1 = print_page(400, 600, [6, 3, 2, 5], 99);
        let threshold = pages[big].1.len();
        for (i, (_, bytes)) in pages.iter().enumerate() {
            assert!(
                i == big || bytes.len() < threshold,
                "sanity: page {i} is under page {big}'s size"
            );
        }
        cbz_of(&tree.join("large.cbz"), pages);
        let (unit, digest) = scanned(&tree, "large.cbz");
        let large = LargePages::new(threshold);
        let (tell, asked) = mpsc::channel();
        let mut between = move |phase: Phase, i: usize| {
            let _ = tell.send((phase, i));
            true
        };
        std::thread::scope(|scope| {
            // Taken in here so a failed assertion drops it before the scope
            // joins the reader it blocks.
            let held = large.lock.lock().expect("the lock is free");
            let reader = scope.spawn(|| read_unit(&unit, &digest, None, &large, &mut between));
            while asked
                .recv_timeout(Duration::from_secs(10))
                .expect("the read reaches the large page")
                != (phase, big)
            {}
            assert!(
                asked.recv_timeout(Duration::from_millis(300)).is_err(),
                "page {big} waits: nothing asked about page {next} yet"
            );
            drop(held);
            let read = reader.join().expect("the read ends");
            assert!(matches!(read, Read::Stored(_)), "page {big}: {read:?}");
        });
    }
}

/// A file of companions alone holds no page and leaves nothing unread, so it
/// is stored unreadable for holding no page, and the reason says so.
#[test]
fn a_file_of_companions_alone_is_unreadable_for_holding_no_page() {
    let tree = TempDir::new("read-unit-companions-only");
    cbz_of(
        &tree.join("info.cbz"),
        [("ComicInfo.xml".to_owned(), b"<ComicInfo/>".to_vec())],
    );
    let (unit, digest) = scanned(&tree, "info.cbz");
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    assert_eq!(row.outcome, Outcome::Unreadable);
    assert_eq!(row.pages, 0);
    assert_eq!(row.reason.as_deref(), Some("it holds no page"));
}

/// The strip fixture's sampled pages after the join: `border_sample`'s
/// entries 0, 2, …, 22 fall in page 0 (the cover), 1 (p01–p12), 3 (p14),
/// 5 (p16), 7 (p18), 8 (p19–p21) and 9 (p22–p23), each measured once.
const STRIP_SAMPLED_PAGES: [usize; 7] = [0, 1, 3, 5, 7, 8, 9];

/// A file with no run is read as it was before the join: its sample, then
/// each entry walked once, and nothing asked under `Phase::Join`.
#[test]
fn a_file_with_no_run_is_walked_once() {
    let tree = TempDir::new("read-unit-walked-once");
    let planted = print_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, rel_path_of(&planted));
    let mut asked = Vec::new();
    stored(read(&unit, &digest, &mut |phase, i| {
        asked.push((phase, i));
        true
    }));
    let expected: Vec<(Phase, usize)> = border_sample(26)
        .map(|i| (Phase::Sample, i))
        .chain((0..26).map(|i| (Phase::Walk, i)))
        .collect();
    assert_eq!(asked, expected, "the sample, then each entry walked once");
}

/// A file holding a run is walked once under `Phase::Walk`, as any file is,
/// then asked under `Phase::Join` before each sampled page of the joined
/// file, by page, and before each entry of its second walk, by entry: so the
/// pass's page hook, which counts `Walk`, sees each entry once. In an
/// archive and in a folder.
#[test]
fn a_file_with_a_run_is_walked_again_under_join() {
    for folder in [false, true] {
        let tree = TempDir::new("read-unit-walked-again");
        let rel_path = plant(&tree, folder, strip_fixture_pages());
        let (unit, digest) = scanned(&tree, rel_path);
        let mut asked = Vec::new();
        stored(read(&unit, &digest, &mut |phase, i| {
            asked.push((phase, i));
            true
        }));
        let expected: Vec<(Phase, usize)> = border_sample(24)
            .map(|i| (Phase::Sample, i))
            .chain((0..24).map(|i| (Phase::Walk, i)))
            .chain(STRIP_SAMPLED_PAGES.map(|page| (Phase::Join, page)))
            .chain((0..24).map(|i| (Phase::Join, i)))
            .collect();
        assert_eq!(
            asked, expected,
            "{rel_path}: the sample, the walk, the joined file's sample, then the second walk"
        );
    }
}

/// A run over the pixel cap is read as a file with no run: each entry a page
/// of its own, and no second walk.
#[test]
fn a_run_over_the_pixel_cap_is_read_a_page_an_entry() {
    let a_band_fewer = [vec![(1024, 512); 127], vec![(1024, 64)]].concat();
    assert_eq!(
        fingerprint::tight_strip_runs(&a_band_fewer),
        vec![0..128],
        "sanity: the shape joins under the cap"
    );
    let band = jpeg_page(1024, 512);
    let entries: Vec<(String, Vec<u8>)> = (0..128)
        .map(|i| (format!("p{i:03}.jpg"), band.clone()))
        .chain([("p128.jpg".to_owned(), jpeg_page(1024, 64))])
        .collect();
    let tree = TempDir::new("read-unit-over-the-cap");
    let rel_path = plant(&tree, false, entries);
    let (unit, digest) = scanned(&tree, rel_path);
    let mut asked = Vec::new();
    let row = stored(read(&unit, &digest, &mut |phase, i| {
        asked.push((phase, i));
        true
    }));
    assert_eq!(
        (row.outcome, row.pages),
        (Outcome::Whole, 129),
        "{:?}",
        row.reason
    );
    let entries: Vec<Option<u32>> = (decode(&row.prints).expect("the prints read back"))
        .into_iter()
        .map(|print| print.map(|print| print.entries))
        .collect();
    assert_eq!(entries, vec![Some(1); 129], "each entry a page of its own");
    let joins: Vec<&(Phase, usize)> = (asked.iter())
        .filter(|&&(phase, _)| phase == Phase::Join)
        .collect();
    assert!(joins.is_empty(), "no second walk: {joins:?}");
}

/// A `false` under `Phase::Join` ends the read with nothing stored and
/// nothing asked after it: at the second walk's first entry, the first
/// `Join` after the joined file's sampled pages; at its entry 5, inside the
/// run p01–p12, asked from within the walk; and at the very first `Join`,
/// before its first sampled page.
#[test]
fn a_stop_during_the_second_walk_stores_nothing() {
    let tree = TempDir::new("read-unit-stop-join");
    let planted = strip_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, rel_path_of(&planted));
    for (joins_before, index, at) in [
        (
            STRIP_SAMPLED_PAGES.len(),
            0,
            "the second walk's first entry",
        ),
        (
            STRIP_SAMPLED_PAGES.len() + 5,
            5,
            "the second walk's entry 5",
        ),
        (0, 0, "the first sampled page"),
    ] {
        let mut asked = Vec::new();
        let mut joins = 0;
        let read = read(&unit, &digest, &mut |phase, i| {
            asked.push((phase, i));
            if phase != Phase::Join {
                return true;
            }
            joins += 1;
            joins <= joins_before
        });
        assert!(matches!(read, Read::Stopped), "stopped at {at}: {read:?}");
        assert_eq!(
            joins,
            joins_before + 1,
            "stopped at {at}: no Join asked after it"
        );
        assert_eq!(
            asked.last(),
            Some(&(Phase::Join, index)),
            "stopped at {at}: nothing asked after it"
        );
    }
}

/// The strip fixture with p20, the middle part of the run p19–p21, replaced
/// by bytes no decoder reads. The entry not decoded is in no run: the run is
/// cut before it, and p21 after it has no band to be cut from, so p19, p20
/// and p21 are pages of their own while the file's other runs join, and its
/// border, as pinned. The file is partial, and `pages` counts every entry.
#[test]
fn an_entry_that_does_not_decode_is_in_no_run() {
    let mut entries = strip_fixture_pages();
    entries[20].1 = b"a png by name only".to_vec();

    let tree = TempDir::new("read-unit-strip-undecoded-walk");
    let rel_path = plant(&tree, false, entries.clone());
    let walked = walk(
        (&tree.join(rel_path)).into(),
        24,
        Border::default(),
        &LargePages::new(LARGE_PAGE_BYTES),
        &mut |_, _| true,
        None,
    )
    .expect("nothing stops the walk");
    assert_eq!(
        fingerprint::tight_strip_runs(&walked.sizes),
        [1..13, 22..24],
        "p20 is in no run, and p19–p21's is cut at it"
    );

    for folder in [false, true] {
        let tree = TempDir::new("read-unit-strip-undecoded");
        let rel_path = plant(&tree, folder, entries.clone());
        let (unit, digest) = scanned(&tree, rel_path);
        let row = stored(read(&unit, &digest, &mut |_, _| true));
        assert_eq!(row.outcome, Outcome::Partial, "{rel_path}: p20 refused");
        assert_eq!(row.pages, 24, "{rel_path}: one per entry");
        assert!(
            row.reason
                .as_deref()
                .is_some_and(|why| why.contains("p20.png")),
            "{rel_path}: the reason names p20.png: {:?}",
            row.reason
        );
        let prints = decode(&row.prints).expect("the prints read back");
        assert_eq!(
            prints.len(),
            12,
            "{rel_path}: the pinned ten, p19–p21 as three pages"
        );
        assert_eq!(prints[9], None, "{rel_path}: p20 is not decoded");
        for (page, entry, height) in [(8, "p19", 80), (10, "p21", 72)] {
            let print = prints[page].unwrap_or_else(|| panic!("{rel_path}: {entry} is hashed"));
            assert_eq!(
                (print.entries, print.width, print.height),
                (1, 120 - 12, height - 10),
                "{rel_path}: {entry} alone, less the pinned border"
            );
        }
        for (page, pinned_page) in (0..8).map(|page| (page, page)).chain([(11, 9)]) {
            let print = prints[page].unwrap_or_else(|| panic!("{rel_path}: page {page} is hashed"));
            assert_eq!(
                PinnedJoin {
                    entries: print.entries,
                    print: pinned(&print),
                },
                STRIP_FIXTURE[pinned_page],
                "{rel_path}: page {page} as pinned"
            );
        }
    }
}

/// A strip folder's page rewritten in place once its first walk has ended: a
/// run's part to another size, to bytes no decoder reads, and to other art at
/// its own size, and a page of its own to another size. The folder's own
/// stamp does not move, so only the second walk can tell: the bytes the
/// prints would come from do not hash to the digest, and nothing is stored.
#[test]
fn a_strip_folder_changed_between_its_walks_stores_nothing() {
    for (name, bytes) in [
        ("p05.png", print_page(160, 90, [6, 6, 0, 0], 99)),
        ("p05.png", b"a png by name only".to_vec()),
        ("p05.png", print_page(160, 100, [6, 6, 0, 0], 99)),
        ("p13.png", print_page(176, 96, [6, 6, 5, 5], 99)),
    ] {
        let tree = TempDir::new("read-unit-strip-changed");
        let rel_path = plant(&tree, true, strip_fixture_pages());
        let (unit, digest) = scanned(&tree, rel_path);
        let mut rewritten = false;
        let read = read(&unit, &digest, &mut |phase, _| {
            if phase == Phase::Join && !rewritten {
                std::fs::write(unit.path.join(name), &bytes).expect("rewrites the page");
                rewritten = true;
            }
            true
        });
        assert!(rewritten, "{name}: the read reached its second walk");
        assert_eq!(
            stamp_of(&unit.path),
            Some((unit.size, unit.mtime)),
            "{name}: the fixture: the folder's own stamp is as scanned"
        );
        assert!(
            matches!(read, Read::NotItsDigest(NotIts::Changed)),
            "{name}: {read:?}"
        );
    }
}

/// A strip archive rewritten between its walks at its own size, its mtime
/// put back, so its stamp is as scanned: a run's part, and a page of its own,
/// to bytes no decoder reads. The second walk ends and the read is gone, as
/// an archive changed while it is read is: `NotItsDigest` is a folder's, and
/// its pass says the folder's pages do not hash to its digest.
#[test]
fn a_strip_archive_changed_between_its_walks_at_its_stamp_is_gone() {
    for bad in ["p05.png", "p13.png"] {
        let tree = TempDir::new("read-unit-strip-archive-changed");
        let rel_path = plant(&tree, false, strip_fixture_pages());
        let (unit, digest) = scanned(&tree, rel_path);
        let mut rewritten = false;
        let read = read(&unit, &digest, &mut |phase, _| {
            if phase == Phase::Join && !rewritten {
                let modified = (std::fs::metadata(&unit.path).and_then(|m| m.modified()))
                    .expect("reads its mtime");
                cbz_of(
                    &unit.path,
                    strip_fixture_pages().into_iter().map(|(name, bytes)| {
                        let bytes = if name == bad {
                            vec![b'x'; bytes.len()]
                        } else {
                            bytes
                        };
                        (name, bytes)
                    }),
                );
                File::options()
                    .write(true)
                    .open(&unit.path)
                    .and_then(|file| file.set_modified(modified))
                    .expect("puts its mtime back");
                rewritten = true;
            }
            true
        });
        assert!(rewritten, "{bad}: the read reached its second walk");
        assert_eq!(
            stamp_of(&unit.path),
            Some((unit.size, unit.mtime)),
            "{bad}: the fixture: the archive's stamp is as scanned"
        );
        assert!(matches!(read, Read::Gone), "{bad}: {read:?}");
    }
}

/// A joined page's border is measured on the joined page, not on its first
/// part alone: every part has side bars of 6 and the first alone of 12, so
/// only the first part's columns are flat to 12. Every page the join samples
/// is joined, so a part measured alone would set the file's border.
#[test]
fn a_joined_page_is_measured_whole_for_the_border() {
    let tree = TempDir::new("read-unit-joined-border");
    let rel_path = plant(
        &tree,
        false,
        (0..12)
            .map(|i| {
                let (height, bars) = match i % 3 {
                    0 => (100, [12, 12, 5, 0]),
                    1 => (100, [6, 6, 0, 0]),
                    _ => (40, [6, 6, 0, 5]),
                };
                (format!("p{i:02}.png"), print_page(160, height, bars, i))
            })
            .collect(),
    );
    let (unit, digest) = scanned(&tree, rel_path);
    let row = stored(read(&unit, &digest, &mut |_, _| true));
    let pages: Vec<_> = (joins_of(&row).iter())
        .map(|join| (join.entries, join.print.width, join.print.height))
        .collect();
    assert_eq!(pages, vec![(3, 148, 230); 4], "entries, width, height");
}

/// A strip folder's run part rewritten in place at its own size during the
/// first walk, before the walk reaches it: the first walk's bytes do not hash
/// to the digest, so nothing is stored, and the file is not walked again for
/// a join that could store nothing either.
#[test]
fn a_strip_folder_that_is_not_its_digest_is_not_walked_again() {
    let tree = TempDir::new("read-unit-strip-not-its-digest");
    let rel_path = plant(&tree, true, strip_fixture_pages());
    let (unit, digest) = scanned(&tree, rel_path);
    let mut asked = Vec::new();
    let read = read(&unit, &digest, &mut |phase, i| {
        asked.push((phase, i));
        if (phase, i) == (Phase::Walk, 3) {
            let other = print_page(160, 100, [6, 6, 0, 0], 99);
            std::fs::write(unit.path.join("p10.png"), other).expect("rewrites the page");
        }
        true
    });
    assert_eq!(
        stamp_of(&unit.path),
        Some((unit.size, unit.mtime)),
        "the fixture: the folder's own stamp is as scanned"
    );
    let Read::NotItsDigest(NotIts::Hashed { digest: hashed, .. }) = &read else {
        panic!("not a walk that hashed every page: {read:?}");
    };
    assert_eq!(
        Ok(hashed),
        taiyaku_read::member_digest(&unit.path).as_ref(),
        "carries the digest of the bytes the walk read"
    );
    assert!(
        !asked.iter().any(|&(phase, _)| phase == Phase::Join),
        "no second walk: {asked:?}"
    );
}

/// The second walk given no digest, as an archive's is, whose reader holds
/// each page to its checksum instead: a run's part, or a page of its own,
/// decoding to another size than the first walk gave ends it, since the runs
/// the first walk found need not be this file's.
#[test]
fn a_page_of_another_size_ends_the_second_walk() {
    for (name, bytes) in [
        ("p05.png", print_page(160, 90, [6, 6, 0, 0], 99)),
        ("p13.png", print_page(176, 96, [6, 6, 5, 5], 99)),
    ] {
        let tree = TempDir::new("read-unit-second-walk-size");
        let folder = tree.join(plant(&tree, true, strip_fixture_pages()));
        let large = LargePages::new(LARGE_PAGE_BYTES);
        let first = walk(
            (&folder).into(),
            24,
            Border::default(),
            &large,
            &mut |_, _| true,
            None,
        )
        .expect("nothing stops the walk");
        let units = fingerprint::units(24, &fingerprint::tight_strip_runs(&first.sizes));
        let second = |folder: &Path| {
            walk_joined(
                folder.into(),
                &first,
                &units,
                Border::default(),
                None,
                &large,
                &mut |_, _| true,
            )
        };
        assert!(
            second(&folder).is_ok_and(|prints| prints.len() == STRIP_FIXTURE.len()),
            "{name}: the fixture: unchanged, its runs are joined"
        );
        std::fs::write(folder.join(name), &bytes).expect("rewrites the page");
        let changed = second(&folder);
        assert!(matches!(changed, Err(Read::Gone)), "{name}: {changed:?}");
    }
}

/// A strip run of JPEG XL pages is joined as its PNG twin is. The twins are
/// djxl's decodes of lossless encodings, so the two files hold the same
/// pixels and must give the same records, entries included; the twin is held
/// to its join first, so two files that both fail to join do not pass.
#[test]
fn a_jpeg_xl_run_is_joined() {
    crate::jxl::register();
    let prints_of = |twin: bool| {
        let entries = [
            ("p00", "lossless"),
            ("p01", "band"),
            ("p02", "band"),
            ("p03", "tail"),
            ("p04", "lossless"),
        ]
        .map(|(name, page)| {
            let (extension, fixture) = if twin {
                ("png", format!("{page}.djxl.png"))
            } else {
                ("jxl", format!("{page}.jxl"))
            };
            (
                format!("{name}.{extension}"),
                jxl_fixture(&fixture).to_vec(),
            )
        });
        let tree = TempDir::new("read-unit-jxl-run");
        let rel_path = plant(&tree, false, entries.to_vec());
        let (unit, digest) = scanned(&tree, rel_path);
        let row = stored(read(&unit, &digest, &mut |_, _| true));
        let file = if twin {
            "the PNG twin"
        } else {
            "the JPEG XL file"
        };
        assert_eq!(
            (row.outcome, row.pages),
            (Outcome::Whole, 5),
            "{file}: every entry hashed"
        );
        decode(&row.prints).expect("the prints read back")
    };
    let twin = prints_of(true);
    assert_eq!(
        (twin.iter())
            .map(|print| print.map(|print| print.entries))
            .collect::<Vec<_>>(),
        [Some(1), Some(3), Some(1)],
        "the twin joins band, band and tail"
    );
    assert_eq!(prints_of(false), twin, "the JPEG XL file joins as its twin");
}

/// What the run p01-p03 of [`run_of_small_parts`] decodes to: its parts and its
/// joined page.
const SMALL_RUN_BYTES: usize = 384_000;

/// Five entries, the middle three a run, p01-p03, of 400×200, 400×200 and
/// 400×80, whose decoded bytes are [`SMALL_RUN_BYTES`] while each entry's
/// encoded size is under a quarter of them: a lock at a threshold near the
/// run's bytes is the run's hold, never one entry's decode.
fn run_of_small_parts() -> Vec<(String, Vec<u8>)> {
    let pages: Vec<(String, Vec<u8>)> = [
        (96, 128, [6, 6, 5, 5]),
        (400, 200, [6, 6, 5, 0]),
        (400, 200, [6, 6, 0, 0]),
        (400, 80, [6, 6, 0, 5]),
        (96, 128, [6, 6, 5, 5]),
    ]
    .into_iter()
    .zip(0u32..)
    .map(|((width, height, bars), i)| (format!("p{i:02}.png"), print_page(width, height, bars, i)))
    .collect();
    assert_eq!(
        fingerprint::strip_run_bytes(&[(400, 200), (400, 200), (400, 80)]),
        SMALL_RUN_BYTES,
        "sanity: what the run decodes to"
    );
    for (i, (_, bytes)) in pages.iter().enumerate() {
        assert!(
            bytes.len() < SMALL_RUN_BYTES / 4,
            "sanity: entry {i} is under a quarter of the run's bytes"
        );
    }
    pages
}

/// A run holds the lock by what it decodes to, from before its first part
/// decodes until its page is described: at the threshold the run decodes to,
/// the second walk's asks before p02 and p03 see the lock held and its ask
/// before p04 sees it let go, and in each read the three parts and the join
/// run on the holder's thread, eight calls; a byte over, none of this. A hold
/// let go after the next ask is seen at p04; one at a part's encoded size
/// passes no call; one let go before a join, or one around the join alone,
/// passes fewer than eight.
#[test]
fn a_run_of_small_parts_holds_the_lock_from_its_first_part_through_its_join() {
    let tree = TempDir::new("read-unit-small-run");
    let rel_path = plant(&tree, false, run_of_small_parts());
    let (unit, digest) = scanned(&tree, rel_path);
    for (threshold, held, calls) in [(SMALL_RUN_BYTES, true, 8), (SMALL_RUN_BYTES + 1, false, 0)] {
        let passing = Arc::new(AtomicUsize::new(0));
        let large = LargePages::new(threshold).counting_passes(Some(Arc::clone(&passing)));
        let (tell, asked) = mpsc::channel();
        let (go, gone_on) = mpsc::channel::<()>();
        let mut between = move |phase: Phase, i: usize| {
            let _ = tell.send((phase, i));
            if phase == Phase::Join {
                let _ = gone_on.recv();
            }
            true
        };
        let seen = std::thread::scope(|scope| {
            // Owned in here so a failed assertion drops it before the scope
            // joins the reader waiting on it.
            let go = go;
            let reader = scope.spawn(|| read_unit(&unit, &digest, None, &large, &mut between));
            let mut seen = Vec::new();
            while seen.len() < 8 {
                let (phase, i) = asked
                    .recv_timeout(Duration::from_secs(10))
                    .expect("the read asks before each page");
                if phase == Phase::Join {
                    let locked = matches!(large.lock.try_lock(), Err(TryLockError::WouldBlock));
                    seen.push((i, locked));
                    go.send(()).expect("the reader waits for its go");
                }
            }
            let read = reader.join().expect("the read ends");
            assert!(
                matches!(read, Read::Stored(_)),
                "threshold {threshold}: {read:?}"
            );
            seen
        });
        assert_eq!(
            seen,
            [
                (0, false),
                (1, false),
                (2, false),
                (0, false),
                (1, false),
                (2, held),
                (3, held),
                (4, false),
            ],
            "threshold {threshold}: the lock at each Join ask, the re-sample's pages \
             then the second walk's entries"
        );
        assert_eq!(
            passing.load(SeqCst),
            calls,
            "threshold {threshold}: the calls on the holder's thread, the re-sample's \
             three parts and join then the second walk's"
        );
    }
}

/// The re-sample holds the lock for a run's page too: with the lock taken at
/// its ask, page 1, the joined p01-p03, waits for it, and nothing more is
/// asked until it is let go.
#[test]
fn a_sampled_run_of_small_parts_waits_for_the_lock() {
    let tree = TempDir::new("read-unit-sampled-run");
    let rel_path = plant(&tree, false, run_of_small_parts());
    let (unit, digest) = scanned(&tree, rel_path);
    let waiting = Arc::new(AtomicUsize::new(0));
    let large = LargePages::new(SMALL_RUN_BYTES).counting(Some(Arc::clone(&waiting)));
    let (tell, asked) = mpsc::channel();
    let (go, gone_on) = mpsc::channel::<()>();
    let mut waited = false;
    let mut between = move |phase: Phase, i: usize| {
        let _ = tell.send((phase, i));
        if (phase, i) == (Phase::Join, 1) && !waited {
            waited = true;
            let _ = gone_on.recv();
        }
        true
    };
    std::thread::scope(|scope| {
        // Owned in here, as `held` is, so a failed assertion drops both
        // before the scope joins the reader they hold.
        let go = go;
        let reader = scope.spawn(|| read_unit(&unit, &digest, None, &large, &mut between));
        while asked
            .recv_timeout(Duration::from_secs(10))
            .expect("the re-sample reaches page 1")
            != (Phase::Join, 1)
        {}
        let held = large.lock.lock().expect("the lock is free");
        go.send(()).expect("the reader waits at page 1");
        let deadline = Instant::now() + Duration::from_secs(10);
        while waiting.load(SeqCst) == 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(waiting.load(SeqCst), 1, "the run's page waits for the lock");
        assert!(
            asked.recv_timeout(Duration::from_millis(300)).is_err(),
            "nothing asked about page 2 yet"
        );
        drop(held);
        let read = reader.join().expect("the read ends");
        assert!(matches!(read, Read::Stored(_)), "{read:?}");
    });
}

/// At a threshold every page meets, a run's hold, its parts' decodes and its
/// join each take the lock on one thread, so the run would wait for itself
/// but for the holder passing through: the five entries, and the strip
/// fixture, whose runs follow one another, are read whole and joined as at
/// the server's threshold. Each read is on a thread of its own, so one that
/// waits for itself fails the wait rather than hanging the run.
#[test]
fn a_run_whose_parts_each_take_the_lock_does_not_wait_for_itself() {
    let read_at = |threshold: usize, unit: &Unit, digest: &str| {
        let (unit, digest) = (unit.clone(), digest.to_owned());
        let (tell, told) = mpsc::channel();
        std::thread::spawn(move || {
            let large = LargePages::new(threshold);
            let _ = tell.send(read_unit(&unit, &digest, None, &large, &mut |_, _| true));
        });
        stored(
            told.recv_timeout(Duration::from_secs(30))
                .unwrap_or_else(|e| panic!("at {threshold}, the read ends: {e}")),
        )
    };
    let tree = TempDir::new("read-unit-run-at-one");
    let rel_path = plant(&tree, false, run_of_small_parts());
    let (unit, digest) = scanned(&tree, rel_path);
    let entries: Vec<Option<u32>> = (decode(&read_at(1, &unit, &digest).prints))
        .expect("the prints read back")
        .into_iter()
        .map(|print| print.map(|print| print.entries))
        .collect();
    assert_eq!(entries, [Some(1), Some(3), Some(1)], "p01-p03 joins");
    let tree = TempDir::new("read-unit-strip-at-one");
    let planted = strip_fixture_cbz(&tree);
    let (unit, digest) = scanned(&tree, rel_path_of(&planted));
    assert_eq!(
        read_at(1, &unit, &digest).prints,
        read_at(LARGE_PAGE_BYTES, &unit, &digest).prints,
        "the strip fixture reads at 1 as at the server's threshold"
    );
}

/// A read stopped inside a run, after its hold is taken, lets the lock go:
/// the lock is free once the read ends, and the next read through the same
/// pages is stored.
#[test]
fn a_run_stopped_mid_way_lets_the_lock_go() {
    let tree = TempDir::new("read-unit-run-stopped");
    let rel_path = plant(&tree, false, run_of_small_parts());
    let (unit, digest) = scanned(&tree, rel_path);
    let large = LargePages::new(SMALL_RUN_BYTES);
    let read = read_unit(&unit, &digest, None, &large, &mut |phase, i| {
        (phase, i) != (Phase::Join, 3)
    });
    assert!(matches!(read, Read::Stopped), "stopped at p03: {read:?}");
    assert!(
        large.lock.try_lock().is_ok(),
        "the stopped run let the lock go"
    );
    let read = read_unit(&unit, &digest, None, &large, &mut |_, _| true);
    assert!(matches!(read, Read::Stored(_)), "the next read: {read:?}");
}

/// A part's encoded size still locks that part's decode and the join, where
/// the run's hold does not: p02, padded to a byte over what the run decodes
/// to, is the threshold, so the run takes no hold, while p02's decode, then
/// the join, each wait for the lock and nothing is asked about the entry
/// after either until it is let go. The joined page is a buffer at least its
/// largest part's decode, so the join takes that decode's lock. A part decoded
/// outside the lock never waits, nor does a join outside it.
#[test]
fn a_run_holding_a_large_entry_is_joined_under_the_lock() {
    let tree = TempDir::new("read-unit-large-run");
    let mut pages = run_of_small_parts();
    let threshold = SMALL_RUN_BYTES + 1;
    pages[2].1.resize(threshold, 0);
    assert_eq!(
        fingerprint::decode_luma(&pages[2].1).map(|raw| raw.dimensions()),
        Ok((400, 200)),
        "sanity: p02 decodes as it did, padded"
    );
    let rel_path = plant(&tree, false, pages);
    let (unit, digest) = scanned(&tree, rel_path);
    let waiting = Arc::new(AtomicUsize::new(0));
    let large = LargePages::new(threshold).counting(Some(Arc::clone(&waiting)));
    let (tell, asked) = mpsc::channel();
    let (go, gone_on) = mpsc::channel::<()>();
    // The re-sample asks about the joined file's pages 0 to 2, then the second
    // walk about entries 0 to 4: so its asks follow the second (Join, 0).
    let mut walks = 0;
    let mut between = move |phase: Phase, i: usize| {
        let _ = tell.send((phase, i));
        if (phase, i) == (Phase::Join, 0) {
            walks += 1;
        }
        if phase == Phase::Join && walks == 2 && (i == 2 || i == 3) {
            let _ = gone_on.recv();
        }
        true
    };
    std::thread::scope(|scope| {
        // Owned in here, as `held` is, so a failed assertion drops both
        // before the scope joins the reader they hold.
        let go = go;
        let reader = scope.spawn(|| read_unit(&unit, &digest, None, &large, &mut between));
        let reach = |ask: (Phase, usize), what: &str| {
            while asked
                .recv_timeout(Duration::from_secs(10))
                .unwrap_or_else(|e| panic!("the read reaches {what}: {e}"))
                != ask
            {}
        };
        reach((Phase::Join, 0), "the re-sample");
        reach((Phase::Join, 0), "the second walk");
        for (entry, what) in [(2, "p02's decode"), (3, "the join")] {
            reach((Phase::Join, entry), what);
            let held = large
                .lock
                .try_lock()
                .expect("a run under the threshold holds no lock");
            go.send(()).expect("the reader waits for its go");
            let deadline = Instant::now() + Duration::from_secs(10);
            while waiting.load(SeqCst) == 0 && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(1));
            }
            assert_eq!(waiting.load(SeqCst), 1, "{what} waits for the lock");
            assert_eq!(
                asked.try_recv().ok(),
                None,
                "{what}: nothing asked about entry {} yet",
                entry + 1
            );
            drop(held);
        }
        let read = reader.join().expect("the read ends");
        assert!(matches!(read, Read::Stored(_)), "{read:?}");
    });
}
