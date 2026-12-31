use super::*;
use crate::test_support::TempDir;

#[test]
fn bounded_archive_reads_charge_packed_bytes_and_leave_other_codecs_to_ordinary_reads() {
    use std::io::Write as _;
    use zip::CompressionMethod::{Deflated, Stored, Zstd};

    let dir = TempDir::new("bounded-zip-input");
    let path = dir.join("figures.zip");
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    for (name, method) in [
        ("stored.png", Stored),
        ("deflated.png", Deflated),
        ("bad-crc.png", Deflated),
        ("zstd.png", Zstd),
    ] {
        let options = zip::write::SimpleFileOptions::default().compression_method(method);
        zip.start_file(name, options).unwrap();
        zip.write_all(b"x").unwrap();
    }
    zip.finish().unwrap();

    let (packed, bad_crc_offset) = {
        let mut zip = zip::ZipArchive::new(File::open(&path).unwrap()).unwrap();
        let packed = zip.by_name("deflated.png").unwrap().compressed_size();
        let bad = zip.by_name("bad-crc.png").unwrap();
        assert_eq!(bad.compressed_size(), packed);
        (
            packed,
            usize::try_from(bad.central_header_start()).unwrap() + 16,
        )
    };
    assert!(packed > 2, "deflate framing outweighs the one-byte output");
    let mut archive = std::fs::read(&path).unwrap();
    archive[bad_crc_offset] ^= 1;
    std::fs::write(&path, archive).unwrap();

    let mut remaining = packed;
    let over_member_cap = archive_page_bounded(&path, "deflated.png", packed - 1, &mut remaining);
    assert!(
        over_member_cap.is_none(),
        "packed size exceeds the member cap"
    );
    assert_eq!(remaining, packed, "rejected before reading the member");

    let mut remaining = packed - 1;
    let over_total_cap = archive_page_bounded(&path, "deflated.png", 512, &mut remaining);
    assert!(
        over_total_cap.is_none(),
        "packed size exceeds the remaining budget"
    );
    assert_eq!(remaining, packed - 1);

    let mut remaining = packed * 2;
    assert!(archive_page_bounded(&path, "bad-crc.png", 512, &mut remaining).is_none());
    assert_eq!(remaining, packed, "CRC failure still costs packed bytes");
    let page = archive_page_bounded(&path, "deflated.png", 512, &mut remaining).unwrap();
    assert_eq!(page.bytes, b"x");
    assert_eq!(remaining, 0, "both reads exhausted the budget");

    let mut remaining = 512;
    assert!(archive_page_bounded(&path, "zstd.png", 512, &mut remaining).is_none());
    assert_eq!(remaining, 512, "rejected codec is never opened");
    assert_eq!(archive_page(&path, "zstd.png").unwrap().bytes, b"x");
    let page = archive_page_bounded(&path, "stored.png", 512, &mut remaining).unwrap();
    assert_eq!(page.bytes, b"x");
}

#[test]
fn a_versioned_page_read_requires_the_matching_zip_stamp() {
    let dir = TempDir::new("zip-stamp");
    let original = crate::test_support::cbz_pages(&dir, "original.cbz", 1, 0);
    let replacement = crate::test_support::cbz_pages(&dir, "replacement.cbz", 2, 5);
    let expected = FileStamp::of_path(&original).unwrap();
    assert_ne!(FileStamp::of_path(&replacement).unwrap(), expected);
    assert_eq!(
        archive_page_at(&original, "000.png", expected)
            .unwrap()
            .name,
        "000.png"
    );
    let error = archive_page_at(&replacement, "000.png", expected)
        .expect_err("the replacement is a different archive");
    assert!(error.contains("archive changed while reading"), "{error}");
    assert_eq!(
        archive_page(&replacement, "000.png").unwrap().name,
        "000.png"
    );
}

/// A member that yields no pages is almost always a mistake, and saying
/// nothing about it is the worst possible response. The error has to name
/// what it found instead.
#[test]
fn a_member_with_no_pages_says_what_it_found_instead() {
    let dir = TempDir::new("nopages");
    std::fs::write(dir.join("cover.psd"), b"not an image we read").unwrap();
    std::fs::write(dir.join("notes.txt"), b"hello").unwrap();

    let error = read_member(&dir).unwrap_err();
    assert!(error.contains("no page images"), "unhelpful: {error}");
    assert!(
        error.contains("psd"),
        "should name what it skipped: {error}"
    );
}

/// The message someone actually sees. "invalid Zip archive: could not find
/// EOCD" tells a person holding a perfectly good 7-Zip file nothing they
/// can act on; naming the format tells them exactly what happened and that
/// converting it will work.
#[test]
fn reading_a_seven_zip_archive_says_so() {
    let dir = TempDir::new("container");
    let path = dir.join("container.cb7");
    std::fs::write(&path, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04]).unwrap();

    let error = read_member(&path).unwrap_err();
    assert!(error.contains("7-Zip"), "unhelpful error: {error}");
}

/// A build that reads no PDF refuses one by name and says the build is why,
/// through every function that opens a member, as it refuses a RAR, and never
/// as a corrupt cbz.
#[cfg(not(pdf))]
#[test]
fn a_pdf_is_refused_by_name_without_a_pdf_backend() {
    assert_eq!(unsupported_container(b"%PDF-1.7\n"), Some("a PDF"));
    let dir = TempDir::new("no-pdf-backend");
    let path = dir.join("volume.pdf");
    std::fs::write(&path, b"%PDF-1.7\n").unwrap();
    let refusals = [
        ("member_pages", member_pages(&path).map(|_| ())),
        ("member_page_names", member_page_names(&path).map(|_| ())),
        ("member_page", member_page(&path, 0).map(|_| ())),
        (
            "member_unread_entries",
            member_unread_entries(&path).map(|_| ()),
        ),
        (
            "member_entry",
            member_entry(&path, "ComicInfo.xml").map(|_| ()),
        ),
        (
            "read_edition",
            read_edition(std::slice::from_ref(&path)).map(|_| ()),
        ),
    ];
    for (call, got) in refusals {
        let Err(error) = got else {
            panic!("{call}: not refused");
        };
        assert!(
            error.contains(&format!(
                "{}: this is a PDF, and this build of taiyaku reads no PDF (it was built without the pdf-hayro feature)",
                path.display()
            )),
            "{call}: {error}"
        );
    }
}

/// A build that reads no PDF counts none: the count is refused as the member
/// is, naming the build as why, and is not one to try later.
#[cfg(not(pdf))]
#[test]
fn a_pdf_is_counted_as_unreadable_without_a_pdf_backend() {
    let dir = TempDir::new("no-pdf-backend-count");
    let path = dir.join("colours.pdf");
    std::fs::copy(crate::test_support::pdf_fixture("colours.pdf").path, &path).unwrap();
    assert_eq!(
        count_member(&path),
        Err(CountFailure::Unreadable(format!(
            "{}: this is a PDF, and this build of taiyaku reads no PDF (it was built without the pdf-hayro feature)",
            path.display()
        )))
    );
}

/// With a PDF backend, a PDF is no unsupported container: the backend answers.
#[cfg(pdf)]
#[test]
fn a_pdf_header_is_left_to_the_pdf_backend() {
    assert_eq!(unsupported_container(b"%PDF-1.7\n"), None);
}

/// Extensions lie in both directions: a zip is often named `.cbr`, and a
/// real 7-Zip archive is often named `.cbz`. Reporting "invalid Zip
/// archive: could not find EOCD" to someone holding a perfectly good
/// 7-Zip file tells them nothing they can act on, so the leading bytes
/// decide what the error says.
#[test]
fn an_unreadable_container_is_named_by_its_leading_bytes() {
    let seven_zip = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04];
    let mut tar = vec![0u8; 512];
    tar[257..262].copy_from_slice(b"ustar");
    let zip = [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00];

    assert_eq!(unsupported_container(&seven_zip), Some("a 7-Zip archive"));
    assert_eq!(unsupported_container(&tar), Some("a tar archive"));
    // Zip is supported, so it is not something to complain about.
    assert_eq!(unsupported_container(&zip), None);
}

const RAR5_HEADER: &[u8] = b"Rar!\x1a\x07\x01\x00";
const RAR4_HEADER: &[u8] = b"Rar!\x1a\x07\x00";

/// The owner's ruling: a build that reads no RAR refuses one by name and says
/// the build is why, through every function that opens a member, and never as
/// a corrupt cbz.
#[cfg(not(rar))]
#[test]
fn a_rar_header_is_refused_without_a_rar_backend() {
    assert_eq!(unsupported_container(RAR5_HEADER), Some("a RAR archive"));
    assert_eq!(unsupported_container(RAR4_HEADER), Some("a RAR archive"));

    let dir = TempDir::new("no-rar-backend");
    for (name, header) in [("rar5.cbz", RAR5_HEADER), ("rar4.cbz", RAR4_HEADER)] {
        let path = dir.join(name);
        std::fs::write(&path, header).unwrap();
        let refusals = [
            ("member_pages", member_pages(&path).map(|_| ())),
            ("member_page_names", member_page_names(&path).map(|_| ())),
            ("member_page", member_page(&path, 0).map(|_| ())),
            (
                "member_unread_entries",
                member_unread_entries(&path).map(|_| ()),
            ),
            (
                "member_entry",
                member_entry(&path, "ComicInfo.xml").map(|_| ()),
            ),
            (
                "read_edition",
                read_edition(std::slice::from_ref(&path)).map(|_| ()),
            ),
        ];
        for (call, got) in refusals {
            let Err(error) = got else {
                panic!("{name}: {call}: not refused");
            };
            assert!(error.contains("a RAR archive"), "{name}: {call}: {error}");
            assert!(
                error.contains("this build of taiyaku reads no RAR"),
                "{name}: {call}: {error}"
            );
            assert!(
                !error.contains("not a readable cbz"),
                "{name}: {call}: {error}"
            );
        }
    }
}

/// With a RAR backend, a RAR is no unsupported container: the backend answers.
#[cfg(rar)]
#[test]
fn a_rar_header_is_left_to_the_rar_backend() {
    assert_eq!(unsupported_container(RAR5_HEADER), None);
    assert_eq!(unsupported_container(RAR4_HEADER), None);
}

/// Only a RAR or a PDF is refused for the build's sake: no build reads a 7-Zip
/// or a tar, so their refusal says what taiyaku reads instead.
#[test]
fn a_container_no_build_reads_is_not_refused_for_want_of_a_rar_backend() {
    let mut tar = vec![0u8; 512];
    tar[257..262].copy_from_slice(b"ustar");
    let seven_zip = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04];
    for (kind, header) in [
        ("a 7-Zip archive", &seven_zip[..]),
        ("a tar archive", &tar[..]),
    ] {
        let mut source = header;
        let error =
            refuse_unsupported_container(&mut source, Path::new("volume.cbz")).expect_err(kind);
        assert!(
            error.contains(&format!("this is {kind}. taiyaku reads zip-based archives")),
            "{error}"
        );
    }
}

