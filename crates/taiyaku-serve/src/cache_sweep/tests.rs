use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use super::*;
use crate::cover;
use crate::test_support::{Fixture, scanned_file_backed_library, write_pages};

/// A digest no member of the scanned store holds. Lowercase hex, so only its
/// absence from `member` sets it apart from the held one.
const UNHELD: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// The ruled period between sweeps, written out so that a changed [`EVERY`]
/// fails the tests that wait on it.
const DAY: Duration = Duration::from_secs(24 * 60 * 60);

/// A scanned store, its one member's digest, and the two cache directories,
/// made beside the scanned tree and never inside it.
struct Store {
    fixture: Fixture,
    library: Arc<taiyaku_library::Library>,
    held: String,
    covers: PathBuf,
    thumbs: PathBuf,
}

fn store(label: &str) -> Store {
    let fixture = Fixture::new(label);
    let library = scanned_file_backed_library(&fixture);
    let held: String = library
        .conn()
        .query_row("SELECT sha256 FROM member", [], |row| row.get(0))
        .expect("reads the one member's digest");
    assert_ne!(held, UNHELD);
    let covers = fixture.path().join("covers");
    let thumbs = fixture.path().join("thumbs");
    for dir in [&covers, &thumbs] {
        std::fs::create_dir_all(dir).expect("makes a cache directory");
    }
    Store {
        fixture,
        library,
        held,
        covers,
        thumbs,
    }
}

impl Store {
    fn sweep(&self, started: SystemTime) -> Result<Swept, String> {
        self.sweep_after(started, || {})
    }

    fn sweep_after(
        &self,
        started: SystemTime,
        after_listing: impl FnOnce(),
    ) -> Result<Swept, String> {
        sweep_with(&self.dirs(), &self.library, 0, started, after_listing)
    }

    fn dirs(&self) -> [PathBuf; 2] {
        [self.covers.clone(), self.thumbs.clone()]
    }

    /// Sweeps `dirs` under `cap` on another thread, so an eviction that never
    /// ends fails within five seconds instead of hanging the run.
    fn sweep_capped_over(
        &self,
        dirs: [PathBuf; 2],
        cap: u64,
        started: SystemTime,
        after_listing: impl FnOnce() + Send + 'static,
    ) -> Swept {
        let library = Arc::clone(&self.library);
        let (sent, received) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = sent.send(sweep_with(&dirs, &library, cap, started, after_listing));
        });
        received
            .recv_timeout(Duration::from_secs(5))
            .expect("the sweep ends within five seconds")
            .expect("sweeps")
    }

    fn sweep_capped(&self, cap: u64, started: SystemTime) -> Swept {
        self.sweep_capped_over(self.dirs(), cap, started, || {})
    }

    /// A cover, a tile and a reading page of `digest`.
    fn rendered(&self, digest: &str) -> [PathBuf; 3] {
        [
            cover::cache_path(&self.covers, digest, None),
            cover::thumb_cache_path(&self.thumbs, digest, 1, cover::THUMB_LONG_EDGE, None),
            cover::page_cache_path(&self.thumbs, digest, 1, 1536, None),
        ]
    }
}

/// Five minutes ago: the process "started" before anything a test plants.
fn started() -> SystemTime {
    SystemTime::now() - Duration::from_secs(300)
}

fn plant(path: &Path, bytes: usize) {
    std::fs::write(path, vec![b'x'; bytes]).expect("plants a cache file");
}

fn set_modified(path: &Path, modified: SystemTime) {
    std::fs::File::options()
        .write(true)
        .open(path)
        .and_then(|file| file.set_modified(modified))
        .expect("sets a file's mtime");
}

/// Plants `path` with `bytes` bytes, last used `hours` hours before `started`.
fn plant_used(path: &Path, bytes: usize, started: SystemTime, hours: u64) {
    plant(path, bytes);
    set_modified(path, started - Duration::from_secs(3600 * hours));
}

fn tally(files: u64, bytes: u64) -> Tally {
    Tally { files, bytes }
}

fn name(path: &Path) -> &str {
    path.file_name()
        .and_then(OsStr::to_str)
        .expect("a minted name is UTF-8")
}

#[test]
fn every_name_the_cache_mints_parses_with_its_digest() {
    let dir = Path::new("/cache/taiyaku/thumbs");
    let mut minted = vec![cover::cache_path(dir, UNHELD, None)];
    minted.extend(
        cover::TILE_LONG_EDGES.map(|edge| cover::thumb_cache_path(dir, UNHELD, 7, edge, None)),
    );
    minted.push(cover::page_cache_path(dir, UNHELD, 7, 1536, None));
    minted.push(cover::jxl_jpeg_cache_path(dir, UNHELD, 7));
    for path in &minted {
        assert_eq!(
            parse(name(path)),
            Some(Parsed::Key { digest: UNHELD }),
            "{}",
            path.display()
        );
        let staging = taiyaku_read::atomic::temp_path(path, "jpg");
        assert_eq!(
            parse(name(&staging)),
            Some(Parsed::Staging),
            "{}",
            staging.display()
        );
    }
}

/// The JPEG of a JPEG XL page is a key at any version, and its version is
/// digits as every other field's is.
#[test]
fn the_jpeg_of_a_jpeg_xl_page_parses_and_a_version_not_digits_does_not() {
    let staging = taiyaku_read::atomic::temp_path(Path::new(&format!("{UNHELD}-p3-j1.jpg")), "jpg");
    for (file, parsed) in [
        (
            format!("{UNHELD}-p3-j1.jpg"),
            Some(Parsed::Key { digest: UNHELD }),
        ),
        (name(&staging).to_owned(), Some(Parsed::Staging)),
        (format!("{UNHELD}-p3-j.jpg"), None),
        (format!("{UNHELD}-p3-jx.jpg"), None),
    ] {
        assert_eq!(parse(&file), parsed, "{file}");
    }
}

