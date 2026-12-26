use std::fs::{self, File};
use std::io::{BufReader, Write};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Barrier};
use std::time::{Duration, Instant, SystemTime};

use zip::write::SimpleFileOptions;

use super::*;
use crate::test_support::TempDir;

#[test]
fn a_stamp_requires_unix_identity_and_a_modification_time() {
    let dir = TempDir::new("stamp-identity");
    let stamp = FileStamp {
        len: 1,
        modified: Some(SystemTime::UNIX_EPOCH),
        ..FileStamp::of_path(dir.path()).unwrap()
    };
    assert_eq!(stamp.identifies_file(), cfg!(unix));
    assert!(!stamp.without_modification_time().identifies_file());
}

fn make_cbz(path: &Path, names: &[&str]) {
    let file = File::create(path).expect("create cbz");
    let mut writer = zip::ZipWriter::new(file);
    let opts = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for (i, name) in names.iter().enumerate() {
        writer.start_file(*name, opts).expect("start entry");
        writer
            .write_all(format!("page-{i}").as_bytes())
            .expect("write entry");
    }
    writer.finish().expect("finish cbz");
}

/// `path`'s zip, opened as `pages` opens one: stamped through the handle it
/// reads, before the parse.
fn open(path: &Path) -> (FileStamp, zip::ZipArchive<BufReader<File>>) {
    let file = File::open(path).expect("open cbz");
    let stamp = FileStamp::from_metadata(&file.metadata().expect("stat cbz"));
    let zip = zip::ZipArchive::new(BufReader::new(file)).expect("zip");
    (stamp, zip)
}

#[test]
fn zip_index_cache_hits_and_invalidates_on_file_change() {
    let dir = TempDir::new("zip_index_cache");
    let cbz = dir.join("vol.cbz");
    make_cbz(&cbz, &["10.jpg", "2.jpg", "1.jpg"]);

    let cache = ArchiveIndexCache::with_capacity(8);

    let (stamp1, zip1) = open(&cbz);
    let first = cache.zip_entries(&cbz, stamp1, &zip1);
    assert_eq!(cache.stats().misses, 1);
    assert_eq!(cache.stats().hits, 0);
    let names1: Vec<&str> = first.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names1, vec!["1.jpg", "2.jpg", "10.jpg"]);

    let (stamp2, zip2) = open(&cbz);
    let second = cache.zip_entries(&cbz, stamp2, &zip2);
    assert_eq!(cache.stats().hits, 1);
    assert_eq!(cache.stats().misses, 1);
    assert!(Arc::ptr_eq(&first, &second));

    // Overwrite CBZ in place with different page count/size.
    make_cbz(&cbz, &["a.jpg", "b.jpg"]);
    let (stamp3, zip3) = open(&cbz);
    let third = cache.zip_entries(&cbz, stamp3, &zip3);
    assert_eq!(cache.stats().misses, 2);
    let names3: Vec<&str> = third.iter().map(|(n, _)| n.as_str()).collect();
    assert_eq!(names3, vec!["a.jpg", "b.jpg"]);
}

#[test]
fn dir_index_cache_invalidates_when_nested_subdirectory_changes() {
    let dir = TempDir::new("dir_index_cache");
    let sub = dir.join("ch1");
    fs::create_dir_all(&sub).expect("mkdir sub");
    fs::write(sub.join("01.jpg"), b"p1").expect("write p1");

    let cache = ArchiveIndexCache::with_capacity(8);
    let first = cache.dir_paths(&dir, None).expect("first dir lookup");
    assert_eq!(first.len(), 1);
    assert_eq!(cache.stats().misses, 1);

    let second = cache.dir_paths(&dir, None).expect("second dir lookup");
    assert_eq!(cache.stats().hits, 1);
    assert!(Arc::ptr_eq(&first, &second));

    // Modify nested subdirectory only; explicitly bump sub's mtime in case coarse
    // filesystem timestamp granularity matches the prior write within the same tick.
    let p2 = sub.join("02.jpg");
    fs::write(&p2, b"p2").expect("write p2");
    let bumped = SystemTime::now() + Duration::from_secs(5);
    let sub_handle = File::open(&sub).expect("open sub");
    sub_handle.set_modified(bumped).expect("bump sub mtime");

    let third = cache.dir_paths(&dir, None).expect("third dir lookup");
    assert_eq!(third.len(), 2);
    assert_eq!(cache.stats().misses, 2);
}

