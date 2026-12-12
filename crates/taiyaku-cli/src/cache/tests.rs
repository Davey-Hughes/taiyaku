use super::*;

/// A member of three small pages as a directory, which `member_digest` and
/// `read_edition` take just as they take an archive, and which a test can
/// build without a zip writer.
///
/// The pages differ from each other so the entry that gets cached holds
/// three distinct hashes: an entry of three identical ones would be
/// returned correctly by a cache that had mixed the order up.
fn member_of_three_pages(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    for page in 0..3u32 {
        let image = image::GrayImage::from_fn(24, 32, |x, y| {
            image::Luma([((x * 7 + y * 31 + page * 53) % 200) as u8])
        });
        image.save(dir.join(format!("{page:03}.png"))).unwrap();
    }
}

/// A temporary root nobody else is using, removed when the test ends.
fn scratch(name: &str) -> taiyaku_read::test_support::TempDir {
    // O117's shared helper: unique to the process and the call, and removed
    // when the test ends.
    taiyaku_read::test_support::TempDir::new(&format!("cache-{name}"))
}

/// The whole point of the cache, and the only thing that proves the entry
/// was found rather than silently rewritten: the second run reports itself
/// as cached and returns what the first one decoded.
///
/// This also pins where an entry is written. A path that did not depend on
/// the digest — every member sharing one file, or every member missing its
/// own — reads back as a permanent miss, which is a cache that is merely
/// slow and so fails nothing else.
#[test]
fn a_second_run_over_unchanged_bytes_is_answered_from_the_cache() {
    let root = scratch("hit");
    let member = root.join("v01");
    member_of_three_pages(&member);

    let (cold, was_cached) = member_pages(&root.join("cache"), &member).expect("decodes");
    let (warm, was_cached_again) =
        member_pages(&root.join("cache"), &member).expect("reads the cache");

    let _ = std::fs::remove_dir_all(&root);
    assert!(!was_cached, "the first run has nothing to read");
    assert!(was_cached_again, "the second run must not decode again");
    assert_eq!(cold.len(), 3);
    let hashes = |pages: &[CachedPage]| pages.iter().map(|p| p.hash).collect::<Vec<_>>();
    assert_eq!(
        hashes(&cold),
        hashes(&warm),
        "the cached hashes are the decoded ones, in page order"
    );
    assert_eq!(
        hashes(&cold).len(),
        3,
        "three distinct pages, or the comparison above proves nothing"
    );
    assert_ne!(cold[0].hash, cold[1].hash);
}

/// Whether an entry of today's print, rewritten with everything intact but
/// its version, is read back as a hit.
fn read_at_version(name: &str, version: u32) -> bool {
    let root = scratch(name);
    let member = root.join("v01");
    member_of_three_pages(&member);
    let cache = root.join("cache");

    let (pages, _) = member_pages_as(&cache, &member, Variant::Today).expect("decodes");
    let digest = taiyaku_read::member_digest(&member).unwrap();
    let entry = CachedMember {
        version,
        sha256: digest.clone(),
        print: None,
        pages,
    };
    std::fs::write(
        entry_path(&cache, &digest, Variant::Today),
        serde_json::to_string(&entry).unwrap(),
    )
    .unwrap();

    let (_, was_cached) = member_pages_as(&cache, &member, Variant::Today).expect("decodes again");
    was_cached
}

/// An entry written before the hash changed is not comparable with one
/// written after it, which is what `version` is for. Accepting it would
/// align a volume against hashes from a different fingerprint.
#[test]
fn an_entry_from_another_cache_version_is_ignored_rather_than_trusted() {
    assert!(
        read_at_version("version-now", CACHE_VERSION),
        "the rewrite alone does not stop a hit"
    );
    assert!(
        !read_at_version("version", CACHE_VERSION + 1),
        "an entry of another version is not a hit"
    );
}

/// An entry of today's print at version 1 was made by the print before the
/// strip join, so its hashes are not comparable with today's: read as a hit,
/// a strip member would be aligned by pages the server no longer makes.
#[test]
fn an_old_todays_entry_is_not_read() {
    assert!(
        !read_at_version("old-today", 1),
        "an entry of version 1 is decoded again"
    );
}

/// The entry names the bytes it describes, and the file it sits in is named
/// for them too. Trusting an entry whose recorded digest disagrees with the
/// member's would mean returning one archive's hashes for another.
#[test]
fn an_entry_whose_digest_disagrees_with_the_member_is_ignored() {
    let root = scratch("digest");
    let member = root.join("v01");
    member_of_three_pages(&member);
    let cache = root.join("cache");

    let (pages, _) = member_pages_as(&cache, &member, Variant::Today).expect("decodes");
    let digest = taiyaku_read::member_digest(&member).unwrap();
    let mismatched = CachedMember {
        version: CACHE_VERSION,
        sha256: "not the digest of anything".to_string(),
        print: None,
        pages,
    };
    std::fs::write(
        entry_path(&cache, &digest, Variant::Today),
        serde_json::to_string(&mismatched).unwrap(),
    )
    .unwrap();

    let (_, was_cached) = member_pages_as(&cache, &member, Variant::Today).expect("decodes again");

    let _ = std::fs::remove_dir_all(&root);
    assert!(!was_cached, "an entry that names other bytes is not a hit");
}

/// The cache file a print's entry for `member` sits in: `suffix` is empty for
/// today's and `.{name}` for a variant's.
fn entry_file(cache: &Path, member: &Path, suffix: &str) -> PathBuf {
    let digest = taiyaku_read::member_digest(member).unwrap();
    cache.join(format!("{digest}{suffix}.json"))
}

