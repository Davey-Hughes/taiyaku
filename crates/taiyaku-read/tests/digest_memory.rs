//! Hashing a folder holds one page's bytes at a time (O344). No test of the
//! digest's value can see that: reading every page before hashing them gives
//! the same digest. So this test reads the process's peak resident memory
//! across the hash instead. That peak counts every thread in the process, which
//! is why this is the only test in its binary: under `cargo test` another test
//! in the same binary would run beside it and count toward the peak. Writing a
//! counting global allocator instead would need `unsafe`, which the workspace
//! forbids.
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

#[test]
fn a_folders_digest_holds_one_page_at_a_time() {
    const PAGE: usize = 4 << 20;
    const PAGES: usize = 16;
    let folder = TempDir::new("digest-memory");
    for i in 0..PAGES {
        let fill = u8::try_from(i).expect("sixteen pages fit a byte");
        std::fs::write(folder.join(format!("{i:02}.jpg")), vec![fill; PAGE])
            .expect("a page is written");
    }

    // Writing 5 resets the peak (VmHWM) to what is resident now, so the
    // pages written above do not count. Without it the peak cannot be read
    // for the hash alone, so a kernel or container that refuses the write
    // fails this test rather than letting it pass unmeasured.
    std::fs::write("/proc/self/clear_refs", "5").unwrap_or_else(|e| {
        panic!("cannot reset the peak resident set through /proc/self/clear_refs: {e}")
    });
    let before = status_kib("VmHWM:");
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