/// Row 11's second half (PDF spec §5): a PDF's cover, tile and reading page
/// are named with its render tag, and each, as its staging file, is read as its
/// digest's, so the sweep counts and evicts it as any other; a stem ending in
/// `-x` and what is not eight lowercase hex digits is no key, and an untagged
/// name reads as before.
#[test]
fn the_sweep_reads_a_tagged_name() {
    const TAG: &str = "x0a1b2c3d";
    let dir = Path::new("/cache/taiyaku/thumbs");
    for (tagged, untagged) in [
        (
            cover::cache_path(dir, UNHELD, Some(TAG)),
            cover::cache_path(dir, UNHELD, None),
        ),
        (
            cover::thumb_cache_path(dir, UNHELD, 7, cover::THUMB_LONG_EDGE, Some(TAG)),
            cover::thumb_cache_path(dir, UNHELD, 7, cover::THUMB_LONG_EDGE, None),
        ),
        (
            cover::page_cache_path(dir, UNHELD, 7, 1536, Some(TAG)),
            cover::page_cache_path(dir, UNHELD, 7, 1536, None),
        ),
    ] {
        let stem = name(&untagged)
            .strip_suffix(".jpg")
            .expect("a rendering is a `.jpg`");
        assert_eq!(name(&tagged), format!("{stem}-{TAG}.jpg"));
        let staging = taiyaku_read::atomic::temp_path(&tagged, "jpg");
        for (file, parsed) in [
            (
                name(&tagged).to_owned(),
                Some(Parsed::Key { digest: UNHELD }),
            ),
            (name(&staging).to_owned(), Some(Parsed::Staging)),
            (
                name(&untagged).to_owned(),
                Some(Parsed::Key { digest: UNHELD }),
            ),
            (format!("{stem}-xZZZZZZZZ.jpg"), None),
            (format!("{stem}-x0A1B2C3D.jpg"), None),
            (format!("{stem}-x0a1b2c3.jpg"), None),
            (format!("{stem}-x0a1b2c3d4.jpg"), None),
        ] {
            assert_eq!(parse(&file), parsed, "{file}");
        }
    }
}

/// An alignment's name carries the read version and the alignment version,
/// and the name an older build kept, with one version, still parses: either
/// is a key of its first book's digest, at any version, and a version that is
/// not digits is none (O781).
#[test]
fn an_alignment_of_either_shape_parses_with_its_first_digest() {
    let pins = "1".repeat(64);
    let pair = format!("{UNHELD}-{}-{pins}", "a".repeat(64));
    let current =
        std::path::Path::new("/cache/taiyaku/books").join(format!("{pair}-align-r1-v1.zst"));
    let staging = taiyaku_read::atomic::temp_path(&current, "zst");
    for (file, parsed) in [
        (
            format!("{pair}-align-r1-v1.zst"),
            Some(Parsed::Key { digest: UNHELD }),
        ),
        (
            format!("{pair}-align-r3-v12.zst"),
            Some(Parsed::Key { digest: UNHELD }),
        ),
        (
            format!("{pair}-align-v1.zst"),
            Some(Parsed::Key { digest: UNHELD }),
        ),
        (name(&staging).to_owned(), Some(Parsed::Staging)),
        (format!("{pair}-align-r-v1.zst"), None),
        (format!("{pair}-align-r1-v.zst"), None),
        (format!("{pair}-align-r1v1.zst"), None),
        (format!("{pair}-align-rx-v1.zst"), None),
        (format!("{pair}-align-v.zst"), None),
        (format!("{pair}-align-r1.zst"), None),
    ] {
        assert_eq!(parse(&file), parsed, "{file}");
    }
}

/// An hour older than the process, so one taken for a staging file would go
/// as a leftover.
#[test]
fn an_unheld_digest_s_jpeg_of_a_jpeg_xl_page_goes_and_a_held_one_s_stays() {
    let store = store("sweep-jxl-jpeg");
    let started = started();
    let held = cover::jxl_jpeg_cache_path(&store.thumbs, &store.held, 3);
    let unheld = cover::jxl_jpeg_cache_path(&store.thumbs, UNHELD, 3);
    plant_used(&held, 10, started, 1);
    plant_used(&unheld, 100, started, 1);

    let swept = store.sweep(started).expect("sweeps");

    assert!(held.exists(), "{} stays", held.display());
    assert!(!unheld.exists(), "{} goes", unheld.display());
    assert_eq!(
        swept,
        Swept {
            orphans: tally(1, 100),
            left: tally(1, 10),
            ..Swept::default()
        }
    );
}

#[test]
fn an_unheld_digest_s_renderings_go_and_a_held_one_s_stay() {
    let store = store("sweep-orphans");
    let held = store.rendered(&store.held);
    let unheld = store.rendered(UNHELD);
    for (path, bytes) in held.iter().zip([10, 20, 40]) {
        plant(path, bytes);
    }
    for (path, bytes) in unheld.iter().zip([100, 200, 400]) {
        plant(path, bytes);
    }

    let swept = store.sweep(started()).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            orphans: tally(3, 700),
            left: tally(3, 70),
            ..Swept::default()
        }
    );
    for path in &held {
        assert!(path.exists(), "{} stays", path.display());
    }
    for path in &unheld {
        assert!(!path.exists(), "{} goes", path.display());
    }
}

