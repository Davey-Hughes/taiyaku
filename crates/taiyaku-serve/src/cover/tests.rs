use super::*;
use crate::test_support::{
    Mark, drawn_marks, hold_every_permit, hold_permits, jxl_fixture, marked_jpeg, marks_of,
    with_exif_orientation,
};
use std::sync::atomic::Ordering;
use taiyaku_read::header_exif_segments;

/// Runs `future` to its end on a runtime of its own: the generations are
/// `async`, and these tests hold permits from plain threads, where waiting is
/// allowed.
fn run<F: std::future::Future>(future: F) -> F::Output {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("a test runtime")
        .block_on(future)
}

/// What a generation came to, with a panic in it raised again here, so a test
/// fails with the message it panicked with.
fn ran<T>(offloaded: Offloaded<T>) -> Result<T, String> {
    offloaded.unwrap_or_else(|panic| std::panic::resume_unwind(panic.into_panic()))
}

/// [`super::cached_or_generated`], at a cover's priority.
fn cached_or_generated(
    dir: &Path,
    sha256: &str,
    page: impl FnOnce() -> Result<Vec<u8>, String> + Send + 'static,
) -> Result<Vec<u8>, String> {
    ran(run(super::cached_or_generated(
        dir,
        sha256,
        0,
        None,
        Priority::Background,
        || page().map(Some),
    )))
    .map(|opt| opt.expect("test cover page"))
}

/// [`super::cached_or_generated_thumb`], at a tile's priority.
fn cached_or_generated_thumb(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    page: impl FnOnce() -> Result<Vec<u8>, String> + Send + 'static,
) -> Result<Vec<u8>, String> {
    ran(run(super::cached_or_generated_thumb(
        dir,
        sha256,
        offset,
        long_edge,
        None,
        Priority::Background,
        || page().map(Some),
    )))
    .map(|opt| opt.expect("test thumb page"))
}

/// [`super::cached_or_generated_page`], at a reading page's priority.
fn cached_or_generated_page<P: AsRef<[u8]> + Send + 'static>(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    page: impl FnOnce() -> Result<P, String> + Send + 'static,
) -> Result<Fitted<P>, String> {
    ran(run(super::cached_or_generated_page(
        dir,
        sha256,
        offset,
        long_edge,
        None,
        Priority::Active,
        || page().map(Some),
    )))
    .map(|opt| opt.expect("test fitted page"))
}

/// [`super::cached_or_generated_jxl_jpeg`], at a reading page's priority.
fn cached_or_generated_jxl_jpeg(
    dir: &Path,
    sha256: &str,
    offset: u32,
    page: &[u8],
) -> Result<Vec<u8>, String> {
    ran(run(super::cached_or_generated_jxl_jpeg(
        dir,
        sha256,
        offset,
        Priority::Active,
        page.to_vec(),
    )))
}

/// [`super::page_resized_by`], at a reading page's priority.
fn page_resized_by(
    dir: &Path,
    sha256: &str,
    offset: u32,
    long_edge: u32,
    page: impl FnOnce() -> Result<Vec<u8>, String> + Send + 'static,
    resize: impl FnOnce(&[u8], u32) -> Result<Vec<u8>, String> + Send + 'static,
) -> Result<Fitted<Vec<u8>>, String> {
    ran(run(super::page_resized_by(
        dir,
        sha256,
        offset,
        long_edge,
        None,
        Priority::Active,
        || page().map(Some),
        resize,
    )))
    .map(|opt| opt.expect("test resized page"))
}

/// [`super::thumbnail_at`] at a cover's long edge, its decoded size dropped.
fn thumbnail(page: &[u8]) -> Result<Vec<u8>, String> {
    thumbnail_at(page, LONG_EDGE)
}

/// [`super::thumbnail_at`], its decoded size dropped.
fn thumbnail_at(page: &[u8], long_edge: u32) -> Result<Vec<u8>, String> {
    super::thumbnail_at(page, long_edge, |_| {})
}

/// A pixel channel value synthesized for a fixture image below.
///
/// # Panics
///
/// Panics if `v` exceeds `u8::MAX`. It cannot at any call site: `real_page_bytes`
/// multiplies a coordinate `from_fn` bounds to `0..16` by 16, topping out at
/// `15 * 16 == 240`, and the aspect-ratio fixture below and `page_of` take
/// `x % 256` / `y % 256`, always inside `0..256` by construction.
fn channel(v: u32) -> u8 {
    u8::try_from(v).expect("channel value exceeds u8::MAX")
}

/// A real, small, decodable page. The shared `test_support::work`
/// fixture's "pages" are ASCII strings and cannot be decoded — that is by
/// design (see `bytes_that_are_not_an_image_fail_by_name`) — so any test
/// that needs a cover actually produced builds its own image rather than
/// weakening that fixture.
fn real_page_bytes() -> Vec<u8> {
    let page = image::RgbImage::from_fn(16, 16, |x, y| {
        let r = channel(x * 16);
        let g = channel(y * 16);
        image::Rgb([r, g, 200])
    });
    let mut encoded = std::io::Cursor::new(Vec::new());
    image::DynamicImage::ImageRgb8(page)
        .write_to(&mut encoded, image::ImageFormat::Png)
        .unwrap();
    encoded.into_inner()
}

/// A `width` by `height` gradient page encoded as `format`, for tests that need
/// a page of a given size: above a long edge, at it or under it (O147).
///
/// Kept here rather than in `test_support`, since only this module sizes a
/// cover or a tile. Each caller asserts what it relies on, the size and
/// whether the bytes are a whole JPEG, since the encoder decides both.
fn page_of(width: u32, height: u32, format: image::ImageFormat) -> Vec<u8> {
    let page = image::RgbImage::from_fn(width, height, |x, y| {
        image::Rgb([channel(x % 256), channel(y % 256), 128])
    });
    let mut encoded = std::io::Cursor::new(Vec::new());
    image::DynamicImage::ImageRgb8(page)
        .write_to(&mut encoded, format)
        .unwrap();
    encoded.into_inner()
}

/// A cover is smaller than the page it came from, and is a JPEG whatever
/// the page was — an OPDS entry states one type and a client is entitled
/// to believe it.
#[test]
fn a_cover_is_a_bounded_jpeg_whatever_the_page_was() {
    // A 900x1400 PNG, which is portrait like a manga page.
    let page = image::RgbImage::from_fn(900, 1400, |x, y| {
        let r = channel(x % 256);
        let g = channel(y % 256);
        image::Rgb([r, g, 128])
    });
    let mut encoded = std::io::Cursor::new(Vec::new());
    image::DynamicImage::ImageRgb8(page)
        .write_to(&mut encoded, image::ImageFormat::Png)
        .unwrap();

    let cover = thumbnail(&encoded.into_inner()).unwrap();
    let decoded = image::load_from_memory(&cover).unwrap();

    assert!(cover.starts_with(b"\xff\xd8\xff"), "a cover is a JPEG");
    assert_eq!(decoded.height(), LONG_EDGE, "the long edge is bounded");
    assert!(decoded.width() <= LONG_EDGE, "and so is the short one");
    // The shape, not an exact pixel count: which way `thumbnail` rounds
    // 900x1400 into a 512 box is an implementation detail of `image`, and
    // pinning it would fail on a patch release without anything being
    // wrong. What must hold is that the page was not distorted.
    let before = 900.0 / 1400.0;
    let after = f64::from(decoded.width()) / f64::from(decoded.height());
    assert!(
        (before - after).abs() < 0.01,
        "aspect ratio changed: {before} -> {after}"
    );
}

/// Bytes that are not an image fail with a message rather than producing
/// a zero-byte cover an OPDS client would render as a broken tile.
#[test]
fn bytes_that_are_not_an_image_fail_by_name() {
    let refused = thumbnail(b"not an image at all").expect_err("must not invent a cover");
    assert!(refused.contains("cover"), "must say what failed: {refused}");
}

/// The cache is keyed by content, so it does not need invalidating on
/// that axis alone: a replaced archive has a different hash and
/// therefore a different path.
#[test]
fn the_cache_path_is_keyed_by_the_member_hash() {
    let dir = Path::new("/tmp/covers");
    let one = cache_path(dir, "abc123", None);
    let two = cache_path(dir, "def456", None);

    assert_ne!(one, two);
    assert!(one.to_string_lossy().contains("abc123"));
    assert_eq!(one.extension().unwrap(), "jpg");
}

/// Content alone is not the whole cache key. `cache_path`'s real behaviour —
/// proven here via `keyed_path` with the actual module constants substituted in
/// as arguments, not a second hand-typed literal — must change when the
/// generation parameters do, or a `LONG_EDGE` bump (a higher-DPI screen) leaves
/// every cached file silently the wrong size until someone clears the cache
/// directory by hand.
#[test]
fn changing_a_generation_parameter_changes_the_cache_path() {
    let dir = Path::new("/tmp/covers");
    let sha = "abc123";

    let current = cache_path(dir, sha, None);
    assert_eq!(
        current,
        keyed_path(dir, sha, LONG_EDGE, FORMAT_VERSION, None),
        "cache_path must be derived from the real constants, not a copy of them"
    );

    let bigger_edge = keyed_path(dir, sha, LONG_EDGE + 1, FORMAT_VERSION, None);
    let newer_format = keyed_path(dir, sha, LONG_EDGE, FORMAT_VERSION + 1, None);

    assert_ne!(
        current, bigger_edge,
        "a changed LONG_EDGE must change the path"
    );
    assert_ne!(
        current, newer_format,
        "a changed format version must change the path"
    );
    assert_ne!(
        bigger_edge, newer_format,
        "the two parameters must not collide with each other"
    );
}

/// Two attempts for the same key must never be handed the same temp filename
/// to write through, or a concurrent pair racing on a cold cache can interleave
/// and publish a corrupted cover forever. Also checks the leftover-file safety
/// property: a temp name must never collide with what `cache_path` itself would
/// produce, so an unrenamed temp file can never be mistaken for a real cover by
/// the read path.
///
/// Exercises `taiyaku_read::atomic::temp_path` directly.
#[test]
fn temp_paths_for_the_same_key_never_collide_or_look_like_a_cover() {
    let path = cache_path(Path::new("/tmp/covers"), "abc123", None);

    let one = taiyaku_read::atomic::temp_path(&path, "jpg");
    let two = taiyaku_read::atomic::temp_path(&path, "jpg");

    assert_ne!(one, two, "two attempts must not share a temp name");
    assert_ne!(one, path, "must not just be the canonical path");
    assert_ne!(two, path, "must not just be the canonical path");
    // `cache_path` always ends exactly in `.jpg`; the read path in
    // `cached_or_generated` looks up nothing else. A leftover temp file
    // that ended the same way could be mistaken for a real cover.
    assert!(
        !one.to_string_lossy().ends_with(".jpg"),
        "a temp name must not end where the read path would find it: {one:?}"
    );
    assert!(
        !two.to_string_lossy().ends_with(".jpg"),
        "a temp name must not end where the read path would find it: {two:?}"
    );
}

/// The cache-hit path is the one every OPDS grid view relies on to make a
/// second request cheap. Bytes matching alone would not prove it — JPEG
/// encoding is deterministic, so a second *regeneration* from the same page
/// would produce identical bytes too — so the second call's generator panics
/// if it is ever invoked at all.
#[test]
fn a_cache_hit_reads_back_the_same_bytes_without_regenerating() {
    let scratch = crate::test_support::Fixture::new("cover-cache-hit");
    let dir = scratch.join("covers");

    let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let page = real_page_bytes();

    let (counting, fetched) = (std::sync::Arc::clone(&calls), page.clone());
    let first = cached_or_generated(&dir, "deadbeef", move || {
        counting.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(fetched)
    })
    .unwrap();
    assert_eq!(
        calls.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "a miss must generate exactly once"
    );

    let second = cached_or_generated(&dir, "deadbeef", || {
        panic!("a cache hit must not regenerate")
    })
    .unwrap();

    assert_eq!(
        first, second,
        "a cache hit must return exactly what was cached"
    );
    assert!(
        first.starts_with(b"\xff\xd8\xff"),
        "and it must be a real jpeg"
    );
}

/// A whole JPEG at a cover's cache path in `dir`, last modified at `used`.
fn cached_cover_used(dir: &Path, used: std::time::SystemTime) -> PathBuf {
    std::fs::create_dir_all(dir).unwrap();
    let path = cache_path(dir, "deadbeef", None);
    std::fs::write(&path, thumbnail(&real_page_bytes()).unwrap()).unwrap();
    std::fs::File::options()
        .write(true)
        .open(&path)
        .and_then(|file| file.set_modified(used))
        .unwrap();
    path
}

fn modified(path: &Path) -> std::time::SystemTime {
    std::fs::metadata(path)
        .and_then(|metadata| metadata.modified())
        .unwrap()
}

/// A read through the cache whose `page` panics, so it can only be a hit.
fn hit(dir: &Path) {
    cached_or_generated(dir, "deadbeef", || {
        panic!("a cache hit must not regenerate")
    })
    .expect("a hit answers");
}

#[test]
fn a_hit_on_a_rendering_last_used_over_a_day_ago_marks_it_used_now() {
    let scratch = crate::test_support::Fixture::new("cover-touch-stale");
    let dir = scratch.join("covers");
    let a_day_and_a_minute = std::time::Duration::from_secs(24 * 60 * 60 + 60);
    let path = cached_cover_used(&dir, std::time::SystemTime::now() - a_day_and_a_minute);

    let before = std::time::SystemTime::now();
    hit(&dir);
    let after = std::time::SystemTime::now();

    let used = modified(&path);
    assert!(
        before <= used && used <= after,
        "the mtime {used:?} is not between {before:?} and {after:?}"
    );
}

/// A minute under a day ago is within a day, and an mtime ahead of now, as a
/// clock set back leaves, counts as young.
#[test]
fn a_hit_on_a_rendering_used_within_a_day_or_dated_ahead_keeps_its_mtime() {
    let (minute, day) = (
        std::time::Duration::from_secs(60),
        std::time::Duration::from_secs(24 * 60 * 60),
    );
    let now = std::time::SystemTime::now();
    for (label, used) in [
        ("a minute under a day ago", now - day + minute),
        ("a day ahead", now + day),
    ] {
        let scratch = crate::test_support::Fixture::new("cover-touch-young");
        let dir = scratch.join("covers");
        let path = cached_cover_used(&dir, used);
        let had = modified(&path);

        hit(&dir);

        assert_eq!(modified(&path), had, "a cover last used {label}");
    }
}

/// `cached_or_generated`'s doc promises a read-only cache directory degrades
/// the feed rather than breaking it. Pointed at a path that cannot be created —
/// here, a directory nested under an existing plain file — because
/// `create_dir_all` fails cleanly on that without needing permissions tricks
/// that would not be portable across CI runners.
#[test]
fn a_cover_survives_a_cache_directory_that_cannot_be_created() {
    let scratch = crate::test_support::Fixture::new("cover-blocker");
    let blocker = scratch.join("blocker-file");
    std::fs::write(&blocker, b"not a directory").unwrap();
    let dir = blocker.join("covers");

    let page = real_page_bytes();
    let fetched = page.clone();
    let result = cached_or_generated(&dir, "deadbeef", move || Ok(fetched));

    let bytes = result.expect("an unwritable cache must not fail the request");
    assert!(
        bytes.starts_with(b"\xff\xd8\xff"),
        "the generated cover must still be real bytes, not empty ones"
    );
}

/// A directory unique to this test, so tests sharing a name for their cache key
/// cannot see each other's files — and one that removes itself when the test
/// ends. `test_support::Fixture` carries the argument for both halves.
fn tempdir_for_test() -> crate::test_support::Fixture {
    crate::test_support::Fixture::new("thumb")
}

/// A filmstrip tile is smaller than a cover, and the two never collide in
/// the cache even for page 0 of the same member — which is the one page
/// that is both.
///
/// The page is above both edges, since a page within one is not enlarged to it
/// (O147), and a 16x16 page would make the tile and the cover one encode.
#[test]
fn a_thumb_is_smaller_than_a_cover_and_keyed_apart() {
    let dir = std::path::Path::new("/tmp/does-not-matter");
    assert_ne!(
        cache_path(dir, "abc", None),
        thumb_cache_path(dir, "abc", 0, THUMB_LONG_EDGE, None)
    );

    let page = page_of(900, 1400, image::ImageFormat::Png);
    let cover = thumbnail(&page).unwrap();
    let tile = thumbnail_at(&page, THUMB_LONG_EDGE).unwrap();
    assert!(
        tile.len() < cover.len(),
        "tile {} should be smaller than cover {}",
        tile.len(),
        cover.len()
    );
}

/// Two pages of one member are two tiles. Keying on the member alone —
/// which is what a cover does, because a member has one cover — would serve
/// page 0's tile for every page in the volume.
#[test]
fn each_page_of_a_member_gets_its_own_tile() {
    let dir = std::path::Path::new("/tmp/does-not-matter");
    assert_ne!(
        thumb_cache_path(dir, "abc", 0, THUMB_LONG_EDGE, None),
        thumb_cache_path(dir, "abc", 1, THUMB_LONG_EDGE, None)
    );
}

/// A tile's cache path changes with each parameter it was generated under, one
/// at a time (O106). Without the hash, page N of every member would share one
/// tile file. Without `THUMB_LONG_EDGE` or `FORMAT_VERSION`, a change to how
/// tiles are made would leave every old tile served as the new one.
///
/// The name is pinned for the page key's reason: every tile already cached is
/// named this way, and renaming them regenerates them all. It is built from
/// the constants, so changing one still passes.
#[test]
fn changing_any_tile_parameter_changes_the_tile_path() {
    let dir = Path::new("/cache");
    let current = thumb_keyed_path(dir, "abc", 7, THUMB_LONG_EDGE, FORMAT_VERSION, None);

    assert_eq!(
        current,
        thumb_cache_path(dir, "abc", 7, THUMB_LONG_EDGE, None),
        "thumb_cache_path must use the real constants, not copies of them"
    );
    assert_eq!(
        current,
        dir.join(format!("abc-p7-{THUMB_LONG_EDGE}v{FORMAT_VERSION}.jpg")),
        "the name every cached tile already has"
    );
    for (changed, other) in [
        (
            "sha256",
            thumb_keyed_path(dir, "abd", 7, THUMB_LONG_EDGE, FORMAT_VERSION, None),
        ),
        (
            "offset",
            thumb_keyed_path(dir, "abc", 8, THUMB_LONG_EDGE, FORMAT_VERSION, None),
        ),
        (
            "long edge",
            thumb_keyed_path(dir, "abc", 7, THUMB_LONG_EDGE + 1, FORMAT_VERSION, None),
        ),
        (
            "format version",
            thumb_keyed_path(dir, "abc", 7, THUMB_LONG_EDGE, FORMAT_VERSION + 1, None),
        ),
    ] {
        assert_ne!(
            current, other,
            "a changed {changed} must change the tile path"
        );
    }
}

/// A second request for the same tile reads the cache rather than decoding
/// again. Pinned by counting generations, not by timing.
#[test]
fn a_cached_tile_is_not_regenerated() {
    let dir = tempdir_for_test();
    let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let page = || {
        let calls = std::sync::Arc::clone(&calls);
        move || {
            calls.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            Ok(real_page_bytes())
        }
    };
    let first = cached_or_generated_thumb(dir.path(), "abc", 7, THUMB_LONG_EDGE, page()).unwrap();
    let second = cached_or_generated_thumb(dir.path(), "abc", 7, THUMB_LONG_EDGE, page()).unwrap();
    assert_eq!(first, second);
    assert_eq!(calls.load(std::sync::atomic::Ordering::Relaxed), 1);
}