/// Editing a pattern moves no directory's stamp, so the rule a listing was
/// taken under is part of what it answers for.
#[test]
fn a_directory_listing_answers_only_for_the_rule_it_was_taken_under() {
    let dir = TempDir::new("dir_index_cache_rule");
    fs::write(dir.join("01.jpg"), b"p1").expect("write p1");
    fs::write(dir.join("02.jpg"), b"p2").expect("write p2");
    let without = |name: &'static str| {
        LeftOut::new(name, move |path: &Path, _| {
            path.file_name().is_some_and(|last| last == name)
        })
    };
    let (first, second) = (without("01.jpg"), without("02.jpg"));
    let cache = ArchiveIndexCache::with_capacity(8);
    let listed = |rule: Option<&LeftOut>| {
        let paths = cache.dir_paths(&dir, rule).expect("lists the directory");
        let names = paths.iter().map(|path| {
            let name = path.file_name().expect("a page file");
            name.to_string_lossy().into_owned()
        });
        (names.collect::<Vec<_>>(), cache.stats().hits)
    };

    assert_eq!(listed(None).0, ["01.jpg", "02.jpg"]);
    assert_eq!(listed(Some(&first)).0, ["02.jpg"]);
    assert_eq!(listed(Some(&second)).0, ["01.jpg"]);
    assert_eq!(
        listed(Some(&without("02.jpg"))),
        (vec!["01.jpg".to_string()], 1),
        "the same rule made anew is a hit"
    );
    assert_eq!(listed(None).0, ["01.jpg", "02.jpg"]);
}

#[test]
fn index_cache_evicts_least_recently_used_at_capacity() {
    let dir = TempDir::new("index_cache_lru");
    let a = dir.join("a.cbz");
    let b = dir.join("b.cbz");
    let c = dir.join("c.cbz");
    make_cbz(&a, &["1.jpg"]);
    make_cbz(&b, &["1.jpg"]);
    make_cbz(&c, &["1.jpg"]);

    let mut cache = ArchiveIndexCache::with_capacity(2);
    let look_up = |cache: &mut ArchiveIndexCache, p: &Path| {
        let (stamp, zip) = open(p);
        cache.zip_entries(p, stamp, &zip);
    };

    look_up(&mut cache, &a);
    look_up(&mut cache, &b);
    // Touch a so b becomes least recently used.
    look_up(&mut cache, &a);
    assert_eq!(cache.stats().hits, 1);

    // Insert c -> evicts b.
    look_up(&mut cache, &c);
    assert_eq!(cache.len(), 2);

    // a and c are hits; b is a miss.
    look_up(&mut cache, &a);
    look_up(&mut cache, &c);
    assert_eq!(cache.stats().hits, 3);

    let misses_before = cache.stats().misses;
    look_up(&mut cache, &b);
    assert_eq!(cache.stats().misses, misses_before + 1);
}