/// The signature sits at bytes 257..262, so 262 bytes is exactly enough to
/// read it. A guard asking for 263 would call a 262-byte buffer unrecognised;
/// `get` asks for what it reads.
///
/// No real tar is this short — one header block is 512 bytes — but a bound
/// that is one out is worth removing rather than pinning, and a slice guard
/// written as arithmetic is a thing a test has to keep honest.
#[test]
fn the_tar_signature_is_read_from_the_shortest_buffer_that_holds_it() {
    let mut exact = vec![0u8; 262];
    exact[257..262].copy_from_slice(b"ustar");
    assert_eq!(unsupported_container(&exact), Some("a tar archive"));

    let mut one_short = vec![0u8; 261];
    one_short[256..261].copy_from_slice(b"ustar");
    assert_eq!(
        unsupported_container(&one_short),
        None,
        "too short to hold the signature at its offset, whatever it contains"
    );
}

/// A page prints as its name and size. Deriving `Debug` would dump several
/// megabytes of JPEG into any failure that touches one, which is why it is
/// hand-written — and a hand-written impl is code, so it can be wrong.
#[test]
fn a_page_prints_as_its_name_and_size_rather_than_its_bytes() {
    let page = Page {
        name: "p1.jpg".into(),
        bytes: vec![0xFF, 0xD8, 0xFF, 0xE0],
    };
    assert_eq!(format!("{page:?}"), "Page(p1.jpg, 4 bytes)");
}

/// Two independent reasons to skip an entry, and they must stay
/// independent. A resource fork is `__MACOSX/…` whether or not its
/// basename begins with a dot, and a dotfile is a dotfile wherever it
/// sits — so the test needs one of each that the *other* rule would keep.
///
/// `__MACOSX/p1.jpg` is the discriminating one: the usual resource fork is
/// `__MACOSX/._p1.jpg`, which both rules reject, and an archive holding
/// only those cannot tell the two conditions apart.
#[test]
fn a_resource_fork_and_a_dotfile_are_each_skipped_on_their_own_account() {
    let dir = TempDir::new("skips");
    let path = cbz(
        &dir,
        "skips.cbz",
        &[
            "__MACOSX/p1.jpg",
            ".hidden.jpg",
            "__MACOSX/._p2.jpg",
            "p1.jpg",
            "p2.jpg",
        ],
    );

    let pages = read_member(&path).unwrap();
    let names: Vec<&str> = pages.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(
        names,
        ["p1.jpg", "p2.jpg"],
        "a fork with an ordinary basename and a dotfile outside a fork are both skipped"
    );
}

/// A file is hashed a buffer at a time, so its digest is pinned over a file
/// several buffers long that ends partway through one, of bytes that repeat
/// on no buffer's length: a piece hashed twice, left out, or hashed past the
/// bytes read moves it. Computed outside this crate, as the test below says
/// why: `hashlib.sha256(bytes(i % 251 for i in range(3 * 65536 + 5)))`.
#[test]
fn a_files_digest_is_the_same_taken_a_buffer_at_a_time() {
    const LEN: usize = 3 * 65_536 + 5;
    assert!(
        LEN > 2 * HASH_BUFFER && !LEN.is_multiple_of(HASH_BUFFER),
        "the fixture: several buffers and part of one"
    );
    let scratch = TempDir::new("digest-buffers");
    let file = scratch.join("long.cbz");
    let bytes: Vec<u8> = (0..LEN)
        .map(|i| u8::try_from(i % 251).expect("under 251"))
        .collect();
    std::fs::write(&file, bytes).unwrap();
    assert_eq!(
        member_digest(&file).unwrap(),
        "9937582fc9d65ea246b1bf6c8cdb8951b0c260f394854366097033af709f86f7"
    );
}

/// The digest is what tells a reader the archive was replaced, so a stub
/// returning a constant would report every member as unchanged forever.
/// Pinned against a hash computed outside this crate rather than against
/// `Sha256` called a second time here, which would agree with any bug both
/// copies shared.
///
/// A directory hashes its pages' bytes in order, not the directory itself,
/// so the same bytes split across two files must not collide with them
/// concatenated in one.
#[test]
fn a_members_digest_is_the_hash_of_its_content() {
    let scratch = TempDir::new("digest");
    let file = scratch.join("digest.bin");
    std::fs::write(&file, b"taiyaku page").unwrap();
    let got = member_digest(&file).unwrap();
    assert_eq!(
        got, "e7a8b30f8c6591c8e3341e1f6b0b4f6658cfe5b09b048dafabeaf9ef113622bd",
        "sha256 of the file's bytes"
    );

    let dir = TempDir::new("digest-dir");
    std::fs::write(dir.join("1.jpg"), b"taiyaku ").unwrap();
    std::fs::write(dir.join("2.jpg"), b"pageone").unwrap();
    let got = member_digest(&dir).unwrap();
    assert_eq!(
        got, "ce663f7c43b7eb8989b012dfa7c8183eb4e052b8ac0f178b87132354b02b8d72",
        "sha256 over the pages' bytes in reading order, joined"
    );

    let dir = TempDir::new("digest-natural");
    std::fs::write(dir.join("10.jpg"), b"tenth page").unwrap();
    std::fs::write(dir.join("2.jpg"), b"second page ").unwrap();
    std::fs::write(dir.join("notes.txt"), b"not a page").unwrap();
    let got = member_digest(&dir).unwrap();
    assert_eq!(
        got, "3faade3f03e7555923d6f1ff175aa1c31d4cef893ea5ef6e45b409205ac0b1de",
        "sha256 of `second page tenth page`: 2.jpg, then 10.jpg, and no notes.txt"
    );

    let empty = TempDir::new("digest-empty");
    let got = member_digest(&empty).unwrap();
    assert_eq!(
        got, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "sha256 of nothing, for a folder with no pages"
    );

    // A page that lists but cannot be read back: a link to nothing.
    #[cfg(unix)]
    {
        let broken = TempDir::new("digest-broken");
        std::fs::write(broken.join("1.jpg"), b"a page").unwrap();
        std::os::unix::fs::symlink(broken.join("gone"), broken.join("2.jpg")).unwrap();
        let error = member_digest(&broken).unwrap_err();
        assert!(
            error.starts_with(&format!("{}: ", broken.join("2.jpg").display())),
            "names the page it could not read, then why: {error}"
        );
    }
}

/// What the fingerprint pass's large-page lock rests on (O686): each page
/// comes to the guard opened and sized, with none of its bytes read, and is
/// read whole before the guard returns. The guard here rewrites the page in
/// place before it reads, which the open file sees, and again after, which it
/// must not; so the digest is the rewritten bytes' only if the read happens
/// inside the guard, and the size each page brings is the one it had before.
#[test]
fn a_guarded_digest_reads_each_page_inside_its_guard() {
    use sha2::{Digest, Sha256};
    use std::io::Write as _;

    let rewrite = |page: &Path, bytes: &[u8]| {
        // Truncated and written through, so the file the digest opened, which
        // this does not replace, holds the new bytes.
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(page)
            .unwrap();
        file.write_all(bytes).unwrap();
    };
    let dir = TempDir::new("digest-guarded");
    std::fs::write(dir.join("10.jpg"), b"tenth page").unwrap();
    std::fs::write(dir.join("2.jpg"), b"second page ").unwrap();
    std::fs::write(dir.join("notes.txt"), b"not a page").unwrap();
    let mut seen = Vec::new();
    let got = member_digest_guarded(&dir, &mut |page, size, read| {
        let name = page.file_name().unwrap().to_string_lossy().into_owned();
        rewrite(page, format!("inside {name} ").as_bytes());
        read()?;
        rewrite(page, b"after the guard");
        seen.push((name, size));
        Ok(())
    })
    .unwrap();
    assert_eq!(
        seen,
        [
            ("2.jpg".to_owned(), Some(12)),
            ("10.jpg".to_owned(), Some(10)),
        ],
        "each page once, in reading order, with its size before the guard"
    );
    let want: String = Sha256::digest(b"inside 2.jpg inside 10.jpg ")
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    assert_eq!(
        got, want,
        "the bytes the pages held inside their guards, and none from after"
    );

    // The digest is `member_digest`'s, whose test above pins the pages, their
    // order and the bytes: the same folder through both.
    let dir = TempDir::new("digest-guarded-same");
    std::fs::write(dir.join("10.jpg"), b"tenth page").unwrap();
    std::fs::write(dir.join("2.jpg"), b"second page ").unwrap();
    assert_eq!(
        member_digest_guarded(&dir, &mut |_, _, read| read()).unwrap(),
        member_digest(&dir).unwrap(),
        "a guard that only reads gives member_digest's digest"
    );

    // What the guard returns is the page's result, and a page it does not
    // read is not left out of the digest unremarked.
    let refused = member_digest_guarded(&dir, &mut |_, _, _| Err("refused".to_owned()));
    assert_eq!(refused, Err("refused".to_owned()), "the guard's error");
    let unread = member_digest_guarded(&dir, &mut |_, _, _| Ok(())).unwrap_err();
    assert!(
        unread.starts_with(&format!("{}: ", dir.join("2.jpg").display())),
        "names the page its guard did not read: {unread}"
    );
    let twice = member_digest_guarded(&dir, &mut |_, _, read| {
        read()?;
        read()
    })
    .unwrap_err();
    assert!(
        twice.starts_with(&format!("{}: ", dir.join("2.jpg").display())),
        "names the page its guard read twice: {twice}"
    );

    // A single file is hashed with no call to the guard.
    let file = dir.join("10.jpg");
    let mut called = false;
    let got = member_digest_guarded(&file, &mut |_, _, read| {
        called = true;
        read()
    })
    .unwrap();
    assert!(!called, "a file's digest takes no page guard");
    assert_eq!(got, member_digest(&file).unwrap(), "the file's digest");

    // A folder with no pages calls no guard and hashes to the digest of nothing.
    let empty = TempDir::new("digest-guarded-empty");
    let mut called = false;
    let got = member_digest_guarded(&empty, &mut |_, _, read| {
        called = true;
        read()
    })
    .unwrap();
    assert!(!called, "no page, no guard");
    assert_eq!(
        got, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "sha256 of nothing"
    );
}