/// `scan_root` forgets a volume whose directory has gone, and only a derive
/// would drop its `member` row: a missing work's renderings must stay.
#[test]
fn a_member_whose_file_has_gone_keeps_its_renderings() {
    let store = store("sweep-gone");
    let tree = store.fixture.path().join("tree");
    // A root that scans empty is refused, so a second volume keeps it from
    // being one.
    write_pages(&tree.join("Other").join("Other - v01"), 3);
    std::fs::remove_dir_all(tree.join("Scanned").join("Scanned - v01"))
        .expect("removes the volume");
    {
        let conn = store.library.conn();
        let root = taiyaku_library::scan::roots(&conn)
            .expect("lists the roots")
            .remove(0);
        let report = taiyaku_library::scan::scan_root(&conn, &root).expect("rescans");
        assert_eq!(report.refused, None);
        let count = |table: &str| -> i64 {
            conn.query_row(
                &format!("SELECT count(*) FROM {table} WHERE sha256 = ?1"),
                [&store.held],
                |row| row.get(0),
            )
            .expect("counts the rows holding the digest")
        };
        assert_eq!((count("scan_entry"), count("member")), (0, 1));
    }
    let rendered = store.rendered(&store.held);
    for (path, bytes) in rendered.iter().zip([10, 20, 40]) {
        plant(path, bytes);
    }

    let swept = store.sweep(started()).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            left: tally(3, 70),
            ..Swept::default()
        }
    );
    for path in &rendered {
        assert!(path.exists(), "{} stays", path.display());
    }
}

/// Both files carry this process's pid, so only their age tells the
/// leftover from a write in progress, as in a container where the server is
/// PID 1 on every start. The key is held, so only the age can send it.
#[test]
fn a_staging_file_older_than_the_process_goes_and_a_newer_one_stays() {
    let store = store("sweep-leftovers");
    let started = started();
    let key = cover::cache_path(&store.covers, &store.held, None);
    let old = taiyaku_read::atomic::temp_path(&key, "jpg");
    let young = taiyaku_read::atomic::temp_path(&key, "jpg");
    let pid = format!(".tmp.{}.", std::process::id());
    assert!(name(&old).contains(&pid) && name(&young).contains(&pid));
    plant(&old, 30);
    set_modified(&old, started - Duration::from_secs(3600));
    plant(&young, 50);

    let swept = store.sweep(started).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            leftovers: tally(1, 30),
            left: tally(1, 50),
            ..Swept::default()
        }
    );
    assert!(!old.exists(), "the leftover goes");
    assert!(young.exists(), "the write in progress stays");
}

/// Each is an hour older than the process, so one taken for a leftover
/// would go too. The unheld ones break a key in one place each, a letter past
/// `f` or a field that is empty or not all digits, so a parser that lets any
/// one rule slip turns that name into an orphan or a leftover.
#[test]
fn a_name_that_does_not_parse_stays_and_is_counted() {
    let store = store("sweep-unrecognised");
    let started = started();
    let names = [
        "notes.txt".to_owned(),
        "cover-512v1.jpg".to_owned(),
        format!("{}-512v1.jpg", &UNHELD[..63]),
        format!("{}-512v1.jpg", UNHELD.to_uppercase()),
        format!("{}-512.jpg", store.held),
        format!("{}-512v1.png", store.held),
        "cover-512v1.jpg.tmp.1.0".to_owned(),
        format!("{}g-512v1.jpg", &UNHELD[..63]),
        format!("{UNHELD}-x512v1.jpg"),
        format!("{UNHELD}-px-160v1.jpg"),
        format!("{UNHELD}-512vx.jpg"),
        format!("{UNHELD}-512v.jpg"),
        format!("{UNHELD}-512v1.jpg.tmp.x.0"),
        format!("{UNHELD}-512v1.jpg.tmp.1.x"),
    ];
    for (name, bytes) in names.iter().zip(1..) {
        let path = store.covers.join(name);
        plant(&path, bytes);
        set_modified(&path, started - Duration::from_secs(3600));
    }

    let swept = store.sweep(started).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            left: tally(14, 105),
            unrecognised: 14,
            ..Swept::default()
        }
    );
    for name in &names {
        assert!(store.covers.join(name).exists(), "{name} stays");
    }
}

#[test]
fn an_entry_that_is_not_a_regular_file_is_left_and_not_counted() {
    let store = store("sweep-not-files");
    let held = cover::cache_path(&store.covers, &store.held, None);
    plant(&held, 10);
    let dir = cover::thumb_cache_path(&store.thumbs, UNHELD, 0, cover::THUMB_LONG_EDGE, None);
    std::fs::create_dir(&dir).expect("makes a directory named as a key");
    let link = cover::cache_path(&store.thumbs, UNHELD, None);
    std::os::unix::fs::symlink(&held, &link).expect("links a key's name to a file");

    let swept = store.sweep(started()).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            left: tally(1, 10),
            ..Swept::default()
        }
    );
    assert!(dir.is_dir(), "the directory stays");
    assert!(link.symlink_metadata().is_ok(), "the link stays");
    assert!(held.exists(), "its target stays");
}

#[test]
fn a_file_written_after_the_listing_stays_though_its_digest_is_new() {
    const ADDED: &str = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    let store = store("sweep-listing-first");
    let written = cover::thumb_cache_path(&store.thumbs, ADDED, 0, cover::THUMB_LONG_EDGE, None);

    let swept = store
        .sweep_after(started(), || {
            plant(&written, 10);
            store
                .library
                .conn()
                .execute("UPDATE member SET sha256 = ?1", [ADDED])
                .expect("the member now holds the new digest");
        })
        .expect("sweeps");

    assert!(written.exists(), "the file written after the listing stays");
    assert_eq!(swept, Swept::default());
}

