//! Hashing a directory holds one page's bytes at a time (O344), and hashing a
//! file holds one buffer of it. No test of the digest's value can see either:
//! reading everything before hashing it gives the same digest. So these tests
//! read the process's peak resident memory across the hash instead. That peak
//! counts every thread in the process, which is why these are the only tests
//! in their binary, and why each holds [`ALONE`]: under `cargo test` another
//! test in the same binary would run beside it and count toward the peak.
//! Writing a counting global allocator instead would need `unsafe`, which the
//! workspace forbids.
#![cfg(target_os = "linux")]

use taiyaku_read::test_support::TempDir;

/// A field of `/proc/self/status`, in KiB.
fn status_kib(field: &str) -> u64 {
    let status = std::fs::read_to_string("/proc/self/status").expect("/proc/self/status reads");
    let line = status
        .lines()
        .find(|line| line.starts_with(field))
        .unwrap_or_else(|| panic!("/proc/self/status has no {field} line"));
    line.split_whitespace()
        .nth(1)
        .and_then(|kib| kib.parse().ok())
        .unwrap_or_else(|| panic!("{field} is not a count of KiB: {line}"))
}

/// Held by each test for as long as it runs, so that no two measure at once.
static ALONE: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Reset the peak resident set (`VmHWM`) to what is resident, and return it.
/// Writing 5 resets it, so what a test wrote before does not count. Without
/// it the peak cannot be read for the hash alone, so a kernel or container
/// that refuses the write fails the test rather than letting it pass
/// unmeasured.
fn peak_reset() -> u64 {
    std::fs::write("/proc/self/clear_refs", "5").unwrap_or_else(|e| {
        panic!("cannot reset the peak resident set through /proc/self/clear_refs: {e}")
    });
    status_kib("VmHWM:")
}

#[test]
fn a_folders_digest_holds_one_page_at_a_time() {
    const PAGE: usize = 4 << 20;
    const PAGES: usize = 16;
    let _alone = ALONE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let folder = TempDir::new("digest-memory");
    for i in 0..PAGES {
        let fill = u8::try_from(i).expect("sixteen pages fit a byte");
        std::fs::write(folder.join(format!("{i:02}.jpg")), vec![fill; PAGE])
            .expect("a page is written");
    }

    let before = peak_reset();
    let digest = taiyaku_read::member_digest(&folder);
    let peak = status_kib("VmHWM:");
    digest.expect("the folder hashes");

    // The loop holds one page, and at most one more should the allocator not
    // hand the freed buffer back; holding every page holds all sixteen. Four
    // pages' worth sits far from both, so neither the allocator nor the
    // kernel's accounting can move a right loop over it or a wrong one under.
    let page_kib = u64::try_from(PAGE / 1024).expect("a page's KiB fit a u64");
    let held = peak.saturating_sub(before);
    assert!(
        held < 4 * page_kib,
        "hashing {PAGES} pages of {page_kib} KiB raised the peak by {held} KiB: \
         more than one page was held at once"
    );
}

/// A file's digest is taken through a buffer of fixed size, whatever the
/// file's: an archive of several hundred megabytes is hashed at every first
/// scan, and by each worker of the fingerprint pass at once.
#[test]
fn a_files_digest_holds_one_buffer_of_it() {
    const PIECE: usize = 64 << 10;
    const PIECES: usize = 1024;
    let _alone = ALONE
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let scratch = TempDir::new("digest-memory-file");
    let path = scratch.join("volume.cbz");
    // Written a piece at a time, so that no buffer the file's size is left
    // with the allocator for a hash that reads the file whole to be handed
    // without the peak moving.
    let mut file = std::fs::File::create(&path).expect("the file is created");
    for i in 0..PIECES {
        let fill = u8::try_from(i % 251).expect("under 251");
        std::io::Write::write_all(&mut file, &vec![fill; PIECE]).expect("a piece is written");
    }
    drop(file);

    let before = peak_reset();
    let digest = taiyaku_read::member_digest(&path);
    let peak = status_kib("VmHWM:");
    digest.expect("the file hashes");

    // The file is 64 MiB and the buffer far under one: an eighth of the file
    // sits far from both, as four pages do above.
    let file_kib = u64::try_from(PIECE * PIECES / 1024).expect("a file's KiB fit a u64");
    let held = peak.saturating_sub(before);
    assert!(
        held < file_kib / 8,
        "hashing a file of {file_kib} KiB raised the peak by {held} KiB: \
         more than a buffer of it was held at once"
    );
}