/// Write a cbz whose entries are stored in the order given.
fn cbz(dir: &Path, name: &str, entries: &[&str]) -> PathBuf {
    use std::io::Write;
    let path = dir.join(name);
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    for entry in entries {
        zip.start_file(*entry, zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(entry.as_bytes()).unwrap();
    }
    zip.finish().unwrap();
    path
}

/// Two rules a reader of the sidecar has to implement identically or every
/// lookup is wrong, so they are guarantees of the format rather than
/// details of this reader — see `docs/sidecar.md`, "How a member becomes
/// pages".
///
/// Central-directory order is whatever the packer happened to write, so a
/// reader iterating entries as stored can get a different page sequence from
/// one that sorts by name. And a `ComicInfo.xml` is not a page and must not
/// shift the numbering.
#[test]
fn entries_are_pages_in_name_order_whatever_order_they_were_stored_in() {
    let dir = TempDir::new("order");
    let path = cbz(
        &dir,
        "order.cbz",
        &["p10.jpg", "ComicInfo.xml", "p2.jpg", "p1.jpg"],
    );

    let pages = read_member(&path).unwrap();
    let names: Vec<&str> = pages.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(names, ["p1.jpg", "p2.jpg", "p10.jpg"]);
}

/// Sorting on the basename rather than the whole path scatters an edition
/// with a directory per chapter beyond recovery, and the corpus holds the case:
/// Go-Toubun's Full Colour edition nests pages under `Chapter 15 - …/` and
/// carries a `ZBlank (1).jpg` in each directory. On the basename every
/// chapter's blank sorts to the front and the chapters interleave.
#[test]
fn nested_pages_sort_on_the_whole_path_not_the_basename() {
    let dir = TempDir::new("nested");
    let path = cbz(
        &dir,
        "nested.cbz",
        &[
            "Chapter 2/001.jpg",
            "Chapter 1/ZBlank (1).jpg",
            "Chapter 1/001.jpg",
        ],
    );

    let pages = read_member(&path).unwrap();
    let names: Vec<&str> = pages.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(
        names,
        [
            "Chapter 1/001.jpg",
            "Chapter 1/ZBlank (1).jpg",
            "Chapter 2/001.jpg"
        ],
        "chapter 1 must finish before chapter 2 begins"
    );
}

/// Archive page order is the natural order of the decoded names, so a name
/// has to come back as the one the packer wrote. A valid UTF-8 name whose
/// entry leaves the UTF-8 flag clear is still that name; read through
/// codepage 437 it would sort as mojibake.
#[test]
fn a_utf8_page_name_without_the_utf8_flag_lists_under_its_real_name() {
    let dir = TempDir::new("unflagged");
    let path = cbz(&dir, "unflagged.cbz", &["カラー版.jpg"]);
    clear_utf8_flag(&path);

    let pages = read_member(&path).unwrap();
    let names: Vec<&str> = pages.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(names, ["カラー版.jpg"]);
}

/// A page whose name is not UTF-8 still decodes, through codepage 437. If
/// decoding could fail, the page would drop out of the sequence and every
/// page after it would move to the index before.
#[test]
fn a_codepage_437_page_name_lists_in_its_sort_position() {
    let dir = TempDir::new("cp437");
    let path = cp437_cbz(&dir);

    let pages = read_member(&path).unwrap();
    let names: Vec<&str> = pages.iter().map(|p| p.name.as_str()).collect();
    assert_eq!(names, ["001.jpg", "002 été.jpg", "003.jpg"]);
    assert_eq!(
        pages[1].bytes, b"two",
        "the decoded name reads back its own entry"
    );
}

/// Write a three-page cbz whose middle page is named in codepage 437
/// bytes, `002 été.jpg` once decoded, with the UTF-8 flag clear.
fn cp437_cbz(dir: &Path) -> PathBuf {
    use std::io::Write as _;
    const CP437_NAME: &[u8] = b"002 \x82t\x82.jpg";
    const PLACEHOLDER: &str = "002 _t_.jpg";
    let path = dir.join("cp437.cbz");
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    for (name, bytes) in [
        ("001.jpg", b"one"),
        (PLACEHOLDER, b"two"),
        ("003.jpg", b"tri"),
    ] {
        zip.start_file(name, zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(bytes).unwrap();
    }
    zip.finish().unwrap();
    let mut raw = std::fs::read(&path).unwrap();
    let sites: Vec<usize> = raw
        .windows(PLACEHOLDER.len())
        .enumerate()
        .filter(|(_, window)| *window == PLACEHOLDER.as_bytes())
        .map(|(at, _)| at)
        .collect();
    assert_eq!(sites.len(), 2, "the local header and the central directory");
    for at in sites {
        raw[at..at + CP437_NAME.len()].copy_from_slice(CP437_NAME);
    }
    std::fs::write(&path, &raw).unwrap();
    path
}

/// Clear the UTF-8 flag, general purpose bit 11, in a one-entry archive's
/// local header and central directory header. `ZipWriter` sets it for every
/// non-ASCII name and has no option to leave it clear. The flag word sits at
/// offset 6 of the local header (APPNOTE.TXT §4.3.7) and offset 8 of the
/// central directory header (§4.3.12).
fn clear_utf8_flag(path: &Path) {
    const UTF8: u16 = 1 << 11;
    let mut raw = std::fs::read(path).unwrap();
    for (signature, offset) in [([0x50, 0x4B, 0x03, 0x04], 6), ([0x50, 0x4B, 0x01, 0x02], 8)] {
        let field = raw
            .windows(4)
            .position(|w| w == signature)
            .expect("the header")
            + offset;
        let flags = u16::from_le_bytes([raw[field], raw[field + 1]]);
        // Without this the patch could be a no-op and the test would prove
        // nothing about an unflagged name.
        assert_ne!(flags & UTF8, 0, "the writer set the flag this clears");
        raw[field..field + 2].copy_from_slice(&(flags & !UTF8).to_le_bytes());
    }
    std::fs::write(path, &raw).unwrap();
}

/// **A scan's walk reads an archive the same for four hundred pages as for
/// four**: sniffing its format and listing its pages each read only the
/// central directory, through one buffer. A walk that opened each entry's
/// local header, or parsed the directory unbuffered, reads once or more per
/// page, a round trip each over a network share.
///
/// The test runs itself again as a child under `strace`, as O104's tests do,
/// sniffing and listing each archive, and counts the reads on its own path.
#[cfg(target_os = "linux")]
#[test]
fn listing_an_archive_reads_no_more_for_four_hundred_pages_than_for_four() {
    const CHILD: &str = "TAIYAKU_TEST_PAGES_LISTING_READS_CHILD";
    const COUNTS: [u32; 2] = [4, 400];
    if let Some(dir) = std::env::var_os(CHILD) {
        for count in COUNTS {
            let path = Path::new(&dir).join(format!("{count}.cbz"));
            assert_eq!(
                crate::sniff(&path),
                Ok(crate::Format::Zip),
                "{}",
                path.display()
            );
            assert_eq!(member_pages(&path), Ok(count), "{}", path.display());
        }
        return;
    }

    let scratch = TempDir::new("listing-reads");
    // Canonical, because strace prints the path behind each descriptor.
    let dir = std::fs::canonicalize(&scratch).unwrap();
    for count in COUNTS {
        numbered_cbz(&dir, count);
    }

    let log = crate::test_support::strace(
        "pages::tests::listing_an_archive_reads_no_more_for_four_hundred_pages_than_for_four",
        (CHILD, dir.as_os_str()),
        "read,pread64",
        &dir.join("strace.log"),
    );
    let [four, four_hundred] =
        COUNTS.map(|count| reads_of(&log, &dir.join(format!("{count}.cbz"))));
    eprintln!("reads: {four} for 4 pages, {four_hundred} for 400 pages");
    assert!(
        four > 0,
        "no read of the four-page archive was seen, so the counts prove nothing:\n{log}"
    );
    assert_eq!(
        four_hundred, four,
        "listing 400 pages read {four_hundred} times where 4 pages read {four}"
    );
}

/// Write a cbz of `count` stored pages named `p001.jpg` onward.
///
/// Each page carries 128 bytes so that even the smallest archive is longer
/// than the 512-byte header `open_archive` sniffs: a shorter file costs that
/// sniff a second read, at end of file, and the counts would differ by it.
#[cfg(target_os = "linux")]
fn numbered_cbz(dir: &Path, count: u32) -> PathBuf {
    use std::io::Write as _;
    let path = dir.join(format!("{count}.cbz"));
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for n in 1..=count {
        zip.start_file(format!("p{n:03}.jpg"), stored).unwrap();
        zip.write_all(&[0; 128]).unwrap();
    }
    zip.finish().unwrap();
    assert!(
        std::fs::metadata(&path).unwrap().len() > 512,
        "{} must outlast the header sniff",
        path.display()
    );
    path
}

/// How many `read` and `pread64` calls in an `strace -y` log were made on
/// `file`, whose path strace prints after the descriptor.
#[cfg(target_os = "linux")]
fn reads_of(log: &str, file: &Path) -> usize {
    let on_file = format!("<{}>", file.display());
    log.lines()
        .filter(|line| {
            ["read(", "pread64("].iter().any(|call| {
                line.split_once(call).is_some_and(|(before, args)| {
                    (before.is_empty() || before.ends_with(' '))
                        && args
                            .trim_start_matches(|c: char| c.is_ascii_digit())
                            .starts_with(&on_file)
                })
            })
        })
        .count()
}

/// The listing reads each entry from the central directory, never its local
/// header, so for a well-formed archive it must list exactly what reading
/// through each local header listed. Every fixture the order and skip tests
/// use is here, plus a directory entry named like an image, and a middle
/// page `by_index` refuses: flagged encrypted, AES-encrypted, AES with its
/// flag clear, and in a method `zip` cannot decode. All but the AES page are
/// each kept out by one check alone, so each fails when its check goes.
#[test]
fn a_central_directory_listing_matches_one_read_through_each_local_header() {
    let dir = TempDir::new("central");
    let unflagged = cbz(&dir, "unflagged.cbz", &["カラー版.jpg"]);
    clear_utf8_flag(&unflagged);
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let aes = stored.with_aes_encryption(zip::AesMode::Aes256, "password");
    let flagged = middle_page_cbz(&dir, "flagged.cbz", stored);
    edit_middle_headers(&flagged, FLAGS, |flags| flags | ENCRYPTED);
    let aes_unflagged = middle_page_cbz(&dir, "aes-unflagged.cbz", aes);
    edit_middle_headers(&aes_unflagged, FLAGS, |flags| {
        assert_ne!(flags & ENCRYPTED, 0, "the writer flagged its AES page");
        flags & !ENCRYPTED
    });
    let jpeg_method = middle_page_cbz(&dir, "jpeg-method.cbz", stored);
    edit_middle_headers(&jpeg_method, METHOD, |_| WINZIP_JPEG);
    let archives = [
        cbz(
            &dir,
            "order.cbz",
            &["p10.jpg", "ComicInfo.xml", "p2.jpg", "p1.jpg"],
        ),
        cbz(
            &dir,
            "nested.cbz",
            &[
                "Chapter 2/001.jpg",
                "Chapter 1/ZBlank (1).jpg",
                "Chapter 1/001.jpg",
            ],
        ),
        cbz(
            &dir,
            "skips.cbz",
            &[
                "__MACOSX/p1.jpg",
                ".hidden.jpg",
                "__MACOSX/._p2.jpg",
                "p1.jpg",
                "p2.jpg",
            ],
        ),
        unflagged,
        cp437_cbz(&dir),
        directory_entry_cbz(&dir),
        flagged,
        middle_page_cbz(&dir, "aes.cbz", aes),
        aes_unflagged,
        jpeg_method,
    ];

    let differing: Vec<String> = archives
        .iter()
        .filter_map(|path| {
            let expected = listed_through_each_local_header(path);
            assert!(!expected.is_empty(), "{} lists no page", path.display());
            let listed = member_page_names(path).unwrap();
            (listed != expected).then(|| {
                format!(
                    "{}: listed {listed:?}, by_index {expected:?}",
                    path.display()
                )
            })
        })
        .collect();
    assert!(
        differing.is_empty(),
        "the listing differs from one read through each local header:\n{}",
        differing.join("\n")
    );
}

/// Write a cbz holding a directory entry `scans.png/` beside its pages.
fn directory_entry_cbz(dir: &Path) -> PathBuf {
    use std::io::Write as _;
    let path = dir.join("directory.cbz");
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    let options = zip::write::SimpleFileOptions::default();
    zip.add_directory("scans.png/", options).unwrap();
    for name in ["scans.png/002.png", "001.png"] {
        zip.start_file(name, options).unwrap();
        zip.write_all(name.as_bytes()).unwrap();
    }
    zip.finish().unwrap();
    path
}

/// General purpose bit 0, set on an encrypted entry (APPNOTE.TXT §4.4.4).
const ENCRYPTED: u16 = 1;
/// WinZip's JPEG compression method, one `zip` cannot decode.
const WINZIP_JPEG: u16 = 96;
/// A header field's offset from the local header's signature and from the
/// central directory header's (APPNOTE.TXT §4.3.7, §4.3.12).
const FLAGS: (usize, usize) = (6, 8);
const METHOD: (usize, usize) = (8, 10);

/// Write a cbz of `p1.jpg`, `p2.jpg` and `p3.jpg`, stored, with the middle
/// page written with `middle`.
fn middle_page_cbz(dir: &Path, name: &str, middle: zip::write::SimpleFileOptions) -> PathBuf {
    use std::io::Write as _;
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let path = dir.join(name);
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    for (page, options) in [("p1.jpg", stored), ("p2.jpg", middle), ("p3.jpg", stored)] {
        zip.start_file(page, options).unwrap();
        zip.write_all(page.as_bytes()).unwrap();
    }
    zip.finish().unwrap();
    path
}

/// Rewrite one 16-bit field of `p2.jpg`'s local and central headers in a
/// cbz from [`middle_page_cbz`], to what `edit` makes of its value.
fn edit_middle_headers(path: &Path, (local, central): (usize, usize), edit: impl Fn(u16) -> u16) {
    let fields = {
        let zip = zip::ZipArchive::new(File::open(path).unwrap()).unwrap();
        let entry = zip.by_index_data(1).unwrap();
        assert_eq!(entry.name().unwrap(), "p2.jpg");
        [
            usize::try_from(entry.header_start()).unwrap() + local,
            usize::try_from(entry.central_header_start()).unwrap() + central,
        ]
    };
    let mut raw = std::fs::read(path).unwrap();
    for at in fields {
        let value = u16::from_le_bytes([raw[at], raw[at + 1]]);
        raw[at..at + 2].copy_from_slice(&edit(value).to_le_bytes());
    }
    std::fs::write(path, &raw).unwrap();
}

/// An archive's page names as listing found them by opening each entry's
/// local header: `by_index`, then the filters and sort `page_names_from`
/// applies. The oracle for the central-directory listing.
fn listed_through_each_local_header(path: &Path) -> Vec<String> {
    let mut zip = zip::ZipArchive::new(File::open(path).unwrap()).unwrap();
    let mut names: Vec<String> = (0..zip.len())
        .filter_map(|i| {
            let entry = zip.by_index(i).ok()?;
            if !entry.is_file() {
                return None;
            }
            let name = entry.name().ok()?.into_owned();
            if name.starts_with("__MACOSX") || name.rsplit('/').next()?.starts_with('.') {
                return None;
            }
            is_page_name(&name).then_some(name)
        })
        .collect();
    names.sort_by(|a, b| natural_cmp(a, b));
    names
}

/// An entry whose local header does not parse is still a page: it is
/// listed in its sort position, and reading it fails naming it. Dropping it
/// from the list instead would move every later page to the index before,
/// so a bookmark or an alignment past it would land on the wrong page.
#[test]
fn an_entry_whose_local_header_is_damaged_is_listed_and_fails_when_read() {
    const LOCAL_HEADER: [u8; 4] = [0x50, 0x4B, 0x03, 0x04];
    let dir = TempDir::new("damaged");
    let path = cbz(&dir, "damaged.cbz", &["p3.jpg", "p2.jpg", "p1.jpg"]);
    let mut raw = std::fs::read(&path).unwrap();
    let headers: Vec<usize> = raw
        .windows(4)
        .enumerate()
        .filter(|(_, window)| *window == LOCAL_HEADER)
        .map(|(at, _)| at)
        .collect();
    assert_eq!(headers.len(), 3, "one local header per entry");
    // The second stored entry is p2.jpg, the middle page.
    raw[headers[1]..headers[1] + 4].copy_from_slice(b"XXXX");
    std::fs::write(&path, &raw).unwrap();

    assert_eq!(
        member_page_names(&path).unwrap(),
        ["p1.jpg", "p2.jpg", "p3.jpg"],
        "the damaged page keeps its place"
    );
    let error = member_page(&path, 1).unwrap_err();
    assert!(
        error.contains(&path.display().to_string()) && error.contains("p2.jpg"),
        "the error names the archive and the page: {error}"
    );
    assert_eq!(member_page(&path, 0).unwrap().bytes, b"p1.jpg");
    assert_eq!(member_page(&path, 2).unwrap().bytes, b"p3.jpg");
}

/// What `serve` does on every page request. Reading the whole edition to
/// answer "give me page 47" is hundreds of megabytes for one JPEG, so the
/// index has to be addressable directly — and it has to land on the same
/// page `read_member` would give at that position, or the server and the
/// aligner disagree about what page 47 is.
#[test]
fn a_page_reads_by_index_in_the_order_read_member_gives() {
    let dir = TempDir::new("byindex");
    let path = cbz(
        &dir,
        "byindex.cbz",
        &["p10.jpg", "ComicInfo.xml", "p2.jpg", "p1.jpg"],
    );

    let names = member_page_names(&path).unwrap();
    let second = member_page(&path, 1).unwrap();
    let whole = read_member(&path).unwrap();
    assert_eq!(names, ["p1.jpg", "p2.jpg", "p10.jpg"]);
    assert_eq!(second.name, "p2.jpg");
    assert_eq!(second.bytes, b"p2.jpg");
    assert_eq!(
        names,
        whole.iter().map(|p| p.name.clone()).collect::<Vec<_>>(),
        "names must agree with what read_member sequences"
    );
}

/// What the book-image route does with the listing it keeps: each listed
/// name reads the page its index does, and a name the archive lacks is an
/// error rather than another page.
#[test]
fn a_page_reads_by_its_listed_name_as_by_its_index() {
    let dir = TempDir::new("byname");
    let path = cbz(
        &dir,
        "byname.cbz",
        &["p10.jpg", "ComicInfo.xml", "p2.jpg", "p1.jpg"],
    );

    let names = member_page_names(&path).unwrap();
    for (index, name) in names.iter().enumerate() {
        let by_name = archive_page(&path, name).unwrap();
        let by_index = member_page(&path, u32::try_from(index).unwrap()).unwrap();
        assert_eq!(
            (&by_name.name, &by_name.bytes),
            (&by_index.name, &by_index.bytes)
        );
    }
    assert!(
        archive_page(&path, "P1.jpg").is_err(),
        "names match exactly"
    );
}

/// `docs/sidecar.md` rule 1: a sidecar's `members` array *is* the page
/// order and must not be re-sorted, because its paths are relative to the
/// sidecar and may point into unrelated trees. `read_edition` sorts — it is
/// handed shell globs, which are not in reading order — so a caller holding
/// a sidecar needs the other one, and the two must be demonstrably
/// different or the second is just a renamed call.
#[test]
fn a_sidecars_member_order_is_the_page_order_and_is_not_re_sorted() {
    // Named so that natural order is the reverse of the order given.
    let dir = TempDir::new("given-b");
    let b = cbz(&dir, "given-b.cbz", &["b1.jpg"]);
    let a = cbz(&dir, "given-a.cbz", &["a1.jpg"]);
    let as_given = vec![b.clone(), a.clone()];

    let in_order = read_members_in_order(&as_given).unwrap();
    let sorted = read_edition(&as_given).unwrap();
    assert_eq!(
        in_order.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(),
        ["b1.jpg", "a1.jpg"],
        "the array order is the page order"
    );
    assert_eq!(
        sorted.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(),
        ["a1.jpg", "b1.jpg"],
        "read_edition sorts, which is right for a glob and wrong for a sidecar"
    );
}

/// `member_pages` is the path `align` takes to record a member's page
/// count, and it lists rather than reads. Listing that went straight to
/// `ZipArchive::new` would report a RAR file — the single most common thing
/// to find behind a `.cbr`, or behind a `.cbz` that lies — as "not a
/// readable cbz" while reading the same file says "this is a RAR archive".
/// Same file, same tool, two answers, and the useful one on the path nobody
/// takes.
#[test]
fn counting_a_rar_archives_pages_names_the_format() {
    let dir = TempDir::new("count-container");
    let path = dir.join("count-container.cbz");
    std::fs::write(&path, b"Rar!\x1a\x07\x01\x00").unwrap();

    let counted = member_pages(&path).unwrap_err();
    let listed = member_page_names(&path).unwrap_err();
    let addressed = member_page(&path, 0).unwrap_err();
    for error in [&counted, &listed, &addressed] {
        assert!(error.contains("RAR"), "unhelpful error: {error}");
    }
}

/// Every ordering test above builds a cbz; this one covers the directory
/// branches of `member_page_names` and `member_page`, including
/// `strip_prefix`, which turns an absolute path into a member-relative name.
/// Without this test, `strip_prefix` regressing to leave the temp-dir
/// prefix in page names, or a nested directory sorting on the wrong key,
/// would still pass every other test in this file.
#[test]
fn a_directory_page_reads_by_index_in_the_order_read_member_gives() {
    let dir = TempDir::new("dir-byindex");
    std::fs::create_dir_all(dir.join("Chapter 1")).unwrap();
    std::fs::create_dir_all(dir.join("Chapter 2")).unwrap();
    std::fs::write(dir.join("Chapter 2/001.jpg"), b"Chapter 2/001.jpg").unwrap();
    std::fs::write(
        dir.join("Chapter 1/ZBlank (1).jpg"),
        b"Chapter 1/ZBlank (1).jpg",
    )
    .unwrap();
    std::fs::write(dir.join("Chapter 1/001.jpg"), b"Chapter 1/001.jpg").unwrap();

    let names = member_page_names(&dir).unwrap();
    let second = member_page(&dir, 1).unwrap();
    let whole = read_member(&dir).unwrap();
    assert_eq!(
        names,
        [
            "Chapter 1/001.jpg",
            "Chapter 1/ZBlank (1).jpg",
            "Chapter 2/001.jpg"
        ],
        "chapter 1 must finish before chapter 2 begins, and names must be member-relative"
    );
    assert_eq!(
        second.name, "Chapter 1/ZBlank (1).jpg",
        "a directory page's name must be member-relative too"
    );
    assert_eq!(second.bytes, b"Chapter 1/ZBlank (1).jpg");
    assert_eq!(
        names,
        whole.iter().map(|p| p.name.clone()).collect::<Vec<_>>(),
        "names must agree with what read_member sequences"
    );
}

/// The signature a duplicate set is settled by is a list of page sizes, so
/// this has to agree with `read_edition` on *which* entries are pages, on
/// what order they come in, and on how big each one is. Uncompressed, not
/// as stored: an archive and a directory holding one scan must produce the
/// same list, which is the whole point of signing pages rather than files.
#[test]
fn page_sizes_are_uncompressed_in_reading_order_and_skip_non_pages() {
    let dir = TempDir::new("sizes");
    let path = cbz(
        &dir,
        "sizes.cbz",
        &["p10.jpg", "ComicInfo.xml", "p2.jpg", "p1.jpg"],
    );

    let pages = read_member(&path).unwrap();
    let sizes = member_page_sizes(&path).unwrap();
    let expected: Vec<u64> = pages.iter().map(|p| p.bytes.len() as u64).collect();
    assert_eq!(sizes, expected, "sizes must match the bytes actually read");
    assert_eq!(sizes.len(), 3, "ComicInfo.xml is not a page");
}

/// The property the duplicate signature rests on: repackaging a scan from
/// loose images into a cbz must not change what it signs as.
#[test]
fn a_directory_and_an_archive_of_the_same_pages_size_identically() {
    let dir = TempDir::new("sizes-dir");
    for entry in ["p1.jpg", "p2.jpg", "p10.jpg"] {
        std::fs::write(dir.join(entry), entry.as_bytes()).unwrap();
    }
    // Stored in a different order, as a repacker would.
    let archive_dir = TempDir::new("sizes-arc");
    let archive = cbz(
        &archive_dir,
        "sizes-arc.cbz",
        &["p10.jpg", "p2.jpg", "p1.jpg"],
    );

    let from_dir = member_page_sizes(&dir).unwrap();
    let from_archive = member_page_sizes(&archive).unwrap();
    assert_eq!(from_dir, from_archive);
    assert_eq!(from_dir, vec![6, 6, 7], "p1.jpg, p2.jpg, p10.jpg by length");
}

/// Same declared size as the probe the project notes record: ~2 GiB for an
/// entry whose real content is a handful of bytes.
const OVERSTATED: u32 = 0x7FFF_FFF0;

/// Build a cbz and patch its first entry's central-directory
/// uncompressed-size field to `declared`, a lie — the same thing a
/// hostile or corrupt `.cbz` would carry — rather than reimplementing
/// the read path against a mock. Shared by both capacity-ceiling tests
/// below, so `read_archive`'s and `member_page`'s identical clamp are
/// proven against identically-constructed evidence.
///
/// The central directory's uncompressed-size field sits at offset 24 of
/// the 46-byte fixed header that follows the `PK\x01\x02` signature
/// (APPNOTE.TXT §4.3.12). Patched, not the local file header, because
/// `entry.size()` reads the central directory — patching only that one
/// leaves the entry's actual stored bytes untouched, so an overstated
/// size still reads correctly.
fn lying_size_cbz(dir: &Path, name: &str, entries: &[&str], declared: u32) -> PathBuf {
    let path = cbz(dir, name, entries);
    let mut raw = std::fs::read(&path).unwrap();
    let central_directory = raw
        .windows(4)
        .position(|w| w == [0x50, 0x4B, 0x01, 0x02])
        .expect("a central directory file header");
    let size_field = central_directory + 24;
    raw[size_field..size_field + 4].copy_from_slice(&declared.to_le_bytes());
    std::fs::write(&path, &raw).unwrap();
    path
}

/// A literal, not `MAX_ENTRY_CAPACITY_HINT` itself: asserting
/// `capacity() <= MAX_ENTRY_CAPACITY_HINT` passes for *any* ceiling at or
/// above the declared lie — raise the constant to 4 GiB and the assertion
/// still goes green, having proved nothing about whether the clamp does
/// anything useful. This bound sits comfortably above the 32 MiB ceiling
/// (allocator rounding, and room to retune the ceiling within its own order
/// of magnitude without editing this test) and 30-fold below the ~2 GiB lie,
/// so it still catches a regression that quietly enlarges the ceiling or
/// drops the clamp outright.
const RESERVATION_CEILING: usize = 64 * 1024 * 1024;

/// The path `read_archive` takes: every page in the member, collected at
/// once. See `MAX_ENTRY_CAPACITY_HINT`'s doc comment for why that makes
/// the per-entry ceiling matter in aggregate too.
#[test]
fn a_declared_size_far_past_reality_does_not_reserve_past_the_ceiling() {
    let dir = TempDir::new("lying-size");
    let path = lying_size_cbz(&dir, "lying-size.cbz", &["p1.jpg"], OVERSTATED);

    let pages = read_member(&path).unwrap();
    assert_eq!(pages.len(), 1);
    assert_eq!(
        pages[0].bytes, b"p1.jpg",
        "the real bytes must still be read correctly despite the lie"
    );
    assert!(
        pages[0].bytes.capacity() < RESERVATION_CEILING,
        "a declared ~2 GiB must not reserve anywhere near it; got {} bytes reserved",
        pages[0].bytes.capacity()
    );
}

/// The path `taiyaku-serve` actually calls on every page request: one
/// entry, addressed by index, never the whole archive. `read_archive`
/// and `member_page` carry the identical
/// `entry.size().min(MAX_ENTRY_CAPACITY_HINT)` clamp, and a change that
/// broke the clamp on `member_page` alone (a copy-paste that dropped the
/// `.min()`, say) would otherwise ship with the suite green, on the one path
/// a server request actually reaches.
#[test]
fn a_lying_member_page_does_not_reserve_past_the_ceiling_either() {
    let dir = TempDir::new("lying-size-member-page");
    let path = lying_size_cbz(&dir, "lying-size-member-page.cbz", &["p1.jpg"], OVERSTATED);

    let page = member_page(&path, 0).unwrap();
    assert_eq!(
        page.bytes, b"p1.jpg",
        "the real bytes must still be read correctly despite the lie"
    );
    assert!(
        page.bytes.capacity() < RESERVATION_CEILING,
        "a declared ~2 GiB must not reserve anywhere near it; got {} bytes reserved",
        page.bytes.capacity()
    );
}

/// The triple `for_each_member_page`'s local-header caller relies on:
/// natural order (not stored order — this archive is written 002 first),
/// the real uncompressed size of each entry, and its crc32.
///
/// Deflated deliberately, as most of this corpus's entries are: the point of
/// this function is that it never inflates one to answer.
#[test]
fn member_page_entries_reads_names_sizes_and_crcs_from_an_archive() {
    let dir = TempDir::new("entries-archive");
    let path = dir.join("entries-archive.cbz");
    {
        use std::io::Write as _;
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        let options = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated);
        for (name, bytes) in [("002.jpg", &b"second page"[..]), ("001.jpg", &b"first"[..])] {
            zip.start_file(name, options).unwrap();
            zip.write_all(bytes).unwrap();
        }
        zip.finish().unwrap();
    }

    let entries = member_page_entries(&path).unwrap();
    assert_eq!(
        entries.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
        vec!["001.jpg", "002.jpg"]
    );
    assert_eq!(entries[0].size, 5);
    assert_eq!(entries[1].size, 11);
    assert_eq!(entries[0].crc32, crc32fast::hash(b"first"));
    assert_eq!(entries[1].crc32, crc32fast::hash(b"second page"));
}

/// A directory member's entries, hashed and sized from the bytes actually
/// read rather than left to trust the filesystem — both fields checked on
/// both entries, since a zeroed or wrong `size` here would otherwise pass
/// undetected.
#[test]
fn member_page_entries_hashes_a_directory_members_pages() {
    let dir = TempDir::new("entries-dir");
    std::fs::create_dir_all(dir.join("member/ch1")).unwrap();
    std::fs::write(dir.join("member/ch1/002.jpg"), b"two").unwrap();
    std::fs::write(dir.join("member/ch1/001.jpg"), b"one").unwrap();
    // Not a page, and must not become an entry.
    std::fs::write(dir.join("member/ComicInfo.xml"), b"<x/>").unwrap();

    let entries = member_page_entries(&dir.join("member")).unwrap();
    // The whole path relative to the member, not the basename — `docs/sidecar.md`.
    assert_eq!(
        entries.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
        vec!["ch1/001.jpg", "ch1/002.jpg"]
    );
    assert_eq!(entries[0].size, 3, "\"one\" is 3 bytes");
    assert_eq!(entries[1].size, 3, "\"two\" is 3 bytes");
    assert_eq!(entries[0].crc32, crc32fast::hash(b"one"));
    assert_eq!(entries[1].crc32, crc32fast::hash(b"two"));
}

/// The path a download's local-header writer takes: one archive open, one
/// page in memory at a time, each handed to `f` with the entry that
/// describes it.
#[test]
fn for_each_member_page_visits_every_page_in_order_with_its_entry() {
    let dir = TempDir::new("each-page");
    let path = dir.join("each-page.cbz");
    {
        use std::io::Write as _;
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        for (name, bytes) in [("001.jpg", &b"one"[..]), ("002.jpg", &b"two"[..])] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .unwrap();
            zip.write_all(bytes).unwrap();
        }
        zip.finish().unwrap();
    }

    let mut seen: Vec<(String, u64, Vec<u8>)> = Vec::new();
    for_each_member_page(&path, &mut |entry, bytes| {
        seen.push((entry.name.clone(), entry.size, bytes.to_vec()));
        Ok(())
    })
    .unwrap();
    assert_eq!(
        seen,
        vec![
            ("001.jpg".to_string(), 3, b"one".to_vec()),
            ("002.jpg".to_string(), 3, b"two".to_vec()),
        ]
    );
}