/// O105: files at the right cache path that are not a whole JPEG, each named
/// for the test messages.
///
/// An empty file and a zero-filled one both fail both halves of the check a
/// hit must pass, so a check that tested only one half would still reject
/// them. The other four are each built to fail exactly one half:
///
/// - `truncated` keeps its start marker and loses its end marker.
/// - `cut on D9` is cut short on a `D9` byte that is not preceded by `FF`, so a
///   check reading only the last byte of the end marker accepts it.
/// - `headless` keeps its end marker and loses its start marker.
/// - `third byte` has `FF D8` but not the `FF` after it, so a check reading
///   only two bytes of the start marker accepts it.
///
/// The assertions below check those four constructions rather than trusting
/// them. A truncation that happened to end on `FF D9` would test nothing.
fn broken_cache_files() -> [(&'static str, Vec<u8>); 6] {
    let whole = thumbnail(&real_page_bytes()).unwrap();
    let truncated = whole[..whole.len() / 2].to_vec();
    let mut cut_on_d9 = truncated.clone();
    cut_on_d9.push(0xd9);
    let mut headless = whole.clone();
    headless[0] = 0;
    let mut third_byte = whole.clone();
    third_byte[2] = 0;

    assert!(truncated.starts_with(b"\xff\xd8\xff") && !truncated.ends_with(b"\xff\xd9"));
    assert!(cut_on_d9.starts_with(b"\xff\xd8\xff") && !cut_on_d9.ends_with(b"\xff\xd9"));
    assert!(cut_on_d9.ends_with(b"\xd9"));
    assert!(!headless.starts_with(b"\xff\xd8\xff") && headless.ends_with(b"\xff\xd9"));
    assert!(!third_byte.starts_with(b"\xff\xd8\xff") && third_byte.ends_with(b"\xff\xd9"));
    assert!(third_byte.starts_with(b"\xff\xd8"));

    [
        ("empty", Vec::new()),
        ("zero-filled", vec![0; whole.len()]),
        ("truncated", truncated),
        ("cut on D9", cut_on_d9),
        ("headless", headless),
        ("third byte", third_byte),
    ]
}

/// O105: a cached cover that is not a whole JPEG is regenerated and replaced.
///
/// Four assertions per case, and the last is the one a lazy fix fails: the
/// replacement must itself be a hit. Otherwise "always regenerate" would pass
/// the first three.
#[test]
fn a_broken_cached_cover_is_regenerated_and_replaced() {
    let expected = thumbnail(&real_page_bytes()).unwrap();
    for (kind, broken) in broken_cache_files() {
        let dir = tempdir_for_test();
        let path = cache_path(dir.path(), "abc", None);
        std::fs::write(&path, &broken).unwrap();
        let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));

        let served = cached_or_generated(dir.path(), "abc", {
            let calls = std::sync::Arc::clone(&calls);
            move || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(real_page_bytes())
            }
        })
        .unwrap();

        assert_eq!(calls.load(Ordering::SeqCst), 1, "{kind}: must regenerate");
        assert_eq!(served, expected, "{kind}: must serve the regenerated cover");
        assert_eq!(
            std::fs::read(&path).unwrap(),
            expected,
            "{kind}: must replace the broken file"
        );
        let again = cached_or_generated(dir.path(), "abc", move || {
            panic!("{kind}: the replacement must be a hit")
        })
        .unwrap();
        assert_eq!(again, expected, "{kind}: must serve the replacement");
    }
}

/// O105, for a filmstrip tile.
#[test]
fn a_broken_cached_tile_is_regenerated_and_replaced() {
    let expected = thumbnail_at(&real_page_bytes(), THUMB_LONG_EDGE).unwrap();
    for (kind, broken) in broken_cache_files() {
        let dir = tempdir_for_test();
        let path = thumb_cache_path(dir.path(), "abc", 7, THUMB_LONG_EDGE, None);
        std::fs::write(&path, &broken).unwrap();
        let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));

        let served = cached_or_generated_thumb(dir.path(), "abc", 7, THUMB_LONG_EDGE, {
            let calls = std::sync::Arc::clone(&calls);
            move || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(real_page_bytes())
            }
        })
        .unwrap();

        assert_eq!(calls.load(Ordering::SeqCst), 1, "{kind}: must regenerate");
        assert_eq!(served, expected, "{kind}: must serve the regenerated tile");
        assert_eq!(
            std::fs::read(&path).unwrap(),
            expected,
            "{kind}: must replace the broken file"
        );
        let again = cached_or_generated_thumb(dir.path(), "abc", 7, THUMB_LONG_EDGE, move || {
            panic!("{kind}: the replacement must be a hit")
        })
        .unwrap();
        assert_eq!(again, expected, "{kind}: must serve the replacement");
    }
}

/// O105, for a reading-sized page. This one does not go through `at_path`, so
/// it needs its own witness. The long edge is 8 against a 16x16 page, so the
/// page is resized and a file is cached.
#[test]
fn a_broken_cached_reading_page_is_regenerated_and_replaced() {
    let expected = resize_to_long_edge(&real_page_bytes(), 8).unwrap();
    for (kind, broken) in broken_cache_files() {
        let dir = tempdir_for_test();
        let path = page_cache_path(dir.path(), "abc", 3, 8, None);
        std::fs::write(&path, &broken).unwrap();
        let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));

        let served = cached_or_generated_page(dir.path(), "abc", 3, 8, {
            let calls = std::sync::Arc::clone(&calls);
            move || {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(real_page_bytes())
            }
        })
        .unwrap();

        assert_eq!(calls.load(Ordering::SeqCst), 1, "{kind}: must regenerate");
        assert_eq!(
            served,
            Fitted::Resized(expected.clone()),
            "{kind}: must serve the regenerated page"
        );
        assert_eq!(
            std::fs::read(&path).unwrap(),
            expected,
            "{kind}: must replace the broken file"
        );
        let again =
            cached_or_generated_page(dir.path(), "abc", 3, 8, move || -> Result<Vec<u8>, _> {
                panic!("{kind}: the replacement must be a hit")
            })
            .unwrap();
        assert_eq!(
            again,
            Fitted::Resized(expected.clone()),
            "{kind}: must serve the replacement"
        );
    }
}

/// The step a generation is held at, for
/// `a_permit_was_free_while_a_generation_was_held`: `wait_here` says the
/// generation has reached it, then blocks until the test lets it go.
struct HeldStep {
    reached: std::sync::mpsc::Sender<()>,
    release: std::sync::mpsc::Receiver<()>,
}

impl HeldStep {
    fn wait_here(self) {
        let _ = self.reached.send(());
        // An error means the test has let go, which is the release too.
        let _ = self.release.recv();
    }
}

/// Holds every generation permit but one, runs `generate` on another thread,
/// which takes the last one and calls `HeldStep::wait_here` part-way through,
/// and returns whether a probe asking for a permit had one after 300 ms (O129).
///
/// **A generation that holds its permit leaves none free**, so the answer is
/// `false` however slow the machine is; one whose guard was bound to `_` gave
/// its permit back at once, and the probe takes it. The wait for the step ends
/// after five seconds, so a generation that never reaches it fails, not hangs.
fn a_permit_was_free_while_a_generation_was_held(generate: impl FnOnce(HeldStep) + Send) -> bool {
    let (_one_holder, held) = hold_permits(MAX_CONCURRENT_GENERATIONS - 1);
    let (reached, reached_seen) = std::sync::mpsc::channel();
    let (release, released) = std::sync::mpsc::channel();
    let step = HeldStep {
        reached,
        release: released,
    };
    let taken = std::sync::atomic::AtomicBool::new(false);
    let probe_took = &taken;
    let (got_there, early) = std::thread::scope(|scope| {
        scope.spawn(move || generate(step));
        let got_there = reached_seen
            .recv_timeout(std::time::Duration::from_secs(5))
            .is_ok();
        scope.spawn(move || {
            let _permit = GENERATION_LIMIT.acquire_blocking(crate::limit::Priority::Active);
            probe_took.store(true, Ordering::SeqCst);
        });
        std::thread::sleep(std::time::Duration::from_millis(300));
        let early = probe_took.load(Ordering::SeqCst);
        drop(release);
        drop(held);
        (got_there, early)
    });
    assert!(
        got_there,
        "the generation never reached its held step within five seconds"
    );
    early
}

/// Runs `request` on another thread while this thread holds every generation
/// permit, and returns what it served, or `None` if it had not finished
/// within five seconds.
///
/// A request that wrongly waits for a permit blocks past the deadline: a
/// cache hit, or a page that already fits (O111). The permits are released
/// after it, so that test fails instead of hanging.
fn served_while_every_permit_is_held<T: Send>(request: impl FnOnce() -> T + Send) -> Option<T> {
    let (_one_holder, held) = hold_every_permit();
    let (sent, received) = std::sync::mpsc::channel();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            let _ = sent.send(request());
        });
        let served = received
            .recv_timeout(std::time::Duration::from_secs(5))
            .ok();
        drop(held);
        served
    })
}

/// Starts `generate` on another thread while this thread holds every
/// generation permit. Returns whether it had raised its flag after 300 ms,
/// and whether it had once the permits were released and it finished.
///
/// `generate` raises the flag at the step that must wait for a permit. For
/// a cover that is the fetch. For a reading page it is finishing, because a
/// page fetches and reads its header before it takes one (O111).
///
/// A correct generation cannot reach that step while the permits are held,
/// so the first answer is `false` however slow the machine is. Only a
/// generation that skips the permit can make it `true`, and 300 ms is ample
/// for that to show. The permits are released before the thread is joined,
/// so a correct implementation cannot hang this.
fn flagged_while_every_permit_is_held(
    generate: impl FnOnce(std::sync::Arc<std::sync::atomic::AtomicBool>) + Send,
) -> (bool, bool) {
    let flag = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (_one_holder, held) = hold_every_permit();
    let seen = std::sync::Arc::clone(&flag);
    let early = std::thread::scope(|scope| {
        scope.spawn(move || generate(seen));
        std::thread::sleep(std::time::Duration::from_millis(300));
        let early = flag.load(Ordering::SeqCst);
        drop(held);
        early
    });
    (early, flag.load(Ordering::SeqCst))
}

/// A cache hit never waits for a generation permit. `cached`'s doc gives that
/// as the reason it checks markers rather than decoding: the hit runs outside
/// `GENERATION_LIMIT`, so a warm grid stays fully parallel while a cold one
/// queues. This one covers `at_path`, which covers and tiles share.
#[test]
fn a_cached_cover_is_served_while_every_generation_permit_is_held() {
    let dir = tempdir_for_test();
    let warm = cached_or_generated(dir.path(), "abc", || Ok(real_page_bytes())).unwrap();

    let served = served_while_every_permit_is_held(|| {
        cached_or_generated(dir.path(), "abc", || {
            panic!("a cache hit must not regenerate")
        })
        .unwrap()
    });

    assert_eq!(
        served.as_deref(),
        Some(warm.as_slice()),
        "a warm cover must not wait for a generation permit"
    );
}

/// The same, for `cached_or_generated_page`, which has its own copy of the
/// hit.
#[test]
fn a_cached_reading_page_is_served_while_every_generation_permit_is_held() {
    let dir = tempdir_for_test();
    let warm = cached_or_generated_page(dir.path(), "abc", 3, 8, || Ok(real_page_bytes())).unwrap();
    assert!(
        matches!(warm, Fitted::Resized(_)),
        "a 16x16 page resized to 8 is cached"
    );

    let served = served_while_every_permit_is_held(|| {
        cached_or_generated_page(dir.path(), "abc", 3, 8, || -> Result<Vec<u8>, _> {
            panic!("a cache hit must not regenerate")
        })
        .unwrap()
    });

    assert_eq!(
        served,
        Some(warm),
        "a warm reading page must not wait for a generation permit"
    );
}

/// A cold generation waits for a permit, which is the half of
/// `GENERATION_LIMIT` the hit tests above do not reach. The permit is what
/// bounds peak memory, and `MAX_CONCURRENT_GENERATIONS` gives the
/// measurement. This one covers `at_path`.
///
/// It does not pin how many permits there are. That number is a tuning
/// choice with its reason in its own doc comment, and this test holds however
/// many it says.
#[test]
fn a_cold_cover_waits_for_a_generation_permit() {
    let dir = tempdir_for_test();

    let (early, finally) = flagged_while_every_permit_is_held(|fetched| {
        cached_or_generated(dir.path(), "abc", move || {
            fetched.store(true, Ordering::SeqCst);
            Ok(real_page_bytes())
        })
        .unwrap();
    });

    assert!(
        !early,
        "a cold cover must not fetch its page while every permit is held"
    );
    assert!(finally, "and must fetch it once a permit is free");
}

/// The same, for `cached_or_generated_page`, which takes its own permit
/// around the resize.
///
/// **What waits is the resize, not the fetch.** The fetch and the header parse
/// run outside the permit (O111), so a page that fits skips the queue. A page
/// that needs resizing fetches while the permits are held and waits before it
/// decodes, so the flag is raised once the call has returned a resized page.
/// Deleting the permit around the resize makes it finish inside the 300 ms.
#[test]
fn a_cold_reading_page_that_needs_resizing_waits_for_a_generation_permit() {
    let dir = tempdir_for_test();

    let (early, finally) = flagged_while_every_permit_is_held(|resized| {
        let served =
            cached_or_generated_page(dir.path(), "abc", 3, 8, || Ok(real_page_bytes())).unwrap();
        assert!(
            matches!(served, Fitted::Resized(_)),
            "a 16x16 page asked for at 8 is resized"
        );
        resized.store(true, Ordering::SeqCst);
    });

    assert!(
        !early,
        "a reading page must not be resized while every permit is held"
    );
    assert!(finally, "and must be once a permit is free");
}

/// A library cover is a page asked for at `Background`, and it waits for its
/// permit before it fetches, as a tile does: it queues behind reading pages,
/// and a page fetched first would be held in memory through that wait, one
/// per cover in a cold grid.
#[test]
fn a_cold_background_page_waits_for_a_permit_before_it_fetches() {
    let dir = tempdir_for_test();

    let (early, finally) = flagged_while_every_permit_is_held(|fetched| {
        let served = ran(run(super::cached_or_generated_page(
            dir.path(),
            "abc",
            3,
            8,
            None,
            Priority::Background,
            move || {
                fetched.store(true, Ordering::SeqCst);
                Ok(Some(real_page_bytes()))
            },
        )))
        .unwrap()
        .expect("background page");
        assert!(
            matches!(served, Fitted::Resized(_)),
            "a 16x16 page asked for at 8 is resized"
        );
    });

    assert!(
        !early,
        "a background page must not fetch while every permit is held"
    );
    assert!(finally, "and must fetch once a permit is free");
}

/// O111: a page that already fits never waits for a generation permit.
///
/// Learning that it fits takes the fetch and a header parse. Neither decodes
/// anything, so neither needs the permit, which bounds decode memory.
#[test]
fn a_page_that_already_fits_is_served_while_every_generation_permit_is_held() {
    let dir = tempdir_for_test();

    let served = served_while_every_permit_is_held(|| {
        cached_or_generated_page(dir.path(), "abc", 3, 16, || Ok(real_page_bytes())).unwrap()
    });

    assert_eq!(
        served,
        Some(Fitted::Original(real_page_bytes())),
        "a 16x16 page fits a long edge of 16 and must not wait for a permit"
    );
}

/// A page is resized exactly when its long edge exceeds the request.
///
/// The permit sits between `fits_within` and `resize_to_long_edge` (O111).
/// This pins the boundary on both sides, a page equal to the request and one a
/// pixel over, through the halves and through `cached_or_generated_page`, and
/// pins the resized bytes to what `resize_to_long_edge` makes.
#[test]
fn a_page_is_resized_only_when_its_long_edge_exceeds_the_request() {
    let page = real_page_bytes();
    assert!(
        fits_within("boundary", 0, &page, 16).unwrap(),
        "16x16 fits 16"
    );
    assert!(
        !fits_within("boundary", 0, &page, 15).unwrap(),
        "16x16 does not fit 15"
    );
    let resized = resize_to_long_edge(&page, 15).unwrap();
    let decoded = image::load_from_memory(&resized).unwrap();
    assert_eq!(decoded.width().max(decoded.height()), 15);

    let dir = tempdir_for_test();
    assert_eq!(
        cached_or_generated_page(dir.path(), "abc", 3, 16, {
            let page = page.clone();
            move || Ok(page)
        })
        .unwrap(),
        Fitted::Original(page.clone()),
        "a page equal to the request is handed back"
    );
    assert_eq!(
        cached_or_generated_page(dir.path(), "abc", 3, 15, move || Ok(page)).unwrap(),
        Fitted::Resized(resized),
        "a page a pixel over it is resized, to what `resize_to_long_edge` makes"
    );
}

/// A second request for the same reading-sized page reads the cache rather
/// than resizing again. A hit check that turned down every file would make the
/// page cache regenerate on every request.
#[test]
fn a_cached_reading_page_is_not_regenerated() {
    let dir = tempdir_for_test();
    let first =
        cached_or_generated_page(dir.path(), "abc", 3, 8, || Ok(real_page_bytes())).unwrap();
    assert!(
        matches!(first, Fitted::Resized(_)),
        "a 16x16 page resized to 8 is cached"
    );
    let second = cached_or_generated_page(dir.path(), "abc", 3, 8, || -> Result<Vec<u8>, _> {
        panic!("a cache hit must not regenerate")
    })
    .unwrap();
    assert_eq!(second, first);
}

/// O107: a page that already fits is fetched once, handed back as it was
/// fetched, and not cached.
///
/// The page here is not a bare `Vec`, so "as it was fetched" means more than
/// the same bytes: the field beside them has to come back too. That field is
/// what lets `get_page` keep the content type. The route test
/// `a_page_that_already_fits_the_width_is_read_once` counts the reads.
#[test]
fn a_page_that_already_fits_is_fetched_once_and_handed_back() {
    #[derive(Debug, PartialEq)]
    struct Fetched {
        bytes: Vec<u8>,
        content_type: &'static str,
    }
    impl AsRef<[u8]> for Fetched {
        fn as_ref(&self) -> &[u8] {
            &self.bytes
        }
    }

    let dir = tempdir_for_test();
    let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counting = std::sync::Arc::clone(&calls);
    let fitted = cached_or_generated_page(dir.path(), "abc", 3, 16, move || {
        counting.fetch_add(1, Ordering::SeqCst);
        Ok(Fetched {
            bytes: real_page_bytes(),
            content_type: "image/png",
        })
    })
    .unwrap();

    assert_eq!(calls.load(Ordering::SeqCst), 1, "fetched once");
    assert_eq!(
        fitted,
        Fitted::Original(Fetched {
            bytes: real_page_bytes(),
            content_type: "image/png",
        }),
        "a 16x16 page fits a long edge of 16 and comes back as it was fetched"
    );
    assert!(
        !page_cache_path(dir.path(), "abc", 3, 16, None).exists(),
        "and nothing is cached for it"
    );
}

