use std::fs::{self, File};
use std::io::{BufReader, Write};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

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

    let mut cache = ArchiveIndexCache::with_capacity(8);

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

    let mut cache = ArchiveIndexCache::with_capacity(8);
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
    let mut cache = ArchiveIndexCache::with_capacity(8);
    let mut listed = |rule: Option<&LeftOut>| {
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
