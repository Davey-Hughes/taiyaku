# Explicit symlink cycle detection in directory walkers (O791)

Both recursive directory walkers (`taiyaku_cli::inventory::totals_at` and
`taiyaku_library::scan::measure_dir`) rely on `MAX_DEPTH = 32` to catch symlink
cycles. On Linux, when mount namespaces are created concurrently, a retried
path lookup retains its first walk's symlink hop count and can hit `ELOOP` from
21 hops upward — below 32. `Path::is_dir()` swallows `ELOOP` as `false`
(silently truncating the walk) or `read_dir` fails with raw `ELOOP`. A
two-link-per-level cycle beneath real directories hits `ELOOP` even on a quiet
machine.

## Approaches

1. **Lower `MAX_DEPTH` to 19** so a one-link cycle stays within 40 hops across
   two walks. Rejected: still breaks on multi-hop symlinks or symlinked root
   paths, and lowers the legal tree depth ceiling.
2. **Keep `MAX_DEPTH = 32` and canonicalize every directory** to track visited
   ancestors. Rejected: adds `realpath` path-walk syscalls on every directory
   during library scans over NFS.
3. **Keep `MAX_DEPTH = 32` and track active ancestors by `(dev, ino)` on Unix
   (with `canonicalize` fallback on non-Unix), plus propagate `ELOOP` from
   `metadata`** (chosen). `scan::measure_dir` already calls `metadata` on each
   directory and `is_dir()` already stats each entry, so `(dev, ino)` adds zero
   extra syscalls on Unix while catching cycles on their first revisit (1–2
   hops).

## Behavior

- Keep `MAX_DEPTH = 32` as the hard recursion ceiling for non-cyclic trees.
  Depth errors report `"nested past 32 directories deep"`.
- Maintain an active ancestor stack (push on entering a directory's child
  recursion, pop on return) keyed by `(dev, ino)` on Unix (`MetadataExt`) and
  canonical path on non-Unix.
- Refuse any directory whose ID is already in the ancestor stack with a hard
  error naming `"symlink cycle"` and the offending path (and ancestor path).
- Inspect `std::fs::metadata` on child entries instead of calling
  `Path::is_dir()`. Treat `std::io::ErrorKind::FilesystemLoop` (`ELOOP`) as a
  hard `"symlink cycle"` error rather than silently treating the entry as a
  non-directory. Preserve existing behavior for all other metadata errors
  (such as dangling symlinks).
- Pop ancestors on return so non-cyclic sibling or DAG symlinks continue to
  walk normally.
- In `scan.rs`, propagate cycle errors like `TooDeep` (never caught as
  `Unreadable`), so `scan_root` always records `last_scan_status = "failed"`.
  Respect dotfile skipping and `excluder` / `nested` skips before descending
  into a child directory.

## Scope and constraints

- Touch only `crates/taiyaku-cli/src/inventory.rs` (and its tests),
  `crates/taiyaku-library/src/scan.rs` (and its tests), and `docs/status.md`
  (close O791 and update counts). Leave `taiyaku-read/src/pages.rs` out of
  scope.
- Rust MSRV 1.92, edition 2024, `unsafe_code = "forbid"`, no new crates,
  pedantic Clippy clean, comment-guard clean.
- Use "directory", never "folder", in docs, comments, and new code.

## Verification

- TDD for both walkers: direct self-loop, two-link cycle beneath 11 real
  directories, direct symlink-to-symlink `ELOOP` loop (`a -> b -> a`),
  non-cyclic sibling symlink, dangling symlink, `MAX_DEPTH = 32` boundary (at
  limit and past limit), and `last_scan_status = "failed"` in `scan.rs`.
- Hand-apply defects to prove each new test fails before trusting it.
- Full local gate (`scripts/check-all.sh`) and whole-branch review before PR.