#[test]
fn a_cache_directory_not_made_yet_is_an_empty_one() {
    let store = store("sweep-no-thumbs");
    std::fs::remove_dir(&store.thumbs).expect("removes the empty thumbs");
    let orphan = cover::cache_path(&store.covers, UNHELD, None);
    plant(&orphan, 10);

    let swept = store
        .sweep(started())
        .expect("a directory not made yet is no failure");

    assert_eq!(
        swept,
        Swept {
            orphans: tally(1, 10),
            ..Swept::default()
        }
    );
    assert!(!orphan.exists(), "the orphan in covers still goes");
}

#[test]
fn a_listing_that_fails_deletes_nothing() {
    let store = store("sweep-unlistable");
    std::fs::remove_dir(&store.covers).expect("removes the empty covers");
    plant(&store.covers, 1);
    let orphan = cover::thumb_cache_path(&store.thumbs, UNHELD, 0, cover::THUMB_LONG_EDGE, None);
    plant(&orphan, 10);

    let error = store
        .sweep(started())
        .expect_err("a directory that will not list is a failure");

    assert_eq!(
        error,
        format!(
            "could not list {}: Not a directory (os error 20)",
            store.covers.display()
        )
    );
    assert!(orphan.exists(), "nothing is deleted");
}

#[test]
fn a_digest_read_that_fails_deletes_nothing() {
    let store = store("sweep-no-member");
    let orphan = cover::cache_path(&store.covers, UNHELD, None);
    plant(&orphan, 10);
    store
        .library
        .conn()
        .execute_batch("ALTER TABLE member RENAME TO member_gone")
        .expect("takes the member table away");

    let error = store
        .sweep(started())
        .expect_err("a failed read is not an empty store");

    assert_eq!(
        error,
        "could not read the held digests: no such table: member"
    );
    assert!(orphan.exists(), "nothing is deleted");
}

#[test]
fn missing_and_nonregular_orphans_are_not_counted_as_deleted_or_left() {
    let store = store("sweep-undeletable");
    let gone = cover::cache_path(&store.covers, UNHELD, None);
    let stuck = cover::thumb_cache_path(&store.thumbs, UNHELD, 0, cover::THUMB_LONG_EDGE, None);
    plant(&gone, 10);
    plant(&stuck, 20);

    let swept = store
        .sweep_after(started(), || {
            std::fs::remove_file(&gone).expect("deletes the first");
            std::fs::remove_file(&stuck).expect("deletes the second");
            std::fs::create_dir(&stuck).expect("puts a directory in its place");
        })
        .expect("a failed delete does not fail the sweep");

    assert_eq!(swept, Swept::default());
    assert!(stuck.is_dir(), "the directory stays");
}

#[test]
fn a_refresh_after_listing_spares_the_oldest_key() {
    let store = store("sweep-refresh-after-list");
    let started = started();
    let oldest = cover::cache_path(&store.covers, &store.held, None);
    let next = cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None);
    plant_used(&oldest, 100, started, 48);
    plant_used(&next, 100, started, 1);

    let swept = sweep_with(&store.dirs(), &store.library, 100, started, || {
        cover::record_use(&oldest).expect("refreshes the old key");
    })
    .expect("sweeps");

    assert!(oldest.is_file(), "the refreshed key stays");
    assert!(!next.exists(), "the next oldest key goes");
    assert_eq!(swept.evicted, tally(1, 100));
    assert_eq!(swept.left, tally(1, 100));
}

#[cfg(unix)]
#[test]
fn an_atomic_replacement_after_listing_spares_the_new_inode_even_at_the_same_mtime() {
    let store = store("sweep-replace-after-list");
    let started = started();
    let oldest = cover::cache_path(&store.covers, &store.held, None);
    let next = cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None);
    plant_used(&oldest, 100, started, 2);
    plant_used(&next, 100, started, 1);
    let replacement = store.fixture.join("replacement");
    plant_used(&replacement, 100, started, 2);

    let swept = sweep_with(&store.dirs(), &store.library, 100, started, || {
        std::fs::rename(&replacement, &oldest).expect("replaces the old key");
    })
    .expect("sweeps");

    assert!(oldest.is_file(), "the replacement stays");
    assert!(!next.exists(), "the next oldest key goes");
    assert_eq!(swept.evicted, tally(1, 100));
    assert_eq!(swept.left, tally(1, 100));
}

#[test]
fn a_larger_replacement_after_listing_counts_its_current_size() {
    let store = store("sweep-larger-after-list");
    let started = started();
    let oldest = cover::cache_path(&store.covers, &store.held, None);
    let next = cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None);
    plant_used(&oldest, 100, started, 2);
    plant_used(&next, 100, started, 1);

    let swept = sweep_with(&store.dirs(), &store.library, 100, started, || {
        plant_used(&oldest, 150, started, 2);
    })
    .expect("sweeps");

    assert_eq!(swept.evicted, tally(1, 100));
    assert_eq!(swept.left, tally(1, 150));
}