/// O106: a reading page's key changes with each parameter it was rendered
/// under. `page_key_at` takes the version as an argument for `keyed_path`'s
/// reason: a test can vary it without a second copy of `PAGE_FORMAT_VERSION`.
///
/// The key is both the cache file's name and the page's `ETag`, and
/// `routes`' `a_resized_page_tag_is_the_cache_key_it_was_rendered_under`
/// holds the tag to it. A key missing a parameter gives two renderings one
/// file and one tag: without the offset, every page of a member at one width
/// is served whichever page was cached first, and validates the others' tags.
///
/// **Each parameter changes on its own.**
/// `a_reading_page_and_a_tile_never_share_a_cache_path` changes offset and
/// edge together, so it cannot show a key that lacks the offset.
///
/// **The name's shape is pinned too**, because O106 promised it would not
/// change: every page already cached is named `<sha256>-p<offset>-r<edge>v2.jpg`,
/// and a key in any other shape regenerates all of them. Swapping offset and
/// edge is the case that needs it, since the swapped key still tells every
/// page apart. The version is left out of the pin so that a bump still passes.
#[test]
fn changing_any_rendering_parameter_changes_the_page_key() {
    let dir = std::path::Path::new("/cache");
    let current = page_key_at("abc", 3, 800, PAGE_FORMAT_VERSION, None);

    assert_eq!(
        current,
        page_key("abc", 3, 800, None),
        "page_key must use the real constant, not a copy of it"
    );
    assert_eq!(
        page_cache_path(dir, "abc", 3, 800, None),
        dir.join(format!("{current}.jpg")),
        "the cache file is named by the key"
    );
    assert!(
        current.starts_with("abc-p3-r800v"),
        "the name every cached page already has: {current}"
    );
    for (changed, other) in [
        (
            "sha256",
            page_key_at("abd", 3, 800, PAGE_FORMAT_VERSION, None),
        ),
        (
            "offset",
            page_key_at("abc", 4, 800, PAGE_FORMAT_VERSION, None),
        ),
        (
            "long edge",
            page_key_at("abc", 3, 801, PAGE_FORMAT_VERSION, None),
        ),
        (
            "format version",
            page_key_at("abc", 3, 800, PAGE_FORMAT_VERSION + 1, None),
        ),
    ] {
        assert_ne!(current, other, "a changed {changed} must change the key");
    }
}

/// A cover's version changes exactly when the `ETag` of a cover size (the JPEG
/// variant's, which every cover is) would, whatever the size: it is what lets
/// `routes::COVER_CACHE_CONTROL` keep an address for good, so an input the tags
/// have and the version lacks would keep old bytes under an address that no
/// longer names them.
///
/// Every pair of inputs below is compared both ways at every cover size: the
/// two tags differ if and only if the two versions do. Each input changes on
/// its own, for `changing_any_rendering_parameter_changes_the_page_key`'s
/// reason; the three sizes of one page share one version.
///
/// **Hex, `-` and `j` only** over a real digest. `cover_address` encodes it
/// all the same, since an imported sidecar's hash need not be hex.
#[test]
fn a_cover_version_changes_exactly_when_a_cover_tag_does_at_every_size() {
    let sha = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
    let other_sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    let current = cover_version_at(sha, 0, PAGE_FORMAT_VERSION, JXL_JPEG_VERSION, None);
    assert_eq!(
        current,
        cover_version(sha, 0, None),
        "cover_version must use the real constants, not copies of them"
    );
    assert!(
        current
            .chars()
            .all(|c| c.is_ascii_hexdigit() || c == '-' || c == 'j'),
        "hex, `-` and `j` only: {current}"
    );

    // A cover's tag with its versions as arguments, pinned to the one
    // `routes::page_etag` sends at today's versions, so the loop below compares
    // the route's tags and not a copy of them.
    let cover_tag = |sha: &str, offset: u32, edge: u32, format_version: u32, jpeg_version: u32| {
        jxl_variant_at(
            &page_key_at(sha, offset, edge, format_version, None),
            jpeg_version,
        )
    };
    for edge in COVER_LONG_EDGES {
        assert_eq!(
            format!(
                "\"{}\"",
                cover_tag(sha, 0, edge, PAGE_FORMAT_VERSION, JXL_JPEG_VERSION)
            ),
            crate::routes::page_etag(
                sha,
                0,
                Some(edge),
                crate::routes::PageVariant::JxlAsJpeg,
                None
            ),
            "the tag a cover is sent at {edge} px"
        );
    }

    let inputs = [
        ("as it is", sha, 0, PAGE_FORMAT_VERSION, JXL_JPEG_VERSION),
        (
            "sha256",
            other_sha,
            0,
            PAGE_FORMAT_VERSION,
            JXL_JPEG_VERSION,
        ),
        ("offset", sha, 1, PAGE_FORMAT_VERSION, JXL_JPEG_VERSION),
        (
            "format version",
            sha,
            0,
            PAGE_FORMAT_VERSION + 1,
            JXL_JPEG_VERSION,
        ),
        (
            "JPEG version",
            sha,
            0,
            PAGE_FORMAT_VERSION,
            JXL_JPEG_VERSION + 1,
        ),
    ];
    for (a_name, a_sha, a_offset, a_format, a_jpeg) in inputs {
        for (b_name, b_sha, b_offset, b_format, b_jpeg) in inputs {
            let versions_differ = cover_version_at(a_sha, a_offset, a_format, a_jpeg, None)
                != cover_version_at(b_sha, b_offset, b_format, b_jpeg, None);
            for edge in COVER_LONG_EDGES {
                let tags_differ = cover_tag(a_sha, a_offset, edge, a_format, a_jpeg)
                    != cover_tag(b_sha, b_offset, edge, b_format, b_jpeg);
                assert_eq!(
                    versions_differ, tags_differ,
                    "{a_name} against {b_name} at {edge} px: the tags differ \
                     {tags_differ}, the versions differ {versions_differ}"
                );
            }
        }
    }
}

/// Two different outputs must never share one path. `page_cache_path` and
/// `thumb_cache_path` can be asked for the same sha, offset and long edge —
/// a tile cropped to a strip, and the whole page — and a content-addressed
/// cache that returned one for the other would show a reader a crop where a
/// page belongs.
///
/// The `r` in the name is what keeps them apart, and a `page_cache_path` that
/// returned `Default::default()` — the empty path, shared by every page of
/// every work — would fail this.
#[test]
fn a_reading_page_and_a_tile_never_share_a_cache_path() {
    let dir = std::path::Path::new("/cache");
    // At the tile's own long edge, so the two differ by the `r` in the
    // name rather than by the size — which is the case the doc calls out.
    let page = page_cache_path(dir, "abc", 3, THUMB_LONG_EDGE, None);
    let tile = thumb_cache_path(dir, "abc", 3, THUMB_LONG_EDGE, None);

    assert_ne!(page, tile, "same inputs, two different outputs");
    assert!(page.starts_with(dir), "under the cache directory");
    assert!(
        page.to_string_lossy().contains("abc"),
        "content-addressed: {page:?}"
    );
    assert_ne!(
        page,
        page_cache_path(dir, "abc", 4, 1600, None),
        "a different offset is a different page"
    );
    assert_ne!(
        page,
        page_cache_path(dir, "abc", 3, 800, None),
        "and a different size is a different rendering"
    );
}

/// O134: the long edge a tile is generated at and the path it is cached under
/// come from one argument. A second size is a second file, and the first is
/// left exactly as it was — which is what lets a library that has been read
/// keep every tile it has already made.
///
/// The page is above the larger rung, since a page within one is not enlarged
/// to it (O147).
#[test]
fn a_tile_is_cached_and_generated_at_the_long_edge_it_was_asked_for() {
    let dir = tempdir_for_test();
    let page = || Ok(page_of(900, 1400, image::ImageFormat::Png));

    let small = cached_or_generated_thumb(dir.path(), "abc", 7, THUMB_LONG_EDGE, page).unwrap();
    let large = cached_or_generated_thumb(dir.path(), "abc", 7, 480, page).unwrap();

    assert_eq!(long_edge_of(&small), THUMB_LONG_EDGE, "the 160 px tile");
    assert_eq!(long_edge_of(&large), 480, "the 480 px tile");
    assert!(
        thumb_cache_path(dir.path(), "abc", 7, THUMB_LONG_EDGE, None).exists(),
        "the 160 px file is still there"
    );
    assert!(
        thumb_cache_path(dir.path(), "abc", 7, 480, None).exists(),
        "and the 480 px file is beside it"
    );
    assert_ne!(
        std::fs::read(thumb_cache_path(
            dir.path(),
            "abc",
            7,
            THUMB_LONG_EDGE,
            None
        ))
        .unwrap(),
        std::fs::read(thumb_cache_path(dir.path(), "abc", 7, 480, None)).unwrap(),
        "two sizes are two images, not one file written twice"
    );
}

/// The long edge of an encoded image, for the test above.
fn long_edge_of(bytes: &[u8]) -> u32 {
    let image = image::load_from_memory(bytes).expect("a decodable image");
    image.width().max(image.height())
}

/// `TILE_LONG_EDGES` is pinned to a literal here, deliberately, rather than
/// being read through the constant (O134).
///
/// Every other test that touches `TILE_LONG_EDGES` — `routes/tests.rs`'s
/// `the_tile_route_sizes_any_page_to_a_tile_rung` and
/// `a_download_only_account_gets_the_unsized_tile_whatever_rung_it_asks_for` —
/// gets its edges by `for edge in crate::cover::TILE_LONG_EDGES`, so each one
/// tests whatever the constant currently says rather than what it must say.
/// None of them can see its *values* change.
///
/// `web/src/tileSize.ts`'s `TILE_LADDER` is documented to hold the same three
/// numbers, and `web/tests/tileSize.test.ts` pins its half the same way this
/// test pins this side. Without this test the two could drift and every test
/// on both sides would stay green: a rung present on one side only is not
/// rejected — `routes.rs::get_thumb`'s `tile_edge` falls back to the 160 px
/// tile for a `w` it does not recognise, the same fallback `cover_edge`
/// already makes — so a screen asking for a rung this server dropped, or
/// offering one the server never made, is served a soft image instead of the
/// sharp one it asked for, and nothing goes red.
#[test]
fn tile_long_edges_is_pinned_to_its_literal() {
    assert_eq!(
        TILE_LONG_EDGES,
        [160, 320, 480],
        "web/src/tileSize.ts's TILE_LADDER must hold the same three; a rung \
         missing from either side is answered with the 160 px tile instead of \
         failing loudly"
    );
}

/// Whether `bytes` are a whole JPEG, its start and end markers, and if so
/// the size it decodes to.
fn whole_jpeg_size(bytes: &[u8]) -> Option<(u32, u32)> {
    if !(bytes.starts_with(b"\xff\xd8\xff") && bytes.ends_with(b"\xff\xd9")) {
        return None;
    }
    let image = image::load_from_memory_with_format(bytes, image::ImageFormat::Jpeg).ok()?;
    Some((image.width(), image.height()))
}

/// Made once: the second call is a hit, so it answers whatever page it is
/// handed.
#[test]
fn a_jpeg_xl_page_is_made_into_a_jpeg_once_and_cached() {
    crate::jxl::register();
    let page = jxl_fixture("lossy.jxl");
    assert_eq!(
        crate::jxl::rebuilt_jpeg(page),
        None,
        "the fixture: lossy.jxl has no JPEG to rebuild, so its JPEG is encoded"
    );
    let dir = tempdir_for_test();

    let made =
        cached_or_generated_jxl_jpeg(dir.path(), "abc", 3, page).expect("lossy.jxl makes a JPEG");

    assert_eq!(
        whole_jpeg_size(&made),
        Some((96, 128)),
        "a whole JPEG of the page"
    );
    let written = std::fs::read(jxl_jpeg_cache_path(dir.path(), "abc", 3)).ok();
    assert!(
        written.as_ref() == Some(&made),
        "written at its cache path: {:?} bytes there, {} made",
        written.map(|bytes| bytes.len()),
        made.len()
    );
    let again = cached_or_generated_jxl_jpeg(dir.path(), "abc", 3, b"not a page");
    assert!(
        again.as_ref() == Ok(&made),
        "a second call is a hit, whatever page it is handed: {:?}",
        again.map(|bytes| bytes.len())
    );
}

/// A page cjxl made from a JPEG, keeping the data to rebuild it, is that
/// JPEG's own bytes, with no second generation of loss.
#[test]
fn a_recompressed_jpeg_page_is_its_original_jpeg() {
    crate::jxl::register();
    let page = jxl_fixture("recompressed.jxl");
    let original = jxl_fixture("recompressed.jpg");
    assert!(
        page.starts_with(crate::source::JXL_CONTAINER),
        "the fixture: recompressed.jxl is a container, which can carry a JPEG's reconstruction data"
    );
    assert_eq!(
        whole_jpeg_size(original),
        Some((96, 128)),
        "the fixture: recompressed.jpg is the whole page"
    );
    let dir = tempdir_for_test();

    let made = cached_or_generated_jxl_jpeg(dir.path(), "abc", 0, page);
    assert!(
        made.as_deref() == Ok(original),
        "recompressed.jpg's own {} bytes: {:?}",
        original.len(),
        made.map(|bytes| bytes.len())
    );
}

/// A page made from a JPEG with bytes after its end marker is encoded as any
/// other is, so its file is one `cached` takes back: the rebuild would end on
/// those bytes and be made again on every request.
#[test]
fn a_rebuild_with_bytes_after_its_end_marker_is_encoded_and_kept() {
    crate::jxl::register();
    let page = jxl_fixture("trailing.jxl");
    let original = jxl_fixture("trailing.jpg");
    let rebuilt = crate::jxl::rebuilt_jpeg(page);
    assert!(
        rebuilt.as_deref() == Some(original) && !original.ends_with(b"\xff\xd9"),
        "the fixture: trailing.jxl rebuilds trailing.jpg, bytes after its end marker and all: \
         {:?} bytes rebuilt, {} in trailing.jpg",
        rebuilt.map(|bytes| bytes.len()),
        original.len()
    );
    let dir = tempdir_for_test();

    let made = cached_or_generated_jxl_jpeg(dir.path(), "abc", 0, page)
        .expect("trailing.jxl makes a JPEG");

    assert_eq!(
        whole_jpeg_size(&made),
        Some((96, 128)),
        "a whole JPEG, ending on its end marker"
    );
    let again = cached_or_generated_jxl_jpeg(dir.path(), "abc", 0, b"not a page");
    assert!(
        again.as_ref() == Ok(&made),
        "a second call is a hit, whatever page it is handed: {:?}",
        again.map(|bytes| bytes.len())
    );
}

/// O105 and Review Focus 3, for the JPEG of a JPEG XL page: a JPEG cut short
/// at its cache path is a miss, made again and replaced, never served.
#[test]
fn a_cut_short_jpeg_in_the_cache_is_made_again() {
    crate::jxl::register();
    let page = jxl_fixture("lossy.jxl");
    let elsewhere = tempdir_for_test();
    let whole = cached_or_generated_jxl_jpeg(elsewhere.path(), "abc", 3, page)
        .expect("lossy.jxl makes a JPEG");
    let half = &whole[..whole.len() / 2];
    assert!(
        half.starts_with(b"\xff\xd8\xff") && !half.ends_with(b"\xff\xd9"),
        "the fixture: the first half of a JPEG, its start marker without its end"
    );
    let dir = tempdir_for_test();
    let path = jxl_jpeg_cache_path(dir.path(), "abc", 3);
    std::fs::write(&path, half).unwrap();

    let served =
        cached_or_generated_jxl_jpeg(dir.path(), "abc", 3, page).expect("lossy.jxl makes a JPEG");

    assert_eq!(
        whole_jpeg_size(&served),
        Some((96, 128)),
        "a whole JPEG, made again"
    );
    let written = std::fs::read(&path).ok();
    assert!(
        written.as_ref() == Some(&served),
        "the cut-short file is replaced: {:?} bytes there, {} served",
        written.map(|bytes| bytes.len()),
        served.len()
    );
}

/// The top left of the 8x8 block sampled in `alpha.jxl`'s transparent quarter
/// (0..48, 0..64), at least 8 px inside it, so a JPEG's ringing at the
/// quarter's edge is not what is measured.
const TRANSPARENT_SAMPLE: (u32, u32) = (16, 24);

/// The top left of the 8x8 block sampled in `alpha.jxl`'s opaque ground, for
/// `TRANSPARENT_SAMPLE`'s reason at least 8 px from the quarter, the image's
/// edge and any ink.
const OPAQUE_SAMPLE: (u32, u32) = (8, 76);

/// The mean of each channel over the 8x8 block whose top left is `at`.
fn block_mean(image: &image::RgbaImage, at: (u32, u32)) -> [u32; 4] {
    let mut sums = [0; 4];
    for y in at.1..at.1 + 8 {
        for x in at.0..at.0 + 8 {
            for (sum, value) in sums.iter_mut().zip(image.get_pixel(x, y).0) {
                *sum += u32::from(value);
            }
        }
    }
    sums.map(|sum| sum / 64)
}

/// Review Focus 1: a JPEG has no alpha, so a transparent ground is laid on
/// white, as a page's paper is, and not dropped to the black its pixels hold.
#[test]
fn a_transparent_ground_becomes_white() {
    crate::jxl::register();
    let reference =
        image::load_from_memory_with_format(jxl_fixture("alpha.djxl.png"), image::ImageFormat::Png)
            .expect("alpha.djxl.png decodes")
            .into_rgba8();
    assert!(
        (0..64).all(|y| (0..48).all(|x| reference.get_pixel(x, y).0 == [0, 0, 0, 0])),
        "the fixture: alpha.djxl.png's top-left quarter is black at alpha 0"
    );
    assert!(
        (OPAQUE_SAMPLE.1..OPAQUE_SAMPLE.1 + 8).all(|y| (OPAQUE_SAMPLE.0..OPAQUE_SAMPLE.0 + 8)
            .all(|x| reference.get_pixel(x, y).0[3] == u8::MAX)),
        "the fixture: the opaque sample is opaque throughout"
    );
    let expected = block_mean(&reference, OPAQUE_SAMPLE);
    let dir = tempdir_for_test();

    let made = cached_or_generated_jxl_jpeg(dir.path(), "abc", 0, jxl_fixture("alpha.jxl"))
        .expect("alpha.jxl makes a JPEG");
    let made = image::load_from_memory_with_format(&made, image::ImageFormat::Jpeg)
        .expect("a JPEG")
        .into_rgba8();

    let ground = block_mean(&made, TRANSPARENT_SAMPLE);
    assert!(
        ground[..3].iter().all(|&channel| channel >= 250),
        "the transparent ground is white: {ground:?}"
    );
    let opaque = block_mean(&made, OPAQUE_SAMPLE);
    assert!(
        opaque[..3]
            .iter()
            .zip(&expected[..3])
            .all(|(made, expected)| made.abs_diff(*expected) <= 12),
        "the opaque page is as it was: {opaque:?} against {expected:?}"
    );
}

/// This JPEG is the page a reader looks at, so it is encoded above the quality
/// covers and tiles are; on the same pixels, a longer file is the sign of it.
#[test]
fn the_jpeg_of_a_jpeg_xl_page_is_encoded_above_the_cover_quality() {
    crate::jxl::register();
    let page = jxl_fixture("lossless.jxl");
    assert_eq!(
        crate::jxl::rebuilt_jpeg(page),
        None,
        "the fixture: lossless.jxl has no JPEG to rebuild, so its JPEG is encoded"
    );
    let (decoded, _) = decode_limited(page, "test").expect("lossless.jxl decodes");
    assert!(
        !decoded.color().has_alpha(),
        "the fixture: lossless.jxl has no alpha, so both encode the same pixels"
    );
    let at_cover_quality = encode_jpeg(decoded, None, "test").expect("encodes").len();
    let dir = tempdir_for_test();

    let made = cached_or_generated_jxl_jpeg(dir.path(), "abc", 0, page)
        .expect("lossless.jxl makes a JPEG");

    assert!(
        made.len() > at_cover_quality,
        "{} bytes against the cover quality's {at_cover_quality}",
        made.len()
    );
}