/// `f`'s `Err` stops the walk on the spot: a client that hung up must not
/// cost the rest of the volume.
#[test]
fn for_each_member_page_stops_at_the_first_refusal() {
    let dir = TempDir::new("each-stop");
    let path = dir.join("each-stop.cbz");
    {
        use std::io::Write as _;
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        for name in ["001.jpg", "002.jpg", "003.jpg"] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .unwrap();
            zip.write_all(b"x").unwrap();
        }
        zip.finish().unwrap();
    }

    let mut count = 0usize;
    let refused = for_each_member_page(&path, &mut |_, _| {
        count += 1;
        if count == 2 {
            Err("the caller gave up".to_string())
        } else {
            Ok(())
        }
    });
    assert_eq!(refused, Err("the caller gave up".to_string()));
    // The third page was never read: a download whose client hung up must not
    // keep inflating the rest of the volume.
    assert_eq!(count, 2);
}

/// Pinned so it cannot be "tidied up" back to symmetry:
/// `for_each_member_page` must report the real byte count `read_to_end`
/// produced, not the central directory's declared `uncompressed_size`. `zip`
/// fails a read that runs past that field, but a corrupt or hand-edited
/// archive can overstate it and still read back cleanly, crc32 and all, so
/// reporting the declared size would hand `f` an entry whose `size`
/// disagreed with the `bytes` beside it.
///
/// `member_page_entries` must keep reporting the declared lie on the very
/// same file: it is the planning function, and reading page data to verify
/// the size would destroy the property it exists for. The two are supposed
/// to disagree on a lying archive — that disagreement is what lets a later
/// plan-vs-stream comparison catch an archive that changed mid-download.
#[test]
fn for_each_member_page_reports_the_real_size_while_member_page_entries_keeps_the_declared_lie() {
    let dir = TempDir::new("lying-size-for-each");
    let path = lying_size_cbz(&dir, "lying-size-for-each.cbz", &["p1.jpg"], OVERSTATED);

    let mut seen: Vec<PageEntry> = Vec::new();
    for_each_member_page(&path, &mut |entry, _bytes| {
        seen.push(entry.clone());
        Ok(())
    })
    .unwrap();
    let planned = member_page_entries(&path).unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(
        seen[0].size,
        b"p1.jpg".len() as u64,
        "for_each_member_page must report the real byte count, not the declared lie"
    );
    assert_eq!(
        planned[0].size,
        u64::from(OVERSTATED),
        "member_page_entries is the planning function and must keep reporting \
         the declared lie, or the plan-vs-stream comparison can never catch one"
    );
}