/// The two oldest are the largest and bring the total exactly to the cap,
/// across both directories, so evicting the newest or the smallest first, or
/// one file more, shows.
#[test]
fn the_cap_evicts_the_least_recently_used_down_to_the_cap_and_no_further() {
    let store = store("sweep-cap");
    let started = started();
    let held = &store.held;
    let oldest_first = [
        cover::cache_path(&store.covers, held, None),
        cover::thumb_cache_path(&store.thumbs, held, 1, cover::THUMB_LONG_EDGE, None),
        cover::page_cache_path(&store.thumbs, held, 1, 1536, None),
        cover::thumb_cache_path(&store.thumbs, held, 2, cover::THUMB_LONG_EDGE, None),
    ];
    for (path, (bytes, hours)) in oldest_first
        .iter()
        .zip([(400, 4), (300, 3), (200, 2), (100, 1)])
    {
        plant_used(path, bytes, started, hours);
    }

    let swept = store.sweep_capped(300, started);

    assert_eq!(
        swept,
        Swept {
            evicted: tally(2, 700),
            left: tally(2, 300),
            ..Swept::default()
        }
    );
    for path in &oldest_first[..2] {
        assert!(!path.exists(), "{} goes", path.display());
    }
    for path in &oldest_first[2..] {
        assert!(path.exists(), "{} stays", path.display());
    }
}

/// The two oldest are a reading page of an old page version and a tile at a
/// rung no ladder asks for now. Taken for unrecognised, either would stay and
/// the current cover would go in its place.
#[test]
fn a_key_of_an_old_version_or_rung_is_evicted_like_any_other() {
    let store = store("sweep-old-keys");
    let started = started();
    let held = &store.held;
    let old_page = store.thumbs.join(format!("{held}-p1-r1536v1.jpg"));
    assert_ne!(
        old_page,
        cover::page_cache_path(&store.thumbs, held, 1, 1536, None)
    );
    assert!(!cover::TILE_LONG_EDGES.contains(&200) && !cover::COVER_LONG_EDGES.contains(&200));
    let old_rung = cover::thumb_cache_path(&store.thumbs, held, 1, 200, None);
    let current = cover::cache_path(&store.covers, held, None);
    plant_used(&old_page, 100, started, 3);
    plant_used(&old_rung, 200, started, 2);
    plant_used(&current, 300, started, 1);

    let swept = store.sweep_capped(300, started);

    assert_eq!(
        swept,
        Swept {
            evicted: tally(2, 300),
            left: tally(1, 300),
            ..Swept::default()
        }
    );
    assert!(!old_page.exists(), "the old page version goes");
    assert!(!old_rung.exists(), "the old rung goes");
    assert!(current.exists(), "the current cover stays");
}

/// The oldest is an alignment an older build kept under the one version it
/// had (`…-align-v1`). Taken for unrecognised, it would stay for good and the
/// current alignment would go in its place (O781).
#[test]
fn an_alignment_of_the_old_shape_is_evicted_like_any_other() {
    let store = store("sweep-old-alignment");
    let started = started();
    let held = &store.held;
    let books = store.fixture.join("books");
    std::fs::create_dir_all(&books).expect("makes the books directory");
    let pins = "1".repeat(64);
    let old = books.join(format!("{held}-{UNHELD}-{pins}-align-v1.zst"));
    let current = books.join(format!("{held}-{UNHELD}-{pins}-align-r1-v1.zst"));
    plant_used(&old, 100, started, 2);
    plant_used(&current, 300, started, 1);

    let swept = store.sweep_capped_over([store.covers.clone(), books], 300, started, || {});

    assert_eq!(
        swept,
        Swept {
            evicted: tally(1, 100),
            left: tally(1, 300),
            ..Swept::default()
        }
    );
    assert!(!old.exists(), "the old alignment goes");
    assert!(current.exists(), "the current alignment stays");
}

/// The unrecognised file and the young staging file are over the cap
/// together, and either one fits beside both keys: a total that left either
/// out would keep the keys.
#[test]
fn a_cap_held_up_by_files_it_may_not_evict_evicts_every_key_and_ends() {
    let store = store("sweep-held-up");
    let started = started();
    let keys = [
        cover::cache_path(&store.covers, &store.held, None),
        cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None),
    ];
    for (path, hours) in keys.iter().zip([2, 1]) {
        plant_used(path, 50, started, hours);
    }
    let unrecognised = store.covers.join("notes.txt");
    plant(&unrecognised, 400);
    let young = taiyaku_read::atomic::temp_path(&keys[0], "jpg");
    plant(&young, 400);

    let swept = store.sweep_capped(500, started);

    assert_eq!(
        swept,
        Swept {
            evicted: tally(2, 100),
            left: tally(2, 800),
            unrecognised: 1,
            ..Swept::default()
        }
    );
    for path in &keys {
        assert!(!path.exists(), "{} goes", path.display());
    }
    assert!(unrecognised.exists(), "the unrecognised file stays");
    assert!(young.exists(), "the write in progress stays");
}

#[test]
fn a_cap_of_zero_is_no_cap() {
    let store = store("sweep-no-cap");
    let started = started();
    let keys = [
        cover::cache_path(&store.covers, &store.held, None),
        cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None),
    ];
    for (path, hours) in keys.iter().zip([2, 1]) {
        plant_used(path, 100, started, hours);
    }

    let swept = store.sweep_capped(0, started);

    assert_eq!(
        swept,
        Swept {
            left: tally(2, 200),
            ..Swept::default()
        }
    );
    for path in &keys {
        assert!(path.exists(), "{} stays", path.display());
    }
}