/// A cut-short JPEG XL page makes no JPEG and leaves no file: neither the
/// rebuild nor the decode may take the part that arrived as the page. Cut one
/// byte past its header, at each eighth and one byte short of the whole.
#[test]
fn a_cut_short_jpeg_xl_page_makes_no_jpeg_and_leaves_no_file() {
    crate::jxl::register();
    let page = jxl_fixture("recompressed.jxl");
    assert!(
        crate::jxl::rebuilt_jpeg(page).is_some(),
        "the fixture: the whole page rebuilds its JPEG, so a cut copy meets the rebuild first"
    );
    let header = (1..page.len())
        .find(|&length| {
            image::ImageReader::new(std::io::Cursor::new(&page[..length]))
                .with_guessed_format()
                .expect("guessing reads from memory")
                .into_dimensions()
                .is_ok()
        })
        .expect("a header that ends before the file does");
    let mut lengths: Vec<usize> = [header + 1, page.len() - 1]
        .into_iter()
        .chain((1..8).map(|eighths| page.len() * eighths / 8))
        .collect();
    lengths.sort_unstable();
    lengths.dedup();

    for length in lengths {
        let dir = tempdir_for_test();
        let made = cached_or_generated_jxl_jpeg(dir.path(), "abc", 0, &page[..length]);
        assert!(
            made.is_err(),
            "cut to {length} of {} bytes: made {} bytes",
            page.len(),
            made.as_ref().map_or(0, Vec::len)
        );
        assert!(
            !jxl_jpeg_cache_path(dir.path(), "abc", 0).exists(),
            "cut to {length} of {} bytes: a file is left",
            page.len()
        );
    }
}

/// The name of the JPEG of a JPEG XL page, which is both its cache file's stem
/// and its full-size tag (O106), in the shape every such file is cached under.
#[test]
fn the_jpeg_cache_name_is_the_page_tag() {
    let sha = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
    let key = jxl_jpeg_key(sha, 3);

    assert_eq!(
        key,
        format!("{sha}-p3-j1"),
        "the name every such file is cached under (O106)"
    );
    assert_eq!(
        jxl_jpeg_cache_path(Path::new("/cache"), sha, 3)
            .file_name()
            .and_then(std::ffi::OsStr::to_str),
        Some(format!("{key}.jpg").as_str()),
        "the cache file is named by the key"
    );
}

/// A cover is always the JPEG variant, so its version names the JPEG version
/// too: a bump left out would keep old bytes under an address kept for good.
#[test]
fn a_cover_version_names_the_jpeg_xl_rendering() {
    let sha = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";

    assert_ne!(
        cover_version_at(sha, 0, 2, 1, None),
        cover_version_at(sha, 0, 2, 2, None),
        "a changed JPEG version changes the cover version"
    );
    assert_eq!(
        cover_version(sha, 0, None),
        cover_version_at(sha, 0, PAGE_FORMAT_VERSION, JXL_JPEG_VERSION, None),
        "cover_version must use the real constants, not copies of them"
    );
}

/// A pixel part transparent is blended with white by its alpha, as a page's
/// paper would show through it, not dropped to its colour or to white: alpha
/// 128 over black is mid grey.
#[test]
fn a_part_transparent_pixel_is_blended_onto_white() {
    let pixels: [[u8; 4]; 5] = [
        [0, 0, 0, 128],
        [200, 50, 0, 64],
        [10, 100, 200, 192],
        [10, 100, 200, 255],
        [10, 100, 200, 0],
    ];
    assert!(
        pixels
            .iter()
            .filter(|[.., alpha]| (1..255).contains(alpha))
            .count()
            == 3,
        "the fixture: three of the pixels are part transparent"
    );
    let image = image::RgbaImage::from_fn(5, 1, |x, _| {
        image::Rgba(pixels[usize::try_from(x).unwrap()])
    });

    let flat = onto_white(image::DynamicImage::ImageRgba8(image));

    for (x, [red, green, blue, alpha]) in (0..).zip(pixels) {
        let alpha = f64::from(alpha) / 255.0;
        for (index, value) in [red, green, blue].into_iter().enumerate() {
            let expected = f64::from(value) * alpha + 255.0 * (1.0 - alpha);
            let made = flat.get_pixel(x, 0).0[index];
            assert!(
                (f64::from(made) - expected).abs() <= 1.0,
                "pixel {x}, channel {index}: {made}, expected {expected:.1}"
            );
        }
    }
}

/// A JPEG `width` by `height` that ends at its EOI, for the O147 tests below.
/// It asserts both, since the encoder decides them.
fn whole_jpeg_of(width: u32, height: u32) -> Vec<u8> {
    let jpeg = page_of(width, height, image::ImageFormat::Jpeg);
    assert!(whole_jpeg(&jpeg), "premise: the fixture is a whole JPEG");
    let decoded = image::load_from_memory(&jpeg).unwrap();
    assert_eq!(
        decoded.width(),
        width,
        "premise: the fixture is {width} wide"
    );
    assert_eq!(decoded.height(), height, "premise: and {height} high");
    jpeg
}

/// O147: a whole JPEG within the long edge comes back as its own bytes, at a
/// tile rung, at an edge equal to its own and as a cover, and is resized only
/// above it, whether its long edge is its height or its width.
///
/// A byte comparison rather than a size, as the row asks: a re-encode at the
/// page's own size passes a size check and still costs the page a generation
/// of loss.
#[test]
fn a_whole_jpeg_within_the_long_edge_is_handed_back_as_it_is() {
    let jpeg = whole_jpeg_of(12, 20);

    assert_the_page(
        &thumbnail_at(&jpeg, 480).unwrap(),
        &jpeg,
        "a page under the 480 rung",
    );
    assert_the_page(
        &thumbnail_at(&jpeg, 20).unwrap(),
        &jpeg,
        "a page whose long edge equals the request",
    );
    assert_the_page(
        &thumbnail(&jpeg).unwrap(),
        &jpeg,
        "a page under a cover's long edge",
    );

    let shrunk = thumbnail_at(&jpeg, 19).unwrap();
    assert!(shrunk != jpeg, "a page a pixel over the request is resized");
    assert_eq!(long_edge_of(&shrunk), 19, "to the request");

    // A request between a landscape page's height and its width is over its
    // long edge, which a rule reading the height alone would not see.
    let wide = whole_jpeg_of(20, 12);
    assert_the_page(
        &thumbnail_at(&wide, 20).unwrap(),
        &wide,
        "a landscape page whose width equals the request",
    );
    let narrowed = thumbnail_at(&wide, 19).unwrap();
    assert!(
        narrowed != wide,
        "a landscape page a pixel wider than the request is resized"
    );
    assert_eq!(long_edge_of(&narrowed), 19, "to the request");
}

/// How a viewer that honours EXIF draws `jpeg`, and whether it carries EXIF.
fn exif_of(jpeg: &[u8]) -> (image::metadata::Orientation, bool) {
    let mut decoder = image::codecs::jpeg::JpegDecoder::new(std::io::Cursor::new(jpeg)).unwrap();
    let carries_exif = image::ImageDecoder::exif_metadata(&mut decoder)
        .unwrap()
        .is_some();
    let drawn = image::ImageDecoder::orientation(&mut decoder).unwrap();
    (drawn, carries_exif)
}

/// O147 and O679: a whole JPEG within the long edge comes back as its own
/// bytes only when a viewer draws it as stored, its EXIF orientation 1 or
/// absent. One that orientation 6 turns is turned as a viewer turns it, at its
/// own size and shrunk, with no EXIF left to turn it a second time.
#[test]
fn a_whole_jpeg_is_handed_back_as_it_is_only_when_drawn_as_stored() {
    use image::metadata::Orientation;
    let untagged = marked_jpeg(96, 160);
    let upright = with_exif_orientation(&untagged, 1);
    let turned = with_exif_orientation(&untagged, 6);
    assert_eq!(
        exif_of(&untagged),
        (Orientation::NoTransforms, false),
        "premise: the untagged page carries no EXIF"
    );
    assert_eq!(
        exif_of(&upright),
        (Orientation::NoTransforms, true),
        "premise: orientation 1 is EXIF that draws the page as stored"
    );
    assert_eq!(
        exif_of(&turned),
        (Orientation::Rotate90, true),
        "premise: orientation 6 turns the page"
    );
    assert!(
        whole_jpeg(&untagged) && whole_jpeg(&upright) && whole_jpeg(&turned),
        "premise: all three pages are whole JPEGs"
    );
    assert_eq!(
        marks_of(&untagged),
        [Mark::Red, Mark::Green, Mark::Blue, Mark::White],
        "premise: the page's quarters as stored"
    );

    for (kind, page) in [("no tag", &untagged), ("orientation 1", &upright)] {
        assert_the_page(
            &thumbnail_at(page, 480).unwrap(),
            page,
            &format!("{kind}: a page under the 480 rung"),
        );
        assert_the_page(
            &thumbnail(page).unwrap(),
            page,
            &format!("{kind}: a page under a cover's long edge"),
        );
    }

    for (what, served, size) in [
        (
            "the 480 rung",
            thumbnail_at(&turned, 480).unwrap(),
            (160, 96),
        ),
        (
            "its own long edge",
            thumbnail_at(&turned, 160).unwrap(),
            (160, 96),
        ),
        ("a cover", thumbnail(&turned).unwrap(), (160, 96)),
        (
            "a tile shrunk to 80",
            thumbnail_at(&turned, 80).unwrap(),
            (80, 48),
        ),
    ] {
        assert!(
            served != turned,
            "orientation 6 at {what}: not the page's own bytes, which a viewer turns"
        );
        assert!(whole_jpeg(&served), "orientation 6 at {what}: a whole JPEG");
        assert_eq!(
            exif_of(&served),
            (Orientation::NoTransforms, false),
            "orientation 6 at {what}: no EXIF to turn it again"
        );
        let decoded = image::load_from_memory(&served).unwrap();
        assert_eq!(
            (decoded.width(), decoded.height()),
            size,
            "orientation 6 at {what}: the page's size, turned"
        );
        assert_eq!(
            marks_of(&served),
            drawn_marks(6),
            "orientation 6 at {what}: the corners where a viewer draws them"
        );
    }
}

/// O679: each EXIF orientation is applied once, to a tile that fits and to
/// one that is shrunk: a mirror (2 and 4) keeps the page's size, a quarter
/// turn (5 to 8) swaps it, and the corners land where a viewer draws them.
#[test]
fn every_exif_orientation_is_drawn_as_a_viewer_draws_it() {
    use image::metadata::Orientation;
    let page = marked_jpeg(96, 160);
    for orientation in 1..=8 {
        let tagged = with_exif_orientation(&page, orientation);
        for (long_edge, stored) in [(480, (96, 160)), (80, (48, 80))] {
            let served = thumbnail_at(&tagged, long_edge).unwrap();
            let what = format!("orientation {orientation} at {long_edge}");
            let decoded = image::load_from_memory(&served).unwrap();
            let size = if orientation >= 5 {
                (stored.1, stored.0)
            } else {
                stored
            };
            assert_eq!((decoded.width(), decoded.height()), size, "{what}: size");
            assert_eq!(marks_of(&served), drawn_marks(orientation), "{what}");
            assert_eq!(
                exif_of(&served).0,
                Orientation::NoTransforms,
                "{what}: drawn as it is stored"
            );
        }
    }
}

/// O679: a reading page resized to a long edge is drawn as a viewer draws the
/// page, mirrored or turned, with no EXIF; one that fits is still the page's
/// own bytes, its EXIF with them, for the viewer to apply.
#[test]
fn a_resized_reading_page_is_drawn_as_a_viewer_draws_the_page() {
    use image::metadata::Orientation;
    let dir = tempdir_for_test();
    for (orientation, size) in [(2, (48, 80)), (6, (80, 48))] {
        let page = with_exif_orientation(&marked_jpeg(96, 160), orientation);
        let sha = format!("o{orientation}");
        let Fitted::Resized(resized) = cached_or_generated_page(dir.path(), &sha, 0, 80, {
            let page = page.clone();
            move || Ok(page)
        })
        .unwrap() else {
            panic!("orientation {orientation}: a page over 80 is resized");
        };
        let decoded = image::load_from_memory(&resized).unwrap();
        assert_eq!(
            (decoded.width(), decoded.height()),
            size,
            "orientation {orientation}: resized"
        );
        assert_eq!(
            marks_of(&resized),
            drawn_marks(orientation),
            "orientation {orientation}: resized"
        );
        assert_eq!(
            exif_of(&resized),
            (Orientation::NoTransforms, false),
            "orientation {orientation}: resized, no EXIF"
        );
        assert_eq!(
            cached_or_generated_page(dir.path(), &sha, 0, 160, {
                let page = page.clone();
                move || Ok(page)
            })
            .unwrap(),
            Fitted::Original(page.clone()),
            "orientation {orientation}: a page that fits is its own bytes"
        );
    }
}

/// O679: EXIF that cannot be read without guessing turns nothing and refuses
/// nothing. An orientation outside 1 to 8 or a TIFF that does not parse reads
/// as stored; two EXIF segments are applied in neither order, since viewers
/// differ over which they follow.
#[test]
fn exif_that_cannot_be_read_turns_nothing_and_refuses_nothing() {
    use image::metadata::Orientation;
    let page = marked_jpeg(96, 160);
    let mut garbled = page[..2].to_vec();
    garbled.extend_from_slice(b"\xff\xe1\x00\x0eExif\0\0XXXXXX");
    garbled.extend_from_slice(&page[2..]);
    let six_then_one = with_exif_orientation(&with_exif_orientation(&page, 1), 6);
    let one_then_six = with_exif_orientation(&with_exif_orientation(&page, 6), 1);
    assert_eq!(
        exif_of(&one_then_six).0,
        Orientation::Rotate90,
        "premise: `image` follows the last segment, which turns the page"
    );
    let dir = tempdir_for_test();
    for (kind, tagged) in [
        ("orientation 0", with_exif_orientation(&page, 0)),
        ("orientation 9", with_exif_orientation(&page, 9)),
        ("a TIFF that does not parse", garbled),
        ("6, then 1", six_then_one),
        ("1, then 6", one_then_six),
    ] {
        for (long_edge, size) in [(480, (96, 160)), (80, (48, 80))] {
            let served = thumbnail_at(&tagged, long_edge)
                .unwrap_or_else(|e| panic!("{kind} at {long_edge}: {e}"));
            let decoded = image::load_from_memory(&served).unwrap();
            assert_eq!(
                (decoded.width(), decoded.height()),
                size,
                "{kind} at {long_edge}"
            );
            assert_eq!(marks_of(&served), drawn_marks(1), "{kind} at {long_edge}");
        }
        let Fitted::Resized(resized) = cached_or_generated_page(dir.path(), kind, 0, 80, {
            let tagged = tagged.clone();
            move || Ok(tagged)
        })
        .unwrap_or_else(|e| panic!("{kind}, a reading page: {e}")) else {
            panic!("{kind}: a page over 80 is resized");
        };
        assert_eq!(marks_of(&resized), drawn_marks(1), "{kind}, a reading page");
    }
}

/// O679: only the EXIF segments in a JPEG's headers decide how it is turned.
/// An image appended after the EOI, as a multi-picture file carries one, with
/// an EXIF segment of its own, leaves the first image's orientation applied;
/// a file holding one is still never handed back whole.
#[test]
fn only_exif_in_the_headers_decides_the_orientation() {
    let appended = with_exif_orientation(&whole_jpeg_of(12, 20), 1);
    for orientation in [6, 1] {
        let mut file = with_exif_orientation(&marked_jpeg(96, 160), orientation);
        file.extend_from_slice(&appended);
        assert!(whole_jpeg(&file), "premise: it ends at the appended EOI");
        assert_eq!(
            header_exif_segments(&file),
            Some(1),
            "premise: one EXIF segment before the first scan"
        );
        for (long_edge, stored) in [(480, (96, 160)), (80, (48, 80))] {
            let what = format!("orientation {orientation} at {long_edge}");
            let served = thumbnail_at(&file, long_edge).unwrap();
            assert!(served != file, "{what}: not the file's own bytes");
            let decoded = image::load_from_memory(&served).unwrap();
            let size = if orientation == 6 {
                (stored.1, stored.0)
            } else {
                stored
            };
            assert_eq!((decoded.width(), decoded.height()), size, "{what}");
            assert_eq!(marks_of(&served), drawn_marks(orientation), "{what}");
        }
    }
}

/// O679: stray bytes between a JPEG's header segments, a stuffed 0xFF 0x00
/// and 0xFF fill bytes among them, which a decoder skips on its way to the
/// next marker, do not hide the page's orientation: a tile that fits, a
/// shrunk one and a resized reading page are drawn turned, as a viewer draws
/// the page. Stray bytes that run to the end of the file end the walk with
/// nothing counted.
#[test]
fn a_jpeg_with_stray_bytes_between_its_header_segments_is_drawn_by_its_orientation() {
    use image::metadata::Orientation;
    let tagged = with_exif_orientation(&marked_jpeg(96, 160), 6);
    let dir = tempdir_for_test();
    for (stray, what) in [
        (&[0, 0][..], "0x00 0x00"),
        (&[0xff, 0][..], "a stuffed 0xFF 0x00"),
        (&[0xff, 0xff, 0xff][..], "0xFF fill bytes"),
    ] {
        // After the SOI and the EXIF segment, before the encoder's own segments.
        let mut page = tagged[..38].to_vec();
        page.extend_from_slice(stray);
        page.extend_from_slice(&tagged[38..]);
        assert_eq!(
            exif_of(&page).0,
            Orientation::Rotate90,
            "premise: the decoder skips {what} and reads orientation 6"
        );

        for (long_edge, size) in [(480, (160, 96)), (80, (80, 48))] {
            let served = thumbnail_at(&page, long_edge).unwrap();
            let decoded = image::load_from_memory(&served).unwrap();
            assert_eq!(
                (decoded.width(), decoded.height()),
                size,
                "{what}: a tile at {long_edge}: the page's size, turned"
            );
            assert_eq!(
                marks_of(&served),
                drawn_marks(6),
                "{what}: a tile at {long_edge}"
            );
        }
        let Fitted::Resized(resized) = cached_or_generated_page(dir.path(), what, 0, 80, {
            let page = page.clone();
            move || Ok(page)
        })
        .unwrap() else {
            panic!("{what}: a page over 80 is resized");
        };
        assert_eq!(
            marks_of(&resized),
            drawn_marks(6),
            "{what}: a resized reading page"
        );
    }

    let mut unended = tagged[..38].to_vec();
    unended.extend_from_slice(&[0, 0, 0]);
    assert_eq!(
        header_exif_segments(&unended),
        None,
        "stray bytes to the end of the file: no marker to walk to"
    );
}

/// O679: a cover, a tile or a reading page cached under the format version it
/// was made at before orientation was applied (1 for covers and tiles, 2 for
/// reading pages) is never served again: the turned page is made afresh. A
/// library cover's address, which a browser keeps for good, changes too.
#[test]
fn a_rendering_cached_before_orientation_was_applied_is_not_served() {
    let dir = tempdir_for_test();
    let (dir, sha) = (dir.path(), "turned");
    let unturned = marked_jpeg(48, 80);
    std::fs::create_dir_all(dir).unwrap();
    for old in [
        keyed_path(dir, sha, LONG_EDGE, 1, None),
        thumb_keyed_path(dir, sha, 0, 80, 1, None),
        dir.join(format!("{}.jpg", page_key_at(sha, 0, 80, 2, None))),
    ] {
        std::fs::write(old, &unturned).unwrap();
    }
    let page = with_exif_orientation(&marked_jpeg(96, 160), 6);

    let cover = cached_or_generated(dir, sha, {
        let page = page.clone();
        move || Ok(page)
    })
    .unwrap();
    assert_eq!(marks_of(&cover), drawn_marks(6), "the cover");
    let tile = cached_or_generated_thumb(dir, sha, 0, 80, {
        let page = page.clone();
        move || Ok(page)
    })
    .unwrap();
    assert_eq!(marks_of(&tile), drawn_marks(6), "the tile");
    let Fitted::Resized(reading) = cached_or_generated_page(dir, sha, 0, 80, {
        let page = page.clone();
        move || Ok(page)
    })
    .unwrap() else {
        panic!("a page over 80 is resized");
    };
    assert_eq!(marks_of(&reading), drawn_marks(6), "the reading page");
    assert_ne!(
        cover_version(sha, 0, None),
        cover_version_at(sha, 0, 2, JXL_JPEG_VERSION, None),
        "a library cover's address"
    );
}