/// The other direction of the lie: data that runs past its declared size
/// fails the read, so the walk returns the error and `f` never receives a
/// page cut to what the archive claimed.
#[test]
fn for_each_member_page_refuses_an_entry_holding_more_than_it_declares() {
    let dir = TempDir::new("understated-size-for-each");
    let path = lying_size_cbz(&dir, "understated-size-for-each.cbz", &["p1.jpg"], 1);

    let mut seen: Vec<PageEntry> = Vec::new();
    let read = for_each_member_page(&path, &mut |entry, _bytes| {
        seen.push(entry.clone());
        Ok(())
    });
    let error = read.expect_err("an entry holding more than it declares must fail the read");
    assert!(
        error.contains("p1.jpg"),
        "the error names the entry: {error}"
    );
    assert!(seen.is_empty(), "no page reaches `f`: {seen:?}");
}

/// `member_entry` is what `taiyaku-cli::credits` reads `ComicInfo.xml`
/// through, so this pins the one property that function relies on: it
/// finds a non-page entry `page_names_from` would have filtered out, and
/// reads back the bytes of that entry specifically rather than whichever
/// happened to be first.
#[test]
fn member_entry_finds_a_named_archive_entry_among_pages_and_reads_its_own_bytes() {
    let dir = TempDir::new("member-entry");
    let path = cbz(
        &dir,
        "member-entry.cbz",
        &["p1.jpg", "ComicInfo.xml", "p2.jpg"],
    );

    let found = member_entry(&path, "ComicInfo.xml").unwrap();
    let missing = member_entry(&path, "Nonexistent.xml").unwrap();
    assert_eq!(
        found,
        Some(b"ComicInfo.xml".to_vec()),
        "`cbz`'s helper writes each entry's own name as its bytes, so this \
             also proves the *matched* entry was read rather than any other"
    );
    assert_eq!(
        missing, None,
        "an entry that is not there is absent, not an error"
    );
}

