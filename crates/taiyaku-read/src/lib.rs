//! Reading an edition's pages from the containers it is stored in.
//!
//! The page sequence a member contributes is normative — `docs/sidecar.md`,
//! "How a member becomes pages" — so it has to be derived in exactly one
//! place. Two callers deriving it separately is the defect this crate exists
//! to make impossible.
//!
//! It also reads a book's text: [`read_book`] turns an EPUB into an ordered
//! list of text blocks, for the books work.

pub mod atomic;
mod book;
mod chapter_name;
mod format;
mod index_cache;
mod issue_name;
mod left_out;
mod naming;
mod orientation;
mod page_height;
mod pages;
#[cfg(pdf)]
mod pdf;
#[cfg(rar)]
mod rar;
mod symlink;

pub use book::{
    Block, BlockId, BlockKind, Book, BookImages, Figure, ImageLink, LinkTarget, Mark, MarkKind,
    PageProgressionDirection, book_with_images, epub_cover, open_book_with_images, read_book,
};
pub use chapter_name::{
    ChapterName, read_chapter_name, read_chapter_name_from, same_chapter_number,
};
pub use format::{Format, sniff};
pub use index_cache::FileStamp;
pub use issue_name::{
    Certainty, IssueName, IssueNumber, RunName, directory_title, is_bare_volume, read_issue_name,
    read_run_name,
};
pub use left_out::{LeftOut, MemberAt};
pub use naming::{
    chapter_number, chapter_number_from, digit_run_cmp, natural_cmp, part_number, title_end,
    volume_number, volume_number_marked, volume_range_marked, year_in_parentheses,
};
pub use orientation::{exif_orientation, header_exif_segments, unambiguous_exif_orientation};
pub use page_height::median_page_height;
pub use pages::{
    CountFailure, Counted, MemberLayout, Page, PageEntry, PageGuard, PageSizes, archive_page,
    archive_page_at, archive_page_bounded, count_member, count_member_pages, for_each_member_page,
    is_page_name, member_cover, member_digest, member_digest_guarded, member_entry, member_page,
    member_page_entries, member_page_names, member_page_sizes, member_pages, member_unread_entries,
    read_edition, read_members_in_order, reader_signature,
};
pub use symlink::{DirId, is_symlink_loop};

/// How much a single image decode may allocate.
///
/// O10: here, rather than in either consumer. A copy in each of
/// `taiyaku-cli`'s fingerprinting and `taiyaku-serve`'s cover generation,
/// across a crate boundary with no dependency edge between the two, would each
/// need a comment asking whoever changed one to keep the other in step. That
/// is the arrangement that drifts. Both depend on this crate — it is the one
/// they share — and both decode pages *this* crate handed them, so the
/// ceiling on that decode belongs alongside the bytes.
///
/// Not `taiyaku-core`: that crate compiles to WebAssembly and describes the
/// format. A native decoder's memory ceiling is neither.
///
/// The `image` default is 512 MB, which rejects this corpus's largest pages
/// outright — the Color Walk art books run 430 MB at 10200×14039, and the
/// buffer plus the decoder's working space crosses it. Raised rather than
/// removed, because the limit is what turns a malformed header claiming
/// enormous dimensions into an error instead of an out-of-memory kill.
///
/// This bounds how large one decode may get, not how many run at once. A
/// cover request is more exposed than the aligner on the second count — it
/// runs inline in a request handler rather than a batch job — which is why
/// `taiyaku-serve` bounds its concurrency separately.
pub const MAX_DECODE_ALLOC: u64 = 3 * 1024 * 1024 * 1024;

/// The budget of the open PDFs when nothing sets it: 1 GiB. Each is a helper
/// process holding the whole file, and the budget counts the helper whole,
/// its file, its parse and the process, not the pages it draws.
pub const DEFAULT_PDF_MEMORY: u64 = 1024 * 1024 * 1024;

/// Sets the budget of the open PDFs, each helper counted whole, at start: a
/// load that would overrun it waits, letting go of idle helpers first, and a
/// single file whose helper is larger than it is held alone. Accepted in a
/// build that reads no PDF, where it changes nothing, so one deployment's
/// settings work with either build.
pub fn set_pdf_memory(bytes: u64) {
    #[cfg(pdf)]
    pdf::set_memory_budget(bytes);
    #[cfg(not(pdf))]
    let _ = bytes;
}

/// Runs the PDF reader process that a server starts for each PDF it opens,
/// on this process's stdin and stdout, until stdin ends. The `taiyaku`
/// binary's hidden `__pdf-helper` subcommand calls it, and so does the test
/// `pdf_helper_entry!` writes into another crate's tests. A build that reads
/// no PDF says so on stderr and exits with status 1.
#[doc(hidden)]
pub fn run_pdf_helper() -> ! {
    #[cfg(pdf)]
    pdf::helper::run();
    #[cfg(not(pdf))]
    {
        eprintln!(
            "taiyaku: this build of taiyaku reads no PDF (it was built without the pdf-hayro feature)"
        );
        std::process::exit(1)
    }
}

#[cfg(test)]
mod corpus;
#[cfg(any(test, feature = "test-support"))]
#[doc(hidden)]
pub mod test_support;

#[cfg(test)]
mod tests;