/// O147: a whole JPEG carrying more than one EXIF segment is a JPEG at its
/// own size whatever each segment says, since viewers differ over which one
/// they follow. One EXIF segment beside an XMP one, which is APP1 too, is
/// still its own bytes.
#[test]
fn a_jpeg_with_two_exif_segments_is_not_handed_back_as_it_is() {
    use image::metadata::Orientation;
    let upright = with_exif_orientation(&whole_jpeg_of(12, 20), 1);
    let turned_first = with_exif_orientation(&upright, 6);
    assert_eq!(
        Orientation::from_exif_chunk(&turned_first[12..]),
        Some(Orientation::Rotate90),
        "premise: the first EXIF segment, which Chromium follows, turns the page"
    );
    assert_eq!(
        exif_of(&turned_first),
        (Orientation::NoTransforms, true),
        "premise: `image` follows the last, which does not"
    );

    for (what, served) in [
        ("the 480 rung", thumbnail_at(&turned_first, 480).unwrap()),
        ("a cover", thumbnail(&turned_first).unwrap()),
    ] {
        assert!(
            served != turned_first,
            "two EXIF segments at {what}: not the page's own bytes"
        );
        assert!(
            whole_jpeg(&served),
            "two EXIF segments at {what}: a whole JPEG"
        );
        assert_eq!(
            exif_of(&served),
            (Orientation::NoTransforms, false),
            "two EXIF segments at {what}: no EXIF for a viewer to follow"
        );
        let decoded = image::load_from_memory(&served).unwrap();
        assert_eq!(
            (decoded.width(), decoded.height()),
            (12, 20),
            "two EXIF segments at {what}: at the page's own size"
        );
    }

    let xmp = b"http://ns.adobe.com/xap/1.0/\0<x:xmpmeta xmlns:x='adobe:ns:meta/'/>";
    let mut beside_xmp = upright[..2].to_vec();
    beside_xmp.extend_from_slice(b"\xff\xe1");
    beside_xmp.extend_from_slice(&u16::try_from(xmp.len() + 2).unwrap().to_be_bytes());
    beside_xmp.extend_from_slice(xmp);
    beside_xmp.extend_from_slice(&upright[2..]);
    let mut decoder =
        image::codecs::jpeg::JpegDecoder::new(std::io::Cursor::new(&beside_xmp)).unwrap();
    assert!(
        image::ImageDecoder::xmp_metadata(&mut decoder)
            .unwrap()
            .is_some(),
        "premise: the page carries an XMP segment"
    );
    assert_eq!(
        exif_of(&beside_xmp),
        (Orientation::NoTransforms, true),
        "premise: and one EXIF segment, of orientation 1"
    );
    assert_the_page(
        &thumbnail_at(&beside_xmp, 480).unwrap(),
        &beside_xmp,
        "one EXIF segment beside an XMP one: a page under the 480 rung",
    );
}

/// O147: bytes whose headers the decoder refuses have no orientation, so a
/// page is handed back whole only when its orientation was read.
/// `thumbnail_at` asks only after the same bytes have decoded, which no such
/// bytes do, so this asks `exif_orientation` and `drawn_as_stored` themselves.
#[test]
fn bytes_whose_headers_cannot_be_read_have_no_orientation() {
    let bare: &[u8] = b"\xff\xd8\xff\xd9";
    assert!(
        whole_jpeg(bare),
        "premise: an SOI and an EOI are a whole JPEG"
    );
    assert!(
        image::codecs::jpeg::JpegDecoder::new(std::io::Cursor::new(bare)).is_err(),
        "premise: the decoder refuses their headers"
    );
    assert_eq!(
        exif_orientation(bare),
        None,
        "headers that cannot be read: no orientation"
    );
    assert!(
        !drawn_as_stored(bare, None),
        "no orientation: not drawn as stored, so never handed back whole"
    );
}

/// O147: a page within the long edge that is not a whole JPEG is encoded as a
/// JPEG at its own size: a PNG, for the always-JPEG rule, and a JPEG with
/// bytes after its EOI, which `cached` would refuse as a hit.
#[test]
fn a_page_within_the_long_edge_that_is_not_a_whole_jpeg_is_a_jpeg_at_its_own_size() {
    let png = page_of(12, 20, image::ImageFormat::Png);
    assert!(!whole_jpeg(&png), "premise: a PNG is not a JPEG");
    let mut trailing = whole_jpeg_of(12, 20);
    trailing.extend_from_slice(&[0, 0]);
    assert!(
        trailing.starts_with(b"\xff\xd8\xff") && !whole_jpeg(&trailing),
        "premise: a JPEG that does not end at its EOI"
    );

    for (kind, page) in [("png", &png), ("trailing bytes", &trailing)] {
        let out = thumbnail_at(page, 480).unwrap();
        assert!(whole_jpeg(&out), "{kind}: a whole JPEG");
        let decoded = image::load_from_memory(&out).unwrap();
        assert_eq!(decoded.width(), 12, "{kind}: at the page's own width");
        assert_eq!(decoded.height(), 20, "{kind}: and its own height");
    }
}

/// O147: a tile rung above its page caches the page at its own size under the
/// rung's name, and serves what it cached: no file named for 480 holds a page
/// enlarged to 480.
#[test]
fn a_tile_rung_above_its_page_caches_the_page_at_its_own_size() {
    let dir = tempdir_for_test();
    let png = page_of(12, 20, image::ImageFormat::Png);
    let jpeg = whole_jpeg_of(12, 20);

    let (png_page, jpeg_page) = (png.clone(), jpeg.clone());
    let from_png =
        cached_or_generated_thumb(dir.path(), "abc", 1, 480, move || Ok(png_page)).unwrap();
    let from_jpeg =
        cached_or_generated_thumb(dir.path(), "abc", 2, 480, move || Ok(jpeg_page)).unwrap();

    assert!(
        std::fs::read(thumb_cache_path(dir.path(), "abc", 1, 480, None)).unwrap() == from_png,
        "png: the cached file is what was served"
    );
    let decoded = image::load_from_memory(&from_png).unwrap();
    assert_eq!(decoded.width(), 12, "png: at the page's own width");
    assert_eq!(decoded.height(), 20, "png: and its own height");

    assert!(
        std::fs::read(thumb_cache_path(dir.path(), "abc", 2, 480, None)).unwrap() == from_jpeg,
        "jpeg: the cached file is what was served"
    );
    assert_the_page(&from_jpeg, &jpeg, "jpeg");
}

/// Asserts that `served` is `page`'s own bytes, and says what came back
/// instead by its length and long edge rather than every byte.
#[track_caller]
fn assert_the_page(served: &[u8], page: &[u8], what: &str) {
    assert!(
        served == page,
        "{what}: must be the page's own {} bytes, got {} bytes with a long edge of {}",
        page.len(),
        served.len(),
        long_edge_of(served)
    );
}

/// O129: a cover holds its generation permit while it is made. `at_path` takes
/// the permit and fetches inside it, so the fetch is held there while a probe
/// asks for the one permit the test left.
#[test]
fn a_cover_holds_its_generation_permit_while_it_is_made() {
    let dir = tempdir_for_test();

    let early = a_permit_was_free_while_a_generation_was_held(|step| {
        let cover = cached_or_generated(dir.path(), "abc", || {
            step.wait_here();
            Ok(real_page_bytes())
        })
        .unwrap();
        assert!(whole_jpeg(&cover), "the cover is made once it is let go");
    });

    assert!(
        !early,
        "a permit was free while the cover was being made: its guard was dropped as soon as \
         it was taken"
    );
}

/// O129: a reading page holds its generation permit while it is resized. The
/// resize is held inside the permit, through `page_resized_by`'s seam, and then
/// runs `resize_to_long_edge`, while a probe asks for the one permit the test
/// left.
#[test]
fn a_reading_page_holds_its_generation_permit_while_it_is_resized() {
    let dir = tempdir_for_test();

    let early = a_permit_was_free_while_a_generation_was_held(|step| {
        let fitted = page_resized_by(
            dir.path(),
            "abc",
            3,
            8,
            || Ok(real_page_bytes()),
            |page, long_edge| {
                step.wait_here();
                resize_to_long_edge(page, long_edge)
            },
        )
        .unwrap();
        assert!(
            matches!(fitted, Fitted::Resized(_)),
            "a 16x16 page is resized to 8 once it is let go"
        );
    });

    assert!(
        !early,
        "a permit was free while the page was being resized: its guard was dropped as soon \
         as it was taken"
    );
}

/// A made tile or cover remembers the size the page route's header read would
/// give, so the two paths decide "fits" alike: as stored, an EXIF turn
/// applied to the tile and not to the size, and for a PNG and a JPEG XL page.
/// A tile served from the cache decodes nothing and remembers nothing.
#[test]
fn a_made_tile_or_cover_remembers_the_size_the_header_gives() {
    crate::jxl::register();
    let dir = tempdir_for_test();
    let mut pages: Vec<(String, Vec<u8>)> = (1..=8)
        .map(|o| {
            let tagged = with_exif_orientation(&marked_jpeg(96, 160), o);
            (format!("orientation {o}"), tagged)
        })
        .collect();
    pages.push(("png".into(), page_of(30, 50, image::ImageFormat::Png)));
    for name in ["lossy.jxl", "grey.jxl", "alpha.jxl"] {
        pages.push((name.into(), jxl_fixture(name).to_vec()));
    }
    for (n, (what, page)) in pages.into_iter().enumerate() {
        let header = image_dimensions(&page).unwrap();
        let tile_sha = format!("remembered-tile-{n}");
        let cover_sha = format!("remembered-cover-{n}");
        let tile = cached_or_generated_thumb(dir.path(), &tile_sha, 5, 80, {
            let page = page.clone();
            move || Ok(page)
        })
        .unwrap();
        ran(run(super::cached_or_generated(
            dir.path(),
            &cover_sha,
            2,
            None,
            Priority::Background,
            move || Ok(Some(page)),
        )))
        .unwrap()
        .expect("cover");
        assert_eq!(
            cached_dimensions(&tile_sha, 5),
            Some(header),
            "{what}: tile"
        );
        assert_eq!(
            cached_dimensions(&cover_sha, 2),
            Some(header),
            "{what}: cover"
        );
        assert_eq!(cached_dimensions(&cover_sha, 0), None, "{what}: its offset");
        if what == "orientation 6" {
            let drawn = image::load_from_memory(&tile).unwrap();
            assert_eq!(
                (drawn.width(), drawn.height(), header),
                (80, 48, (96, 160)),
                "premise: the tile is turned and the size is as stored"
            );
        }
    }

    let warm = "remembered-tile-hit";
    std::fs::create_dir_all(dir.path()).unwrap();
    std::fs::write(
        thumb_cache_path(dir.path(), warm, 0, 80, None),
        marked_jpeg(8, 8),
    )
    .unwrap();
    cached_or_generated_thumb(dir.path(), warm, 0, 80, || Err("not read".into())).unwrap();
    assert_eq!(cached_dimensions(warm, 0), None, "a hit decodes nothing");
}

#[test]
fn cached_dimensions_decide_whether_a_page_fits() {
    let sha = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc";
    remember_dimensions(sha, 0, (800, 1200));
    assert_eq!(cached_dimensions(sha, 0), Some((800, 1200)));
    assert!(cached_fits_within(sha, 0, 1536));
    assert!(!cached_fits_within(sha, 0, 1024));
}

/// The reader builds a page's and a tile's `?v=` as
/// `{sha256}-{offset}-{suffix}` from `GET /api/me`'s `asset_versions`; each
/// must be exactly the version the routes compare it against, or every
/// address the reader builds is revalidated and none is kept.
#[test]
fn the_versions_the_reader_builds_from_api_me_are_the_ones_the_routes_check() {
    for (sha, offset) in [("abc", 0), ("0f".repeat(32).as_str(), 41)] {
        assert_eq!(
            format!("{sha}-{offset}-{}", page_version_suffix()),
            cover_version(sha, offset, None)
        );
        assert_eq!(
            format!("{sha}-{offset}-{}", tile_version_suffix()),
            tile_version(sha, offset, None)
        );
    }
    assert_eq!(
        tile_version("abc", 7, None),
        cover_version_at("abc", 7, FORMAT_VERSION, JXL_JPEG_VERSION, None),
        "a tile is versioned by how tiles are made, not by how pages are"
    );
}

/// `render_tags` matches `render_tag` case-insensitively and completes the
/// reader's page and tile versions identically to `cover_version`/`tile_version`.
#[test]
fn render_tags_match_render_tag_and_complete_reader_versions() {
    let tags = render_tags();
    let expected_keys: Vec<&str> = if taiyaku_read::reader_signature("pdf").is_some() {
        vec![".epub", ".pdf"]
    } else {
        vec![".epub"]
    };
    assert_eq!(tags.keys().copied().collect::<Vec<_>>(), expected_keys);
    for (ext, tag) in &tags {
        assert_eq!(
            render_tag(&format!("v/a{ext}")).as_deref(),
            Some(tag.as_str())
        );
        assert_eq!(
            render_tag(&format!("v/a{}", ext.to_uppercase())).as_deref(),
            Some(tag.as_str())
        );
        assert_eq!(
            format!("abc-7-{}-{tag}", page_version_suffix()),
            cover_version("abc", 7, Some(tag))
        );
        assert_eq!(
            format!("abc-7-{}-{tag}", tile_version_suffix()),
            tile_version("abc", 7, Some(tag))
        );
    }
}

/// Row 11's first half (PDF spec §5): a member whose path ends `.pdf`, in any
/// case, is tagged with its renderer's signature, `x` and eight lowercase hex
/// digits, a new one for a new signature; a CBZ, a PDF not named `.pdf` (the
/// spec's accepted residual) and a build with no PDF signature are not. A tag
/// ends every key, file name, version and `ETag` it reaches, so each differs
/// from the untagged one, the full-size `ETag` among them.
#[test]
fn a_pdf_members_keys_carry_its_renderers_tag() {
    let one = render_tag_at("v/a.pdf", Some("s1")).expect("a PDF is tagged");
    let two = render_tag_at("v/a.pdf", Some("s2")).expect("a PDF is tagged");
    assert_ne!(one, two, "a new signature is a new tag");
    for tag in [&one, &two] {
        let digits = tag.strip_prefix('x').unwrap_or_default();
        assert!(
            digits.len() == 8
                && digits
                    .bytes()
                    .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')),
            "{tag}: `x` and eight lowercase hex digits"
        );
    }
    assert_eq!(
        render_tag_at("v/a.PDF", Some("s1")),
        Some(one.clone()),
        "a PDF named `.PDF`"
    );
    for (path, signature) in [
        ("v/a.cbz", Some("s1")),
        ("v/a.bin", Some("s1")),
        ("v/a.pdf", None),
    ] {
        assert_eq!(
            render_tag_at(path, signature),
            None,
            "{path} under {signature:?}"
        );
    }
    assert_eq!(
        render_tag("v/a.pdf"),
        render_tag_at("v/a.pdf", taiyaku_read::reader_signature("pdf").as_deref()),
        "render_tag reads this build's PDF signature"
    );

    let dir = Path::new("/cache");
    let tag = Some(one.as_str());
    let stem = |path: PathBuf| -> String {
        let name = path.file_name().and_then(|name| name.to_str());
        name.and_then(|name| name.strip_suffix(".jpg"))
            .unwrap_or_else(|| panic!("{}: a `.jpg`", path.display()))
            .to_owned()
    };
    let etag = |long_edge: Option<u32>, variant, tag: Option<&str>| {
        crate::routes::page_etag("abc", 7, long_edge, variant, tag)
            .trim_matches('"')
            .to_owned()
    };
    let stored = crate::routes::PageVariant::Stored;
    let jpeg = crate::routes::PageVariant::JxlAsJpeg;
    for (what, tagged, untagged) in [
        (
            "a cover's file",
            stem(cache_path(dir, "abc", tag)),
            stem(cache_path(dir, "abc", None)),
        ),
        (
            "a tile's file",
            stem(thumb_cache_path(dir, "abc", 7, 320, tag)),
            stem(thumb_cache_path(dir, "abc", 7, 320, None)),
        ),
        (
            "a reading page's file",
            stem(page_cache_path(dir, "abc", 7, 800, tag)),
            stem(page_cache_path(dir, "abc", 7, 800, None)),
        ),
        (
            "a tile's key",
            tile_key("abc", 7, 320, tag),
            tile_key("abc", 7, 320, None),
        ),
        (
            "a reading page's key",
            page_key("abc", 7, 800, tag),
            page_key("abc", 7, 800, None),
        ),
        (
            "a cover's version",
            cover_version("abc", 0, tag),
            cover_version("abc", 0, None),
        ),
        (
            "a tile's version",
            tile_version("abc", 7, tag),
            tile_version("abc", 7, None),
        ),
        (
            "a resized page's tag",
            etag(Some(800), stored, tag),
            etag(Some(800), stored, None),
        ),
        (
            "a full-size page's tag",
            etag(None, stored, tag),
            etag(None, stored, None),
        ),
    ] {
        assert_eq!(tagged, format!("{untagged}-{one}"), "{what}");
    }
    for long_edge in [Some(800), None] {
        assert_eq!(
            etag(long_edge, jpeg, tag),
            jxl_variant_at(&etag(long_edge, stored, tag), JXL_JPEG_VERSION),
            "the JPEG variant's tag at {long_edge:?} is the tagged one's"
        );
    }
}

/// O106 for a tile: its tag is its cache file's name, so every parameter of the
/// one is a parameter of the other.
#[test]
fn a_tile_tag_is_its_cache_file_name() {
    let dir = Path::new("/cache");
    assert_eq!(
        thumb_cache_path(dir, "abc", 7, 320, None),
        dir.join(format!("{}.jpg", tile_key("abc", 7, 320, None)))
    );
    let current = tile_key_at("abc", 7, 320, FORMAT_VERSION, None);
    for changed in [
        tile_key_at("abd", 7, 320, FORMAT_VERSION, None),
        tile_key_at("abc", 8, 320, FORMAT_VERSION, None),
        tile_key_at("abc", 7, 480, FORMAT_VERSION, None),
        tile_key_at("abc", 7, 320, FORMAT_VERSION + 1, None),
    ] {
        assert_ne!(changed, current);
    }
}

/// A book image's version names its member and how book images are read and
/// sent, the read version, and not the alignment version (O781).
#[test]
fn a_book_image_version_names_the_member_and_the_format() {
    assert_eq!(
        book_image_version("abc"),
        format!("abc-b{}", crate::book::BOOK_READ_VERSION)
    );
    assert_ne!(book_image_version("abc"), book_image_version("abd"));
}

/// `taiyaku-read` draws a PDF page at most this long edge, the largest a reader
/// asks for, so it draws nothing no client takes. It holds its own copy of the
/// number, which the PDF reader signature names as the last edge of its size
/// rule, so this holds the two together.
#[cfg(feature = "pdf-hayro")]
#[test]
fn a_pdf_page_is_drawn_no_larger_than_the_largest_fit() {
    let signature =
        taiyaku_read::reader_signature("pdf").expect("a build with pdf-hayro reads PDF");
    let ceiling = signature
        .split(':')
        .nth(4)
        .and_then(|rule| rule.rsplit('-').next())
        .and_then(|edge| edge.parse::<u32>().ok())
        .unwrap_or_else(|| panic!("no size rule in {signature}"));
    assert_eq!(ceiling, MAX_FIT_LONG_EDGE, "{signature}");
}