/// A scanning tool's own case convention for the file name is not
/// anything this crate controls, so the match must not depend on it.
#[test]
fn member_entry_matches_an_archive_entrys_name_case_insensitively() {
    let dir = TempDir::new("member-entry-case");
    let path = cbz(&dir, "member-entry-case.cbz", &["comicinfo.xml"]);

    let found = member_entry(&path, "ComicInfo.xml").unwrap();
    assert_eq!(found, Some(b"comicinfo.xml".to_vec()));
}

/// An entry `zip` will not open is no match, so a later entry of the name is
/// found past it, and an archive holding no other has none: a locked
/// `ComicInfo.xml` is an archive without one, never an error.
#[test]
fn member_entry_passes_over_an_entry_that_will_not_open() {
    use std::io::Write as _;
    let dir = TempDir::new("member-entry-locked");
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let locked = stored.with_aes_encryption(zip::AesMode::Aes256, "password");
    let write = |name: &str, entries: &[(&str, zip::write::SimpleFileOptions)]| {
        let path = dir.join(name);
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        for (entry, options) in entries {
            zip.start_file(*entry, *options).unwrap();
            zip.write_all(entry.as_bytes()).unwrap();
        }
        zip.finish().unwrap();
        path
    };

    let both = write(
        "both.cbz",
        &[("comicinfo.xml", locked), ("ComicInfo.XML", stored)],
    );
    assert_eq!(
        member_entry(&both, "ComicInfo.xml").unwrap(),
        Some(b"ComicInfo.XML".to_vec())
    );
    let alone = write("alone.cbz", &[("comicinfo.xml", locked)]);
    assert_eq!(member_entry(&alone, "ComicInfo.xml").unwrap(), None);
}

/// A reader counting the seeks made through it.
struct Seeks<R> {
    inner: R,
    seeks: std::rc::Rc<std::cell::Cell<usize>>,
}

impl<R: Read> Read for Seeks<R> {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        self.inner.read(buffer)
    }
}

impl<R: Seek> Seek for Seeks<R> {
    fn seek(&mut self, to: std::io::SeekFrom) -> std::io::Result<u64> {
        self.seeks.set(self.seeks.get() + 1);
        self.inner.seek(to)
    }
}

/// An entry is found by name in the central directory the open already
/// parsed, and only one of that name is opened: opening an entry seeks to its
/// local header, a round trip on a network share, and a volume holds hundreds
/// of pages before its `ComicInfo.xml`.
#[test]
fn finding_an_entry_opens_none_of_another_name() {
    use std::io::Write as _;
    const PAGES: usize = 64;
    let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for page in 0..PAGES {
        zip.start_file(
            format!("p{page:03}.jpg"),
            zip::write::SimpleFileOptions::default(),
        )
        .unwrap();
        zip.write_all(b"page").unwrap();
    }
    zip.start_file("ComicInfo.xml", zip::write::SimpleFileOptions::default())
        .unwrap();
    zip.write_all(b"info").unwrap();
    let bytes = zip.finish().unwrap().into_inner();

    let seeks = std::rc::Rc::default();
    let mut zip = zip::ZipArchive::new(Seeks {
        inner: std::io::Cursor::new(bytes),
        seeks: std::rc::Rc::clone(&seeks),
    })
    .unwrap();
    seeks.set(0);
    assert_eq!(
        entry_named(&mut zip, "comicinfo.xml").as_deref(),
        Some("ComicInfo.xml")
    );
    assert!(
        seeks.get() < PAGES / 8,
        "{} seeks to find one entry among {PAGES} pages",
        seeks.get()
    );
    seeks.set(0);
    assert_eq!(entry_named(&mut zip, "Nonexistent.xml"), None);
    assert_eq!(seeks.get(), 0, "no entry of the name, so none opened");
}

/// The directory branch of `member_entry` — an alt edition stored as loose
/// files rather than a `.cbz` — must find the same named entry the
/// archive branch does.
#[test]
fn member_entry_reads_a_directory_members_own_file() {
    let dir = TempDir::new("member-entry-dir");
    std::fs::write(dir.join("001.jpg"), b"page").unwrap();
    std::fs::write(dir.join("ComicInfo.xml"), b"<ComicInfo/>").unwrap();

    let found = member_entry(&dir, "ComicInfo.xml").unwrap();
    let missing = member_entry(&dir, "Nonexistent.xml").unwrap();
    assert_eq!(found, Some(b"<ComicInfo/>".to_vec()));
    assert_eq!(missing, None);
}

/// Deliberately not a recursive walk: unlike `directory_page_paths`,
/// which descends into an edition's chapter directories to find images,
/// `member_entry` only looks beside the pages at the member's own level —
/// every `ComicInfo.xml` this crate has read sits there, never nested.
#[test]
fn member_entry_does_not_descend_into_a_directorys_subdirectories() {
    let dir = TempDir::new("member-entry-nested");
    std::fs::create_dir_all(dir.join("Chapter 1")).unwrap();
    std::fs::write(dir.join("Chapter 1").join("ComicInfo.xml"), b"nested").unwrap();

    let found = member_entry(&dir, "ComicInfo.xml").unwrap();
    assert_eq!(
        found, None,
        "a nested ComicInfo.xml is not this member's own"
    );
}