/// Two keys last used at the same instant, listed in the order their names
/// do not sort in: the one whose name sorts first goes, whatever the listing.
#[test]
fn a_tie_in_use_is_broken_by_name() {
    let store = store("sweep-tie");
    let started = started();
    let first = cover::cache_path(&store.covers, &store.held, None);
    let second =
        cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None);
    assert!(name(&first) < name(&second));
    for path in [&first, &second] {
        plant_used(path, 100, started, 1);
    }

    let swept = store.sweep_capped_over(
        [store.thumbs.clone(), store.covers.clone()],
        100,
        started,
        || {},
    );

    assert_eq!(
        swept,
        Swept {
            evicted: tally(1, 100),
            left: tally(1, 100),
            ..Swept::default()
        }
    );
    assert!(!first.exists(), "the name that sorts first goes");
    assert!(second.exists(), "the other stays");
}

#[test]
fn an_eviction_candidate_replaced_by_a_directory_no_longer_counts_toward_the_cap() {
    let store = store("sweep-evict-directory");
    let started = started();
    let oldest = cover::cache_path(&store.covers, &store.held, None);
    let next = cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None);
    plant_used(&oldest, 100, started, 2);
    plant_used(&next, 100, started, 1);

    let swept = sweep_with(&store.dirs(), &store.library, 100, started, || {
        std::fs::remove_file(&oldest).expect("deletes the oldest");
        std::fs::create_dir(&oldest).expect("puts a directory in its place");
    })
    .expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            left: tally(1, 100),
            ..Swept::default()
        }
    );
    assert!(oldest.is_dir(), "the directory stays");
    assert!(next.is_file(), "the next key fits");
}

/// Making the parent unreadable as a directory yields a real metadata error,
/// including when the test runs as root.
#[cfg(unix)]
#[test]
fn an_eviction_that_cannot_be_rechecked_is_counted_and_the_next_oldest_goes() {
    let store = store("sweep-evict-fails");
    let started = started();
    let oldest_first = [
        cover::cache_path(&store.covers, &store.held, None),
        cover::thumb_cache_path(&store.thumbs, &store.held, 1, cover::THUMB_LONG_EDGE, None),
        cover::thumb_cache_path(&store.thumbs, &store.held, 2, cover::THUMB_LONG_EDGE, None),
    ];
    for (path, hours) in oldest_first.iter().zip([3, 2, 1]) {
        plant_used(path, 100, started, hours);
    }
    let covers = store.covers.clone();
    let moved = store.fixture.join("moved");

    let swept = store.sweep_capped_over(store.dirs(), 200, started, move || {
        std::fs::rename(&covers, &moved).expect("moves the listed directory");
        std::fs::write(&covers, b"not a directory").expect("puts a file in its place");
    });
    let error = std::fs::symlink_metadata(&oldest_first[0]).unwrap_err();
    assert_eq!(error.kind(), ErrorKind::NotADirectory);

    assert_eq!(
        swept,
        Swept {
            evicted: tally(1, 100),
            left: tally(2, 200),
            undeleted: 1,
            first_failure: Some(format!("{}: {error}", oldest_first[0].display())),
            ..Swept::default()
        }
    );
    assert!(store.covers.is_file(), "the replacement stays");
    assert!(
        !oldest_first[1].exists(),
        "the next oldest goes in its place"
    );
    assert!(oldest_first[2].exists(), "the newest stays");
}

/// The first sweep runs at once, the next a whole day later and not a second
/// sooner. The paused clock runs through each wait without taking it, and
/// stands still while a tick runs on the blocking pool.
#[tokio::test(start_paused = true)]
async fn the_sweep_runs_at_once_and_then_every_day() {
    let (sent, mut ticked) = tokio::sync::mpsc::unbounded_channel();
    let begun = tokio::time::Instant::now();
    let schedule = every(EVERY, move || {
        let _ = sent.send(tokio::time::Instant::now());
    });

    let first = tokio::time::timeout(Duration::from_secs(1), ticked.recv()).await;
    let early =
        tokio::time::timeout(DAY.saturating_sub(Duration::from_secs(1)), ticked.recv()).await;
    let second = tokio::time::timeout(Duration::from_secs(2), ticked.recv()).await;
    schedule.abort();

    assert_eq!(first, Ok(Some(begun)), "the first sweep runs at once");
    assert!(
        early.is_err(),
        "no sweep comes sooner than a day: {early:?}"
    );
    assert_eq!(
        second,
        Ok(Some(begun + DAY)),
        "the next sweep comes a day after the first"
    );
}