/// The sizes the clients ask a reading page at, pinned to literals as
/// `TILE_LONG_EDGES` is above: `web/src/pageSize.ts`'s `SIZE_LADDER`, and the
/// two `TaiyakuRemotePageProvider` reads at in the iOS app. Each must be a
/// rung, or the server sends a larger page than the one the address names.
#[test]
fn every_size_a_client_asks_a_page_at_is_a_rung_of_its_own() {
    for asked in [512, 768, 1024, 1536, 2048, 3072, 2200] {
        assert_eq!(page_rung(asked), asked);
        assert!(PAGE_LONG_EDGES.contains(&asked), "{asked}");
    }
}

/// Every width the page route can be asked at lands on a rung no smaller than
/// it, and there are no more places to land than there are rungs: that count,
/// and not the ceiling, is how many cache files a page can be given.
#[test]
fn every_width_is_served_at_one_of_the_rungs_and_never_smaller() {
    let mut landed = std::collections::BTreeSet::new();
    for width in 2..=MAX_FIT_LONG_EDGE {
        let rung = page_rung(width);
        assert!(rung >= width, "{width} is served at {rung}");
        assert!(
            PAGE_LONG_EDGES.contains(&rung),
            "{width} is served at {rung}"
        );
        landed.insert(rung);
    }
    assert_eq!(landed.len(), PAGE_LONG_EDGES.len());
    assert_eq!(landed.len(), 24);
}

#[test]
fn cover_long_edges_match_cross_client_contract() {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct CoverGeometryContract {
        long_edges: Vec<u32>,
    }

    let contract: CoverGeometryContract = serde_json::from_str(include_str!(
        "../../../../docs/contracts/cover-geometry.json"
    ))
    .expect("valid cover-geometry contract JSON");
    assert_eq!(COVER_LONG_EDGES.as_slice(), contract.long_edges.as_slice());
}

#[test]
fn render_tag_tags_epub_and_passes_cache_sweep() {
    let epub_lower = render_tag("book.epub").expect(".epub is tagged");
    let epub_upper = render_tag("BOOK.EPUB").expect(".EPUB is tagged");
    assert_eq!(epub_lower, epub_upper);
    let digits = epub_lower.strip_prefix('x').unwrap_or_default();
    assert!(
        digits.len() == 8
            && digits
                .bytes()
                .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')),
        "{epub_lower}: expected `x` and eight lowercase hex digits"
    );
    assert_ne!(
        Some(epub_lower.as_str()),
        render_tag("book.pdf").as_deref(),
        ".epub tag must differ from .pdf tag"
    );
    assert_eq!(render_tag("comic.cbz"), None);

    let digest = "a".repeat(64);
    let file = cache_path(Path::new("/cache"), &digest, Some(&epub_lower));
    let name = file.file_name().and_then(|n| n.to_str()).expect("filename");
    assert_eq!(
        crate::cache_sweep::key(name),
        Some(digest.as_str()),
        "{name}"
    );
}

#[test]
fn missing_cover_skips_cache_write_across_all_generators() {
    let dir = tempdir_for_test();
    let cover = ran(run(super::cached_or_generated(
        dir.path(),
        "missing-cover",
        0,
        None,
        Priority::Background,
        || Ok(None),
    )))
    .expect("missing cover is Ok");
    assert_eq!(cover, None);

    let thumb = ran(run(super::cached_or_generated_thumb(
        dir.path(),
        "missing-thumb",
        0,
        THUMB_LONG_EDGE,
        None,
        Priority::Background,
        || Ok(None),
    )))
    .expect("missing thumb is Ok");
    assert_eq!(thumb, None);

    for priority in [Priority::Background, Priority::Active] {
        let fitted = ran(run(super::cached_or_generated_page::<Vec<u8>>(
            dir.path(),
            "missing-page",
            0,
            256,
            None,
            priority,
            || Ok(None),
        )))
        .expect("missing fitted page is Ok");
        assert_eq!(fitted, None);
    }

    assert_eq!(
        std::fs::read_dir(dir.path()).expect("reads dir").count(),
        0,
        "missing cover must write no cache files"
    );
}

fn avif_of(width: u32, height: u32) -> Vec<u8> {
    use image::ImageEncoder as _;
    let page = image::RgbImage::from_fn(width, height, |x, y| {
        image::Rgb([channel(x % 256), channel(y % 256), 128])
    });
    let mut encoded = Vec::new();
    image::codecs::avif::AvifEncoder::new_with_speed_quality(&mut encoded, 10, 80)
        .write_image(page.as_raw(), width, height, image::ExtendedColorType::Rgb8)
        .unwrap();
    encoded
}

#[cfg(feature = "avif-dav1d")]
async fn cold_avif_waits_for_a_generation_permit(priority: Priority) {
    use crate::test_support::HeldPermits;
    use std::time::Duration;
    use tokio::time::{sleep, timeout};

    let dir = tempdir_for_test();
    let original = avif_of(16, 16);
    let fetched = original.clone();
    let bound = Duration::from_secs(5);
    let held = HeldPermits::every();
    // The queue is process-wide; nextest isolates each priority case.
    let before = GENERATION_LIMIT.waiting();
    let request = super::cached_or_generated_page(dir.path(), "abc", 3, 16, None, priority, || {
        Ok(Some(fetched))
    });
    tokio::pin!(request);
    let observed = timeout(bound, async {
        tokio::select! {
            biased;
            result = &mut request => Some(result),
            () = async {
                while GENERATION_LIMIT.waiting() <= before {
                    sleep(Duration::from_millis(5)).await;
                }
            } => None,
        }
    })
    .await;
    drop(held);

    let early = observed.expect("AVIF request should queue or complete within the deadline");
    let finished_early = early.is_some();
    let result = match early {
        Some(result) => result,
        None => timeout(bound, &mut request)
            .await
            .expect("AVIF request should finish after permits are released"),
    };
    assert_eq!(ran(result), Ok(Some(Fitted::Original(original.clone()))));
    assert!(
        !finished_early,
        "AVIF probe completed before a generation permit was released"
    );
    let fitted = super::cached_or_generated_page(dir.path(), "abc", 3, 8, None, priority, || {
        Ok(Some(original))
    })
    .await;
    let Some(Fitted::Resized(jpeg)) = ran(fitted).unwrap() else {
        panic!("AVIF larger than the requested edge must be resized");
    };
    assert_eq!(image_dimensions(&jpeg), Ok((8, 8)));
}

#[cfg(feature = "avif-dav1d")]
#[tokio::test]
async fn a_cold_active_avif_waits_for_a_generation_permit() {
    cold_avif_waits_for_a_generation_permit(Priority::Active).await;
}

#[cfg(feature = "avif-dav1d")]
#[tokio::test]
async fn a_cold_prefetch_avif_waits_for_a_generation_permit() {
    cold_avif_waits_for_a_generation_permit(Priority::Prefetch).await;
}

#[tokio::test]
async fn avif_reading_pages_fall_back_to_original_without_avif_dav1d() {
    let original = avif_of(16, 16);
    let mut avis = original.clone();
    avis[8..12].copy_from_slice(b"avis");
    let mut mif1_avif = original.clone();
    mif1_avif[8..12].copy_from_slice(b"mif1");
    let box_end = u32::from_be_bytes(mif1_avif[0..4].try_into().unwrap()) as usize;
    if !mif1_avif[16..box_end]
        .as_chunks::<4>()
        .0
        .iter()
        .any(|b| b == b"avif")
    {
        mif1_avif[16..20].copy_from_slice(b"avif");
    }

    #[cfg(not(feature = "avif-dav1d"))]
    {
        use crate::test_support::HeldPermits;
        use std::time::Duration;
        use tokio::time::timeout;

        for (label, bytes) in [
            ("avif", original.as_slice()),
            ("avis", avis.as_slice()),
            ("mif1+avif", mif1_avif.as_slice()),
        ] {
            for priority in [Priority::Active, Priority::Prefetch, Priority::Background] {
                let dir = tempdir_for_test();
                let sha = format!("o925-{label}-{priority:?}");
                let payload = bytes.to_vec();
                let fitted = super::cached_or_generated_page(
                    dir.path(),
                    &sha,
                    0,
                    8,
                    None,
                    priority,
                    move || Ok(Some(payload)),
                )
                .await;
                assert_eq!(
                    ran(fitted),
                    Ok(Some(Fitted::Original(bytes.to_vec()))),
                    "{label} ({priority:?}) must fall back to original bytes without avif-dav1d"
                );
                assert!(
                    !page_cache_path(dir.path(), &sha, 0, 8, None).exists(),
                    "{label} ({priority:?}) fallback must not write a resized cache file"
                );
                assert!(
                    !cached_fits_within(&sha, 0, 8),
                    "{label} ({priority:?}) fallback must not record synthetic dimensions"
                );
            }
        }

        // Active and Prefetch AVIF fallback without avif-dav1d does no decode, so it
        // must not wait behind held generation permits.
        let held = HeldPermits::every();
        for priority in [Priority::Active, Priority::Prefetch] {
            let dir = tempdir_for_test();
            let payload = original.clone();
            let fitted = timeout(
                Duration::from_secs(2),
                super::cached_or_generated_page(
                    dir.path(),
                    "o925-no-permit",
                    0,
                    8,
                    None,
                    priority,
                    move || Ok(Some(payload)),
                ),
            )
            .await
            .expect("AVIF fallback without avif-dav1d must not block on generation permits");
            assert_eq!(ran(fitted), Ok(Some(Fitted::Original(original.clone()))));
        }
        drop(held);

        // A pre-existing cached resized JPEG still hits the cache without calling `page()`.
        let cached_jpeg = page_of(8, 8, image::ImageFormat::Jpeg);
        for priority in [Priority::Active, Priority::Background] {
            let dir = tempdir_for_test();
            let sha = format!("o925-cached-{priority:?}");
            let path = page_cache_path(dir.path(), &sha, 0, 8, None);
            std::fs::write(&path, &cached_jpeg).expect("writes pre-existing cached JPEG");
            let fitted = super::cached_or_generated_page(
                dir.path(),
                &sha,
                0,
                8,
                None,
                priority,
                || -> Result<Option<Vec<u8>>, String> {
                    panic!("cache hit must not read original page")
                },
            )
            .await;
            assert_eq!(
                ran(fitted),
                Ok(Some(Fitted::Resized(cached_jpeg.clone()))),
                "{priority:?} must serve pre-existing cached JPEG without avif-dav1d"
            );
        }

        // Corrupt non-AVIF pages must still fail.
        let dir = tempdir_for_test();
        let err = super::cached_or_generated_page(
            dir.path(),
            "o925-corrupt",
            0,
            8,
            None,
            Priority::Active,
            || Ok(Some(b"not an image".to_vec())),
        )
        .await;
        assert!(
            ran(err).is_err(),
            "corrupt non-AVIF bytes must still fail fit check"
        );
    }

    #[cfg(feature = "avif-dav1d")]
    {
        for (label, bytes) in [
            ("avif", original.as_slice()),
            ("mif1+avif", mif1_avif.as_slice()),
        ] {
            for priority in [Priority::Active, Priority::Prefetch, Priority::Background] {
                let dir = tempdir_for_test();
                let sha = format!("o925-dav1d-{label}-{priority:?}");
                let payload = bytes.to_vec();
                let fitted = super::cached_or_generated_page(
                    dir.path(),
                    &sha,
                    0,
                    8,
                    None,
                    priority,
                    move || Ok(Some(payload)),
                )
                .await;
                let Some(Fitted::Resized(jpeg)) = ran(fitted).unwrap() else {
                    panic!("{label} ({priority:?}) must resize under avif-dav1d");
                };
                assert_eq!(image_dimensions(&jpeg), Ok((8, 8)));
            }
        }
    }
}

#[test]
fn validate_custom_cover_accepts_supported_formats() {
    assert_eq!(MAX_CUSTOM_COVER_BYTES, 16 * 1024 * 1024);

    let jpeg = page_of(16, 16, image::ImageFormat::Jpeg);
    let png = page_of(16, 16, image::ImageFormat::Png);
    let webp = page_of(16, 16, image::ImageFormat::WebP);
    let gif = page_of(16, 16, image::ImageFormat::Gif);
    let jxl_container = jxl_fixture("lossless.jxl");
    let jxl_codestream = jxl_fixture("lossy.jxl");

    for (label, bytes) in [
        ("jpeg", jpeg.as_slice()),
        ("png", png.as_slice()),
        ("webp", webp.as_slice()),
        ("gif", gif.as_slice()),
        ("jxl container", jxl_container),
        ("jxl codestream", jxl_codestream),
    ] {
        assert_eq!(
            validate_custom_cover(bytes),
            Ok(()),
            "{label} must validate cleanly"
        );
    }

    let avif = avif_of(16, 16);
    let mut avis = avif.clone();
    avis[8..12].copy_from_slice(b"avis");
    let mut mif1_avif = avif.clone();
    mif1_avif[8..12].copy_from_slice(b"mif1");
    let box_end = u32::from_be_bytes(mif1_avif[0..4].try_into().unwrap()) as usize;
    if !mif1_avif[16..box_end]
        .as_chunks::<4>()
        .0
        .iter()
        .any(|b| b == b"avif")
    {
        mif1_avif[16..20].copy_from_slice(b"avif");
    }

    #[cfg(feature = "avif-dav1d")]
    {
        for (label, bytes) in [
            ("avif", avif.as_slice()),
            ("mif1+avif", mif1_avif.as_slice()),
        ] {
            assert_eq!(
                validate_custom_cover(bytes),
                Ok(()),
                "{label} must validate under avif-dav1d"
            );
        }
        // `avis` names an AVIF image sequence (`moov`), so a single-frame `meta` payload is sniffed
        // as AVIF (not UnsupportedMediaType) and rejected as InvalidImage.
        assert!(
            matches!(
                validate_custom_cover(&avis),
                Err(CustomCoverReject::InvalidImage(_))
            ),
            "avis without moov must be sniffed as AVIF and rejected as InvalidImage"
        );
    }

    #[cfg(not(feature = "avif-dav1d"))]
    for (label, bytes) in [
        ("avif", avif.as_slice()),
        ("avis", avis.as_slice()),
        ("mif1+avif", mif1_avif.as_slice()),
    ] {
        match validate_custom_cover(bytes) {
            Err(CustomCoverReject::UnsupportedMediaType(msg)) => {
                assert!(
                    msg.to_ascii_lowercase().contains("avif"),
                    "{label}: message must mention AVIF: {msg}"
                );
            }
            other => panic!("{label}: expected UnsupportedMediaType, got {other:?}"),
        }
    }
}

#[test]
fn validate_custom_cover_rejects_empty_unsupported_and_corrupt_inputs() {
    assert_eq!(validate_custom_cover(b""), Err(CustomCoverReject::Empty));

    let bmp = page_of(16, 16, image::ImageFormat::Bmp);
    let tiff = page_of(16, 16, image::ImageFormat::Tiff);
    let heic_ftyp = b"\x00\x00\x00\x18ftypmif1\x00\x00\x00\x00mif1heic";
    for (label, bytes) in [
        (
            "svg",
            b"<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".as_slice(),
        ),
        ("html", b"<!DOCTYPE html><html></html>".as_slice()),
        ("pdf", b"%PDF-1.7\n1 0 obj\n<<>>\nendobj\n".as_slice()),
        ("plain text", b"not an image at all".as_slice()),
        ("bmp", bmp.as_slice()),
        ("tiff", tiff.as_slice()),
        ("mif1 heic", heic_ftyp.as_slice()),
    ] {
        assert!(
            matches!(
                validate_custom_cover(bytes),
                Err(CustomCoverReject::UnsupportedMediaType(_))
            ),
            "{label} must be rejected as UnsupportedMediaType"
        );
    }

    for (label, bytes) in [
        (
            "corrupt jpeg",
            b"\xff\xd8\xff\xe0\x00\x10JFIF\x00".as_slice(),
        ),
        (
            "corrupt png",
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00".as_slice(),
        ),
        ("corrupt webp", b"RIFF\x10\x00\x00\x00WEBPVP8 ".as_slice()),
        ("corrupt gif", b"GIF89a\x01\x00".as_slice()),
        ("corrupt jxl", b"\xff\x0a\x00\x00".as_slice()),
        ("jxl bomb", jxl_fixture("bomb.jxl")),
    ] {
        assert!(
            matches!(
                validate_custom_cover(bytes),
                Err(CustomCoverReject::InvalidImage(_))
            ),
            "{label} must be rejected as InvalidImage"
        );
    }

    #[cfg(feature = "avif-dav1d")]
    assert!(
        matches!(
            validate_custom_cover(b"\x00\x00\x00\x1cftypavif\x00\x00\x00\x00avif"),
            Err(CustomCoverReject::InvalidImage(_))
        ),
        "corrupt avif must be rejected as InvalidImage under avif-dav1d"
    );
}

fn png_chunk(chunk_type: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(12 + data.len());
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(chunk_type);
    out.extend_from_slice(data);
    let mut crc_input = Vec::with_capacity(4 + data.len());
    crc_input.extend_from_slice(chunk_type);
    crc_input.extend_from_slice(data);
    out.extend_from_slice(&crc32fast::hash(&crc_input).to_be_bytes());
    out
}

fn png_dimension_bomb(width: u32, height: u32) -> Vec<u8> {
    let mut png = Vec::from(b"\x89PNG\r\n\x1a\n".as_slice());
    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&width.to_be_bytes());
    ihdr.extend_from_slice(&height.to_be_bytes());
    ihdr.extend_from_slice(&[8, 6, 0, 0, 0]);
    png.extend_from_slice(&png_chunk(b"IHDR", &ihdr));
    png.extend_from_slice(&png_chunk(b"IDAT", &[0x78, 0x9c]));
    png.extend_from_slice(&png_chunk(b"IEND", &[]));
    png
}

fn with_avif_ispe_dimensions(avif: &[u8], width: u32, height: u32) -> Vec<u8> {
    let mut out = avif.to_vec();
    let offset = out
        .windows(12)
        .position(|w| w[0..4] == 20u32.to_be_bytes() && &w[4..8] == b"ispe")
        .expect("avif fixture contains 20-byte ispe box");
    out[offset + 12..offset + 16].copy_from_slice(&width.to_be_bytes());
    out[offset + 16..offset + 20].copy_from_slice(&height.to_be_bytes());
    out
}

struct TestBitWriter {
    bytes: Vec<u8>,
    cur: u8,
    bits_in_cur: u8,
}

impl TestBitWriter {
    fn new() -> Self {
        Self {
            bytes: Vec::new(),
            cur: 0,
            bits_in_cur: 0,
        }
    }

    fn write_bits(&mut self, value: u64, count: u8) {
        for shift in (0..count).rev() {
            let bit = ((value >> shift) & 1) as u8;
            self.cur = (self.cur << 1) | bit;
            self.bits_in_cur += 1;
            if self.bits_in_cur == 8 {
                self.bytes.push(self.cur);
                self.cur = 0;
                self.bits_in_cur = 0;
            }
        }
    }

    fn finish_with_trailing_bits(mut self) -> Vec<u8> {
        self.write_bits(1, 1);
        if self.bits_in_cur > 0 {
            self.cur <<= 8 - self.bits_in_cur;
            self.bytes.push(self.cur);
        }
        self.bytes
    }
}

fn write_uleb128(mut value: usize, out: &mut Vec<u8>) {
    loop {
        let mut byte = (value & 0x7f) as u8;
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            break;
        }
    }
}