/// A variant that read today's entry would measure the control under its own
/// name, and one that wrote over it would leave the recorded caches holding
/// another print.
#[test]
fn a_variant_never_reads_todays_entry() {
    let root = scratch("variant-reads-today");
    let member = root.join("v01");
    member_of_three_pages(&member);
    let cache = root.join("cache");
    let today = entry_file(&cache, &member, "");

    member_pages_as(&cache, &member, Variant::Today).expect("decodes");
    let before = std::fs::read_to_string(&today).expect("today's entry is written");
    let (_, was_cached) = member_pages_as(&cache, &member, Variant::InkFile).expect("decodes");
    let after = std::fs::read_to_string(&today).expect("today's entry is still there");
    let written = entry_file(&cache, &member, ".b").exists();

    let _ = std::fs::remove_dir_all(&root);
    assert!(!was_cached, "B has no entry of its own yet");
    assert_eq!(before, after, "B leaves today's entry byte for byte");
    assert!(written, "B's entry is {{digest}}.b.json");
}

/// Each print's entry has a file of its own, so no print reads another's, and
/// C′'s is not the file the earlier join's entries were left in.
#[test]
fn every_print_has_its_own_entry_file() {
    let root = Path::new("cache");
    let files: std::collections::BTreeSet<PathBuf> = (Variant::ALL.iter())
        .map(|&variant| entry_path(root, "d", variant))
        .collect();
    assert_eq!(files.len(), Variant::ALL.len());
    assert_eq!(
        entry_path(root, "d", Variant::JoinOnly),
        root.join("d.c2.json")
    );
}

/// The other way round: today's print never reads, or writes over, the entry
/// a variant run left in the same cache.
#[test]
fn today_never_reads_a_variants_entry() {
    let root = scratch("today-reads-variant");
    let member = root.join("v01");
    member_of_three_pages(&member);
    let cache = root.join("cache");
    let variant = entry_file(&cache, &member, ".b");

    member_pages_as(&cache, &member, Variant::InkFile).expect("decodes");
    let before = std::fs::read_to_string(&variant).expect("B's entry is written");
    let (_, was_cached) = member_pages_as(&cache, &member, Variant::Today).expect("decodes");
    let after = std::fs::read_to_string(&variant).expect("B's entry is still there");
    let written = entry_file(&cache, &member, "").exists();

    let _ = std::fs::remove_dir_all(&root);
    assert!(!was_cached, "today's print has no entry of its own yet");
    assert_eq!(
        before, after,
        "today's print leaves B's entry byte for byte"
    );
    assert!(written, "today's entry is {{digest}}.json");
}

/// The file name is not the only thing keeping prints apart: an entry names
/// its print, and one in the wrong file, copied or renamed there, is a miss.
#[test]
fn an_entry_whose_print_disagrees_with_its_name_is_ignored() {
    let root = scratch("print-disagrees");
    let member = root.join("v01");
    member_of_three_pages(&member);
    let cache = root.join("cache");

    member_pages_as(&cache, &member, Variant::InkFile).expect("decodes");
    std::fs::copy(
        entry_file(&cache, &member, ".b"),
        entry_file(&cache, &member, ""),
    )
    .expect("copy B's entry over today's");
    let (_, was_cached) = member_pages_as(&cache, &member, Variant::Today).expect("decodes again");

    let _ = std::fs::remove_dir_all(&root);
    assert!(
        !was_cached,
        "an entry B wrote is not today's in today's file"
    );
}

/// Today's entry has no `print` key, and no `entries` key on a page of one
/// entry, as entries had before either key: only the version tells it from an
/// entry of the print before the strip join, and keeps that one from being read.
#[test]
fn todays_entry_is_written_as_before() {
    #[derive(Serialize)]
    struct Page {
        width: u32,
        height: u32,
        hash: PageHash,
        #[serde(skip_serializing_if = "Option::is_none")]
        halves: Option<(PageHash, PageHash)>,
    }
    #[derive(Serialize)]
    struct Before {
        version: u32,
        sha256: String,
        pages: Vec<Page>,
    }

    let root = scratch("today-as-before");
    let member = root.join("v01");
    member_of_three_pages(&member);
    let cache = root.join("cache");

    let (pages, _) = member_pages_as(&cache, &member, Variant::Today).expect("decodes");
    let written = std::fs::read_to_string(entry_file(&cache, &member, "")).expect("written");
    let before = serde_json::to_string(&Before {
        version: CACHE_VERSION,
        sha256: taiyaku_read::member_digest(&member).unwrap(),
        pages: pages
            .iter()
            .map(|page| Page {
                width: page.width,
                height: page.height,
                hash: page.hash,
                halves: page.halves,
            })
            .collect(),
    })
    .unwrap();
    let (_, was_cached) = member_pages_as(&cache, &member, Variant::Today).expect("reads it");

    let _ = std::fs::remove_dir_all(&root);
    assert!(!written.contains("\"print\""), "no print key: {written}");
    assert!(
        !written.contains("\"entries\""),
        "no entries key: {written}"
    );
    assert_eq!(written, before, "today's entry is written as before");
    assert!(was_cached, "and an entry written as before is read back");
}

/// A misspelt or empty `TAIYAKU_MATCH_PRINT` run as today's print would
/// measure the control under the variant's name, and `c` run as C′ would
/// file C′'s results beside those a looser join made under that name.
#[test]
fn an_unknown_variant_name_is_refused() {
    for name in ["A", "ink", "", "c"] {
        let error = Variant::chosen(Some(name)).expect_err("no print has that name");
        assert!(error.ends_with("today, a, b, c2"), "{name:?}: {error}");
    }
    assert_eq!(Variant::chosen(None), Ok(Variant::Today));
}