/// What a member holds that the reader neither reads as a page nor knows as a
/// companion: the entries that keep a file from being read whole. Each
/// companion here is a case a rule must drop, most of them in upper case, one
/// nested ComicInfo.xml; the image types the reader does not decode yet, and a
/// type it does not know, stay unread. The encrypted page separates a listing
/// that asks whether `zip` will open an entry from one that asks only its name.
#[test]
fn unread_entries_are_what_the_reader_neither_reads_nor_knows() {
    const COMPANIONS: [&str; 21] = [
        "ComicInfo.xml",
        "Vol 01/ComicInfo.xml",
        "__MACOSX/._001.png",
        ".DS_Store",
        "THUMBS.DB",
        "Desktop.INI",
        "Credits.TXT",
        "release.NFO",
        "site.URL",
        "check.SFV",
        "check.MD5",
        "check.SHA1",
        "meta.XML",
        "meta.JSON",
        "read.HTM",
        "read.HTML",
        "README.MD",
        "notes.RTF",
        "config.INI",
        "cache.DB",
        "odd.DS_STORE",
    ];
    const UNREAD: [&str; 5] = ["002.jxr", "003.heic", "004.heif", "005.jp2", "extra.xyz"];
    let entries: Vec<&str> = ["001.png"]
        .into_iter()
        .chain(COMPANIONS)
        .chain(UNREAD)
        .collect();
    let dir = TempDir::new("unread");
    let archive = cbz(&dir, "unread.cbz", &entries);
    let folder = loose_files(&dir, "unread", &entries);
    let lower_archive = cbz(&dir, "lower.cbz", &["001.png", "comicinfo.XML"]);
    let lower_folder = loose_files(&dir, "lower", &["001.png", "comicinfo.XML"]);
    let stored =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let locked = middle_page_cbz(
        &dir,
        "locked.cbz",
        stored.with_aes_encryption(zip::AesMode::Aes256, "password"),
    );

    for member in [&archive, &folder] {
        let unread = member_unread_entries(member).unwrap();
        for companion in COMPANIONS {
            assert!(
                !unread.iter().any(|name| name == companion),
                "{}: {companion} is a companion: {unread:?}",
                member.display()
            );
        }
        for entry in UNREAD {
            assert!(
                unread.iter().any(|name| name == entry),
                "{}: {entry} is unread: {unread:?}",
                member.display()
            );
        }
        assert_eq!(unread, UNREAD, "{}", member.display());
    }
    for member in [&lower_archive, &lower_folder] {
        let unread = member_unread_entries(member).unwrap();
        assert!(unread.is_empty(), "{}: {unread:?}", member.display());
    }
    assert_eq!(member_unread_entries(&locked).unwrap(), ["p2.jpg"]);
}

/// Write a folder `name` holding `entries` as files, each its own name as
/// its bytes, as [`cbz`] writes an archive's.
fn loose_files(dir: &Path, name: &str, entries: &[&str]) -> PathBuf {
    let folder = dir.join(name);
    for entry in entries {
        let file = folder.join(entry);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, entry.as_bytes()).unwrap();
    }
    folder
}

/// A source that returns its bytes a few at a time must still be recognised: the
/// tar magic sits at offset 257, so a header assembled from one `read` that
/// stops short would call a tar an unreadable zip.
#[test]
fn a_tar_is_named_even_when_the_source_reads_one_byte_at_a_time() {
    let mut tar = vec![0u8; 512];
    tar[257..262].copy_from_slice(b"ustar");

    let error = refuse_unsupported_container(
        &mut crate::test_support::OneByteAtATime { rest: &tar },
        Path::new("volume.cbz"),
    )
    .unwrap_err();
    assert!(error.contains("this is a tar archive"), "{error}");
}

/// JPEG XL entries are pages, whatever the case of the extension: a reader
/// that stopped at the extension list would count a JPEG XL volume as empty.
#[test]
fn a_jpeg_xl_entry_is_a_page() {
    assert!(is_page_name("001.jxl"), "the lower-case extension");
    assert!(is_page_name("001.JXL"), "the upper-case extension");

    let dir = TempDir::new("jxl-pages");
    let path = cbz(&dir, "jxl.cbz", &["001.jxl", "ComicInfo.xml", "000.jxl"]);

    assert_eq!(member_pages(&path).unwrap(), 2, "the pages counted");
    assert_eq!(
        member_page_names(&path).unwrap(),
        ["000.jxl", "001.jxl"],
        "the two JPEG XL entries in page order, and not ComicInfo.xml"
    );
}

/// Every page extension is in the zip signature, and the RAR one, so adding one
/// counts each zip and RAR again; no other format but a PDF has a signature,
/// and a PDF's names no extension, so a change here counts no other file again.
#[test]
fn the_reader_signature_names_every_page_extension_for_zip() {
    let zip = reader_signature("zip");

    assert_eq!(
        zip,
        Some(format!("zip:{}:sizes1", IMAGE_EXTENSIONS.join(",")))
    );
    assert!(
        zip.as_deref().is_some_and(|zip| zip.contains(",jxl:")),
        "{zip:?}"
    );
    assert_eq!(
        reader_signature("epub-reflow"),
        Some("epub-reflow:v2".to_string())
    );
    for token in ["dir", "epub-fixed", "7z", "tar", ""] {
        assert_eq!(reader_signature(token), None, "{token:?}");
    }
}

/// Ruling P2-R5: the RAR signature names the backend and the libarchive
/// version pkg-config gave the build, so a build that gains RAR counts every
/// RAR again; and, since O351, the rule RAR4 names are read by, so that an
/// archive a build before it refused for a legacy name is counted again.
///
/// pkg-config is found as the `pkg-config` crate finds it for the build script
/// of a native build where no target-specific or `HOST_` variable is set:
/// `PKG_CONFIG` where it is set, else `pkg-config`, else `pkgconf`, so a build
/// pointed at another pkg-config is checked against it.
#[cfg(rar)]
#[test]
fn the_reader_signature_names_libarchives_build_time_version_for_rar() {
    let version = env!("TAIYAKU_LIBARCHIVE_VERSION");
    let modversion = |exe: &std::ffi::OsStr| {
        std::process::Command::new(exe)
            .args(["--modversion", "libarchive"])
            .output()
    };
    let probed = match std::env::var_os("PKG_CONFIG") {
        Some(exe) => modversion(&exe),
        None => modversion("pkg-config".as_ref()).or_else(|_| modversion("pkgconf".as_ref())),
    }
    .expect("pkg-config runs, as it did for the build");
    assert!(probed.status.success(), "{probed:?}");
    assert_eq!(String::from_utf8_lossy(&probed.stdout).trim(), version);

    assert_eq!(
        reader_signature("rar"),
        Some(format!(
            "rar:libarchive-{version}-rar4-cp437:{}:sizes1",
            IMAGE_EXTENSIONS.join(",")
        ))
    );
}

/// A build without a RAR backend counts no RAR, so it has no RAR signature.
#[cfg(not(rar))]
#[test]
fn a_build_without_a_rar_backend_has_no_rar_signature() {
    assert_eq!(reader_signature("rar"), None);
}

/// A build without a PDF backend counts no PDF, so it has no PDF signature.
#[cfg(not(pdf))]
#[test]
fn a_build_without_a_pdf_backend_has_no_pdf_signature() {
    assert_eq!(reader_signature("pdf"), None);
}

/// Writes a zip of `entries`, each a name and its bytes, stored in the order
/// given, at `path`: over whatever is there, in place.
fn zip_at(path: &Path, entries: &[(&str, &[u8])]) {
    use std::io::Write;
    let mut zip = zip::ZipWriter::new(File::create(path).unwrap());
    for (name, bytes) in entries {
        zip.start_file(*name, zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(bytes).unwrap();
    }
    zip.finish().unwrap();
}

/// Three pages, stored in page order.
const OLD_ZIP: &[(&str, &[u8])] = &[
    ("1.jpg", b"old 1"),
    ("2.jpg", b"old 2"),
    ("3.jpg", b"old 3"),
];

/// Two pages under the old names, stored out of page order, so an entry
/// number taken from the old listing lands on the wrong page here as well as
/// past the end.
const NEW_ZIP: &[(&str, &[u8])] = &[("2.jpg", b"new 2"), ("1.jpg", b"new 1")];

/// Reads every page of `OLD_ZIP` at `path` by index and by name, so its
/// handle, its listing and its index are all cached.
fn warm(path: &Path) {
    for (index, (name, bytes)) in (0..).zip(OLD_ZIP) {
        assert_eq!(member_page(path, index).unwrap().bytes, *bytes);
        assert_eq!(archive_page(path, name).unwrap().bytes, *bytes);
    }
}

/// Every hot read of `path` serves `NEW_ZIP`: its pages by index and by
/// name, and nothing at the old file's third page.
fn serves_new_zip(path: &Path) {
    assert_eq!(member_page(path, 0).unwrap().bytes, b"new 1");
    assert_eq!(member_page(path, 1).unwrap().bytes, b"new 2");
    let past = member_page(path, 2).unwrap_err();
    assert!(past.contains("no page 2"), "{past}");
    assert_eq!(archive_page(path, "1.jpg").unwrap().bytes, b"new 1");
    assert_eq!(archive_page(path, "2.jpg").unwrap().bytes, b"new 2");
    assert!(archive_page(path, "3.jpg").is_err());
}

/// The handle pool and the index cache answer the hot reads, so a zip
/// rewritten in place (the same path, the same inode) has to reach both:
/// none of the old file's handle, listing or page count is served after it.
#[test]
fn hot_reads_follow_a_zip_rewritten_in_place() {
    let dir = TempDir::new("rewritten-in-place");
    let path = dir.join("vol.cbz");
    zip_at(&path, OLD_ZIP);
    warm(&path);
    #[cfg(unix)]
    let inode = std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&path).unwrap());

    zip_at(&path, NEW_ZIP);

    #[cfg(unix)]
    assert_eq!(
        std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&path).unwrap()),
        inode,
        "rewritten in place, not replaced"
    );
    serves_new_zip(&path);
}

/// A re-download renames a new file over the old one; a pooled handle still
/// reads the old file, so it must not be handed out for the new one.
#[test]
fn hot_reads_follow_a_zip_renamed_over_the_path() {
    let dir = TempDir::new("renamed-over");
    let path = dir.join("vol.cbz");
    zip_at(&path, OLD_ZIP);
    warm(&path);

    let download = dir.join("vol.cbz.part");
    zip_at(&download, NEW_ZIP);
    std::fs::rename(&download, &path).unwrap();

    serves_new_zip(&path);
}

/// A read that opened the file just before another was renamed over its path
/// finishes on the file it opened, and leaves nothing that pairs that file
/// with the new one: its handle and listing go under the stamp of the handle
/// it read, not of whatever the path names after the open (O384's race, on a
/// zip).
#[test]
fn a_zip_renamed_over_the_path_during_a_read_is_read_afresh_after_it() {
    let dir = TempDir::new("renamed-mid-read");
    let path = dir.join("vol.cbz");
    zip_at(&path, OLD_ZIP);
    let opened = File::open(&path).unwrap();
    let download = dir.join("vol.cbz.part");
    zip_at(&download, NEW_ZIP);
    std::fs::rename(&download, &path).unwrap();

    // The rest of `member_page`'s miss, on the handle opened before the rename.
    let (zip, stamp) = match archive_of(opened, &path).unwrap() {
        (Archive::Zip(zip), stamp) => (zip, stamp),
        #[cfg(rar)]
        (Archive::Rar, _) => panic!("a zip opens as a zip"),
        #[cfg(pdf)]
        (Archive::Pdf(_), _) => panic!("a zip opens as a zip"),
    };
    let held = HeldZip {
        stamp,
        zip,
        entries: None,
    };
    assert_eq!(
        zip_member_page(&path, held, 2).unwrap().bytes,
        b"old 3",
        "the read in flight finishes on the file it opened"
    );

    serves_new_zip(&path);
}