#[expect(clippy::too_many_arguments)]
fn encode_av1_seq_hdr_obu(
    profile: u8,
    width: u32,
    height: u32,
    high_bitdepth: bool,
    twelve_bit: bool,
    mono_chrome: bool,
    subsampling_x: bool,
    subsampling_y: bool,
    full_header: bool,
) -> Vec<u8> {
    let mut bw = TestBitWriter::new();
    bw.write_bits(u64::from(profile), 3);
    bw.write_bits(1, 1); // still_picture
    bw.write_bits(u64::from(!full_header), 1); // reduced_still_picture_header
    if full_header {
        bw.write_bits(1, 1); // timing_info_present_flag
        bw.write_bits(1, 32); // num_units_in_display_tick
        bw.write_bits(1, 32); // time_scale
        bw.write_bits(1, 1); // equal_picture_interval
        bw.write_bits(0b010, 3); // uvlc(1): 1 zero, stop bit 1, 0 => value 1
        bw.write_bits(1, 1); // decoder_model_info_present_flag
        bw.write_bits(4, 5); // buffer_delay_length_minus_1 = 4 (5 bits)
        bw.write_bits(1, 32); // num_units_in_decoding_tick
        bw.write_bits(0, 5); // buffer_removal_time_length_minus_1
        bw.write_bits(0, 5); // frame_presentation_time_length_minus_1
        bw.write_bits(1, 1); // initial_display_delay_present_flag
        bw.write_bits(1, 5); // operating_points_cnt_minus_1 = 1 (2 ops)
        for _ in 0..2 {
            bw.write_bits(0, 12); // operating_point_idc
            bw.write_bits(8, 5); // seq_level_idx > 7
            bw.write_bits(0, 1); // seq_tier
            bw.write_bits(1, 1); // decoder_model_present_for_this_op
            bw.write_bits(0, 5); // decoder_buffer_delay
            bw.write_bits(0, 5); // encoder_buffer_delay
            bw.write_bits(0, 1); // low_delay_mode_flag
            bw.write_bits(1, 1); // initial_display_delay_present_for_this_op
            bw.write_bits(0, 4); // initial_display_delay_minus_1
        }
    } else {
        bw.write_bits(0, 5); // seq_level_idx[0]
    }
    bw.write_bits(15, 4); // frame_width_bits_minus_1 (16 bits)
    bw.write_bits(15, 4); // frame_height_bits_minus_1 (16 bits)
    bw.write_bits(u64::from(width - 1), 16);
    bw.write_bits(u64::from(height - 1), 16);
    if full_header {
        bw.write_bits(0, 1); // frame_id_numbers_present_flag
    }
    bw.write_bits(0, 3); // superblock, filter_intra, intra_edge_filter
    if full_header {
        bw.write_bits(0, 4); // interintra..dual_filter
        bw.write_bits(1, 1); // enable_order_hint
        bw.write_bits(0, 2); // jnt_comp, ref_frame_mvs
        bw.write_bits(1, 1); // seq_choose_screen_content_tools
        bw.write_bits(1, 1); // seq_choose_integer_mv
        bw.write_bits(7, 3); // order_hint_bits_minus_1
    }
    bw.write_bits(0, 3); // enable_superres, cdef, restoration
    bw.write_bits(u64::from(high_bitdepth), 1);
    if profile == 2 && high_bitdepth {
        bw.write_bits(u64::from(twelve_bit), 1);
    }
    if profile != 1 {
        bw.write_bits(u64::from(mono_chrome), 1);
    }
    bw.write_bits(0, 1); // color_description_present_flag
    bw.write_bits(1, 1); // color_range
    if !mono_chrome {
        if profile == 2 && high_bitdepth && twelve_bit {
            bw.write_bits(u64::from(subsampling_x), 1);
            if subsampling_x {
                bw.write_bits(u64::from(subsampling_y), 1);
            }
        }
        let sub_x = if profile == 0 {
            true
        } else if profile == 1 {
            false
        } else if high_bitdepth && twelve_bit {
            subsampling_x
        } else {
            true
        };
        let sub_y = if profile == 0 {
            true
        } else if profile == 1 {
            false
        } else if high_bitdepth && twelve_bit {
            subsampling_x && subsampling_y
        } else {
            false
        };
        if sub_x && sub_y {
            bw.write_bits(0, 2); // chroma_sample_position
        }
    }
    bw.write_bits(0, 1); // separate_uv_delta_q
    bw.write_bits(0, 1); // film_grain_params_present
    let payload = bw.finish_with_trailing_bits();

    let mut obu = vec![0x0a]; // OBU_SEQUENCE_HEADER (type 1), has_size = 1
    write_uleb128(payload.len(), &mut obu);
    obu.extend_from_slice(&payload);
    obu
}

fn bmff_box(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + payload.len());
    out.extend_from_slice(&(8 + payload.len() as u32).to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(payload);
    out
}

fn full_box(kind: &[u8; 4], version: u8, payload: &[u8]) -> Vec<u8> {
    let mut inner = Vec::with_capacity(4 + payload.len());
    inner.extend_from_slice(&[version, 0, 0, 0]);
    inner.extend_from_slice(payload);
    bmff_box(kind, &inner)
}

fn build_test_avif(ispe_dims: (u32, u32), primary: &[u8], alpha: Option<&[u8]>) -> Vec<u8> {
    let mut ftyp = Vec::new();
    ftyp.extend_from_slice(b"avif");
    ftyp.extend_from_slice(&0u32.to_be_bytes());
    ftyp.extend_from_slice(b"avif");
    ftyp.extend_from_slice(b"mif1");
    let ftyp = bmff_box(b"ftyp", &ftyp);
    build_test_avif_with_ftyp(&ftyp, ispe_dims, primary, alpha, None, &[])
}

fn build_test_avif_with_ftyp(
    ftyp: &[u8],
    ispe_dims: (u32, u32),
    primary: &[u8],
    alpha: Option<&[u8]>,
    av1c_and_pixi: Option<(&[u8], &[u8])>,
    essential_primary_properties: &[Vec<u8>],
) -> Vec<u8> {
    let mut hdlr_payload = vec![0u8; 4];
    hdlr_payload.extend_from_slice(b"pict");
    hdlr_payload.extend_from_slice(&[0u8; 13]);
    let hdlr = full_box(b"hdlr", 0, &hdlr_payload);
    let pitm = full_box(b"pitm", 0, &1u16.to_be_bytes());

    let infe = |id: u16| {
        let mut p = Vec::new();
        p.extend_from_slice(&id.to_be_bytes());
        p.extend_from_slice(&0u16.to_be_bytes());
        p.extend_from_slice(b"av01");
        p.push(0);
        full_box(b"infe", 2, &p)
    };
    let mut iinf_payload = Vec::new();
    iinf_payload.extend_from_slice(&(if alpha.is_some() { 2u16 } else { 1u16 }).to_be_bytes());
    iinf_payload.extend_from_slice(&infe(1));
    if alpha.is_some() {
        iinf_payload.extend_from_slice(&infe(2));
    }
    let iinf = full_box(b"iinf", 0, &iinf_payload);

    let iref = if alpha.is_some() {
        let mut auxl = Vec::new();
        auxl.extend_from_slice(&2u16.to_be_bytes());
        auxl.extend_from_slice(&1u16.to_be_bytes());
        auxl.extend_from_slice(&1u16.to_be_bytes());
        full_box(b"iref", 0, &bmff_box(b"auxl", &auxl))
    } else {
        Vec::new()
    };

    let (av1c, pixi) =
        av1c_and_pixi.unwrap_or((&[0x81, 0x00, 0x0c, 0x00], &[0, 0, 0, 0, 3, 8, 8, 8]));
    let av1c = bmff_box(b"av1C", av1c);
    let mut ispe_payload = Vec::new();
    ispe_payload.extend_from_slice(&ispe_dims.0.to_be_bytes());
    ispe_payload.extend_from_slice(&ispe_dims.1.to_be_bytes());
    let ispe = full_box(b"ispe", 0, &ispe_payload);
    let pixi = bmff_box(b"pixi", pixi);
    let mut ipco_payload = [av1c, ispe, pixi].concat();
    if alpha.is_some() {
        ipco_payload.extend_from_slice(&full_box(
            b"auxC",
            0,
            b"urn:mpeg:mpegB:cicp:systems:auxiliary:alpha\0",
        ));
    }
    for property in essential_primary_properties {
        ipco_payload.extend_from_slice(property);
    }
    let ipco = bmff_box(b"ipco", &ipco_payload);

    let mut ipma_payload = Vec::new();
    ipma_payload.extend_from_slice(&(if alpha.is_some() { 2u32 } else { 1u32 }).to_be_bytes());
    ipma_payload.extend_from_slice(&1u16.to_be_bytes());
    let extra_count = u8::try_from(essential_primary_properties.len()).unwrap();
    let primary_count = 3 + extra_count;
    ipma_payload.extend_from_slice(&[primary_count, 1, 2, 3]);
    for i in 0..extra_count {
        let property_index = 4 + u8::from(alpha.is_some()) + i;
        ipma_payload.push(0x80 | property_index);
    }
    if alpha.is_some() {
        ipma_payload.extend_from_slice(&2u16.to_be_bytes());
        ipma_payload.extend_from_slice(&[4, 1, 2, 3, 4]);
    }
    let ipma = full_box(b"ipma", 0, &ipma_payload);
    let iprp = bmff_box(b"iprp", &[ipco, ipma].concat());

    // Build placeholder iloc first to measure `meta` length cleanly, then fill offsets.
    let make_iloc = |primary_off: u32, alpha_off: u32| {
        let mut p = Vec::new();
        p.push(0x44); // offset_size=4, length_size=4
        p.push(0x00); // base_offset_size=0
        p.extend_from_slice(&(if alpha.is_some() { 2u16 } else { 1u16 }).to_be_bytes());
        p.extend_from_slice(&1u16.to_be_bytes());
        p.extend_from_slice(&0u16.to_be_bytes()); // data_ref_idx
        p.extend_from_slice(&1u16.to_be_bytes()); // extent_count
        p.extend_from_slice(&primary_off.to_be_bytes());
        p.extend_from_slice(&(primary.len() as u32).to_be_bytes());
        if let Some(a) = alpha {
            p.extend_from_slice(&2u16.to_be_bytes());
            p.extend_from_slice(&0u16.to_be_bytes());
            p.extend_from_slice(&1u16.to_be_bytes());
            p.extend_from_slice(&alpha_off.to_be_bytes());
            p.extend_from_slice(&(a.len() as u32).to_be_bytes());
        }
        full_box(b"iloc", 0, &p)
    };

    let meta_fixed = [&hdlr[..], &pitm, &iinf, &iref, &iprp].concat();
    let placeholder_iloc = make_iloc(0, 0);
    let meta_len = 12 + meta_fixed.len() + placeholder_iloc.len();
    let mdat_payload_offset = (ftyp.len() + meta_len + 8) as u32;
    let iloc = make_iloc(
        mdat_payload_offset,
        mdat_payload_offset + primary.len() as u32,
    );
    let meta = full_box(b"meta", 0, &[meta_fixed, iloc].concat());

    let mut mdat_payload = primary.to_vec();
    if let Some(a) = alpha {
        mdat_payload.extend_from_slice(a);
    }
    let mdat = bmff_box(b"mdat", &mdat_payload);

    [ftyp.to_vec(), meta, mdat].concat()
}

#[cfg(feature = "avif-dav1d")]
fn avif_with_shared_item_extents(items: u16, extents: u16, implicit: bool) -> Vec<u8> {
    let coded = encode_av1_seq_hdr_obu(0, 16, 16, false, false, false, true, true, false);
    let data = if implicit {
        Vec::new()
    } else {
        [coded, [0x7a, 0, 0x7a, 0].repeat(256)].concat()
    };
    let idat = bmff_box(b"idat", &data);
    let mut iinf = items.to_be_bytes().to_vec();
    let mut iloc = vec![if implicit { 0 } else { 0x44 }, 0];
    iloc.extend(items.to_be_bytes());
    for id in 1..=items {
        let mut infe = id.to_be_bytes().to_vec();
        infe.extend(b"\0\0av01\0");
        iinf.extend(full_box(b"infe", 2, &infe));
        iloc.extend(id.to_be_bytes());
        iloc.extend([0, 1, 0, 0]); // idat construction, local data reference
        iloc.extend(extents.to_be_bytes());
        if !implicit {
            for _ in 0..extents {
                iloc.extend(0u32.to_be_bytes());
                iloc.extend(u32::try_from(idat.len() - 8).unwrap().to_be_bytes());
            }
        }
    }
    let meta = [
        full_box(b"pitm", 0, &1u16.to_be_bytes()),
        full_box(b"iinf", 0, &iinf),
        full_box(b"iloc", 1, &iloc),
        idat,
    ];
    [
        bmff_box(b"ftyp", b"avif\0\0\0\0avifmif1"),
        full_box(b"meta", 0, &meta.concat()),
    ]
    .concat()
}

#[cfg(feature = "avif-dav1d")]
#[test]
fn avif_work_budget_counts_aliases_across_items() {
    assert_eq!(
        avif::check_decode_bounds(&avif_with_shared_item_extents(2, 2, false)),
        Ok(())
    );
    // Four split items fit the budget if only inspection is charged.
    for (items, extents) in [(4, 2), (24, 1)] {
        assert_eq!(
            avif::check_decode_bounds(&avif_with_shared_item_extents(items, extents, false)),
            Err("AVIF: item data exceeds container work budget".to_string()),
            "{items} items × {extents} extents"
        );
    }
}

#[cfg(feature = "avif-dav1d")]
#[test]
fn avif_work_budget_counts_zero_width_extent_entries() {
    // Implicit lengths may resolve to empty slices, with no on-disk entry per extent.
    assert_eq!(
        avif::check_decode_bounds(&avif_with_shared_item_extents(1, 2048, true)),
        Err("AVIF: item data exceeds container work budget".to_string())
    );
}

#[cfg(feature = "avif-dav1d")]
fn avif_with_primary_properties(
    encoded: &[u8],
    dims: (u32, u32),
    properties: &[Vec<u8>],
) -> Vec<u8> {
    fn payload<'a>(mut boxes: &'a [u8], kind: &[u8; 4]) -> &'a [u8] {
        while !boxes.is_empty() {
            let size = u32::from_be_bytes(boxes[..4].try_into().unwrap()) as usize;
            let (container, rest) = boxes.split_at(size);
            if &container[4..8] == kind {
                return &container[8..];
            }
            boxes = rest;
        }
        panic!("missing AVIF fixture box {}", String::from_utf8_lossy(kind));
    }

    let primary = payload(encoded, b"mdat");
    let meta = payload(encoded, b"meta");
    let iprp = payload(&meta[4..], b"iprp");
    let ipco = payload(iprp, b"ipco");
    let av1c_and_pixi = Some((payload(ipco, b"av1C"), payload(ipco, b"pixi")));
    let ftyp = bmff_box(b"ftyp", b"avif\0\0\0\0avifmif1");
    build_test_avif_with_ftyp(&ftyp, dims, primary, None, av1c_and_pixi, properties)
}

#[cfg(feature = "avif-dav1d")]
#[tokio::test]
async fn avif_orientation_is_applied_once_to_covers_and_resized_reader_pages() {
    use image::ImageEncoder as _;

    fn check_art(jpeg: &[u8], dims: (u32, u32), expected: [u8; 4], label: &str) {
        let image = image::load_from_memory(jpeg).unwrap().into_luma8();
        assert_eq!(image.dimensions(), dims, "{label}");
        let (w, h) = dims;
        let actual = [
            (w / 4, h / 4),
            (3 * w / 4, h / 4),
            (w / 4, 3 * h / 4),
            (3 * w / 4, 3 * h / 4),
        ]
        .map(|(x, y)| image.get_pixel(x, y)[0]);
        assert!(
            actual
                .into_iter()
                .zip(expected)
                .all(|(a, e)| a.abs_diff(e) <= 12),
            "{label}: expected {expected:?}, got {actual:?}"
        );
    }

    let dims = (96, 64);
    let [tl, tr, bl, br] = [32, 96, 160, 224];
    let input = image::RgbImage::from_fn(dims.0, dims.1, |x, y| {
        let index = usize::from(x >= dims.0 / 2) + 2 * usize::from(y >= dims.1 / 2);
        image::Rgb([[tl, tr, bl, br][index]; 3])
    });
    let mut encoded = Vec::new();
    image::codecs::avif::AvifEncoder::new_with_speed_quality(&mut encoded, 10, 90)
        .write_image(
            input.as_raw(),
            dims.0,
            dims.1,
            image::ExtendedColorType::Rgb8,
        )
        .unwrap();
    let dir = tempdir_for_test();

    for (label, properties, upright, quadrants) in [
        (
            "rotate",
            vec![bmff_box(b"irot", &[1])],
            (64, 96),
            [tr, br, tl, bl],
        ),
        (
            "mirror",
            vec![bmff_box(b"imir", &[1])],
            (96, 64),
            [tr, tl, br, bl],
        ),
        (
            "rotate then mirror",
            vec![bmff_box(b"irot", &[1]), bmff_box(b"imir", &[1])],
            (64, 96),
            [br, tr, bl, tl],
        ),
    ] {
        let avif = avif_with_primary_properties(&encoded, dims, &properties);
        let shrunk = (upright.0 / 2, upright.1 / 2);
        check_art(&thumbnail_at(&avif, 96).unwrap(), upright, quadrants, label);
        check_art(&thumbnail_at(&avif, 48).unwrap(), shrunk, quadrants, label);

        let original =
            super::cached_or_generated_page(dir.path(), label, 0, 96, None, Priority::Active, {
                let avif = avif.clone();
                move || Ok(Some(avif))
            })
            .await;
        assert_eq!(ran(original), Ok(Some(Fitted::Original(avif.clone()))));
        let resized = super::cached_or_generated_page(
            dir.path(),
            label,
            0,
            48,
            None,
            Priority::Active,
            || Ok(Some(avif)),
        )
        .await;
        let Some(Fitted::Resized(jpeg)) = ran(resized).unwrap() else {
            panic!("{label} should be resized");
        };
        check_art(&jpeg, shrunk, quadrants, label);
    }
}

#[cfg(feature = "avif-dav1d")]
#[test]
fn avif_with_an_essential_crop_is_rejected() {
    let encoded = avif_of(16, 16);
    // The displayed image is the centered 8×8 region of the 16×16 coded frame.
    let aperture: Vec<_> = [8u32, 1, 8, 1, 0, 1, 0, 1]
        .into_iter()
        .flat_map(u32::to_be_bytes)
        .collect();
    let crop = bmff_box(b"clap", &aperture);
    let control = avif_with_primary_properties(&encoded, (16, 16), &[]);
    let cropped = avif_with_primary_properties(&encoded, (16, 16), &[crop]);

    assert_eq!(validate_custom_cover(&control), Ok(()));
    let result = validate_custom_cover(&cropped);
    assert!(
        matches!(result, Err(CustomCoverReject::InvalidImage(_))),
        "an unsupported essential crop must not validate as an uncropped cover: {result:?}"
    );
}

#[cfg(feature = "avif-dav1d")]
#[test]
fn avif_without_a_picture_errors_and_releases_generation_permits() {
    use std::time::Duration;
    use tokio::time::timeout;

    let dir = tempdir_for_test();
    let frameless = build_test_avif(
        (16, 16),
        &encode_av1_seq_hdr_obu(0, 16, 16, false, false, false, true, true, false),
        None,
    );
    let upload_bytes = frameless.clone();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let result = runtime.block_on(async {
        timeout(Duration::from_secs(5), async {
            let permit = GENERATION_LIMIT.acquire(Priority::Background).await;
            let upload = tokio::task::spawn_blocking(move || {
                let _permit = permit;
                validate_custom_cover(&upload_bytes)
            })
            .await;
            let page = super::cached_or_generated_page(
                dir.path(),
                "frameless",
                0,
                16,
                None,
                Priority::Active,
                || Ok(Some(frameless)),
            )
            .await;
            // Every permit must still be available after both error paths.
            let mut all = Vec::new();
            for _ in 0..super::MAX_CONCURRENT_GENERATIONS {
                all.push(GENERATION_LIMIT.acquire(Priority::Active).await);
            }
            (upload, page)
        })
        .await
    });
    // Do not wait indefinitely on a stuck blocking decoder if this regresses.
    runtime.shutdown_background();
    let (upload, page) = result.expect("decode and permit reuse must finish");
    let reason = "Avif decoder requested more data than the image contains";
    let upload = upload.unwrap();
    assert!(
        matches!(&upload, Err(CustomCoverReject::InvalidImage(message)) if message.contains(reason)),
        "{upload:?}"
    );
    assert!(ran(page).unwrap_err().contains(reason));
}