/// The cache is one for every thread, so its lock is free while an archive's
/// listing is built and while a directory is walked: a second thread's look,
/// at this listing or another, waits on neither. `try_lock` fails while the
/// lock is held, by this thread as by another.
#[test]
fn the_caches_lock_is_free_while_a_listing_is_built() {
    let dir = TempDir::new("index_cache_lock");
    let cbz = dir.join("vol.cbz");
    make_cbz(&cbz, &["1.jpg"]);
    let pages = dir.join("pages");
    fs::create_dir_all(&pages).expect("mkdir pages");
    fs::write(pages.join("01.jpg"), b"p1").expect("write p1");
    let cache = ArchiveIndexCache::with_capacity(8);
    let free = || cache.filed.try_lock().is_ok();

    let (stamp, zip) = open(&cbz);
    let mut built = false;
    cache.zip_entries_built(&cbz, stamp, || {
        built = true;
        assert!(free(), "held while an archive's listing is built");
        crate::pages::page_entries_from(&zip).into()
    });
    assert!(built, "the first look builds");

    let mut walked = 0;
    let mut walk = |root: &Path, on_dir: &mut dyn FnMut(&Path)| {
        walked += 1;
        assert!(free(), "held while a directory is walked");
        crate::pages::directory_page_paths_walked(root, None, on_dir)
    };
    let first = cache
        .dir_paths_walked(&pages, None, &mut walk)
        .expect("walks");
    // The second look checks the filed stamps and walks nothing.
    let second = cache
        .dir_paths_walked(&pages, None, &mut walk)
        .expect("is filed");
    assert!(Arc::ptr_eq(&first, &second));
    assert_eq!(walked, 1);
    assert_eq!(cache.stats(), counted(1, 2));
    assert_eq!(cache.len(), 2);
}

/// `hits` and `misses`, and no look that waited.
fn counted(hits: usize, misses: usize) -> CacheStats {
    CacheStats {
        hits,
        misses,
        waits: 0,
    }
}