#[test]
fn directory_walk_calls_back_before_opening_each_directory() {
    let dir = TempDir::new("directory-walk");
    let root = dir.join("work");
    let chapter = root.join("chapter");
    let replacement = loose_files(&dir, "replacement", &["new.jpg"]);
    // A loop in the directory the callback puts there is one only to a walk
    // that asks which directory it reads after the callback, not before.
    #[cfg(unix)]
    std::os::unix::fs::symlink(".", replacement.join("loop")).unwrap();
    let mut visited = Vec::new();
    let pages = directory_page_paths_walked(&root, None, &mut |path| {
        visited.push(path.to_path_buf());
        if path == root {
            loose_files(&dir, "work", &["chapter/old.jpg"]);
        } else if path == chapter {
            std::fs::rename(&chapter, dir.join("old-chapter")).unwrap();
            std::fs::rename(&replacement, &chapter).unwrap();
        }
    })
    .expect("the callback creates the root before the walk opens it");

    assert_eq!(visited, [root, chapter.clone()]);
    assert_eq!(pages, [chapter.join("new.jpg")]);
}

/// A link back up the tree leads only to pages the walk lists anyway. One in
/// each place a link can be: to the directory it sits in, to one between it
/// and the root, and to the root.
#[cfg(unix)]
#[test]
fn a_link_back_up_a_directory_works_tree_adds_no_page() {
    let dir = TempDir::new("directory-loop");
    let pages = ["001.jpg", "ch1/002.jpg", "ch1/part/003.jpg"];
    let plain = loose_files(&dir, "plain", &pages);
    for (name, target) in [("own", "."), ("between", ".."), ("root", "../..")] {
        let work = loose_files(&dir, name, &pages);
        std::os::unix::fs::symlink(target, work.join("ch1/part/loop")).unwrap();

        let mut visited = Vec::new();
        let listed = directory_page_paths_walked(&work, None, &mut |path| {
            visited.push(path.to_path_buf());
        });
        assert_eq!(
            listed,
            Ok(pages.map(|page| work.join(page)).to_vec()),
            "{name}"
        );
        assert_eq!(
            visited,
            [work.clone(), work.join("ch1"), work.join("ch1/part")],
            "{name}: the link itself is not walked"
        );
        assert_eq!(member_digest(&work), member_digest(&plain), "{name}");
    }
}

/// A link to a directory the book sits in leads back to the book too, and on
/// the way to the volumes beside it. So it is by the book's own path and
/// through a link to the book, which has other directories above its name.
#[cfg(unix)]
#[test]
fn a_link_above_a_directory_work_brings_in_no_other_volume() {
    let dir = TempDir::new("directory-above");
    let series = loose_files(&dir, "library/series", &["v1/001.jpg", "v2/001.jpg"]);
    let work = series.join("v1");
    std::os::unix::fs::symlink("..", work.join("series")).unwrap();
    std::os::unix::fs::symlink("../..", work.join("library")).unwrap();
    let alias = dir.join("alias");
    std::os::unix::fs::symlink(&work, &alias).unwrap();

    for root in [work, alias] {
        assert_eq!(
            directory_page_paths(&root, None),
            Ok(vec![root.join("001.jpg")])
        );
    }
}

/// Two directories that link to each other: each is read in its own place and
/// once through the other, where the link back is the loop.
#[cfg(unix)]
#[test]
fn directories_that_link_to_each_other_are_each_walked_through_the_other_once() {
    let dir = TempDir::new("directory-crossed");
    let work = loose_files(&dir, "work", &["a/001.jpg", "b/002.jpg"]);
    std::os::unix::fs::symlink("../b", work.join("a/x")).unwrap();
    std::os::unix::fs::symlink("../a", work.join("b/y")).unwrap();

    let pages = ["a/001.jpg", "a/x/002.jpg", "b/002.jpg", "b/y/001.jpg"];
    assert_eq!(
        directory_page_paths(&work, None),
        Ok(pages.map(|page| work.join(page)).to_vec())
    );
}

/// Only a link to a directory above it is left out. A directory two links
/// name, neither of them above it, is read through each.
#[cfg(unix)]
#[test]
fn a_directory_two_links_name_is_walked_through_both() {
    let dir = TempDir::new("directory-links");
    let shared = loose_files(&dir, "shared", &["001.jpg"]);
    let work = loose_files(&dir, "work", &["ch1/000.jpg", "ch2/000.jpg"]);
    for chapter in ["ch1", "ch2"] {
        std::os::unix::fs::symlink(&shared, work.join(chapter).join("shared")).unwrap();
    }

    let listed = directory_page_paths(&work, None);
    let pages = [
        "ch1/000.jpg",
        "ch1/shared/001.jpg",
        "ch2/000.jpg",
        "ch2/shared/001.jpg",
    ];
    assert_eq!(listed, Ok(pages.map(|page| work.join(page)).to_vec()));
}

/// A directory work is listed once and served from that listing while every
/// directory the walk read is unchanged, so an edit one level down, which
/// leaves the work's own directory as it was, has to reach the next read: no
/// page that went, and no page past the new end.
#[test]
fn hot_reads_follow_an_edit_inside_a_nested_directory() {
    let dir = TempDir::new("nested-edit");
    let work = dir.join("work");
    let chapter = work.join("ch1");
    std::fs::create_dir_all(&chapter).unwrap();
    std::fs::write(chapter.join("01.jpg"), b"old 1").unwrap();
    std::fs::write(chapter.join("02.jpg"), b"old 2").unwrap();
    // Dated back, so the edit below moves the chapter's mtime even where the
    // filesystem's clock is coarser than this test is quick.
    let then = std::time::SystemTime::now() - std::time::Duration::from_secs(60);
    for directory in [&work, &chapter] {
        File::open(directory).unwrap().set_modified(then).unwrap();
    }
    assert_eq!(member_page(&work, 0).unwrap().bytes, b"old 1");
    assert_eq!(member_page(&work, 1).unwrap().bytes, b"old 2");

    std::fs::remove_file(chapter.join("01.jpg")).unwrap();
    std::fs::remove_file(chapter.join("02.jpg")).unwrap();
    std::fs::write(chapter.join("00.jpg"), b"new 0").unwrap();

    assert_eq!(
        std::fs::metadata(&work).unwrap().modified().unwrap(),
        then,
        "the edit leaves the work's own directory as it was"
    );
    let first = member_page(&work, 0).unwrap();
    assert_eq!(first.name, "ch1/00.jpg");
    assert_eq!(first.bytes, b"new 0");
    let past = member_page(&work, 1).unwrap_err();
    assert!(past.contains("no page 1"), "{past}");
}

/// A rule leaving out whatever is named `name`.
fn leaving_out(name: &'static str) -> LeftOut {
    LeftOut::new(name, move |path, _| {
        path.file_name().is_some_and(|last| last == name)
    })
}

/// Every reader of a directory passes over what its rule covers, a directory
/// whose pages would sort first and a page beside the book's own, so the book
/// reads as it would without them (O987).
#[test]
fn every_reader_of_a_directory_passes_over_what_is_left_out() {
    let dir = TempDir::new("left-out");
    let (bare, held) = (dir.join("bare"), dir.join("held"));
    for work in [&bare, &held] {
        std::fs::create_dir_all(work).unwrap();
        std::fs::write(work.join("01.jpg"), b"one").unwrap();
        std::fs::write(work.join("02.jpg"), b"two").unwrap();
    }
    std::fs::create_dir_all(held.join("00 extras")).unwrap();
    std::fs::write(held.join("00 extras/00.jpg"), b"an extra").unwrap();
    let rule = leaving_out("00 extras");
    let at = MemberAt::new(&held, Some(&rule));

    assert_eq!(member_page_names(at).unwrap(), ["01.jpg", "02.jpg"]);
    assert_eq!(member_cover(at).unwrap().unwrap().bytes, b"one");
    assert_eq!(member_page(at, 1).unwrap().bytes, b"two");
    assert!(member_page(at, 2).is_err(), "no page past the book's own");
    assert_eq!(member_digest(at).unwrap(), member_digest(&bare).unwrap());
    assert_eq!(member_page_sizes(at).unwrap(), [3, 3]);
    assert_eq!(
        member_page_entries(at).unwrap(),
        member_page_entries(&bare).unwrap()
    );
    let mut visited = Vec::new();
    for_each_member_page(at, &mut |entry, _| {
        visited.push(entry.name.clone());
        Ok(())
    })
    .unwrap();
    assert_eq!(visited, ["01.jpg", "02.jpg"]);

    let last = leaving_out("02.jpg");
    assert_eq!(
        member_page_names(MemberAt::new(&bare, Some(&last))).unwrap(),
        ["01.jpg"],
        "a page file is left out as a directory is"
    );
}

/// The cross-client page rules (docs/contracts/archive-pages.json): the iOS client
/// lists a downloaded copy's pages by the same file, so a case moved here moves there.
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArchivePagesContract {
    image_extensions: Vec<String>,
    page_paths: Vec<PagePathCase>,
    natural_order: Vec<NameListCase>,
    archive_order: Vec<NameListCase>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct PagePathCase {
    path: String,
    is_page: bool,
}

#[derive(serde::Deserialize)]
struct NameListCase {
    name: String,
    names: Vec<String>,
}

fn archive_pages_contract() -> ArchivePagesContract {
    serde_json::from_str(include_str!(
        "../../../../docs/contracts/archive-pages.json"
    ))
    .expect("valid archive-pages contract JSON")
}

#[test]
fn listed_pages_match_the_cross_client_contract() {
    let contract = archive_pages_contract();
    assert_eq!(contract.image_extensions, IMAGE_EXTENSIONS);
    assert!(!contract.page_paths.is_empty());
    for case in contract.page_paths {
        assert_eq!(is_listed_page(&case.path), case.is_page, "{}", case.path);
    }
}

#[test]
fn natural_order_matches_the_cross_client_contract() {
    let contract = archive_pages_contract();
    assert!(!contract.natural_order.is_empty());
    for case in contract.natural_order {
        let mut shuffled = case.names.clone();
        shuffled.reverse();
        shuffled.sort_by(|a, b| natural_cmp(a, b));
        assert_eq!(shuffled, case.names, "{}", case.name);
    }
    // Names that compare equal keep the archive's order, whichever it is.
    assert!(!contract.archive_order.is_empty());
    for case in contract.archive_order {
        let reversed: Vec<String> = case.names.iter().rev().cloned().collect();
        for stored in [case.names, reversed] {
            let mut sorted = stored.clone();
            sorted.sort_by(|a, b| natural_cmp(a, b));
            assert_eq!(sorted, stored, "{}", case.name);
        }
    }
}