#[test]
fn validate_custom_cover_and_decode_reject_over_max_decode_alloc_dimension_bombs() {
    let dir = tempdir_for_test();

    // PNG dimension bombs (16 GiB RGBA8 and 4 GiB RGBA8, both > 3 GiB MAX_DECODE_ALLOC).
    for (label, dims) in [
        ("png 65536x65536", (65536, 65536)),
        ("png 32768x32768", (32768, 32768)),
    ] {
        let png_bomb = png_dimension_bomb(dims.0, dims.1);
        match validate_custom_cover(&png_bomb) {
            Err(CustomCoverReject::InvalidImage(msg)) => {
                assert!(
                    msg.to_ascii_lowercase().contains("memory"),
                    "{label}: expected memory limit message, got: {msg}"
                );
            }
            other => panic!("{label}: expected InvalidImage, got {other:?}"),
        }
        let generated = ran(run(super::cached_or_generated_at(
            dir.path(),
            label,
            LONG_EDGE,
            Priority::Active,
            move || Ok(Some(png_bomb)),
        )));
        assert!(generated.is_err(), "{label}: resize must also reject bomb");
    }

    let valid_avif = avif_of(16, 16);
    let ispe_bomb = with_avif_ispe_dimensions(&valid_avif, 65536, 65536);
    let seq_8bit_bomb = build_test_avif(
        (16, 16),
        &encode_av1_seq_hdr_obu(0, 65536, 65536, false, false, false, true, true, false),
        None,
    );
    let seq_full_hdr_bomb = build_test_avif(
        (16, 16),
        &encode_av1_seq_hdr_obu(0, 32768, 32768, false, false, false, true, true, true),
        None,
    );
    // 16000x16000 12-bit 4:4:4 + alpha: output alone is ~2.05 GB (< 3 GiB), while decoded planar
    // YUV + alpha + Rgba16 output reaches ~4.10 GB (> 3 GiB MAX_DECODE_ALLOC).
    let seq_12bit_i444_alpha_bomb = build_test_avif(
        (16, 16),
        &encode_av1_seq_hdr_obu(2, 16000, 16000, true, true, false, false, false, false),
        Some(&encode_av1_seq_hdr_obu(
            0, 16000, 16000, true, false, true, true, true, false,
        )),
    );
    let alpha_only_bomb = build_test_avif(
        (16, 16),
        &encode_av1_seq_hdr_obu(0, 16, 16, false, false, false, true, true, false),
        Some(&encode_av1_seq_hdr_obu(
            0, 65536, 65536, false, false, true, true, true, false,
        )),
    );

    #[cfg(feature = "avif-dav1d")]
    {
        for (label, bomb) in [
            ("avif ispe bomb", ispe_bomb),
            ("avif seq hdr 8bit bomb", seq_8bit_bomb),
            ("avif seq hdr full-header bomb", seq_full_hdr_bomb),
            ("avif 12bit 444 + alpha bomb", seq_12bit_i444_alpha_bomb),
            ("avif alpha-only bomb", alpha_only_bomb),
        ] {
            match validate_custom_cover(&bomb) {
                Err(CustomCoverReject::InvalidImage(msg)) => {
                    assert!(
                        msg.to_ascii_lowercase().contains("memory limit"),
                        "{label}: expected pre-decode memory limit error, got: {msg}"
                    );
                }
                other => panic!("{label}: expected InvalidImage, got {other:?}"),
            }

            let dims_err = image_dimensions(&bomb)
                .expect_err(&format!("{label}: image_dimensions must reject bomb"));
            assert!(
                dims_err.to_ascii_lowercase().contains("memory limit"),
                "{label}: image_dimensions expected memory limit error, got: {dims_err}"
            );

            let resize_err = ran(run(super::cached_or_generated_at(
                dir.path(),
                label,
                LONG_EDGE,
                Priority::Active,
                move || Ok(Some(bomb)),
            )))
            .expect_err(&format!("{label}: cached_or_generated_at must reject bomb"));
            assert!(
                resize_err.to_ascii_lowercase().contains("memory limit"),
                "{label}: cached_or_generated_at expected memory limit error, got: {resize_err}"
            );
        }

        // Large valid corpus dimensions (10200x14039 8-bit 4:2:0) fit within MAX_DECODE_ALLOC.
        let under_cap_coded =
            encode_av1_seq_hdr_obu(0, 10200, 14039, false, false, false, true, true, false);
        let under_cap = build_test_avif((10200, 14039), &under_cap_coded, None);
        assert_eq!(
            super::avif::check_decode_bounds(&under_cap),
            Ok(()),
            "10200x14039 8-bit 4:2:0 must fit within MAX_DECODE_ALLOC"
        );

        // Combined primary + alpha bound: each individual plane fits under 3 GiB, while
        // primary (14500x14500 12-bit 4:4:4) + alpha together exceed MAX_DECODE_ALLOC.
        let combined_alpha_bomb = build_test_avif(
            (16, 16),
            &encode_av1_seq_hdr_obu(2, 14500, 14500, true, true, false, false, false, false),
            Some(&encode_av1_seq_hdr_obu(
                0, 14500, 14500, true, false, true, true, true, false,
            )),
        );
        assert!(
            matches!(
                validate_custom_cover(&combined_alpha_bomb),
                Err(CustomCoverReject::InvalidImage(ref msg))
                    if msg.to_ascii_lowercase().contains("memory limit")
            ),
            "combined primary + alpha exceeding MAX_DECODE_ALLOC must be rejected pre-decode"
        );

        // `obu_extension_flag = 1` + `obu_has_size_field = 0` bomb.
        let seq_with_size =
            encode_av1_seq_hdr_obu(0, 65536, 65536, false, false, false, true, true, false);
        let mut ext_unsized_obu = vec![0x0c, 0x00]; // type 1, has_ext=1, has_size=0
        ext_unsized_obu.extend_from_slice(&seq_with_size[2..]);
        let ext_unsized_bomb = build_test_avif((16, 16), &ext_unsized_obu, None);
        assert!(
            matches!(
                validate_custom_cover(&ext_unsized_bomb),
                Err(CustomCoverReject::InvalidImage(ref msg))
                    if msg.to_ascii_lowercase().contains("memory limit")
            ),
            "extended unsized OBU sequence header bomb must be rejected pre-decode"
        );

        // Multi-extent `iloc` splitting the `OBU_SEQUENCE_HEADER` across two extents.
        let split_at = seq_with_size.len() / 2;
        let split_avif = {
            let mut ftyp = Vec::new();
            ftyp.extend_from_slice(b"avif");
            ftyp.extend_from_slice(&0u32.to_be_bytes());
            ftyp.extend_from_slice(b"avif");
            ftyp.extend_from_slice(b"mif1");
            let ftyp = bmff_box(b"ftyp", &ftyp);
            let hdlr = full_box(b"hdlr", 0, &[&[0u8; 4][..], b"pict", &[0u8; 13]].concat());
            let pitm = full_box(b"pitm", 0, &1u16.to_be_bytes());
            let mut infe = Vec::new();
            infe.extend_from_slice(&1u16.to_be_bytes());
            infe.extend_from_slice(&0u16.to_be_bytes());
            infe.extend_from_slice(b"av01\0");
            let iinf = full_box(
                b"iinf",
                0,
                &[&1u16.to_be_bytes()[..], &full_box(b"infe", 2, &infe)].concat(),
            );
            let make_split_iloc = |off1: u32, off2: u32| {
                let mut p = vec![0x44, 0x00];
                p.extend_from_slice(&1u16.to_be_bytes());
                p.extend_from_slice(&1u16.to_be_bytes());
                p.extend_from_slice(&0u16.to_be_bytes());
                p.extend_from_slice(&2u16.to_be_bytes());
                p.extend_from_slice(&off1.to_be_bytes());
                p.extend_from_slice(&(split_at as u32).to_be_bytes());
                p.extend_from_slice(&off2.to_be_bytes());
                p.extend_from_slice(&((seq_with_size.len() - split_at) as u32).to_be_bytes());
                full_box(b"iloc", 0, &p)
            };
            let meta_fixed = [&hdlr[..], &pitm, &iinf].concat();
            let iloc_len = make_split_iloc(0, 0).len();
            let mdat_off = (ftyp.len() + 12 + meta_fixed.len() + iloc_len + 8) as u32;
            let iloc = make_split_iloc(mdat_off, mdat_off + split_at as u32);
            let meta = full_box(b"meta", 0, &[meta_fixed, iloc].concat());
            let mdat = bmff_box(b"mdat", &seq_with_size);
            [ftyp.to_vec(), meta, mdat].concat()
        };
        assert!(
            matches!(
                validate_custom_cover(&split_avif),
                Err(CustomCoverReject::InvalidImage(ref msg))
                    if msg.to_ascii_lowercase().contains("memory limit")
            ),
            "multi-extent iloc split sequence header bomb must be rejected pre-decode"
        );
    }

    #[cfg(not(feature = "avif-dav1d"))]
    for (label, bomb) in [
        ("avif ispe bomb", ispe_bomb),
        ("avif seq hdr 8bit bomb", seq_8bit_bomb),
        ("avif seq hdr full-header bomb", seq_full_hdr_bomb),
        ("avif 12bit 444 + alpha bomb", seq_12bit_i444_alpha_bomb),
        ("avif alpha-only bomb", alpha_only_bomb),
    ] {
        assert!(
            matches!(
                validate_custom_cover(&bomb),
                Err(CustomCoverReject::UnsupportedMediaType(_))
            ),
            "{label}: default build must still report UnsupportedMediaType"
        );
    }
}

#[test]
fn cached_or_generated_at_resizes_and_orients_custom_covers_across_cover_edges() {
    use image::metadata::Orientation;

    let dir = tempdir_for_test();
    assert_eq!(
        cache_path_at(dir.path(), "same-key", LONG_EDGE, None),
        cache_path(dir.path(), "same-key", None)
    );

    let oriented_jpeg = with_exif_orientation(&marked_jpeg(800, 1200), 6);
    let png = page_of(800, 1200, image::ImageFormat::Png);
    let webp = page_of(800, 1200, image::ImageFormat::WebP);

    let inputs = [
        ("exif-jpeg", oriented_jpeg, true),
        ("png", png, false),
        ("webp", webp, false),
        #[cfg(feature = "avif-dav1d")]
        ("avif", avif_of(780, 16), false),
    ];

    for (kind, bytes, check_exif) in inputs {
        let sha = format!("custom-{kind}");
        for edge in COVER_LONG_EDGES {
            let generated = ran(run(super::cached_or_generated_at(
                dir.path(),
                &sha,
                edge,
                Priority::Active,
                {
                    let bytes = bytes.clone();
                    move || Ok(Some(bytes))
                },
            )))
            .unwrap_or_else(|e| panic!("{kind} at {edge}: {e}"))
            .expect("custom cover bytes");

            assert!(whole_jpeg(&generated), "{kind} at {edge}: whole JPEG");
            let decoded = image::load_from_memory(&generated).unwrap();
            assert_eq!(
                decoded.width().max(decoded.height()),
                edge,
                "{kind} at {edge}: long edge"
            );
            if check_exif {
                assert_eq!(marks_of(&generated), drawn_marks(6), "{kind} at {edge}");
                assert_eq!(
                    exif_of(&generated),
                    (Orientation::NoTransforms, false),
                    "{kind} at {edge}: no EXIF"
                );
                assert!(
                    decoded.width() > decoded.height(),
                    "{kind} at {edge}: orientation 6 turns 800x1200 to landscape"
                );
            }

            let expected_path = cache_path_at(dir.path(), &sha, edge, None);
            assert_eq!(
                std::fs::read(&expected_path).unwrap(),
                generated,
                "{kind} at {edge}: written to cache_path_at"
            );

            let hit = ran(run(super::cached_or_generated_at(
                dir.path(),
                &sha,
                edge,
                Priority::Active,
                move || panic!("{kind} at {edge}: cache hit must not invoke fetch"),
            )))
            .unwrap()
            .expect("cached cover");
            assert_eq!(hit, generated, "{kind} at {edge}: cache hit matches");
        }
    }

    // JXL covers (`lossy.jxl`, `alpha.jxl`) flow cleanly across all cover edges.
    for (kind, bytes, expected_edge) in [
        ("jxl-lossy", jxl_fixture("lossy.jxl"), 128),
        ("jxl-alpha", jxl_fixture("alpha.jxl"), 128),
    ] {
        for edge in COVER_LONG_EDGES {
            let generated = ran(run(super::cached_or_generated_at(
                dir.path(),
                kind,
                edge,
                Priority::Active,
                move || Ok(Some(bytes.to_vec())),
            )))
            .unwrap_or_else(|e| panic!("{kind} at {edge}: {e}"))
            .expect("custom jxl cover bytes");
            assert!(whole_jpeg(&generated), "{kind} at {edge}: whole JPEG");
            let decoded = image::load_from_memory(&generated).unwrap();
            assert_eq!(
                decoded.width().max(decoded.height()),
                expected_edge,
                "{kind} at {edge}: long edge"
            );
        }
    }
}

#[test]
fn malformed_ftypavif_headers_never_bypass_avif_gate_or_bounds() {
    let cases = [
        (
            "box_size=1 ftypavif trailing avif",
            b"\x00\x00\x00\x01ftypavif\x00\x00\x00\x00avif".as_slice(),
        ),
        (
            "box_size=1 ftypavif truncated",
            b"\x00\x00\x00\x01ftypavif\x00\x00\x00\x00".as_slice(),
        ),
        (
            "box_size=1 ftypavif non-avif payload",
            b"\x00\x00\x00\x01ftypavif\x00\x00\x00\x00xxxx".as_slice(),
        ),
        (
            "box_size=8 ftypavif",
            b"\x00\x00\x00\x08ftypavif\x00\x00\x00\x00avif".as_slice(),
        ),
        (
            "box_size=4 ftypavif",
            b"\x00\x00\x00\x04ftypavif\x00\x00\x00\x00avif".as_slice(),
        ),
    ];

    #[cfg(feature = "avif-dav1d")]
    for (label, bytes) in cases {
        match validate_custom_cover(bytes) {
            Err(CustomCoverReject::InvalidImage(msg)) => {
                assert!(
                    msg.contains("AVIF:"),
                    "{label}: expected pre-decode AVIF bounds error, got: {msg}"
                );
            }
            other => panic!("{label}: expected InvalidImage, got {other:?}"),
        }
        let dims_err = image_dimensions(bytes).expect_err(&format!(
            "{label}: image_dimensions must reject malformed AVIF"
        ));
        assert!(
            dims_err.contains("AVIF:"),
            "{label}: image_dimensions expected AVIF bounds error, got: {dims_err}"
        );
    }

    #[cfg(not(feature = "avif-dav1d"))]
    for (label, bytes) in cases {
        match validate_custom_cover(bytes) {
            Err(CustomCoverReject::UnsupportedMediaType(msg)) => {
                assert!(
                    msg.contains("avif-dav1d"),
                    "{label}: expected avif-dav1d refusal, got: {msg}"
                );
            }
            other => panic!("{label}: expected UnsupportedMediaType, got {other:?}"),
        }
    }
}

fn rewrite_ftyp_as_64bit(avif: &[u8], major: &[u8; 4]) -> Vec<u8> {
    let ftyp_len = u32::from_be_bytes(avif[0..4].try_into().unwrap()) as usize;
    assert_eq!(&avif[4..8], b"ftyp");
    assert!(
        ftyp_len >= 24,
        "fixture ftyp box ({ftyp_len} bytes) too small for 64-bit rewrite"
    );
    let mut out = avif.to_vec();
    out[0..4].copy_from_slice(&1u32.to_be_bytes());
    out[4..8].copy_from_slice(b"ftyp");
    out[8..16].copy_from_slice(&(ftyp_len as u64).to_be_bytes());
    out[16..20].copy_from_slice(major);
    out[20..24].copy_from_slice(&0u32.to_be_bytes());
    out
}

fn extended_64bit_ftyp_box(major: &[u8; 4], compat: &[u8]) -> Vec<u8> {
    let total_len = (24 + compat.len()) as u64;
    let mut out = Vec::with_capacity(total_len as usize);
    out.extend_from_slice(&1u32.to_be_bytes());
    out.extend_from_slice(b"ftyp");
    out.extend_from_slice(&total_len.to_be_bytes());
    out.extend_from_slice(major);
    out.extend_from_slice(&0u32.to_be_bytes());
    out.extend_from_slice(compat);
    out
}

#[test]
fn extended_64bit_ftyp_avif_and_bombs_follow_avif_bounds_check() {
    let valid = avif_of(16, 16);
    let valid_64_avif = rewrite_ftyp_as_64bit(&valid, b"avif");
    let seq_bomb = encode_av1_seq_hdr_obu(0, 65536, 65536, false, false, false, true, true, false);
    let bomb_64_avif = build_test_avif_with_ftyp(
        &extended_64bit_ftyp_box(b"avif", b""),
        (65536, 65536),
        &seq_bomb,
        None,
        None,
        &[],
    );
    let bomb_64_mif1 = build_test_avif_with_ftyp(
        &extended_64bit_ftyp_box(b"mif1", b"avif"),
        (65536, 65536),
        &seq_bomb,
        None,
        None,
        &[],
    );
    let heic_64 = extended_64bit_ftyp_box(b"mif1", b"heic");
    assert!(super::is_avif(&valid_64_avif));
    assert!(super::is_avif(&bomb_64_mif1));
    assert!(!super::is_avif(&heic_64));
    assert!(matches!(
        validate_custom_cover(&heic_64),
        Err(CustomCoverReject::UnsupportedMediaType(_))
    ));

    #[cfg(feature = "avif-dav1d")]
    {
        assert_eq!(
            validate_custom_cover(&valid_64_avif),
            Ok(()),
            "64-bit ftyp avif must validate under avif-dav1d"
        );

        for (label, bomb) in [
            ("64-bit ftyp avif bomb", bomb_64_avif.as_slice()),
            ("64-bit ftyp mif1+avif bomb", bomb_64_mif1.as_slice()),
        ] {
            match validate_custom_cover(bomb) {
                Err(CustomCoverReject::InvalidImage(msg)) => {
                    assert!(
                        msg.to_ascii_lowercase().contains("memory limit"),
                        "{label}: expected memory limit error, got: {msg}"
                    );
                }
                other => panic!("{label}: expected InvalidImage, got {other:?}"),
            }
            let dims_err = image_dimensions(bomb)
                .expect_err(&format!("{label}: image_dimensions must reject bomb"));
            assert!(
                dims_err.to_ascii_lowercase().contains("memory limit"),
                "{label}: image_dimensions expected memory limit error, got: {dims_err}"
            );
        }
    }

    #[cfg(not(feature = "avif-dav1d"))]
    for (label, bytes) in [
        ("64-bit ftyp avif", valid_64_avif.as_slice()),
        ("64-bit ftyp avif bomb", bomb_64_avif.as_slice()),
        ("64-bit ftyp mif1+avif bomb", bomb_64_mif1.as_slice()),
    ] {
        match validate_custom_cover(bytes) {
            Err(CustomCoverReject::UnsupportedMediaType(msg)) => {
                assert!(
                    msg.contains("avif-dav1d"),
                    "{label}: expected avif-dav1d refusal, got: {msg}"
                );
            }
            other => panic!("{label}: expected UnsupportedMediaType, got {other:?}"),
        }
    }
}