/// Whether `path` is gone within a second of the paused clock, looked at each
/// millisecond.
async fn gone_soon(path: &Path) -> bool {
    for _ in 0..1000 {
        if !path.exists() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    !path.exists()
}

/// The sweep `spawn` starts runs at once and then a day later, not a second
/// sooner: an orphan planted again after the first sweep outlives a day less
/// a second. The paused clock stands still while a sweep runs on the blocking
/// pool, so a look after a wait sees that sweep done.
#[tokio::test(start_paused = true)]
async fn the_spawned_sweep_runs_at_once_and_then_a_day_later() {
    let (_router, state, _fixture) = crate::test_support::router_over_a_live_library();
    std::fs::create_dir_all(&state.cache_dir).expect("makes the covers directory");
    let orphan = cover::cache_path(&state.cache_dir, UNHELD, None);
    plant(&orphan, 1);
    let begun = tokio::time::Instant::now();

    let schedule = spawn(&state, 0).expect("a live registry is swept");
    let first = gone_soon(&orphan).await;
    plant(&orphan, 1);
    tokio::time::sleep_until(begun + DAY.saturating_sub(Duration::from_secs(1))).await;
    let early = !orphan.exists();
    tokio::time::sleep_until(begun + DAY).await;
    let second = gone_soon(&orphan).await;
    schedule.abort();

    assert!(first, "the first sweep runs at once");
    assert!(!early, "no sweep comes sooner than a day");
    assert!(second, "the next sweep comes a day after the first");
}

#[tokio::test]
async fn only_a_live_registry_is_swept() {
    let fixture = Fixture::new("sweep-fixed-registry");
    let fixed = Arc::new(crate::test_support::state(fixture.path()));
    let (_router, live, _live_fixture) = crate::test_support::router_over_a_live_library();

    let fixed_sweep = spawn(&fixed, 0);
    let live_sweep = spawn(&live, 0);
    let (fixed_swept, live_swept) = (fixed_sweep.is_some(), live_sweep.is_some());
    for schedule in [fixed_sweep, live_sweep].into_iter().flatten() {
        schedule.abort();
    }

    assert!(!fixed_swept, "a fixed registry is not swept");
    assert!(live_swept, "a live registry is");
}

#[test]
fn the_line_puts_each_figure_in_its_place_and_names_a_failed_delete() {
    let swept = Swept {
        orphans: tally(1, 2),
        leftovers: tally(3, 4),
        evicted: tally(5, 6),
        left: tally(7, 8),
        unrecognised: 9,
        ..Swept::default()
    };
    let failed = Swept {
        undeleted: 10,
        first_failure: Some("/cache/covers/a.jpg: Permission denied (os error 13)".to_string()),
        ..swept.clone()
    };

    assert_eq!(
        report(&swept),
        "cache sweep: deleted 1 orphan(s) (2 bytes), 3 leftover(s) (4 bytes) and 5 \
         eviction(s) (6 bytes); 7 file(s) (8 bytes) left, 9 of them not recognised"
    );
    assert_eq!(
        report(&failed),
        "cache sweep: deleted 1 orphan(s) (2 bytes), 3 leftover(s) (4 bytes) and 5 \
         eviction(s) (6 bytes); 7 file(s) (8 bytes) left, 9 of them not recognised; 10 \
         could not be deleted, the first: /cache/covers/a.jpg: Permission denied (os error 13)"
    );
}

/// The sweep `serve` runs, over a real state: the tile the route wrote is
/// held and stays, and so does a staging file modified between `started`, two
/// hours back, and now. What else was planted in both directories goes.
#[tokio::test]
async fn the_sweep_of_a_state_reads_both_its_cache_directories() {
    let (router, state, _fixture) =
        crate::test_support::router_over_two_scanned_volumes_of_decodable_pages();
    let works = crate::test_support::get_json(&router, "/api/works").await;
    let address = works[0]["cover"].as_str().expect("a work's tile address");
    let response = crate::test_support::get(&router, address).await;
    assert_eq!(response.status(), 200, "{address}");
    let thumbs = state.thumb_cache_dir();
    let written: Vec<PathBuf> = std::fs::read_dir(&thumbs)
        .expect("lists the tiles")
        .map(|entry| entry.expect("reads an entry").path())
        .collect();
    let [tile] = written.as_slice() else {
        panic!("the route writes one tile: {written:?}");
    };
    let started = SystemTime::now() - Duration::from_secs(2 * 3600);
    std::fs::create_dir_all(&state.cache_dir).expect("makes the covers directory");
    let orphans = [
        cover::cache_path(&state.cache_dir, UNHELD, None),
        cover::thumb_cache_path(&thumbs, UNHELD, 1, cover::THUMB_LONG_EDGE, None),
        cover::page_cache_path(&thumbs, UNHELD, 1, 1536, None),
    ];
    for (path, bytes) in orphans.iter().zip([100, 200, 400]) {
        plant(path, bytes);
    }
    let leftover = taiyaku_read::atomic::temp_path(tile, "jpg");
    plant_used(&leftover, 10, started, 1);
    let young = taiyaku_read::atomic::temp_path(tile, "jpg");
    plant(&young, 20);
    set_modified(&young, started + Duration::from_secs(3600));
    let tile_bytes = std::fs::metadata(tile).expect("reads the tile").len();

    let swept = sweep(&state, 0, started).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            orphans: tally(3, 700),
            leftovers: tally(1, 10),
            left: tally(2, tile_bytes + 20),
            ..Swept::default()
        }
    );
    assert!(tile.exists(), "the route's tile stays");
    assert!(young.exists(), "a staging file since `started` stays");
    for path in orphans.iter().chain([&leftover]) {
        assert!(!path.exists(), "{} goes", path.display());
    }
}

/// The sweep `serve` runs reaches the book cache beside the page caches: an
/// orphan and a leftover there go by name, and under the cap the book file
/// used longest ago goes first.
#[tokio::test]
async fn the_sweep_of_a_state_reads_its_book_cache_under_the_cap() {
    let (_router, state, _fixture) =
        crate::test_support::router_over_two_scanned_volumes_of_decodable_pages();
    let held: String = state
        .library
        .conn()
        .query_row("SELECT sha256 FROM member LIMIT 1", [], |row| row.get(0))
        .expect("reads a member's digest");
    let books = state.book_cache_dir();
    std::fs::create_dir_all(&books).expect("makes the books directory");
    let started = started();
    let pins = "1".repeat(64);
    let read = books.join(format!("{held}-read-v1.zst"));
    let aligned = books.join(format!("{held}-{UNHELD}-{pins}-align-r1-v1.zst"));
    let orphan = books.join(format!("{UNHELD}-read-v1.zst"));
    let leftover = taiyaku_read::atomic::temp_path(&read, "zst");
    plant_used(&read, 400, started, 2);
    plant_used(&aligned, 200, started, 1);
    plant(&orphan, 50);
    plant_used(&leftover, 10, started, 1);

    let swept = sweep(&state, 300, started).expect("sweeps");

    assert_eq!(
        swept,
        Swept {
            orphans: tally(1, 50),
            leftovers: tally(1, 10),
            evicted: tally(1, 400),
            left: tally(1, 200),
            ..Swept::default()
        }
    );
    assert!(aligned.exists(), "the book file used last stays");
    for path in [&read, &orphan, &leftover] {
        assert!(!path.exists(), "{} goes", path.display());
    }
}