/// Hold a walk until `count` looks have waited for it, or for ten seconds
/// where they do not, so that a test of waiting fails and does not hang.
fn until_waited(cache: &ArchiveIndexCache, count: usize) {
    let start = Instant::now();
    while cache.stats().waits < count && start.elapsed() < Duration::from_secs(10) {
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// Run `test`, which waits on other threads' looks, and fail where it has not
/// ended in half a minute: a look that nobody lets go waits for good, and
/// would hold the test run with it.
fn ends(test: fn()) {
    let (ended, end) = std::sync::mpsc::channel::<()>();
    let running = std::thread::spawn(move || {
        // Sent on a panic as well, by the sender going out of scope.
        let _ended = ended;
        test();
    });
    let limit = Duration::from_secs(30);
    if end.recv_timeout(limit) == Err(std::sync::mpsc::RecvTimeoutError::Timeout) {
        panic!("a look was never let go");
    }
    if let Err(panic) = running.join() {
        std::panic::resume_unwind(panic);
    }
}

/// A directory of one page at `dir`'s `name`.
fn make_pages(dir: &Path, name: &str) -> PathBuf {
    let pages = dir.join(name);
    fs::create_dir_all(&pages).expect("mkdir pages");
    fs::write(pages.join("01.jpg"), b"p1").expect("write p1");
    pages
}

/// Many looks can meet one unlisted directory at once, a page of covers' say,
/// and one of them walks it while the rest wait for the listing it files. The
/// walk is held until every other look waits, so the looks do overlap.
#[test]
fn looks_that_meet_one_unlisted_directory_walk_it_once() {
    ends(looks_that_meet_one_unlisted_directory_walk_it_once_within);
}

fn looks_that_meet_one_unlisted_directory_walk_it_once_within() {
    const LOOKS: usize = 8;
    let dir = TempDir::new("index_cache_shared_walk");
    let pages = make_pages(&dir, "pages");
    let cache = ArchiveIndexCache::with_capacity(8);
    let walks = AtomicUsize::new(0);
    let together = Barrier::new(LOOKS);
    let listings: Vec<_> = std::thread::scope(|scope| {
        let looks: Vec<_> = (0..LOOKS)
            .map(|_| {
                scope.spawn(|| {
                    together.wait();
                    cache.dir_paths_walked(&pages, None, |root, on_dir| {
                        if walks.fetch_add(1, Ordering::SeqCst) == 0 {
                            until_waited(&cache, LOOKS - 1);
                        }
                        crate::pages::directory_page_paths_walked(root, None, on_dir)
                    })
                })
            })
            .collect();
        looks
            .into_iter()
            .map(|look| look.join().expect("a look ends").expect("lists"))
            .collect()
    });
    assert_eq!(walks.load(Ordering::SeqCst), 1, "walks");
    for listing in &listings {
        assert_eq!(**listing, [pages.join("01.jpg")]);
    }
    assert_eq!(
        cache.stats(),
        CacheStats {
            hits: LOOKS - 1,
            misses: 1,
            waits: LOOKS - 1,
        }
    );
    assert!(cache.filed().walking.is_empty());
}

/// A walk holds the looks at its own directory and no others: while one runs,
/// another directory is walked and filed, and answered from what was filed,
/// and so is an archive's listing. All on the walk's own thread, which a look
/// that waited for the walk would hold for good.
#[test]
fn a_look_at_another_directory_goes_through_during_a_walk() {
    let dir = TempDir::new("index_cache_other_walk");
    let (slow, other) = (make_pages(&dir, "slow"), make_pages(&dir, "other"));
    let cbz = dir.join("vol.cbz");
    make_cbz(&cbz, &["1.jpg"]);
    let cache = ArchiveIndexCache::with_capacity(8);
    let listed = cache.dir_paths_walked(&slow, None, |root, on_dir| {
        assert_eq!(cache.dir_paths(&other, None)?.len(), 1, "walked");
        assert_eq!(cache.dir_paths(&other, None)?.len(), 1, "filed");
        let (stamp, zip) = open(&cbz);
        assert_eq!(cache.zip_entries(&cbz, stamp, &zip).len(), 1);
        crate::pages::directory_page_paths_walked(root, None, on_dir)
    });
    assert_eq!(listed.expect("lists").len(), 1);
    assert_eq!(cache.stats(), counted(1, 3));
}

/// Two looks at one directory under different rules are owed different
/// listings, so neither waits for the other's walk or is answered by it. The
/// second look runs on the first's own thread, which would wait for good.
#[test]
fn a_look_under_another_rule_walks_during_a_walk() {
    ends(a_look_under_another_rule_walks_during_a_walk_within);
}

fn a_look_under_another_rule_walks_during_a_walk_within() {
    let dir = TempDir::new("index_cache_rule_walk");
    let pages = make_pages(&dir, "pages");
    fs::write(pages.join("02.jpg"), b"p2").expect("write p2");
    let first_only = LeftOut::new("02.jpg", |path: &Path, _| path.ends_with("02.jpg"));
    let cache = ArchiveIndexCache::with_capacity(8);
    let under_rule = cache.dir_paths_walked(&pages, Some(first_only.rule()), |root, on_dir| {
        assert_eq!(cache.dir_paths(&pages, None)?.len(), 2, "under no rule");
        crate::pages::directory_page_paths_walked(root, Some(&first_only), on_dir)
    });
    assert_eq!(*under_rule.expect("lists"), [pages.join("01.jpg")]);
    assert_eq!(cache.stats(), counted(0, 2));
    let again = cache.dir_paths(&pages, Some(&first_only)).expect("lists");
    assert_eq!(*again, [pages.join("01.jpg")]);
    assert_eq!(cache.stats(), counted(1, 2));
    assert_eq!(cache.dir_paths(&pages, None).expect("lists").len(), 2);
    assert!(cache.filed().walking.is_empty());
}

/// A walk that fails, or panics, files nothing and holds nobody: the look
/// waiting for it walks for itself, and so does the next one.
#[test]
fn a_walk_that_fails_or_panics_lets_the_next_look_walk() {
    let dir = TempDir::new("index_cache_failed_walk");
    let pages = make_pages(&dir, "pages");
    for panics in [false, true] {
        let cache = ArchiveIndexCache::with_capacity(8);
        let walking = Barrier::new(2);
        std::thread::scope(|scope| {
            let fails = scope.spawn(|| {
                cache.dir_paths_walked(&pages, None, |_, _| {
                    walking.wait();
                    until_waited(&cache, 1);
                    assert!(!panics, "the walk panics");
                    Err("the walk failed".to_string())
                })
            });
            walking.wait();
            // Not `scope.spawn`'s join, which would wait for good on a look
            // that is never let go: the channel gives up.
            let (sent, found) = std::sync::mpsc::channel();
            let (waiting, waited_in) = (&cache, &pages);
            scope.spawn(move || sent.send(waiting.dir_paths(waited_in, None)));
            let failed = fails.join();
            assert_eq!(failed.is_err(), panics);
            if let Ok(failed) = failed {
                assert_eq!(failed, Err("the walk failed".to_string()));
            }
            let Ok(found) = found.recv_timeout(Duration::from_secs(10)) else {
                // Let it go, so that the scope ends and the test fails.
                cache.filed().walking.clear();
                cache.walk_ended.notify_all();
                panic!("the look that waited was never let go");
            };
            assert_eq!(found.expect("lists").len(), 1);
        });
        assert_eq!(
            cache.stats(),
            CacheStats {
                hits: 0,
                misses: 2,
                waits: 1,
            }
        );
        assert!(cache.filed().walking.is_empty());
        assert_eq!(cache.dir_paths(&pages, None).expect("lists").len(), 1);
        assert_eq!(cache.stats().hits, 1);
    }
}

/// Two threads can miss one archive's listing at once, and the one that read
/// first can file last, over a listing that saw a later change. Its stamps are
/// from before it read, so the next look finds them old and builds again: no
/// look is answered with the old listing, the path holds one of the cache's
/// places, and no other listing loses its own.
#[test]
fn an_older_listing_filed_last_answers_no_later_look() {
    ends(an_older_listing_filed_last_answers_no_later_look_within);
}

fn an_older_listing_filed_last_answers_no_later_look_within() {
    let dir = TempDir::new("index_cache_race");
    let other = dir.join("other.cbz");
    make_cbz(&other, &["1.jpg"]);
    let cbz = dir.join("vol.cbz");
    make_cbz(&cbz, &["1.jpg"]);
    let pages = dir.join("pages");
    fs::create_dir_all(&pages).expect("mkdir pages");
    fs::write(pages.join("01.jpg"), b"p1").expect("write p1");
    let cache = ArchiveIndexCache::with_capacity(2);
    let look_up = |path: &Path| {
        let (stamp, zip) = open(path);
        cache.zip_entries(path, stamp, &zip).len()
    };
    assert_eq!(look_up(&other), 1);

    // The second thread's whole look runs inside the first's build, which is
    // where the lock is free for it.
    let (stamp, zip) = open(&cbz);
    let older = cache.zip_entries_built(&cbz, stamp, || {
        let listed = crate::pages::page_entries_from(&zip).into();
        make_cbz(&cbz, &["1.jpg", "2.jpg"]);
        assert_eq!(look_up(&cbz), 2, "the second thread's look");
        listed
    });
    assert_eq!(older.len(), 1, "read before the change");
    assert_eq!(cache.len(), 2, "one place for the path, and the other kept");
    assert_eq!(look_up(&cbz), 2, "the next look");
    assert_eq!(cache.stats(), counted(0, 4));
    assert_eq!(look_up(&other), 1);
    assert_eq!(cache.stats(), counted(1, 4));

    // A directory is walked by one look at a time, so its listing is only ever
    // older than a change made during its walk. The look that waited for that
    // walk is a later look too, and walks again as the next one would.
    let listed = Barrier::new(2);
    let (older, waited) = std::thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            listed.wait();
            cache.dir_paths(&pages, None)
        });
        let older = cache.dir_paths_walked(&pages, None, |root, on_dir| {
            let read = crate::pages::directory_page_paths_walked(root, None, on_dir)?;
            fs::write(pages.join("02.jpg"), b"p2").expect("write p2");
            // Set past the walk's stamp, which a coarse clock could repeat.
            let later = SystemTime::now() + Duration::from_secs(5);
            let handle = File::open(&pages).expect("open pages");
            handle.set_modified(later).expect("move the time");
            listed.wait();
            until_waited(&cache, 1);
            Ok(read)
        });
        (older, waiter.join().expect("the waiting look ends"))
    });
    assert_eq!(older.expect("walks").len(), 1, "read before the change");
    assert_eq!(waited.expect("walks").len(), 2, "the look that waited");
    assert_eq!(cache.len(), 2);
    assert_eq!(cache.dir_paths(&pages, None).expect("is filed").len(), 2);
    assert_eq!(
        cache.stats(),
        CacheStats {
            hits: 2,
            misses: 6,
            waits: 1,
        }
    );
}