#[test]
fn custom_cover_digests_on_series_work_and_edition_stay_held() {
    let store = store("sweep-custom-covers");
    let series_sha = "11".repeat(32);
    let work_sha = "22".repeat(32);
    let edition_sha = "33".repeat(32);
    for sha in [&series_sha, &work_sha, &edition_sha] {
        assert_ne!(sha, &store.held);
        assert_ne!(sha, UNHELD);
    }

    {
        let conn = store.library.conn();
        let series_id: i64 = conn
            .query_row("SELECT id FROM series LIMIT 1", [], |row| row.get(0))
            .expect("reads a series id");
        let work_id: i64 = conn
            .query_row("SELECT id FROM work LIMIT 1", [], |row| row.get(0))
            .expect("reads a work id");
        let edition_id: i64 = conn
            .query_row("SELECT id FROM edition LIMIT 1", [], |row| row.get(0))
            .expect("reads an edition id");
        conn.execute(
            "UPDATE series SET custom_cover_sha256 = ?1 WHERE id = ?2",
            rusqlite::params![&series_sha, series_id],
        )
        .expect("sets series custom cover");
        conn.execute(
            "UPDATE work SET custom_cover_sha256 = ?1 WHERE id = ?2",
            rusqlite::params![&work_sha, work_id],
        )
        .expect("sets work custom cover");
        conn.execute(
            "UPDATE edition SET custom_cover_sha256 = ?1 WHERE id = ?2",
            rusqlite::params![&edition_sha, edition_id],
        )
        .expect("sets edition custom cover");
    }

    let started = started();
    let series_cover = cover::cache_path_at(&store.covers, &series_sha, 256, None);
    let work_cover = cover::cache_path_at(&store.covers, &work_sha, 512, None);
    let edition_cover = cover::cache_path_at(&store.covers, &edition_sha, 768, None);
    let orphan_cover = cover::cache_path_at(&store.covers, UNHELD, 512, None);
    for path in [&series_cover, &work_cover, &edition_cover] {
        plant_used(path, 100, started, 1);
    }
    plant_used(&orphan_cover, 50, started, 1);

    let custom_dir =
        taiyaku_library::custom_cover::directory_for(&store.fixture.path().join("db/library.db"));
    std::fs::create_dir_all(&custom_dir).expect("makes custom-covers dir");
    let source_upload = custom_dir.join(&series_sha);
    plant(&source_upload, 123);

    let swept = store.sweep(started).expect("sweeps");
    assert_eq!(
        swept,
        Swept {
            orphans: tally(1, 50),
            left: tally(3, 300),
            ..Swept::default()
        }
    );
    assert!(!orphan_cover.exists(), "unheld cover goes as orphan");
    for path in [&series_cover, &work_cover, &edition_cover] {
        assert!(path.exists(), "{} stays held", path.display());
    }
    assert!(
        source_upload.exists(),
        "custom-covers source upload is never swept"
    );

    let member_tile =
        cover::thumb_cache_path(&store.thumbs, &store.held, 0, cover::THUMB_LONG_EDGE, None);
    plant_used(&member_tile, 100, started, 4);
    plant_used(&series_cover, 100, started, 3);
    plant_used(&work_cover, 100, started, 2);
    plant_used(&edition_cover, 100, started, 1);

    let capped = store.sweep_capped(200, started);
    assert_eq!(
        capped,
        Swept {
            evicted: tally(2, 200),
            left: tally(2, 200),
            ..Swept::default()
        }
    );
    assert!(!member_tile.exists(), "oldest member tile is evicted first");
    assert!(
        !series_cover.exists(),
        "next oldest custom cover is evicted by LRU"
    );
    assert!(work_cover.exists(), "newer work custom cover stays");
    assert!(edition_cover.exists(), "newest edition custom cover stays");

    store
        .library
        .conn()
        .execute("UPDATE work SET custom_cover_sha256 = NULL", [])
        .expect("clears work custom cover");
    let after_clear = store.sweep(started).expect("sweeps after clear");
    assert_eq!(
        after_clear,
        Swept {
            orphans: tally(1, 100),
            left: tally(1, 100),
            ..Swept::default()
        }
    );
    assert!(!work_cover.exists(), "cleared work cover becomes orphan");
    assert!(edition_cover.exists(), "edition cover still stays");
}

/// O42: the digests are read on a connection of the read pool, so a sweep
/// does not wait behind whatever holds the shared one, and holds it from
/// nothing. Held here for as long as the read is given to answer.
#[test]
fn the_held_digests_are_read_while_the_shared_connection_is_held() {
    let store = store("held-read-beside-the-shared-connection");
    let library = Arc::clone(&store.library);
    let (answer, answered) = std::sync::mpsc::channel();

    let shared = store.library.conn();
    std::thread::spawn(move || {
        let _ = answer.send(held(&library));
    });
    let read = answered.recv_timeout(Duration::from_secs(10));
    drop(shared);

    let digests = read
        .expect("the read waited for the shared connection")
        .expect("reads the held digests");
    assert!(digests.contains(&store.held), "{digests:?}");
}
