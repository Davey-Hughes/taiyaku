//! `scan_entry` + `rule` + `content_match` → series, works, editions,
//! members, and the alignments of volumes matched by content.
//!
//! **Two inputs, read on every derive, which is what keeps §2's claim true.**
//! Structure comes from the facts and the rules, and from the pairs matched
//! by content, which §6 of
//! `docs/superpowers/specs/2026-11-15-edition-matching-by-content-design.md`
//! adds as the second because a rule is a path pattern and cannot carry a
//! page range, a score or a Split; a rule's literal series still wins over a
//! match ([`joins`]). Nothing else — not a manual accept, which §6.1 routes
//! through a written `rule` for precisely this reason. An input a derive did
//! not read would mean a re-derive either discards the accepts or needs a
//! merge rule to protect them, which is the problem the store spec already
//! solved once with `by: "hand"` and `Sidecar::merge_spoke`; solving it a
//! second time in a different shape is how two mechanisms come to disagree.
//!
//! One more input decides no structure: the admin's picks (copies spec §7),
//! which choose the copy an edition of two or more shows. Each is stored by
//! digest and read on every derive, as a Split is, and derive deletes none, so
//! a pick whose file is away applies again once those bytes are back.
//!
//! **It never opens a file.** Page counts and digests are columns on
//! `scan_entry`, written by the walk, so editing a rule re-derives at memory
//! speed. `derive/tests.rs` deletes the tree before the second derive, which
//! is the only way to test a negative like this.
//!
//! # The files it does open, and why that is not a contradiction
//!
//! §3 makes hashing lazy: `scan.rs` leaves `sha256` NULL because hashing the
//! series on every walk is not affordable. A member about to become part of a
//! work needs its digest — `content_key` is a hash over them — as does the
//! entry of one a work already holds that no rule stages
//! (`digest_held_members`), so this module is where that laziness ends,
//! once per member ever, with the answer written **back onto `scan_entry`**.
//! That is what makes the *next* derive need no filesystem at all, which is
//! the property the tests pin.
//!
//! The second is a copy's page height (copies spec §3): an edition of two or
//! more copies of a volume shows the one of taller pages, and only a page's
//! image header says how tall it is. `measure_heights` reads it once per
//! digest into `page_height`, in the hashing step, and never in a frozen
//! directory, so the next derive opens nothing for a copy it measured. One
//! whose file it could not open is named in the report and tried again. An
//! early pass ([`Mode::Early`]) opens no file, so it measures nothing and
//! leaves a set still to measure to the full derive.
//!
//! # One writer per table, and what it writes directly
//!
//! `work`, `edition` and `member` **rows** are written by [`crate::import`]
//! alone — this module builds a [`Sidecar`] and hands it to
//! `import::scanned_inserting` rather than issuing its own inserts, so the
//! column lists cannot drift from `project.rs`'s reader. What it then writes
//! itself is exactly what the sidecar format has no field for and so cannot
//! carry: `work.series_id`, `work.volume`, `edition.kind`/`edition.language`,
//! `member.chapter_declared`/`chapter_source` and `member.root_id`. All but
//! the last of those are already targeted updates in `librarydoc::apply`, so
//! this is the established shape here rather than a new one; a member's root
//! is the one column nothing but a walk can know. `series` and `series_title`
//! have no importer at all and are written here outright. And where a join
//! moves the edition a work's hub names off it, `work.hub`, which a scan's
//! import leaves as it stands ([`joins::move_left_behind`]).

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::PathBuf;

use rusqlite::{Connection, OptionalExtension};
use taiyaku_core::{Edition, Member, Sidecar, Work};
use taiyaku_read::MemberAt;

use crate::chapter_entry::{self, Place};
use crate::follow::{Carried, Onto, follow_rekeyed, rows_weighed};
use crate::layout::Layout;
use crate::progress::{Outcome, Step, Unwatched, Watch};
use crate::proposals;
use crate::rules::Engine;
use crate::rules::shape::{Shape, holds_a_root, roots_within, standalone_scope};
use crate::scan::Root;
use runs::Runs;

/// The edition key a work gets when nothing sets one.
///
/// Reached when neither a rule nor the root's own `edition_key` column
/// decides — a root someone added and has not configured. `raw` rather than
/// something neutral like `default` because it is what an unconfigured root
/// holding one edition per work actually is in this corpus, and because a
/// reader meets this string: it is the edition name in the swap UI. C4's root
/// editor is what changes it, and a rule overrides it per path.
const DEFAULT_EDITION_KEY: &str = "raw";

/// The `member.chapter_source` this module writes, and the only value it will
/// clear.
///
/// `filename` because every route a rule has to a chapter number reads a
/// name: `builtin-chapter` is handed [`taiyaku_read::chapter_number`] over a
/// path component, and a `regex` rule's `chapter` capture is taken from the
/// same string. `comicinfo` is the other machine source and nothing writes it
/// yet; `hand` is a person's, and the clear below is scoped by this value
/// precisely so a re-derive cannot reach one.
const SCANNER_CHAPTER_SOURCE: &str = "filename";

/// Why derivation could make no structure out of an entry, or no page height
/// of a copy, one field per cause — [`DeriveReport::unreadable`]. O90.
///
/// **A path where a person has to find the file, a count where they do not.**
/// A refused format is counted per token, because one loop fixes the archives
/// of one format and their names add nothing to it, and `by_format` is bounded
/// by the formats there are rather than by the size of the library. A container
/// holding no pages of its own is counted, because its usual instance is a
/// volume directory holding archives, which is a layout and not a fault. The
/// other three are single files something is wrong with, so they are named,
/// for [`DeriveReport::unreadable_hand`]'s reason: the person has to be told
/// *which* file. Each is joined to its root, since two roots can hold the
/// same `rel_path`.
///
/// `docs/superpowers/specs/2026-09-15-o90-unreadable-attribution-design.md`
/// §2.1 records the argument.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Unreadable {
    /// Entries in a format [`taiyaku_read::Format::is_readable`] refuses, by
    /// `scan_entry.format` token — the schema's own vocabulary, for the
    /// reason [`taiyaku_read::Format::token`] gives. A file no signature
    /// matched has a NULL format and no token, and is counted as `unknown`,
    /// the spelling `taiyaku-serve`'s `stamp` already uses for it.
    ///
    /// A format that refused nothing has no key rather than a zero, so an
    /// empty map and a map of zeros cannot both mean "none".
    pub by_format: BTreeMap<String, usize>,
    /// Containers whose pages the walk could not count, so `pages` is NULL:
    /// an archive that would not open, **or one that opened and held nothing
    /// `taiyaku-read` reads as a page**. The store keeps no record of which:
    /// `pages_of` hands `member_pages`' refusal to the scan's log, not to the
    /// row (O131).
    ///
    /// The second is not hypothetical (`docs/notes.md`, "O90").
    pub uncounted: Vec<String>,
    /// Containers that listed cleanly and held no page images of their own,
    /// so `pages` is `Some(0)` — a volume directory holding archives is one,
    /// and the archives inside it are what become the members.
    ///
    /// Only a directory arrives here. An archive with no page images is a
    /// refusal from `member_pages`, never a zero, so it lands in
    /// [`Self::uncounted`] instead.
    pub no_pages: usize,
    /// Members whose file was no longer there to hash, or copies whose file
    /// was no longer there to measure — an unmounted share, or a tree deleted
    /// between the walk and the derive.
    pub vanished: Vec<String>,
    /// Copies whose file is there but would not open to measure its page
    /// height, so the edition holding them is picked without it. Each derive
    /// tries again.
    pub unmeasured: Vec<String>,
}

impl Unreadable {
    /// How many entries were refused by format: `by_format`'s counts, summed.
    ///
    /// A method rather than a field, so the total and the breakdown cannot
    /// disagree.
    #[must_use]
    pub fn refused_format(&self) -> usize {
        self.by_format.values().sum()
    }

    /// Every entry counted for any cause — the one number
    /// [`DeriveReport::unreadable`] was before O90.
    #[must_use]
    pub fn total(&self) -> usize {
        self.refused_format()
            + self.uncounted.len()
            + self.no_pages
            + self.vanished.len()
            + self.unmeasured.len()
    }
}

/// The [`Unreadable::by_format`] key for an entry whose `scan_entry.format`
/// is NULL: a file no signature matched, which [`taiyaku_read::Format::token`]
/// gives no token. `taiyaku-serve`'s `stamp` spells the same fact the same
/// way.
const UNKNOWN_FORMAT: &str = "unknown";

/// Why derive would not join a pair [`DeriveReport::refused_joins`] records.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// A rule's literal `set_series` holds a file of the side that would move.
    HeldByRule,
    /// An admin's hand value holds one, and no rule does.
    HeldByHand,
    /// A work would hold two files under one edition key.
    KeyTaken,
    /// A work would hold both files of a split pair, this one or another.
    Split,
    /// The pair names one file of a spare copy in several files, and a pair of
    /// one file cannot say that the rest of the copy matches.
    PartOfACopy,
}

/// A stored pair derive would not join, by its `content_match` id, and why:
/// one at the bar, or a split one whatever its score.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RefusedJoin {
    pub pair: i64,
    pub why: Refusal,
    /// What the step that refused it found in the way.
    pub blocked_by: Blocker,
}

/// What keeps a refused pair apart, by digest, as the step that refused it
/// found it, so what a person is shown is what derive read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Blocker {
    /// `holder` already shows `key` where `moving` would join it.
    KeyTaken {
        key: String,
        holder: String,
        moving: String,
    },
    /// A rule's literal `set_series`, rule `rule`, holds `file` where its
    /// name puts it.
    HeldByRule { file: String, rule: Option<i64> },
    /// An admin's hand value on the work holding `file` holds it there.
    HeldByHand { file: String },
    /// An admin split the two files apart.
    Split { files: [String; 2] },
    /// `part` is one file of a copy in several, whose files are `copy`.
    PartOfACopy { part: String, copy: Vec<String> },
}

/// What one [`fn@derive`] call turned the facts into.
///
/// `unreadable` is every entry derivation could make no structure out of for
/// want of readable bytes, which is five situations and not one — see
/// [`Unreadable`], which keeps them apart. All five are reported rather than
/// raised, because one unmounted share or one truncated download must not
/// leave a whole library underived.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DeriveReport {
    pub series: usize,
    pub works: usize,
    pub editions: usize,
    pub members: usize,
    /// Chapters left in their series' chapter entry once placement by pages
    /// is done, once per primary.
    pub chapters_in_entries: usize,
    /// Extras and chapter ranges split out of their series' chapter entry into
    /// standalone between-volume works, once per primary
    /// (`placement::split_between_volumes`).
    pub between_volumes: usize,
    /// Chapters placed in a volume by their pages, as a member or a spare,
    /// once per primary (`placement::place_chapters`). Counted on every
    /// derive, as [`Self::joined`] is: a placement is a standing fact of the
    /// files and their pairs, made anew each derive.
    pub chapters_by_pages: usize,
    /// Chapters placed in a volume by hand (`chapter_placement`), once per
    /// primary (`placement::place_chapters`).
    pub chapters_by_hand: usize,
    /// Chapters placed with their named volume, once per primary, even
    /// when kept as a spare of the whole volume.
    pub chapters_by_name: usize,
    /// Each chapter series read as the one volume series its name matches
    /// without punctuation ([`series_fold`], O884), as
    /// `Bocchi the Rock → Bocchi the Rock! (72 chapters)`, by name. Counted
    /// once per primary on every derive, as [`Self::chapters_by_name`] is: the
    /// fold is read anew from the names each derive, and a person who finds
    /// one wrong holds the chapters apart with a rule's literal `set_series`.
    pub folded_series: Vec<String>,
    /// Each title filed as several series because its numbering restarts
    /// ([`runs`], O962), as
    /// `X-Force → X-Force (2002), X-Force (2014), X-Force (2019)`, by title.
    /// Read anew from the names each derive, as [`Self::folded_series`] is,
    /// and a person who finds one wrong holds the title together with a rule's
    /// literal `set_series`.
    pub split_series: Vec<String>,
    /// Entries left unread as Titletree's covers: a `thumbnails` directory
    /// beside a `mangas` one, and each entry beneath it
    /// ([`crate::rules::Resolved::unread_by`]). [`admit`] refuses them
    /// before anything hashes or sizes them, so none is a book.
    ///
    /// Counted for [`Self::suppressed`]'s reason: a directory of images that
    /// stops being a book with no number to say why reads as one lost.
    pub titletree_thumbnails: usize,
    pub unreadable: Unreadable,
    /// Entries an ancestor spoke for — a volume split into chapter
    /// subdirectories contributes one member and three of these. See
    /// [`Seen::claims_subtree`].
    ///
    /// **Counted because a silent drop is indistinguishable from an empty
    /// library.** A rule set that made a series directory speak for its
    /// volumes would swallow every one of them, and without this number the
    /// result reads as a library that happens to hold nothing rather than as
    /// a rule that swallowed it. A `set_series` rule broad enough to match the
    /// root's own `rel_path` collapses the whole library onto one work, and
    /// this is the field that says so.
    ///
    /// **Every entry the ancestor test dropped, not only the ones that would
    /// have been members.** A directory the rules gave neither a volume nor a
    /// chapter is suppressed too — `Series - v01/Chapters/` is one — and it
    /// would otherwise have become a volume-less work of its own, so leaving
    /// it out of the count would be this field under-reporting the very thing
    /// it exists to report.
    pub suppressed: usize,
    /// Works whose `content_key` moved under them — the volume's files
    /// changed, so its identity did, and the row followed rather than a second
    /// one being minted beside it.
    ///
    /// **Reported for the same reason [`Self::suppressed`] is: a reconcile
    /// that silently did the wrong thing would be worse than the bug it
    /// fixes.** Adding a page, repacking an archive or fixing a scan all land
    /// here, and all of them are ordinary. A number nobody prints is a change
    /// nobody can see.
    ///
    /// **It over-counts in one degenerate case.** The test is "the work found
    /// for this group holds a different key", which is not quite "this work
    /// followed its files": a work at the group's address whose key is that of
    /// another edition of the group is answered before the group's content is
    /// looked up. Where that names a second work, the import writes that one,
    /// the first followed nothing, and every derive still counts one. See
    /// `a_removal_counts_once_a_rekey_that_every_derive_counts`.
    pub rekeyed: usize,
    /// Editions left standing on a work this derive wrote or left as it stands,
    /// that it did not derive and [`retire`] did not take: one that holds hand
    /// work, one whose work has a `taiyaku.json`, one with a file placed
    /// nowhere, a volume's with a file on another work, one with no file left.
    ///
    /// **The stated cost of [`crate::import::scanned`] not deleting them.** A
    /// scan cannot tell "the scan never saw this edition" from "a rule edit
    /// removed it", so it must not act as though it can — deleting a
    /// hand-aligned edition is unrecoverable, while an orphan is visible and
    /// fixable: a `raw` a person labelled beside the `colour` a rule made of it.
    ///
    /// So it gets a number, for the same reason [`Self::suppressed`] and
    /// [`Self::rekeyed`] have one — the outcome changes what a person sees
    /// and cannot be inferred from the other counts. `editions` counts what
    /// this derive named; nothing in it says how many were already there.
    ///
    /// **Counted on every derive, not only the one that orphaned it.** A
    /// standing orphan is a standing fact, and a count that appeared once and
    /// then went quiet would say the library had been fixed.
    pub kept_editions: usize,
    /// Works whose every member is now held by a work this derive derived — see
    /// [`superseded`] for the five conditions — and which this derive has
    /// therefore folded away: their reader rows moved onto the target and the
    /// `work` row itself deleted, by `fold::absorb`.
    ///
    /// **Counted for the reason [`Self::kept_editions`] is, and more so.** A
    /// store that silently deleted a work would be worse than the duplication
    /// (O73) it fixes, and a number nobody prints is a change nobody can see.
    /// `derive` itself reaches one other `DELETE FROM work`, of an issue whose
    /// file is in another book and which holds nothing of a person's
    /// ([`issues::forget_unheld`]), counted here too; so this must not do its
    /// job quietly — which is why the counters below travel with it rather
    /// than leaving "1 work folded away" to stand for whatever happened inside.
    pub emptied_works: usize,
    /// Superseded works left standing because the fold was refused.
    ///
    /// **`superseded` covers the digest *set*, not the edition layout.** A
    /// candidate holding `[X, Y]` as one edition, against a target holding
    /// `[X]` and `[Y]` as two, satisfies every one of that function's five
    /// conditions and has no edition on the target holding its archives in
    /// its own order. `fold::absorb` refuses such a pair outright — half a
    /// fold is worse than none — and `derive` counts the refusal
    /// rather than propagating it: a scan that died because one work of
    /// thousands could not be folded would be worse than a scan that folds
    /// nothing. The work stays visible and duplicated, which is the safe
    /// direction, and this is what says so.
    ///
    /// A refusal is not always a mapping failure. `fold::absorb` also refuses
    /// a work carrying a reader's row on an edition key it no longer holds; a
    /// pair where one reader holds one note id on both works, in two copies
    /// that differ (identical ones are dropped, see [`Self::dropped_notes`]);
    /// a pair whose ground truth on a mapped edition was drawn against
    /// different archives on the two sides; and a pair holding different
    /// hand-set titles, volumes or series. `derive` refuses a fold onto a work
    /// whose hand document did not read this pass. None of these is the
    /// fold's to destroy or to rewrite; [`Self::unfoldable`] says which.
    ///
    /// **And a fold that would leave a row naming another page (O121)** — a
    /// reading position or a note whose page and half has no slot on the
    /// surviving edition, or an alignment the surviving work already holds
    /// whose spans the spread flags the fold writes would move. A slot is an
    /// index into one edition's spreads and reading direction, and the fold
    /// places it by page and half rather than carrying the number.
    pub unfolded_works: usize,
    /// Why each of those works, and each of [`Self::unmoved_editions`], stands:
    /// one message each, naming the work and what could not be mapped or moved.
    ///
    /// **A count says something was refused; it does not say what to look
    /// at.** The refusal message `fold::absorb` builds already names the work
    /// id and the edition keys, and dropping it for a number would leave an
    /// operator with "1 superseded work left standing" over a library of
    /// thousands. [`crate::scan::ScanReport::unreadable_dirs`] is the precedent
    /// and the same argument: a `Vec` costs one field, and the alternative is
    /// a person grepping for a work they cannot name.
    ///
    /// In `superseded`'s own order, which is deterministic, so two runs over
    /// an unchanged library produce the same list.
    pub unfoldable: Vec<String>,
    /// Hand documents that could not be read, parsed, or applied, each with
    /// the reason and, ordinarily, the path.
    ///
    /// A `Vec` rather than a counter — `unfoldable`'s choice — because the
    /// person has to be told *which* file to fix.
    ///
    /// **The path is prepended by the read-back, not inherited from the
    /// error — except when `hand::load` fails before it has one to prepend.**
    /// `hand::load`'s own read/parse failures carry the path, and
    /// `librarydoc::apply`'s name a `work_id` and a `series_id` and never a
    /// file, so the read-back prepends the path there — that is the exact gap
    /// this field exists to close. But `hand::load` fails a third way, before
    /// either: `hand::path_for`'s two errors (reading `work.content_key`, then
    /// the hub edition's root) can only name the `work_id`, since SQLite
    /// refused the very query that would have produced an address to name.
    /// Those two propagate through `load` unprefixed, so this field is not
    /// "each with the path" without exception — only whichever a path had
    /// already been resolved by the time something failed.
    pub unreadable_hand: Vec<String>,
    /// Documents written on this pass that were not on disk — O82's retry.
    ///
    /// **Not only what a failed save had left missing.** A failed write is
    /// one cause and not the only one: a root whose `keeps_documents` was off
    /// when the edit was made, and has since been turned on, arrives here with
    /// its marker armed and no file — the ordinary path for anyone opting a
    /// root back in, and the one a person is most likely to be watching.
    /// Naming a cause the count cannot know is how a report starts lying about
    /// the common case.
    ///
    /// **A field rather than a silence, under the same rule as
    /// [`Self::suppressed`] and [`Self::rekeyed`]:** any derivation outcome
    /// that changes what a person sees and cannot be inferred from the other
    /// counts gets one. A correction becoming durable is exactly that.
    pub repaired_documents: usize,
    /// Documents that still could not be written, each naming the path and the
    /// `io::Error` — `hand::Saved::why`'s own shape.
    ///
    /// A `Vec` rather than a counter, for [`Self::unreadable_hand`]'s reason:
    /// the person has to be told *which* root cannot take its documents. A
    /// permanently read-only root reports the same list every scan, which is
    /// honest rather than noisy — the condition really is still true.
    pub unwritable_documents: Vec<String>,
    /// Documents under a root's `.taiyaku` that nothing in the library
    /// addresses — O81 — and, after a removal, each document its carry left in
    /// a removed directory's `.taiyaku`, which no root's reconcile reads.
    ///
    /// **Never a document a live work still addresses.** A root that has
    /// declined to keep documents reports those under
    /// [`Self::declined_documents`] instead: migration 012 defaults every
    /// existing root's `keeps_documents` off, so a report that called an
    /// addressed file an orphan would name *every* hand document in the
    /// library as stranded on the first derive after upgrading.
    ///
    /// Each carries the title out of the file, whose name is a `content_key`,
    /// a hash no person reads a work from. See [`crate::hand::Orphan`].
    pub orphan_documents: Vec<crate::hand::Orphan>,
    /// Documents at a work's own address whose root has declined to keep
    /// them: `root.keeps_documents` is off, so nothing is owed, but a live
    /// work still addresses the file — see [`crate::hand::Declined`].
    ///
    /// **A field rather than a silence, under the same rule as
    /// [`Self::suppressed`] and [`Self::rekeyed`]: any derivation outcome
    /// that changes what a person sees and cannot be inferred from the other
    /// counts gets one.** This name is what lets a person read the difference
    /// between "act on this, it is stranded" and "this root simply no longer
    /// keeps what is here."
    pub declined_documents: Vec<crate::hand::Declined>,
    /// Documents at a work's own address that disagree with the database.
    ///
    /// **Reported and resolved by nothing**, deliberately: O44 records this as
    /// the one document this project designs for hand-editing, so the database
    /// is not automatically right. The design's §2 records the alternatives
    /// and what would earn a resolution rule.
    pub stale_documents: Vec<String>,
    /// Reading positions written onto the target's matching edition by a
    /// fold — writes, not survivors, for the reason `fold::Moved::positions`
    /// states. [`Self::lost_positions`] is the exact number. With them, each
    /// position that followed its page to the edition this derive filed it on: a
    /// chapter's on another work (chapters design §7), a retired edition's under
    /// another key ([`retire`]), or one [`strays::send_home`] took. That overwrites
    /// nothing: where the reader already holds a position there, that one or the
    /// one following waits ([`Self::waiting_rows`]).
    pub moved_positions: usize,
    /// Reading positions that existed before a fold and do not exist after
    /// it — the superseded work's or the target's own.
    ///
    /// **The conflict is reachable, and `fold` documents both routes.**
    /// `fold::edition_map` is explicitly non-injective, so two editions of the
    /// superseded work over identical digests both land on the one edition of
    /// the target that holds them inside a single fold; and `progress.edition`
    /// has no foreign key to `edition(key)`, so the target can already carry a
    /// grandfathered row under the mapped key. "The newer position wins" is
    /// the decision and it stands — a slot number is not mergeable — but the
    /// loser is a reading position the fold's `DELETE` then makes
    /// unrecoverable.
    ///
    /// **A whole-fold identity rather than a per-edition subtraction**, which
    /// matters to what this number can be trusted to say:
    /// `fold::Moved::lost_positions` reads the `progress` rows on both works
    /// before the move loop and on the target after it, so it counts a row
    /// overwritten by an incoming one as well as a row that never landed, and
    /// does not depend on which edition key sorted first.
    ///
    /// Counted for [`Self::moved_truth_collisions`]' reason, which is the same
    /// reason: a silent loss is indistinguishable from no loss.
    pub lost_positions: usize,
    /// Notes moved onto the target's matching edition by a fold, `edition`
    /// rewritten with them, and each note that followed its page to the edition
    /// this derive filed it on, its slot rewritten: a chapter's on another work
    /// (chapters design §7), its key kept, a retired edition's under another key
    /// ([`retire`]), or one [`strays::send_home`] took.
    ///
    /// **Rows moved, and only those.** A copy the fold dropped because the
    /// target already held it identically is [`Self::dropped_notes`], never
    /// here.
    pub moved_notes: usize,
    /// Notes a fold deleted from the superseded work because the target
    /// already held the same note, under the same id, for the same reader —
    /// `fold::Moved::dropped_notes`, summed.
    ///
    /// **O78.** "The same" is every column but the two a fold rewrites: body,
    /// slot, region, colour, `created` and `updated` equal, and the target's
    /// edition exactly the one the superseded work's edition maps onto. Those
    /// two rows are one fact written twice — the ordinary result of one
    /// sidecar imported against both volumes. Copies that differ in anything
    /// refuse the fold, and are named in [`Self::unfoldable`].
    ///
    /// A field rather than a silence, under the rule [`Self::suppressed`] and
    /// [`Self::rekeyed`] state: a reader who counts their notes after a fold
    /// finds these gone, and [`Self::moved_notes`] cannot say why.
    pub dropped_notes: usize,
    /// Positions and notes that could not follow a chapter's page to the edition
    /// this derive wrote that holds it (chapters design §7), or a retired edition's
    /// to another key ([`retire`]), for a reason `follow::Why` names or behind
    /// another copy there, less those [`strays::send_home`] then took, and positions
    /// a newer one pushed to another key. A row whose page left the library counts
    /// until the reader saves a new place or moves or deletes the note (O801).
    ///
    /// **Counted on every derive that finds it**, not once, but for a volume's row on
    /// a retired key or pushed to another, which only that derive counts.
    pub waiting_rows: usize,
    /// Volumes marked read because a reader's position on a chapter entry
    /// lay past every page of it the volume now holds under the same key
    /// (chapters design §7): each at the last page the reader can see, dated
    /// when that position was, so a volume read long ago is not new to the
    /// lists sorted by reading time. A reader who already holds a position on
    /// the volume's edition keeps it, and the volume is not counted.
    pub read_through: usize,
    /// Labelled truth pages, with their boxes, moved onto the target.
    pub moved_truth_pages: usize,
    /// Truth pages a fold left behind because the target already held them.
    ///
    /// Counted for [`Self::kept_editions`]' reason: truth is library-wide, so
    /// this is somebody's labelling that the fold declined to overwrite, and
    /// a labelling silently not moved is exactly the loss these counters
    /// exist to make visible.
    pub moved_truth_collisions: usize,
    /// Rows a fold's `DELETE`, or [`retire`]'s, took that nothing moved.
    ///
    /// Credits, tags, collection places, credit page flags, hand-entered
    /// chapter numbers and hand-classified editions — `fold::DISCARDED` is the
    /// list and states, per entry, why each is counted rather than migrated —
    /// and the spread flags of an edition retired or folded onto a spare. An
    /// edition retired only because its key changed counts none: it holds
    /// nothing set by hand, and the edition under the new key has its spreads.
    /// The alignment a fold cannot carry is [`Self::uncarried_alignments`].
    pub discarded_rows: usize,
    /// Alignments a fold did not carry onto the surviving work and that
    /// nothing there stands in for — `fold::Moved::uncarried_alignments`,
    /// summed.
    ///
    /// **O76.** A fold carries an alignment when every span of it covers the
    /// same pages and halves on the surviving work's editions as it did on the
    /// folded work's. This counts the ones it could not: an alignment naming
    /// an edition the folded work did not hold, one whose spans would cover
    /// other slots there, a hand-corrected one whose pair the surviving work
    /// already answers with a hand-corrected alignment of its own, which it
    /// keeps, and a hand-corrected one between two editions the fold makes
    /// one. A solver's alignment whose pair is already answered is not
    /// counted, having an answer, and nor is a solver's edge between two
    /// editions that become one.
    ///
    /// A field rather than a clause of [`Self::discarded_rows`], because it is
    /// the one thing a fold leaves behind that a person may have made and a
    /// rescan cannot make again.
    pub uncarried_alignments: usize,
    /// Series holding no work at all.
    ///
    /// **Left standing deliberately.** `series` has no dependency on `work` —
    /// `work.series_id` is `ON DELETE SET NULL` in the other direction — so a
    /// fold that deletes a series' last work leaves the row behind. `browse`
    /// filters a series with no works out of its listing, so it is invisible
    /// rather than wrong, and deleting it would cascade `series_title`,
    /// `series_tag`, `credit`, `external_id` and `collection_item` — a second
    /// cascade question, and not the one the fold was built to answer.
    /// Counted so that "invisible" never quietly becomes "unknown".
    ///
    /// **Counted on every derive, over the whole library**, not only over the
    /// works this pass folded: a series standing with nothing in it is a
    /// standing fact, for [`Self::kept_editions`]' reason.
    ///
    /// **So a fold is not the only way in, and the name says so.**
    /// It includes rows with no work regardless of when or how they became
    /// empty.
    pub series_holding_no_work: usize,
    /// Files joining a page sequence another file of their edition opened, as
    /// the second of a volume's two chapter directories does; a copy of a
    /// volume joins none, as one copy shows ([`Self::spares`]).
    ///
    /// **A merge is a page sequence.** Member order is page order (see
    /// [`write_work`]), so two entries in one edition are one continuous
    /// volume as far as every alignment offset after the first member is
    /// concerned. That is right for the chapters of a volume and wrong for
    /// anything else, and derivation cannot always tell which it has: the
    /// rules resolved a volume for both, and that is all it knows.
    ///
    /// So it is counted, for the same reason [`Self::suppressed`] is: a merge
    /// of entries that are not one volume would otherwise be indistinguishable
    /// from a work that genuinely holds one volume, so merges are reported
    /// rather than assumed correct.
    pub merged: usize,
    /// Files this derive filed as spares: a copy of a volume its edition does
    /// not show, or a member's bytes again under a directory that holds them
    /// (copies spec §1, §3). Counted on every derive, for
    /// [`Self::kept_editions`]' reason: a spare is a standing fact of the
    /// files, and a count that went quiet would say the copies had gone.
    pub spares: usize,
    /// Copies of a volume shown as editions of their own, keyed `<key>-2`,
    /// `<key>-3`, … beside the edition showing the best copy: a library
    /// reaching the copy shows each copy apart, or does not reach the best
    /// (copies spec §5). Counted on every derive, for [`Self::spares`]'
    /// reason.
    pub copy_editions: usize,
    /// Editions whose rules named an `edition.kind` the column's closed set
    /// does not hold, so none was written.
    ///
    /// **Counted for the reason [`Self::suppressed`], [`Self::rekeyed`],
    /// [`Self::kept_editions`] and [`Self::merged`] are.** A typo in a
    /// `set_kind` otherwise decides nothing in silence, and reads from every
    /// side exactly like a rule that named no kind at all — while the person
    /// who wrote it is looking at an edition whose kind never moved.
    ///
    /// See [`write_edition_metadata`] for why the value is dropped rather
    /// than stored, and what stores it would break.
    pub unrecognised_kinds: usize,
    /// Newly-opened proposals this derive's own [`proposals::raise`] call
    /// produced.
    ///
    /// **One raiser, like one writer.** `derive` calls `proposals::raise` at
    /// the end of every pass, and this is that call's own count, carried out
    /// through the report rather than re-derived by a second call: a second
    /// call would find every proposal the first had just opened already in
    /// `proposal`, and its `INSERT OR IGNORE` would conflict on every row and
    /// count `0`.
    pub raised: usize,
    /// Members whose root was deleted by a concurrent [`crate::scan::remove_root`]
    /// while this derive was already running, between the group this pass
    /// built in memory and [`write_roots`] writing it back.
    ///
    /// `derive_with` holds no transaction of its own (see this module's own
    /// doc on [`fn@derive_with`]), so under WAL a root removal that commits
    /// mid-pass leaves a member's `Candidate::root_id` naming a row that is
    /// already gone. `write_roots` catches the foreign-key constraint on
    /// `member.root_id` that its `UPDATE` then trips, clears the column to
    /// `NULL` instead — the identical state `schema/006_member_root.sql`'s own
    /// `ON DELETE SET NULL` gives every other member of the removed root — and
    /// counts it here rather than either failing the pass or losing the event,
    /// for [`Self::suppressed`]'s reason; a copy's directory gone the same way
    /// is counted too and gets no `member_root` row. A member counted here
    /// reads as an imported member with no root on record does (O54), and the
    /// next scan that finds it under a surviving root recovers it.
    pub root_removed_mid_derive: usize,
    /// Works this pass marked missing: none of their members is held by any
    /// directory they were under ([`mark_missing`]).
    ///
    /// **Counted because the mark hides.** A partial mount marks every work
    /// whose files it left out and takes each out of every listing, so without
    /// this number one that hides hundreds of works reads as a library that
    /// is merely smaller.
    pub marked_missing: usize,
    /// Marked works this pass cleared: a directory holds a member again, or
    /// the work now has a member under no directory or no member at all, so
    /// no scan is the authority for it ([`mark_missing`]).
    ///
    /// Counted beside [`Self::marked_missing`] for its reason: the remount
    /// that brings those works back says how many it brought.
    pub found_again: usize,
    /// Files that joined another group's work as an edition because their
    /// pages matched one of its volumes ([`joins::apply`]), an edition that
    /// moved with its group's matched file included.
    ///
    /// **Counted on every derive, not only the one that moved them**, for
    /// [`Self::kept_editions`]' reason: a join is a standing fact of the
    /// files, the rules and the match rows, and a count that went quiet once
    /// the rows were written would say the joins had gone.
    pub joined: usize,
    /// Works that joined nothing and moved, with their own volume numbers,
    /// into the series their directory's joined files went to
    /// ([`joins::apply`], spec §4 "Directories follow").
    ///
    /// Counted on every derive, for [`Self::joined`]'s reason.
    pub followed: usize,
    /// Works whose name is a range (`v01-03`): each a book of its own beside
    /// the volumes it collects, titled by its range ([`title_of`]).
    ///
    /// Counted on every derive, for [`Self::joined`]'s reason.
    pub ranged: usize,
    /// Works shown as a comic's issues, each a book with a number of its own
    /// (`work.issue_label`), counted on every derive.
    pub issues: usize,
    /// Pairs whose files share a work by content and whose alignment this pass
    /// did not write: the match pass numbers a file's pages from its prints
    /// and the edition from the scan, which can differ for good
    /// (`fingerprints.rs`, `numbers_other_pages`), and runs on the pass's
    /// numbers would name pages the edition lacks, or the wrong ones
    /// ([`joins::write_alignments`]). Counted on every derive, for
    /// [`Self::joined`]'s reason, so a join without its ⇄ says why.
    pub unwritten_alignments: usize,
    /// Editions a join, an unjoin or a Split left on a work that keeps
    /// others, moved onto the work this derive placed their file on with
    /// their readers' positions, notes and truth ([`joins::move_left_behind`]).
    /// What each carried is in the fold's counts above, and an edition moved
    /// is not one of [`Self::kept_editions`], as it no longer stands.
    pub moved_editions: usize,
    /// Editions such a move refused, left standing on both works, each named
    /// in [`Self::unfoldable`]. Counted on every derive, for
    /// [`Self::kept_editions`]' reason: each derive tries the move again.
    pub unmoved_editions: usize,
    /// Editions this derive did not write, each of whose files is a spare, a
    /// member it wrote, or gone, deleted in the cases [`retire`] lists:
    /// standing, each would serve a spare's pages or show a file twice. Its
    /// readers' rows follow their pages where a file became a spare, or took
    /// another key with no hand work left on it, but wait where [`retire`] says,
    /// as behind another copy that had the key before, unless the file is shown.
    /// The alignments naming it stay; its page flags and credits go, and it is
    /// not one of [`Self::kept_editions`].
    pub retired_editions: usize,
    /// Editions this derive did not write left standing though they hold a
    /// file it filed as a spare, because another of their files is one it
    /// cannot account for: under no directory, or scanned and placed nowhere,
    /// as bytes that are no archive are. Each serves a spare's pages, so it is
    /// counted on every derive, for [`Self::kept_editions`]' reason; on a work
    /// this derive wrote it is one of those too.
    pub unretired_editions: usize,
    /// Page flags, spreads and credit pages alike, dropped because the copy
    /// their edition showed on that page is one it no longer shows there
    /// ([`drop_flags_off_old_copies`]), and spreads alone where another file,
    /// with none read, took their file's place ([`spreads::settle`]): a flag
    /// measures one file's page, not another's. Counted for
    /// [`Self::discarded_rows`]' reason.
    pub dropped_page_flags: usize,
    /// Solver alignments dropped where a content link puts two editions on
    /// one work and no stored pair names the two files they show, or the one
    /// stored has a page count other than theirs; or where one's shown copy
    /// changed and no link puts the two together ([`joins::write_alignments`]):
    /// an alignment numbers one file's pages, and kept under another copy it
    /// would turn a reader to pages that copy does not hold. Counted for
    /// [`Self::discarded_rows`]' reason.
    pub dropped_alignments: usize,
    /// Seeded rule 1 as the person edited or turned it off, which the
    /// migration to the directory rule kept ([`crate::rules::kept_seed_rule`]).
    /// Named on every derive, for [`Self::kept_editions`]' reason: it is a
    /// standing fact, and the report is where a person looks for why a book did
    /// not stand alone. Where it and the directory rule both give a book a
    /// series, the later decides, and a drag can change which, so nothing
    /// reading this field may assume one; a book only one gives a series to,
    /// such as one alone in its own directory, keeps it in either order.
    pub kept_seed_rule: Option<crate::rules::KeptSeedRule>,
    /// Each pair at the bar that a derive would not join, and each split one
    /// whatever its score, with why, which the preview of an align
    /// suggestion's accept gives ([`crate::suggestions::preview`]). A pair that
    /// takes no part is absent, as one whose file is not read whole or no
    /// library matches.
    pub refused_joins: Vec<RefusedJoin>,
}

impl DeriveReport {
    /// Add what a fold, or one edition's move, carried and left behind.
    fn count_moved(&mut self, moved: &crate::fold::Moved) {
        self.moved_positions += moved.positions;
        self.lost_positions += moved.lost_positions;
        self.moved_notes += moved.notes;
        self.dropped_notes += moved.dropped_notes;
        self.moved_truth_pages += moved.truth_pages;
        self.moved_truth_collisions += moved.collisions;
        self.discarded_rows += moved.discarded;
        self.uncarried_alignments += moved.uncarried_alignments;
    }
}

/// Whether a derivation reconciles `<root>/.taiyaku/` or leaves the tree
/// alone.
///
/// **Two call sites, and both of them write.** `derive` calls
/// [`crate::hand::reconcile`] per root, which writes a missing document back
/// where the root keeps them, and `write_work` calls
/// [`crate::hand::rename_from`], which renames a document when a work's
/// `content_key` moves, even inside a root that keeps none — a rekey
/// stranding a document is the defect it exists to prevent.
///
/// **[`Documents::Skip`] suppresses writes, never reads.** `hand::load` stays
/// on: a hand-set title is part of the structure a preview claims to predict,
/// and loading it is what makes the preview's answer the same answer a save
/// would produce. Skipping the read instead would make the preview lie about
/// every work anyone has ever corrected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Documents {
    /// Reconcile `<root>/.taiyaku/` as a real derivation does.
    Reconcile,
    /// Touch no file under any root. Reads stay on.
    Skip,
}

/// [`derive_with`] under [`Documents::Reconcile`] — what a real derivation is.
///
/// Kept as its own function rather than a defaulted parameter because most of
/// its call sites are tests, and none of them has an opinion about documents.
///
/// # Errors
///
/// As [`derive_with`].
pub fn derive(conn: &Connection) -> Result<DeriveReport, String> {
    derive_with(conn, Documents::Reconcile)
}

/// Turn every `scan_entry` in the store, whichever library holds its
/// directory, into series, works, editions and members, through the rules.
///
/// Idempotent by construction: series are reconciled on `sort_title`, and
/// works on `(series_id, volume)`, both across the store, so
/// running this twice over unchanged facts writes no second set of rows, and
/// nothing to a work that has not changed ([`write_work`]).
///
/// **No transaction of its own — but everything under it can still be
/// wrapped in one.** [`write_work`] opens one per work it writes, which
/// `import::scanned_inserting`'s own nests in, and [`crate::fold::absorb`]
/// opens one per fold; all three do it through [`crate::Nested`] rather than
/// `unchecked_transaction` directly: a plain `BEGIN` — the same constraint
/// [`crate::import::replace_alignments`] records — is refused outright inside
/// an already-open transaction, where `Nested` instead nests as a
/// `SAVEPOINT`. Called plainly, as [`fn@derive`]'s callers call it, nothing
/// is open yet, so `Nested` takes the real-`BEGIN` branch for each work and
/// each fold and a derive is atomic per work — save a work rekeyed under
/// [`Documents::Reconcile`], which commits before and after
/// [`crate::hand::rename_from`] (see [`write_work`]) — and not across
/// the store: the right grain for that case, since a store that
/// half-derives has half its works current, not none of them.
///
/// **`preview` is the one caller that needs the store-wide grain, and gets
/// it without this function changing at all.** It wraps a whole `derive_with`
/// pass in a transaction of its own, so it can roll every write back
/// together; the per-work and per-fold `Nested` scopes above then take the
/// `SAVEPOINT` branch instead, nesting inside that outer transaction rather
/// than refusing it. See that type's own doc.
///
/// `documents` governs whether this pass writes under `<root>/.taiyaku/` at
/// all — see [`Documents`]. [`fn@derive`] is this function under
/// [`Documents::Reconcile`], which is what every caller but the rule-editor
/// preview wants.
///
/// # Errors
///
/// Returns an error if the rules or the roots cannot be read, if a `scan_entry`
/// row will not project, or if SQLite refuses one of the statements below. A
/// rule whose pattern does not compile is **not** one of those: `Engine::load`
/// returns it as a complaint and the rule matches nothing, so one malformed
/// pattern cannot leave a library underived. Neither is a file that has gone
/// or a container that will not open; see [`DeriveReport`].
pub fn derive_with(conn: &Connection, documents: Documents) -> Result<DeriveReport, String> {
    done(derive_watched(conn, documents, &[], &Unwatched)?)
}

/// The report of a derive watched by [`Unwatched`], for a caller that never
/// cancels one.
///
/// # Errors
///
/// `Unwatched` is never cancelled; a cancel is an `Err` rather than a panic
/// all the same, as `scan::scan_root` answers it.
pub fn done(outcome: Outcome<DeriveReport>) -> Result<DeriveReport, String> {
    match outcome {
        Outcome::Done(report) => Ok(report),
        Outcome::Cancelled(step) => Err(format!("the derive stopped while {}", step.as_str())),
    }
}

/// [`derive_with`], reporting to `watch` the bytes hashed of the bytes to
/// hash, then the works written of the works to write, then the tail.
///
/// **A cancel leaves what a stop at the same point would.** The flag is read
/// before each folder is sized, each entry classified and each work written,
/// and before the tail. Every digest and work written stays, none is
/// half-written, and the tail waits for the next derive
/// (spec 2026-11-15-first-scan-progress-and-cancel §5).
///
/// A paused directory that `fresh` does not name is frozen ([`frozen_entries`]).
///
/// # Errors
///
/// As [`derive_with`].
pub fn derive_watched(
    conn: &Connection,
    documents: Documents,
    fresh: &[i64],
    watch: &dyn Watch,
) -> Result<Outcome<DeriveReport>, String> {
    derive_in(
        conn,
        documents,
        &setup(conn, fresh)?,
        watch,
        Mode::Full,
        Vec::new(),
    )
}

/// Which derive [`derive_in`] runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Mode {
    /// The derive itself: every entry hashed, every group written, then the
    /// tail.
    Full,
    /// The early pass a filling derive runs while files wait to be hashed
    /// ([`fill::early_pass`]): an entry still to hash holds back the group
    /// its own key names and is read no further, no copy is measured, only
    /// the groups [`fill::early_writes`] keeps are written, and the tail
    /// waits for the full derive, since it reads and writes the whole store.
    Early,
}

/// What a derive reads before its first entry: the rules, the roots, the
/// roots it reads frozen, the roots a library matching by content reaches, and
/// the libraries reaching each root.
struct Setup {
    engine: Engine,
    roots: Vec<Root>,
    frozen: HashSet<i64>,
    /// Each root any library with matching on reaches
    /// ([`crate::matches::reach`]), where a file naming a volume and a chapter
    /// is a chapter ([`is_loose`]).
    matched: HashSet<i64>,
    /// The libraries reaching each root
    /// ([`crate::reach::libraries_reaching_each`]), from `roots`, which key
    /// its loose chapters' entry ([`own_key`]): an early pass and [`place`]
    /// read this one answer, so a held-back group is the one `place` fills.
    reaching: HashMap<i64, Vec<i64>>,
    /// The digest of every file an edition had, shown or aside, before any pass wrote
    /// one, which tells a file rewritten since from a book already here
    /// ([`reading::in_runs`]).
    held: HashSet<String>,
}

/// The [`Setup`] of a derive given `fresh`. A filling derive reads it once
/// and hands the one value to its queue, every pass and its full derive: a
/// pause can change while a job runs (a pressed Scan unpauses its directories
/// before it waits for the job, and a waiting job's cancel pauses them), and a
/// pass that read another frozen set than the full derive would show a volume
/// the job's end then changes, and the full derive would hash files the job's
/// line never counts.
fn setup(conn: &Connection, fresh: &[i64]) -> Result<Setup, String> {
    // Once, for the whole library. `Engine::compile` is where every regex in
    // the rule set is compiled, and compiling per entry would recompile the
    // same handful of patterns for every file in a library of thousands.
    //
    // The complaints are dropped here rather than propagated: a malformed
    // pattern disables its own rule and nothing else, and the callers that
    // report them to a person compile the rules themselves. Surfacing them a
    // second time from here would mean two callers deciding how loudly to say
    // the same thing.
    let (engine, _complaints) = Engine::load(conn)?;
    let roots = crate::scan::roots(conn)?;
    // On `conn`, so a caller's transaction sees the pauses it wrote. A root
    // `fresh` names is read as the walk saved it whatever its pause says: a
    // pressed Scan's unpause is best-effort, and freezing the directory it was
    // pressed for would hash and write nothing of what it walked.
    let frozen: HashSet<i64> = crate::scan::paused(conn)?
        .into_iter()
        .filter(|id| !fresh.contains(id))
        .collect();
    let matched = crate::matches::reach(conn)?.into_keys().collect();
    let reaching = crate::reach::libraries_reaching_each(&roots);
    let held = conn
        .prepare("SELECT sha256 FROM member UNION SELECT sha256 FROM spare")
        .and_then(|mut statement| statement.query_map([], |r| r.get(0))?.collect())
        .map_err(|e| format!("reading the digests the editions have: {e}"))?;
    Ok(Setup {
        engine,
        roots,
        frozen,
        matched,
        reaching,
        held,
    })
}

/// [`derive_watched`] in either [`Mode`], over the rules, the roots and the
/// frozen set `setup` holds, so the passes of a filling derive and its full
/// derive, handed one [`Setup`], read one input.
///
/// `vanished` names the files the caller found gone before it, as
/// [`vanished_name`] names them: its report starts with them, and none is
/// listed or opened again.
fn derive_in(
    conn: &Connection,
    documents: Documents,
    setup: &Setup,
    watch: &dyn Watch,
    mode: Mode,
    vanished: Vec<String>,
) -> Result<Outcome<DeriveReport>, String> {
    let Setup {
        engine,
        roots,
        frozen,
        ..
    } = setup;

    let mut report = DeriveReport {
        kept_seed_rule: crate::rules::kept_seed_rule(conn)?,
        ..DeriveReport::default()
    };
    report.unreadable.vanished = vanished;
    let Grouped {
        groups,
        mut named_series,
        waiting,
        runs,
        numbered,
    } = match grouped(conn, setup, watch, mode, &mut report)? {
        Outcome::Done(grouped) => grouped,
        Outcome::Cancelled(step) => return Ok(Outcome::Cancelled(step)),
    };
    // Before the pick and the joins move an edition out of its group, so the
    // group it leaves, though it keeps no named file, waits as well: the full
    // derive measures first and may move nothing.
    let named_before = if mode == Mode::Early {
        fill::named_groups(conn, &groups, &waiting)?
    } else {
        BTreeSet::new()
    };
    // Before the joins, so an edition's spares move with its shown copy.
    let copy_sets::Picked {
        groups,
        moved,
        mut unmeasured,
    } = copy_sets::pick(conn, groups, frozen, watch, mode, &mut report)?;
    let lost = Some(runs::Lost { runs: &runs, roots });
    let (groups, joined) = joins::apply(conn, groups, &moved, lost, &mut report)?;
    // After the joins: a volume can join another spelling's work, and a
    // chapter anchored in it goes where its file ends up.
    let placement::Placement {
        mut groups,
        unmeasured: chapters_unmeasured,
        anchored,
        by_number,
    } = placement::place_chapters(conn, groups, setup, watch, mode, &mut report)?;
    unmeasured.extend(chapters_unmeasured);
    // Of every group placed, written by this pass or not: `held_work` leaves a
    // row whose content another group claims, or that holds another group's
    // file, and a group an early pass leaves still claims its content and
    // holds its files, so no group it writes takes that group's row.
    let placed = Placed::of(conn, &groups, lost)?;
    if mode == Mode::Early {
        let writes =
            fill::early_writes(conn, &groups, &waiting, &named_before, &unmeasured, &placed)?;
        groups.retain(|key, _| writes.contains(key));
        // Only the series of what it writes (design call 12), so no series
        // shows early holding no work.
        named_series = groups
            .values()
            .filter_map(|group| group.series.clone())
            .collect();
    } else {
        // `joins::apply` and `placement::place_chapters` can place a group in
        // an admin's hand series that no file on disk names.
        named_series.extend(groups.values().filter_map(|group| group.series.clone()));
    }

    // A series with only loose chapters still needs a row to hold its entry.
    let mut series_ids: BTreeMap<String, i64> = BTreeMap::new();
    for title in named_series {
        let id = reconcile_series(conn, &title)?;
        series_ids.insert(title, id);
    }
    report.series = series_ids.len();

    let mut written: BTreeSet<i64> = BTreeSet::new();
    // Each work whose hand document `write_work` could not read or apply this
    // pass, with the read-back's own message. The fold below refuses a pair
    // whose target is one; see its comment.
    let mut unread: BTreeMap<i64, String> = BTreeMap::new();
    // `(work_id, edition key)` pairs this pass wrote or found already written
    // — narrower than `written` alone, because a work in it can still be
    // holding an edition this pass never touched (`DeriveReport::kept_editions`).
    // `superseded` needs the narrower set: only these rows count as evidence
    // that a candidate's material has a home. `group.editions.keys()` is
    // exactly what `import::scanned`'s `Scope::Scan` arm writes into `edition`
    // for a work `write_work` writes, and what `unchanged` found for one it left.
    let mut written_editions: BTreeSet<(i64, String)> = BTreeSet::new();
    // What this pass filed as a spare and wrote as a member, which [`retire`]
    // reads an edition left standing against.
    let mut wrote = Wrote {
        by_number,
        ..Wrote::default()
    };
    // Each edition whose shown copy changed, by work and key, whose solver
    // alignments [`joins::write_alignments`] solves again or drops.
    let mut changed: BTreeSet<(i64, String)> = BTreeSet::new();
    for left in &moved {
        wrote.moved.extend(
            left.paths
                .iter()
                .map(|path| (path.clone(), left.key.clone())),
        );
    }
    let to_write = u64::try_from(groups.len()).unwrap_or(u64::MAX);
    let mut works_written: u64 = 0;
    let mut work_ids: BTreeMap<GroupKey, i64> = BTreeMap::new();
    let mut hubs: BTreeMap<i64, String> = BTreeMap::new();
    // Before the writes, which mark each edition by what it holds then.
    let guests = joins::guests(conn)?;
    // Before the writes, so each chapter edition a reader's row stands on is
    // read as it stood, and [`retire`] can tell an edition from one the writes
    // add. A full pass only: an early one returns before the tail, where the
    // rows follow.
    let chapters_read = if mode == Mode::Full {
        wrote.stood = stored_editions(conn)?;
        let before = reading::before(conn)?;
        let lost = runs::Lost { runs: &runs, roots };
        let issues = (&issues::NoVolume::of(&groups), &numbered);
        let in_runs = reading::in_runs(conn, engine, lost, &setup.held, issues)?;
        Some((before, in_runs))
    } else {
        None
    };
    let of_issues = issues::series_of_issues(conn)?;
    let stopped = issues::Stopped {
        numbered: &numbered,
        series: &of_issues,
    };
    // A group waiting for another ([`waits_for`]) is written in a later
    // round. After a round that writes nothing, the next writes every group
    // left without waiting, so two entries waiting on each other still are.
    let mut pending: Vec<(GroupKey, Group)> = groups.into_iter().collect();
    let mut may_wait = true;
    while !pending.is_empty() {
        let mut waiting = Vec::new();
        let before = works_written;
        for (key, mut group) in pending {
            watch.at(Step::Writing, works_written, Some(to_write));
            // Between works, each written in a transaction of its own, so a
            // cancel leaves none half-written. The issues among them get their
            // order: with none, the series page lists them wrong, Continue
            // offers none of them, and the inbox asks about their series. Best
            // effort, or a store another connection holds would make the cancel a
            // failure: the next derive orders them too.
            if watch.cancelled() {
                let _ = issues::settle(conn, None);
                return Ok(Outcome::Cancelled(Step::Writing));
            }
            let series_id = match &group.series {
                Some(title) => Some(
                    *series_ids
                        .get(title)
                        .ok_or_else(|| format!("no series row was reconciled for `{title}`"))?,
                ),
                None => None,
            };
            if may_wait
                && let Some(first) = waits_for(conn, series_id, &key, &group, &placed)?
                && !work_ids.contains_key(&first)
            {
                waiting.push((key, group));
                continue;
            }
            settle_brought(conn, series_id, &mut group, &placed)?;
            let (work_id, hub, keys) = write_work(
                conn,
                series_id,
                &group,
                &placed,
                documents,
                &mut unread,
                &mut report,
            )?;
            hubs.insert(work_id, hub);
            changed.extend(keys);
            written_editions.extend(group.editions.keys().cloned().map(|key| (work_id, key)));
            wrote.add(work_id, &group);
            written.insert(work_id);
            work_ids.insert(key, work_id);
            works_written += 1;
        }
        may_wait = works_written > before;
        pending = waiting;
    }
    watch.at(Step::Writing, works_written, Some(to_write));
    if mode == Mode::Early {
        issues::settle(conn, None)?;
        return Ok(Outcome::Done(report));
    }
    // Ahead of the cancel below: the writes took the join marks that say which
    // rows follow, so the next derive could not tell.
    joins::follow_files(conn, &written_editions, &guests, &joined.moved, &mut report)?;
    // The rest of the tail reads and writes the whole store, so a cancelled
    // derive leaves all of it to the next one, as a stop does, but for the
    // order of the issues it wrote, as above.
    if watch.cancelled() {
        let _ = issues::settle(conn, None);
        return Ok(Outcome::Cancelled(Step::Writing));
    }
    watch.at(Step::Finishing, 0, None);

    // Once every work is written, as `fold::move_edition` carries rows onto
    // an edition it does not check stands; past the cancel check, so a
    // cancelled derive leaves the move to the next, which finds it the same way.
    let refused_moves = joins::move_left_behind(
        conn,
        &written,
        &written_editions,
        &hubs,
        &joined.moved,
        documents,
        &mut report,
    )?;
    // Before the folds: `fold::edition_map` maps an edition onto one holding
    // its file as a spare, and a row no derive wrote this pass is no evidence
    // it does. After the moves, which place a moved edition's readers by its
    // own spares, as a fold places a folded work's.
    let spares_held = spares_held(conn)?;
    clear_unwritten_spares(conn, &written, &written_editions, frozen)?;

    // **The one place `derive` itself deletes a work holding a person's rows** —
    // `scan::apply_removal` deletes the works a removed root alone accounted
    // for before it calls back into this same `derive_with`.
    // `superseded` decides *which* work the fold takes and
    // `fold::absorb` decides whether it can be taken safely — the reader's
    // rows moving onto the target first, in one transaction, with the delete
    // last. A pair it refuses is counted (`DeriveReport::unfolded_works`) and
    // left standing, never propagated: a scan that died because one work of
    // thousands could not be folded would be worse than a scan that folds
    // nothing.
    //
    // The refusal's own message travels out in `DeriveReport::unfoldable`
    // rather than being dropped for the count beside it: it already names the
    // work and the keys, and a count alone leaves an operator with "1
    // superseded work left standing" over a library of thousands.
    // **Where the document about to become an orphan sits** — read here,
    // before `absorb` runs, because `absorb`'s own `DELETE FROM work` removes
    // the `from_work` row itself: `hand::path_for` joins through `work`,
    // `edition`, `member` and `root` to resolve an address (it never reads
    // `migrated_document`), and once that row is gone there is nothing left
    // for it to join through. Captured after the delete instead, `path_for`
    // would find no `from_work` to query at all.
    //
    // `migrated_document`'s own `ON DELETE CASCADE` is a separate mechanism,
    // not this one: it is what makes the file an orphan in the first place,
    // by taking `from_work`'s marker row with it so `reconcile`'s `owed`
    // query stops naming it — see the "After everything" comment below,
    // where that cascade is the reason this whole loop must run after the
    // fold rather than before it.
    //
    // This does not move, copy or merge the document itself — see
    // [`crate::hand::Absorbed`] for why a fold is not allowed to decide that
    // on its own — it only remembers where to point a person who reads the
    // orphan report.
    let mut absorbed_into: HashMap<PathBuf, crate::hand::Absorbed> = HashMap::new();
    // Each work whose fold was refused, with its refusal's place in
    // `unfoldable`, which [`retired_after`] corrects where [`retire`] then
    // deletes one of its editions.
    let mut refused_folds: BTreeMap<i64, usize> = BTreeMap::new();
    // Before the folds and the retirement, which count what a person set on an edition
    // as gone with it.
    let mut to_empty = issues::carry_by_hand(
        conn,
        (&written, &written_editions),
        &wrote,
        &unread,
        documents,
        &mut report,
    )?;
    let mut folded: BTreeMap<i64, i64> = BTreeMap::new();
    for (from_work, into_work) in superseded(conn, &written, &written_editions, &wrote.copies)? {
        // **Refused while the target's document did not read this pass.** The
        // hand-value clash check reads rows and cannot see what that document
        // holds, and a fold that carries a value can arm the target, after which
        // the fixed file is never read back. Left standing, the next scan
        // reads the fixed file and then folds.
        if let Some(why) = unread.get(&into_work) {
            report.unfolded_works += 1;
            refused_folds.insert(from_work, report.unfoldable.len());
            report.unfoldable.push(format!(
                "work {from_work} was not folded into work {into_work}, whose hand document \
                 did not read on this pass ({why}); fix the file and scan again; nothing was \
                 moved and nothing was deleted"
            ));
            continue;
        }
        // Its reader's rows go each to the issue its file is, which a fold into one
        // of them would lose a place to.
        if issues::left_its_key(conn, from_work)? {
            to_empty.works.insert(from_work, false);
            continue;
        }
        let stops_being_an_issue = issues::stops_being_one(conn, from_work, into_work, &stopped)?;
        // What a person put on an issue is of that book alone, and the other work
        // can show another. Its own stands with no edition, for its file to have
        // again.
        if stops_being_an_issue && issues::holds_a_persons(conn, from_work)? {
            to_empty.works.insert(from_work, true);
            report.unfolded_works += 1;
            refused_folds.insert(from_work, report.unfoldable.len());
            report.unfoldable.push(format!(
                "work {from_work} was not folded into work {into_work}, which has its file and is \
                 no issue, as a reader's place, a note or a hand-set value is on it; nothing was \
                 moved and nothing was deleted"
            ));
            continue;
        }
        let document_path = crate::hand::path_for(conn, from_work)?;
        let outcome = crate::fold::absorb(conn, from_work, into_work)?;
        // An issue's edition goes with a refused fold too, as an entry it is read as
        // a chapter of has its file now, and it would show on both.
        if matches!(outcome, crate::fold::Outcome::EntryProgressConflict(_))
            || (stops_being_an_issue && matches!(outcome, crate::fold::Outcome::Refused(_)))
        {
            to_empty.works.insert(from_work, stops_being_an_issue);
        }
        match outcome {
            crate::fold::Outcome::Folded(moved) => {
                // **The target is read after the fold, unlike the path.** The
                // fold can carry the folded work's hand title onto it
                // (`fold::Moved::hand_carried`), and the orphan report names
                // the work by the title a person will find it under.
                let target: Option<(String, String)> = conn
                    .query_row(
                        "SELECT slug, title FROM work WHERE id = ?1",
                        [into_work],
                        |row| Ok((row.get(0)?, row.get(1)?)),
                    )
                    .optional()
                    .map_err(|e| format!("reading the absorbing work {into_work}: {e}"))?;
                // **A carried value must reach the target's document**, or a
                // rebuild from the files loses it: `reconcile` below writes
                // only a missing document and reports a present one that
                // disagrees as stale. Not under `Documents::Skip`, which writes
                // no file; a target whose document did not read never gets
                // here (see the refusal above). A failed write is
                // `reconcile`'s to report.
                if moved.hand_carried > 0 && documents == Documents::Reconcile {
                    crate::hand::save(conn, into_work)?;
                }
                report.emptied_works += 1;
                report.count_moved(&moved);
                folded.insert(from_work, into_work);
                // Only a completed fold orphans anything — a refused one
                // deletes nothing, per `Outcome::Refused`'s own doc. A path
                // of `None` means `from_work` had no document to strand
                // (an imported work, or one nobody ever hand-edited); a
                // target of `None` cannot happen for a work `superseded`
                // just named as a fold target, but is handled rather than
                // asserted away.
                if let (Some(path), Some((slug, title))) = (document_path, target) {
                    absorbed_into.insert(path, crate::hand::Absorbed { slug, title });
                }
            }
            crate::fold::Outcome::Refused(why)
            | crate::fold::Outcome::EntryProgressConflict(why) => {
                report.unfolded_works += 1;
                refused_folds.insert(from_work, report.unfoldable.len());
                report.unfoldable.push(why);
            }
        }
    }

    // After the folds, each of which takes the one work holding every file of another
    // as it was: a file rewritten, or renamed and aside, leaves its issue to this.
    let editions = (&written, &written_editions);
    issues::filed_elsewhere(conn, editions, &wrote, &stopped, &mut to_empty, &mut report)?;

    // After the folds, which place a folded work's readers by its own spares.
    clear_stale_spares(conn, &written, &wrote, frozen)?;

    // After the folds, so a work whose every file became a spare by name or by
    // bytes has folded, with its readers' rows, onto the work showing them.
    let retired = retire(
        conn,
        &written_editions,
        &wrote,
        &hubs,
        &to_empty,
        &spares_held,
        documents,
        &mut report,
    )?;
    // A refusal said nothing was deleted, which the retirement just made
    // untrue of its work's edition.
    for (work, keys) in &retired.keys {
        if let Some(&at) = refused_folds.get(work) {
            report.unfoldable[at] = retired_after(&report.unfoldable[at], keys);
        }
        for key in keys {
            if let Some(&at) = refused_moves.get(&(*work, key.clone())) {
                report.unfoldable[at] =
                    retired_after(&report.unfoldable[at], std::slice::from_ref(key));
            }
        }
    }

    // After the folds, which carry a whole work's rows by their own rule, and
    // after the retirement, so a row on an edition it took follows on this
    // derive rather than the next.
    if let Some((chapters_read, in_runs)) = &chapters_read {
        let lost = runs::Lost { runs: &runs, roots };
        reading::follow_runs(
            conn,
            in_runs,
            (&lost, &folded),
            &written_editions,
            &mut report,
        )?;
        count_waiting(conn, &retired.followed_off, chapters_read, &mut report)?;
        reading::follow_chapters(conn, chapters_read, &written_editions, &mut report)?;
        // After every step that places a row by what became of its edition, so
        // it sees only what they left; before the read-through marks, so that a
        // place lands before a mark can take its key.
        let counted = strays::Counted {
            followed_off: &retired.followed_off,
            before: chapters_read,
        };
        strays::send_home(conn, &written_editions, &counted, &mut report)?;
        reading::read_through_volumes(conn, chapters_read, &wrote, &mut report)?;
    }
    // After the readers' rows followed their pages, which can leave none on a work.
    report.emptied_works += issues::forget_unheld(conn, &to_empty)?;
    // After the retirement, as a document names every edition its work has.
    if documents == Documents::Reconcile {
        for work in &to_empty.owe_documents {
            crate::hand::save(conn, *work)?;
        }
    }

    let owned: BTreeSet<(i64, String)> = anchored
        .iter()
        .map(|anchor| {
            let work_id = work_ids
                .get(&anchor.into)
                .copied()
                .ok_or_else(|| format!("no work was written for group {:?}", anchor.into))?;
            Ok((work_id, anchor.key.clone()))
        })
        .collect::<Result<_, String>>()?;
    // After the folds, so the host already holds whatever alignment a fold
    // carried onto it, and a person's among them keeps the solver's out.
    joins::write_alignments(conn, &joined, &changed, &owned, &work_ids, &mut report)?;
    placement::write_chapter_alignments(conn, &anchored, &work_ids, &mut report)?;

    // After the folds, so a work folded away this pass is gone rather than
    // marked or counted found again. Under both `Documents` modes: a
    // rolled-back preview predicts the mark as it predicts everything else.
    digest_held_members(conn, roots, frozen, watch, &mut report.unreadable)?;
    (report.marked_missing, report.found_again) = mark_missing(conn)?;
    // After every work has its series and its files, and those of none are marked.
    issues::settle(conn, None)?;
    refresh_block_starts(conn)?;

    // After the folds, because a fold is what empties a series — but over the
    // whole library rather than over the works just folded, for the reason
    // `DeriveReport::series_holding_no_work` gives.
    report.series_holding_no_work = conn
        .query_row(
            "SELECT count(*) FROM series s
              WHERE NOT EXISTS (SELECT 1 FROM work w WHERE w.series_id = s.id)",
            [],
            |r| r.get::<_, i64>(0),
        )
        .map(|n| usize::try_from(n).unwrap_or(usize::MAX))
        .map_err(|e| format!("counting series left with no works: {e}"))?;

    // Raised last, because every kind of proposal points at a series row and
    // this is the point at which every series this derive touched has one.
    // `proposals::raise` is idempotent, so a rescan over unchanged facts opens
    // nothing a person has already dismissed or accepted.
    //
    // **The one call, and its count kept.** A second call anywhere else would
    // see every proposal this call just opened already sitting in `proposal`,
    // and `INSERT OR IGNORE` would report zero new rows for every one of them.
    // See `DeriveReport::raised`.
    report.raised = proposals::raise(conn)?;

    // **After everything — which is two different constraints, not one.**
    //
    // The first is `write_roots`, above: `hand::path_for` resolves an address
    // through `member.root_id`, which is still NULL on a work this pass has
    // just minted until `write_roots` has run for it — the same ordering the
    // read-back's own comment records, and getting it wrong here would report
    // every work in a new library as having no address rather than as
    // reconciled.
    //
    // **The second is the fold above, and it is not about addressing at
    // all.** `migrated_document.work_id` is `ON DELETE CASCADE`, and
    // `fold::absorb`'s `DELETE FROM work` — reached through `superseded` just
    // above — is a place this project takes that cascade; another
    // is `scan::apply_removal`'s own `DELETE FROM work`, which fires it
    // just the same whenever a doomed work carries a `migrated_document` row.
    // Either way — folded away here, or deleted with its root there — the
    // instant the work's row goes, its `migrated_document` row goes with it,
    // so `reconcile`'s `owed` query (which reads that table) stops naming it.
    // Run this loop *before* the fold instead, and the folded work's row is
    // still there: its address is still in `expected`, its file is still
    // `present`, the two agree, and nothing is reported — the document only
    // surfaces as an orphan on some later pass, whenever something else next
    // disturbs the work it was folded into. Run after, as below, and the same
    // pass that deletes the row is the pass that reports the document
    // address-less. `folding_a_work_away_orphans_its_hand_document_on_the_same_pass`
    // pins this.
    // **Skipped whole, not per-root.** `reconcile` writes (gap repair), renames
    // and reports; a preview wants none of the three, and the report fields it
    // populates would be artefacts of a derivation nobody asked to keep.
    if documents == Documents::Reconcile {
        for root in roots {
            let found = crate::hand::reconcile(conn, root)?;
            report.repaired_documents += found.repaired;
            report.unwritable_documents.extend(found.unwritable);
            report.orphan_documents.extend(found.orphans);
            report.declined_documents.extend(found.declined);
            report.stale_documents.extend(found.stale);
        }
    }

    // **Correlated here, not inside `reconcile`.** `reconcile` is a pure
    // per-root function that never sees a fold; `derive` is the one place
    // that watches both the sweep just above and the fold loop before it, so
    // it is the only place this join can be made at all. A path captured in
    // `absorbed_into` that matches no orphan is the ordinary case, not a
    // gap: a work nobody ever hand-edited has no document to strand, so most
    // folds add nothing here.
    for orphan in &mut report.orphan_documents {
        if let Some(absorbed) = absorbed_into.get(&orphan.path) {
            orphan.absorbed_into = Some(absorbed.clone());
        }
    }

    runs::forget_names(conn, &runs)?;

    // Last, once every work holds its range end: the match pass lists again
    // as soon as the row goes.
    pay_derive_owed(conn)?;

    Ok(Outcome::Done(report))
}

/// Delete the row saying no derive has run since the upgrade to copies
/// ([`crate::matches::awaiting_a_derive`]), in a transaction of its own.
/// Read first, so a derive that owes nothing opens no write.
fn pay_derive_owed(conn: &Connection) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("recording that a derive has run: {e}");
    if !crate::matches::awaiting_a_derive(conn)? {
        return Ok(());
    }
    let tx = crate::Nested::open(conn, "derive_owed").map_err(failed)?;
    tx.execute("DELETE FROM derive_owed", []).map_err(failed)?;
    tx.commit().map_err(failed)
}

/// Every root's entries resolved, hashed where they become members, filed
/// into groups by [`place`], and each copy those groups hold measured by
/// [`measure_heights`]. Nothing is written but digests, page heights and the
/// series rows [`runs::carry`] renames.
///
/// In [`Mode::Early`] nothing is hashed, sized or measured: an entry
/// [`hashes`] accepts puts itself and its own key into [`Grouped::waiting`]
/// and goes no further, so it is neither placed nor counted.
fn grouped(
    conn: &Connection,
    setup: &Setup,
    watch: &dyn Watch,
    mode: Mode,
    report: &mut DeriveReport,
) -> Result<Outcome<Grouped>, String> {
    let Setup {
        engine,
        roots,
        frozen,
        ..
    } = setup;
    // Hashing is shown from here, with no total yet: sizing the folders below
    // can take a while on a share, and the screen must not stay on the walk.
    watch.at(Step::Hashing, 0, None);

    let size = mode == Mode::Full;
    let input = read_input(conn, engine, roots, frozen, watch, report, size)?;
    let (to_classify, mut runs) = match input {
        Outcome::Done(read) => read,
        Outcome::Cancelled(step) => return Ok(Outcome::Cancelled(step)),
    };
    // Before anything looks a series up by its name, and before [`place`] reads
    // the hand placements this moves.
    runs::carry(conn, roots, &mut runs)?;
    grouped_from(conn, setup, watch, mode, (to_classify, runs), report)
}

/// [`grouped`] from the input it read, every series named by its run.
fn grouped_from(
    conn: &Connection,
    setup: &Setup,
    watch: &dyn Watch,
    mode: Mode,
    (to_classify, runs): (Input<'_>, Runs),
    report: &mut DeriveReport,
) -> Result<Outcome<Grouped>, String> {
    let Setup {
        frozen,
        matched,
        reaching,
        ..
    } = setup;
    let numbered = issues::numbered(&to_classify);
    let mut staged: Vec<Staged> = Vec::new();
    let mut named_series: BTreeSet<String> = BTreeSet::new();
    let mut waiting = Waiting::default();
    let mut waiting_chapters: BTreeSet<(GroupKey, Vec<i64>)> = BTreeSet::new();
    let declared = chapter_entry::declared_chapters(conn)?;

    // Every root is admitted and claimed before the first digest, so the
    // bytes to hash are known before the first is read. Nothing a root's classify
    // writes is read by another root's admit or claim: a digest lands on its
    // own root's `scan_entry` row, and claims are per root.
    let to_hash: u64 = to_classify
        .iter()
        .flat_map(|(_, kept)| kept)
        .filter_map(|(_, bytes)| *bytes)
        .sum();
    let mut hashed: u64 = 0;
    for (root, kept) in to_classify {
        for (admitted, bytes) in kept {
            if bytes.is_some() {
                watch.at(Step::Hashing, hashed, Some(to_hash));
            }
            if watch.cancelled() {
                return Ok(Outcome::Cancelled(Step::Hashing));
            }
            // The full derive that hashes it counts it, so an early pass,
            // which opens no file, only notes the group it holds back.
            if mode == Mode::Early && hashes(&admitted) {
                // A volume still to hash names its series to the fold as the
                // full derive's would, so a pass folds a chapter the full
                // derive folds and holds back the group it joins.
                if let Some(series) = &admitted.series
                    && admitted.resolved.volume.is_some()
                    && !admitted.resolved.is_chapter()
                {
                    waiting.volumes.insert((series.clone(), root.id));
                }
                let key = own_key_of(&admitted, root, matched, reaching);
                if key.1.is_some() && admitted.resolved.is_chapter() {
                    waiting_chapters.insert((key.clone(), reaching_of(reaching, root.id).to_vec()));
                }
                waiting.keys.insert(key);
                waiting.entries.insert((root.id, admitted.entry.rel_path));
                waiting.frozen.clone_from(frozen);
                continue;
            }
            if hashes(&admitted) {
                watch.reading(conn, Some(root.id));
            }
            classify(
                conn,
                root,
                admitted,
                &mut Sorting {
                    staged: &mut staged,
                    named_series: &mut named_series,
                    report,
                    frozen,
                    matched,
                    declared: &declared,
                },
            )?;
            // After the digest, and for a file found gone too, the figure the
            // total holds, so the count ends at the total.
            if let Some(bytes) = bytes {
                hashed += bytes;
            }
        }
    }
    watch.reading(conn, None);
    watch.at(Step::Hashing, hashed, Some(to_hash));
    let groups = place(
        conn,
        staged,
        &mut named_series,
        &mut waiting,
        &waiting_chapters,
        reaching,
        report,
    )?;
    // An early pass opens no file (O314 design §4), so a set it would measure
    // waits for the full derive ([`fill::early_writes`]).
    if mode == Mode::Full {
        measure_heights(
            conn,
            groups.values().flat_map(|group| group.editions.values()),
            frozen,
            watch,
            report,
        )?;
        if watch.cancelled() {
            return Ok(Outcome::Cancelled(Step::Hashing));
        }
    }
    Ok(Outcome::Done(Grouped {
        groups,
        named_series,
        waiting,
        runs,
        numbered,
    }))
}

/// What [`grouped`] answers.
struct Grouped {
    /// Every group [`place`] filed.
    groups: BTreeMap<GroupKey, Group>,
    /// Every series resolved during grouping and placement.
    named_series: BTreeSet<String>,
    /// In [`Mode::Early`], every entry still to hash. Empty in
    /// [`Mode::Full`], which hashes them.
    waiting: Waiting,
    /// The runs that named the series.
    runs: runs::Runs,
    /// [`issues::numbered`]'s answer.
    numbered: BTreeSet<String>,
}

/// The entries an early pass finds still to hash and the groups that depend
/// on them. A file the queue found gone can still hold a group back.
#[derive(Default)]
struct Waiting {
    /// The own key ([`own_key_of`]) of each and affected chapter entries
    /// ([`join_by_name`]).
    keys: BTreeSet<GroupKey>,
    /// Each as its root's id and `rel_path`.
    entries: HashSet<(i64, String)>,
    /// The roots the job reads frozen, for rule 3, which asks about them only
    /// beside an entry here: empty where none waits.
    frozen: HashSet<i64>,
    /// The series and directory of each that reads as a volume, which
    /// [`series_fold`] reads as the staged volumes it will join.
    volumes: BTreeSet<(String, i64)>,
}

/// Every root's entries as derivation reads them: each admitted, any that
/// another entry speaks for dropped and counted, and each kept one paired with
/// the bytes its digest reads where [`hashes`] says it is read and `report`
/// does not already name it gone. With them, the runs, by which each series is
/// named here, so that every reader of the input files a book alike.
///
/// With `size` false nothing is sized, so every bytes is `None`, and no
/// cancel flag is read, since the only long step a cancel here interrupts is
/// sizing.
fn read_input<'r>(
    conn: &Connection,
    engine: &Engine,
    roots: &'r [Root],
    frozen: &HashSet<i64>,
    watch: &dyn Watch,
    report: &mut DeriveReport,
    size: bool,
) -> Result<Outcome<(Input<'r>, Runs)>, String> {
    // **Two passes over each root's entries, and the second is what stops a
    // volume being counted twice.** The fact layer records the container
    // directory *and* everything beneath it, so "each entry is one member"
    // makes a volume split into chapter subdirectories produce a member for
    // the volume and one per chapter. The first pass resolves every entry
    // once and notes which of them speak for their subtrees; the second drops
    // any whose ancestor does. See [`nested_in_claim`].
    let mut to_classify = Vec::with_capacity(roots.len());
    for root in roots {
        let within = roots_within(roots, root);
        let read = if frozen.contains(&root.id) {
            frozen_entries(conn, root)?
        } else {
            entries(conn, root.id)?
        };
        // A paused root's shape is what passes its freeze, so a file waiting
        // for Scan cannot move a frozen lone book into a series (O320).
        let shape = shape_of(&read, &within);
        let Walked { seen, claims } = walk(engine, root, &shape, &within, read, report);
        let mut kept = Vec::new();
        for admitted in seen {
            match fate(&admitted, &claims) {
                Fate::Kept => {}
                Fate::PassedOver => continue,
                // Counted, never merely skipped, and from both directions. See
                // `DeriveReport::suppressed`: a rule set that made a series
                // directory speak for its volumes would swallow every one of
                // them, and a report with no number for that reads exactly
                // like a library that holds nothing.
                Fate::Suppressed => {
                    report.suppressed += 1;
                    continue;
                }
            }
            let bytes = if size && hashes(&admitted) {
                // Sizing a folder lists it and stats each page, so the flag is
                // read before each one; nothing is written yet, so a cancel
                // here is a stop.
                if is_folder(&admitted.entry) && watch.cancelled() {
                    return Ok(Outcome::Cancelled(Step::Hashing));
                }
                // One the caller found gone is left unsized, so a gone folder
                // is not listed again; `classify` opens nothing for it either.
                let gone = vanished_name(root, &admitted.entry.rel_path);
                (!report.unreadable.vanished.contains(&gone)).then(|| {
                    // An archive is sized by its walked size, a folder by
                    // listing its pages.
                    if is_folder(&admitted.entry) {
                        watch.reading(conn, Some(root.id));
                    }
                    bytes_to_hash(conn, root, &admitted.entry)
                })
            } else {
                None
            };
            kept.push((admitted, bytes));
        }
        to_classify.push((root, kept));
    }
    if size {
        watch.reading(conn, None);
    }
    // After every root is read: a title is decided whole, and its runs can be
    // in different roots.
    let mut runs = runs_among(
        to_classify
            .iter()
            .flat_map(|(root, kept)| kept.iter().map(move |(seen, _)| (*root, seen))),
    );
    for (root, kept) in &mut to_classify {
        for (seen, _) in kept {
            name_by_run(&runs, root, seen);
        }
    }
    // By the series each book is filed under, which its run can have named.
    let mut titles = issues::shown_titles(
        to_classify
            .iter()
            .flat_map(|(root, kept)| kept.iter().map(move |(seen, _)| (*root, seen))),
    );
    for (root, kept) in &mut to_classify {
        for (seen, _) in kept {
            seen.issue_title = titles.remove(&(root.id, seen.entry.rel_path.clone()));
        }
    }
    runs.record_read(
        to_classify
            .iter()
            .flat_map(|(root, kept)| kept.iter().map(move |(seen, _)| (*root, seen))),
    );
    report.split_series = runs
        .split()
        .iter()
        .map(|(title, names)| format!("{title} → {}", names.join(", ")))
        .collect();
    Ok(Outcome::Done((to_classify, runs)))
}

/// One root's entries as the rules read them.
struct Walked {
    /// Each entry [`admit`] let in, in path order.
    seen: Vec<Seen>,
    /// Which of them speak for their subtrees ([`claims_of`]).
    claims: BTreeSet<String>,
}

/// `read`, entries of `root`, as the rules read them over `shape`.
fn walk(
    engine: &Engine,
    root: &Root,
    shape: &Shape,
    within: &[String],
    read: Vec<Entry>,
    report: &mut DeriveReport,
) -> Walked {
    let mut unread = BTreeSet::new();
    let seen: Vec<Seen> = read
        .into_iter()
        .filter_map(|entry| admit(engine, root, shape, within, entry, report, &mut unread))
        .collect();
    let claims = claims_of(&seen, unread);
    Walked { seen, claims }
}

/// What a derive does with an entry of a [`Walked`] ([`fate`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Fate {
    /// Handed to [`classify`].
    Kept,
    /// Dropped for another entry that speaks for it, and counted in
    /// [`DeriveReport::suppressed`].
    Suppressed,
    /// Dropped uncounted.
    PassedOver,
}

fn fate(seen: &Seen, claims: &BTreeSet<String>) -> Fate {
    // A directory in no series that claims nothing is the root or one above
    // books standing alone, or holds nothing readable: no rule set hid
    // anything there, so neither `suppressed` nor `no_pages` counts it. One of
    // chapters claims, and is counted.
    if seen.series.is_none() && is_folder(&seen.entry) && !seen.claims_subtree(claims) {
        Fate::PassedOver
    } else if nested_in_claim(claims, &seen.entry.rel_path)
        || seen.produces(claims) == Produces::Deferred
    {
        Fate::Suppressed
    } else {
        Fate::Kept
    }
}

/// Every root's every row as the rules read it, each series named by its run,
/// for a reader of the rows a paused root's derive leaves for Scan too.
///
/// One walk of a root both decides the runs and answers the reader. A paused
/// root alone is walked again, over what its derive reads of it
/// ([`frozen_entries`]): decided by its rows, a file waiting for Scan would
/// name a run no derive has made.
///
/// # Errors
///
/// If the store refuses a read.
fn walk_store<'r>(
    conn: &Connection,
    engine: &Engine,
    roots: &'r [Root],
    paused: &HashSet<i64>,
) -> Result<Vec<(&'r Root, Walked)>, String> {
    // What it counts is the derive's to report, over the same entries.
    let mut report = DeriveReport::default();
    let mut walked = Vec::with_capacity(roots.len());
    let mut frozen = Vec::new();
    for root in roots {
        let within = roots_within(roots, root);
        let rows = entries(conn, root.id)?;
        let shape = if paused.contains(&root.id) {
            let read = frozen_entries(conn, root)?;
            let shape = shape_of(&read, &within);
            let read = walk(engine, root, &shape, &within, read, &mut report);
            frozen.push((root, read));
            shape
        } else {
            shape_of(&rows, &within)
        };
        let rows = walk(engine, root, &shape, &within, rows, &mut report);
        walked.push((root, rows));
    }
    let runs = runs_among(
        walked
            .iter()
            .filter(|(root, _)| !paused.contains(&root.id))
            .chain(&frozen)
            .flat_map(|(root, Walked { seen, claims })| {
                seen.iter()
                    .filter(move |seen| fate(seen, claims) == Fate::Kept)
                    .map(move |seen| (*root, seen))
            }),
    );
    for (root, rows) in &mut walked {
        for seen in &mut rows.seen {
            name_by_run(&runs, root, seen);
        }
    }
    Ok(walked)
}

/// The runs a derive under `engine`'s rules names its series by, `frozen`
/// naming the roots it reads frozen, for a caller that resolves its entries
/// itself and names each by [`filed_series`].
///
/// # Errors
///
/// If the store refuses a read.
pub(crate) fn runs_of_store(
    conn: &Connection,
    engine: &Engine,
    roots: &[Root],
    frozen: &HashSet<i64>,
) -> Result<Runs, String> {
    let mut report = DeriveReport::default();
    match read_input(conn, engine, roots, frozen, &Unwatched, &mut report, false)? {
        Outcome::Done((_, runs)) => Ok(runs),
        Outcome::Cancelled(_) => unreachable!("nothing is sized, so no cancel is read"),
    }
}

/// The runs of `kept`, the entries of every root that a derive keeps.
fn runs_among<'s>(kept: impl Iterator<Item = (&'s Root, &'s Seen)>) -> Runs {
    let files: Vec<runs::File<'s>> = kept
        .filter_map(|(root, seen)| {
            let rel_path = seen.entry.rel_path.as_str();
            Some(runs::File {
                root_id: root.id,
                rel_path,
                title: seen.series.as_deref()?,
                other_spelling: seen.resolved.other_spelling.as_deref(),
                volume: seen.resolved.volume,
                through: seen.resolved.through(),
                edition_key: edition_key_of(&seen.resolved),
                year: taiyaku_read::year_in_parentheses(&chapter_name(rel_path, root)),
                counts: seen.resolved.volume.is_some()
                    && !seen.resolved.is_chapter()
                    && seen.resolved.series_was_captured,
            })
        })
        .collect();
    Runs::read(&files)
}

/// Name `seen`'s series by the run it is in, if it is in one.
fn name_by_run(runs: &Runs, root: &Root, seen: &mut Seen) {
    let Some(read) = &seen.series else {
        return;
    };
    let run = run_of(runs, root, &seen.entry.rel_path, read, &seen.resolved);
    if let Some(run) = run {
        seen.series = Some(run.to_owned());
    }
}

/// The run of the entry `resolved` read at `rel_path`, whose series reads as
/// `read`. `None` where it keeps that name, as one a rule's literal
/// `set_series` gives always does: a person decided it. So does an issue, whose
/// series is its directory's: it has no volume to be in a run by.
fn run_of<'n>(
    runs: &'n Runs,
    root: &Root,
    rel_path: &str,
    read: &str,
    resolved: &crate::rules::Resolved,
) -> Option<&'n str> {
    runs.name_of(root.id, rel_path, read, edition_key_of(resolved))
        .filter(|_| resolved.series_was_captured && resolved.issue().is_none())
}

/// The series a derive files an entry under, `resolved` being what the rules
/// read of it and `runs` those of the same rules ([`runs_of_store`]). Its work
/// can still stand in a series an admin gave it.
pub(crate) fn filed_series(
    runs: &Runs,
    root: &Root,
    rel_path: &str,
    resolved: &crate::rules::Resolved,
) -> Option<String> {
    let read = resolved.series.as_deref()?;
    let run = run_of(runs, root, rel_path, read, resolved);
    Some(run.unwrap_or(read).to_owned())
}

/// The edition key an entry files under.
fn edition_key_of(resolved: &crate::rules::Resolved) -> &str {
    resolved
        .edition_key
        .as_deref()
        .unwrap_or(DEFAULT_EDITION_KEY)
}

/// What [`read_input`] keeps: each root, in the order given, with its kept
/// entries in walk order, each beside the bytes its digest reads where it was
/// sized.
type Input<'r> = Vec<(&'r Root, Vec<(Seen, Option<u64>)>)>;

/// Store the page height of each copy in an edition of two or more, from the
/// file [`copy_sets::measured_file`] names, as [`measure_files`] stores one, so
/// the pick reads every height there can be (copies spec §3).
///
/// # Errors
///
/// If the store refuses a read or a write.
fn measure_heights<'c>(
    conn: &Connection,
    editions: impl Iterator<Item = &'c Vec<Candidate>>,
    frozen: &HashSet<i64>,
    watch: &dyn Watch,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let files = editions
        .map(|candidates| (candidates, copy_sets::copies_of(candidates)))
        .filter(|(_, copies)| copies.len() > 1)
        .flat_map(|(candidates, copies)| {
            copies
                .into_iter()
                .filter_map(|copy| copy_sets::measured_file(candidates, &copy))
        });
    measure_files(conn, files, frozen, watch, report)
}

/// Store the page height of each of `files` whose digest has none. Never in a
/// frozen directory (O320). A file gone or unreadable now is left unmeasured
/// and named in `report`, as hashing names one gone, for the next derive to
/// try again; one `report` names already is not opened again, so a file
/// measured for two sets, as where a pair grows a set after grouping measured
/// it, is named once. A cancel is read before each file. Never in an early
/// pass, which opens no file.
///
/// # Errors
///
/// If the store refuses a read or a write.
fn measure_files<'c>(
    conn: &Connection,
    files: impl Iterator<Item = &'c Candidate>,
    frozen: &HashSet<i64>,
    watch: &dyn Watch,
    report: &mut DeriveReport,
) -> Result<(), String> {
    let measured = crate::copies::heights(conn)?;
    for file in files {
        if frozen.contains(&file.root_id)
            || measured.contains_key(&file.sha256)
            || report.unreadable.unmeasured.contains(&file.path)
            || report.unreadable.vanished.contains(&file.path)
        {
            continue;
        }
        if watch.cancelled() {
            break;
        }
        // Under its directory's mark, as a digest is, so a copy whose read
        // kills the process at every start pauses that directory (O456).
        watch.reading(conn, Some(file.root_id));
        let path = std::path::Path::new(&file.path);
        let left_out = if file.format == taiyaku_read::Format::Dir {
            match crate::left_out::of_member(conn, path, &file.sha256)? {
                crate::left_out::Taken::By(left_out) => left_out,
                // Another process walked it since it was hashed; the next
                // derive hashes and measures what is there then.
                crate::left_out::Taken::Replaced => continue,
            }
        } else {
            None
        };
        let member = MemberAt::new(path, left_out.as_ref());
        match taiyaku_read::median_page_height(member, file.format) {
            Ok(height) => crate::copies::put_height(conn, &file.sha256, height)?,
            Err(_) if matches!(path.try_exists(), Ok(false)) => {
                let gone = &mut report.unreadable.vanished;
                if !gone.contains(&file.path) {
                    gone.push(file.path.clone());
                }
            }
            Err(_) => report.unreadable.unmeasured.push(file.path.clone()),
        }
    }
    watch.reading(conn, None);
    Ok(())
}

/// A group's identity: the series title, the volume and a range's last volume
/// as their bit patterns, and — where there is no volume or no series — the
/// [`Alone`] that keeps the entry to itself, and in no series only that ([`own_key`]).
///
/// `f64` is neither `Ord` nor `Hash`, and a volume is one — `work.volume` is
/// `REAL` because, in that column's own words, "omnibus and half-volumes
/// exist". The bits are used for grouping only, never for ordering anything a
/// person sees, so the one place they differ from numeric order (negatives)
/// does not reach anything: the real volume is carried alongside in [`Group`]
/// and it is that value the `work` row and the hub lookup are given.
///
/// **The fourth element keeps volume-less entries apart, and `None` is not a
/// group.** An entry the rules gave neither a volume nor a chapter has
/// nothing to be grouped *by*, and keying those on `(series, NULL)` would
/// merge every one of them in a series into a single page sequence. Merging
/// distinct material into one page sequence is the failure
/// [`DeriveReport::merged`]'s doc calls out, since member order is page order
/// and every alignment offset derives from it.
///
/// Within a series, `rel_path` rather than the absolute path keeps one
/// volume-less work present in two roots as one work — what
/// `a_volume_less_work_still_matches_itself_on_the_next_derive` pins; in no
/// series, untitled entries include `root_id` so unrelated roots stay apart.
///
/// Loose chapters use their series' entry for the libraries reaching their
/// directory, or stand alone without a series. [`join_by_name`] can place a
/// chapter under a volume when no matching-enabled library reaches it.
///
/// **No library**, but for a chapter entry ([`Alone::Chapters`], O837's
/// rulings). Directories group together whichever libraries hold them, so a
/// book is one work with one reading position and an edition per edition key:
/// directories sharing a key share one edition ([`DeriveReport::merged`]).
type GroupKey = (Option<String>, Option<u64>, Option<u64>, Option<Alone>);

/// What a volume-less entry, or one in no series, is grouped by
/// ([`GroupKey`]): the title a rule captured, so translations titled alike
/// group, else its own path. A file's declared title groups nothing: no person
/// chose it. In no series a captured title is scoped by [`standalone_scope`]
/// and an untitled path includes its root, so unrelated roots stay apart.
/// Variants keep titles and paths disjoint.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Alone {
    Titled(String),
    Path(String),
    InRoot {
        root_id: i64,
        rel_path: String,
    },
    TitledUnder {
        scope: String,
        title: String,
    },
    /// The series' chapter entry for `libraries`, ascending, the libraries
    /// reaching a directory (design §6): every loose chapter of the series in
    /// a directory they reach, so one work holds them and [`held_work`] finds
    /// it by its series and address. Keyed by the whole set (O837, the owner's
    /// ruling of 2026-12-10), so a library reaching one of its directories
    /// reaches all and lists the entry whole, but for a copy filed by its
    /// primary (O835) and a re-filing's leftovers (O243, O801).
    Chapters {
        libraries: Vec<i64>,
    },
    /// A standalone between-volume work (extra or chapter range) keyed by its
    /// series, canonicalized chapter place, and reaching libraries so editions
    /// merge into one work even when anchored against different volumes and
    /// keep their identity when the anchor shifts.
    Between {
        order: u64,
        extra: bool,
        end: Option<u64>,
        libraries: Vec<i64>,
    },
}

/// Normalize `-0.0` to `0.0` before converting to IEEE-754 bits for map keys.
fn canonical_bits(n: f64) -> u64 {
    (if n == 0.0 { 0.0 } else { n }).to_bits()
}

/// Whether `key` is a series' chapter entry's.
fn is_entry(key: &GroupKey) -> bool {
    matches!(key.3, Some(Alone::Chapters { .. }))
}

/// Whether `key` is a between-volume work's.
fn is_between(key: &GroupKey) -> bool {
    matches!(key.3, Some(Alone::Between { .. }))
}

fn between_key(
    series: &str,
    order: f64,
    extra: bool,
    end: Option<f64>,
    libraries: Vec<i64>,
) -> GroupKey {
    (
        Some(series.to_string()),
        None,
        None,
        Some(Alone::Between {
            order: canonical_bits(order),
            extra,
            end: end.map(canonical_bits),
            libraries,
        }),
    )
}

fn chapter_entry_key(series: &str, libraries: Vec<i64>) -> GroupKey {
    (
        Some(series.to_string()),
        None,
        None,
        Some(Alone::Chapters { libraries }),
    )
}

/// The libraries reaching the directory `root_id` names, as
/// [`Setup::reaching`] holds them, so [`place`] files a chapter where
/// [`own_key_of`] keys it.
fn reaching_of(reaching: &HashMap<i64, Vec<i64>>, root_id: i64) -> &[i64] {
    reaching.get(&root_id).map_or(&[], Vec::as_slice)
}

/// The [`GroupKey`] an entry files under by itself: its series, its volume's
/// bits, its range's end's bits, and, only where there is no volume or no
/// series, the title a rule captured, else its own path (with `root_id` in no
/// series). A loose chapter in a series, `chapter` holding the libraries
/// reaching its directory, files under its series' entry for that set; in none
/// it stands alone as any book there does. [`place`] keys every member by
/// it, so a caller asking it agrees with `place` except on a byte-identical
/// copy or spare, which `place` files under its primary's group.
fn own_key(
    series: Option<&str>,
    volume: Option<f64>,
    through: Option<f64>,
    titled: Option<&str>,
    chapter: Option<&[i64]>,
    root_id: i64,
    rel_path: &str,
) -> GroupKey {
    // In no series, keyed by its scoped title or by `(root_id, rel_path)`
    // whatever its volume: a volume numbers a book within its series, so two
    // `1 - …` books standing alone are two works, and equal relative paths in
    // unrelated roots have no series to join them. The volume stays on its
    // work row.
    let Some(series) = series else {
        let alone = match titled {
            Some(title) => Alone::TitledUnder {
                scope: standalone_scope(rel_path).to_string(),
                title: title.to_string(),
            },
            None => Alone::InRoot {
                root_id,
                rel_path: rel_path.to_string(),
            },
        };
        return (None, None, None, Some(alone));
    };
    if let Some(libraries) = chapter {
        return chapter_entry_key(series, libraries.to_vec());
    }
    let alone = volume.is_none().then(|| match titled {
        Some(title) => Alone::Titled(title.to_string()),
        None => Alone::Path(rel_path.to_string()),
    });
    // The range's end keeps `v01-03` apart from `v01`: one book that
    // collects three, never pages of volume 1, so a group of its own.
    (
        Some(series.to_string()),
        volume.map(f64::to_bits),
        through.map(f64::to_bits),
        alone,
    )
}

/// [`own_key`] of an admitted entry, from the fields [`classify`] hands
/// [`place`]: the title a rule captured, never the one the file declares; a
/// chapter that may join by name keys by its volume, and [`join_by_name`]
/// holds it back while that volume has no primary staged. An early pass holds
/// back the group this names until the entry is hashed. A copy or spare by
/// bytes joins its primary's group, which is not held back for it; where it
/// sorts first in walk order, one derive would have made it the primary under
/// its own group, a difference design call 14 accepts.
fn own_key_of(
    seen: &Seen,
    root: &Root,
    matched: &HashSet<i64>,
    reaching: &HashMap<i64, Vec<i64>>,
) -> GroupKey {
    own_key(
        seen.series.as_deref(),
        seen.resolved.volume,
        seen.resolved.through(),
        seen.resolved.title.as_deref(),
        is_loose(
            &seen.resolved,
            matched.contains(&root.id),
            &chapter_name(&seen.entry.rel_path, root),
        )
        .then_some(reaching_of(reaching, root.id)),
        root.id,
        &seen.entry.rel_path,
    )
}

/// One `scan_entry` row, as derivation reads it.
#[derive(Clone)]
struct Entry {
    rel_path: String,
    format: Option<String>,
    pages: Option<u32>,
    sha256: Option<String>,
    /// The title the file declares, `scan_entry.title`.
    title: Option<String>,
    /// `scan_entry.size`: an archive's bytes, and for a folder the
    /// directory's own size, which [`bytes_to_hash`] does not count by.
    size: u64,
    /// The direction and spreads a PDF's or an archive's count read,
    /// `scan_entry.layout`; `None` for any other entry, and for an archive
    /// whose page sizes are still to be read.
    layout: Option<Layout>,
}

#[derive(Clone)]
enum CandidateTitle {
    Rule(String),
    File(String),
    /// An issue's ([`issues::shown_titles`]).
    Issue(String),
}

/// A resolved entry that will become one member.
#[derive(Clone)]
struct Candidate {
    /// **Absolute.** A member path in a `taiyaku.json` is relative to that
    /// document, and a scanned work has no document — `import::scanned` leaves
    /// `sidecar_path` NULL by design, since one `taiyaku.json` per work
    /// directory cannot describe fourteen volumes sitting beside each other.
    /// So the only path that resolves for every reader of these rows is the
    /// one from the root down. `taiyaku-serve`'s `root.join(&member.path)`
    /// keeps working unchanged, because joining an absolute path replaces the
    /// base.
    path: String,
    /// What member order is computed on. The absolute path would sort two
    /// roots' copies of one volume by which root they came from before by
    /// what they are called.
    rel_path: String,
    /// The root this entry was walked from.
    ///
    /// **A member has one; a work does not.** The `Group` below collects
    /// entries across every root in the store, so this is the only level at
    /// which the question has a single answer — see `member.root_id`'s own
    /// comment in migration 6, and spec C1 §5.1.
    root_id: i64,
    sha256: String,
    pages: u32,
    /// What the walk read the entry as, which [`measure_files`] reads its
    /// pages by.
    format: taiyaku_read::Format,
    /// The chapter number its member records: the rules' for a chapter of a
    /// volume, `chapter_entry::number` of [`Self::place`] for a loose one, so
    /// a range is never written as its first chapter.
    chapter: Option<f64>,
    /// Where a loose chapter (a chapter with no volume) sits among its entry's
    /// chapters, or alone in no series; `None` for anything else.
    place: Option<Place>,
    /// What [`document`] reads its work's direction and its edition's
    /// spreads from: [`Entry::layout`].
    layout: Option<Layout>,
    /// The part of its volume the file name marks
    /// ([`taiyaku_read::part_number`]): a piece of the volume, merged in
    /// order like a chapter rather than kept as a copy ([`copy_sets`]).
    part: Option<f64>,
    /// A rule's `title` capture, else the title the file declares, else an
    /// issue's.
    title: Option<CandidateTitle>,
    /// What the rules resolved for `edition.kind` on **this entry's own**
    /// path, unvalidated: `rule.set_kind` is a bare `TEXT` column while
    /// `edition.kind` is a closed set, and one edition can gather entries
    /// that resolved differently. [`write_edition_metadata`] settles both
    /// questions, because both are questions about an edition rather than
    /// about a member.
    kind: Option<String>,
    /// What the rules resolved for `edition.language` on this entry's own
    /// path. Free text in the schema, so there is nothing to validate it
    /// against — only the same disagreement to settle.
    language: Option<String>,
    /// The same bytes under other directories, one per directory: one volume
    /// is one member however many directories hold it (overlapping-libraries
    /// spec §1), and [`write_roots`] gives each of them a `member_root` row so
    /// a grant on any of those directories reaches it. `path`, `rel_path` and
    /// `root_id` above are the primary copy, the one `member.path` names.
    copies: Vec<CopyAt>,
    /// Files holding pages this one's edition shows through it, in pick
    /// order: another copy of its volume, or its bytes again under a directory
    /// [`Self::copies`] already names ([`copy_sets`]). They travel with the
    /// candidate, so a join, a follow or a Split carries them unchanged.
    spares: Vec<copy_sets::Spare>,
    /// Whether this derive reads the entry's directory frozen
    /// ([`frozen_entries`]), so [`drop_held`] keeps its held reading.
    frozen: bool,
    /// Whether a rule's literal `set_series` named this entry's series, which
    /// holds it where its name puts it against a match by content: a series
    /// read from a name, by a seeded rule or one written by hand, is what
    /// content overrules (spec §4 of the volume-joins design).
    held_by_rule: bool,
    /// The rule whose literal `set_series` named its series, where one held
    /// it: what a refused join names.
    series_rule: Option<i64>,
    /// The volume a loose chapter's name reads, `None` off a loose chapter.
    /// It never places the chapter, which its pages do, and breaks only a
    /// tie of them: two volumes its pages pair with equally well
    /// ([`placement`]; names break ties, §4 of the chapters design).
    volume_hint: Option<f64>,
    /// The stored pair that brought this entry into another group's work
    /// ([`joins::apply`]), which [`write_joined_by`] writes onto its edition.
    joined_by: Option<i64>,
    /// Whether it is a chapter's copy shown beside the one chosen
    /// ([`copy_sets::Filed::Shown`] after the first).
    beside: bool,
}

/// Where one more copy of a [`Candidate`]'s bytes sits. Named for its place
/// rather than `Copy`, which would shadow the prelude's trait in this module.
#[derive(Clone)]
struct CopyAt {
    root_id: i64,
    path: String,
    /// The copy's own `scan_entry` row, which may sit at another path than
    /// the primary's; [`drop_held`] finds it by this.
    rel_path: String,
    /// As [`Candidate::frozen`], for the copy's directory.
    frozen: bool,
}

/// Where a between-volume work sits relative to a volume of its series, and
/// the canonical chapter place that identifies it across anchor shifts.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Between {
    volume: f64,
    side: i8,
    order: f64,
    extra: bool,
    end: Option<f64>,
}

fn between_columns(
    between: Option<Between>,
) -> (Option<f64>, Option<i8>, Option<f64>, bool, Option<f64>) {
    match between {
        Some(between) => (
            Some(between.volume),
            Some(between.side),
            Some(between.order),
            between.extra,
            between.end,
        ),
        None => (None, None, None, false, None),
    }
}

/// One work, before it is a work: every entry across every root, whichever
/// library holds it, that resolved to the same [`GroupKey`], split by
/// edition key. A copy is not one of them: [`place`] files it under its
/// primary, wherever its own rules would have put it.
#[derive(Clone)]
struct Group {
    series: Option<String>,
    /// Written to `work.volume`, in no series too, though there it keys
    /// nothing ([`GroupKey`]).
    volume: Option<f64>,
    /// A range's last volume, `work.volume_end` ([`crate::rules::Resolved::through`]).
    through: Option<f64>,
    /// The comic issue it is, written to `work.issue_label` and `issue_title`.
    /// Its number is no part of its key: two books can have one number.
    issue: Option<crate::rules::shape::Issue>,
    /// Its place in a directory in reading order, `work.issue_reading`
    /// ([`crate::rules::Resolved::reading_place`]).
    reading_place: Option<f64>,
    /// Whether the rule for issues took its volume away
    /// ([`crate::rules::Resolved::has_no_volume`]), so that its book can stand
    /// at one still, or behind another copy of one.
    no_volume: bool,
    /// Whether it is its series' chapter entry ([`is_entry`] of its key),
    /// which [`held_work`] finds by its series and address and [`title_of`]
    /// titles by the chapters it holds.
    entry: bool,
    /// Set when split out of a chapter entry to sit before (`side = -1`) or
    /// after (`side = 1`) a volume of its series.
    between: Option<Between>,
    /// An entry's or between-volume work's address, its key's libraries as
    /// [`chapter_entry::address`] writes them to `work.entry_libraries`;
    /// `None` otherwise.
    entry_address: Option<String>,
    editions: BTreeMap<String, Vec<Candidate>>,
    /// Why each edition of two or more copies shows the one it does, by key.
    shown_by: BTreeMap<String, crate::copies::ShownBy>,
    /// The key the best copy of its set keeps, by the key of each copy shown
    /// as an edition of its own (`edition.copy_of`).
    copy_of: BTreeMap<String, String>,
    /// The digest of the first file of the copy Automatic would show, by the
    /// key of each edition whose set a pick orders (`edition.automatic`): the
    /// steps' first, or the copy the work shows while a paused copy waits.
    automatic: BTreeMap<String, String>,
    /// The hub a host of a join takes where its work is new or its work's hub
    /// is no edition of its own: its best edition, by kind then key, which a
    /// joined edition's key sorting before it would otherwise take
    /// ([`document`]).
    hub_hint: Option<String>,
}

impl Group {
    /// What a message names this group by: its series, else its first file.
    fn named(&self) -> &str {
        match &self.series {
            Some(series) => series,
            None => self
                .editions
                .values()
                .flatten()
                .next()
                .map_or("", |candidate| candidate.rel_path.as_str()),
        }
    }

    /// Whether it holds an edition `key` no guest is in, which can be its hub.
    fn is_own(&self, key: &str) -> bool {
        self.editions
            .get(key)
            .is_some_and(|candidates| candidates.iter().all(|c| c.joined_by.is_none()))
    }

    /// Every path this group holds: each candidate's and each of its copies',
    /// since a work may hold a volume under a directory other than the one
    /// walked first, and each spare's the same way, so a work whose shown copy
    /// changes is found again by the copy it showed (copies spec §6).
    fn paths(&self) -> impl Iterator<Item = &String> {
        self.editions.values().flatten().flat_map(|c| {
            c.paths()
                .chain(c.spares.iter().flat_map(|spare| spare.candidate.paths()))
        })
    }
}

impl Candidate {
    fn is_chapter(&self) -> bool {
        self.chapter.is_some() || self.place.is_some()
    }

    fn epub_title(&self) -> Option<&str> {
        match &self.title {
            Some(CandidateTitle::File(title))
                if self.format == taiyaku_read::Format::EpubReflow && !title.trim().is_empty() =>
            {
                Some(title)
            }
            _ => None,
        }
    }

    /// Its own path, then each of its copies'.
    fn paths(&self) -> impl Iterator<Item = &String> {
        std::iter::once(&self.path).chain(self.copies.iter().map(|k| &k.path))
    }
}

/// What this derive's groups hold, read before any group is written, so
/// every group's [`held_work`] reads the one answer.
struct Placed<'r> {
    /// The group holding each path.
    holder: HashMap<String, GroupKey>,
    /// The group holding each file's bytes, a spare's too.
    bytes: HashMap<String, GroupKey>,
    /// The `content_key` each edition of a group would hash to as its hub,
    /// with the group: the import finds the row holding that key by content
    /// for that group, so no other group takes the row by its address, but
    /// for an entry row left to its address ([`Self::left_to_its_address`]).
    /// Not a guest's edition: a host's work is never keyed by it, and the row
    /// its file left stays with whatever its own group left behind.
    claims: HashMap<String, GroupKey>,
    /// The ordinary numbered addresses groups occupy before any work is written.
    volumes: HashMap<String, Vec<f64>>,
    /// Every path a range's group holds, which [`ranges_on`] reads.
    ranged: HashSet<String>,
    /// The key of every chapter entry's group by its series and address,
    /// which [`held_work`] leaves to it.
    entries: BTreeMap<(String, Option<String>), GroupKey>,
    /// The key of every between-volume work's group by series, place, and
    /// reaching libraries, which [`held_work`] leaves to it.
    betweens: BTreeMap<BetweenAddress, GroupKey>,
    /// The series rows a title's split, its end or a number read the other way can
    /// have left a book in.
    families: runs::Families,
    /// Which run a book with no file left is of. `None` asks only for its
    /// address.
    lost: Option<runs::Lost<'r>>,
    /// The works a file can have left to be an issue, or to stop being one.
    left: issues::Left,
}

type BetweenAddress = (String, u64, bool, Option<u64>, Option<String>);

impl<'r> Placed<'r> {
    fn of(
        conn: &Connection,
        groups: &BTreeMap<GroupKey, Group>,
        lost: Option<runs::Lost<'r>>,
    ) -> Result<Self, String> {
        let mut claims = HashMap::new();
        let mut volumes: HashMap<String, Vec<f64>> = HashMap::new();
        for (key, group) in groups {
            if let (Some(series), Some(volume), None) = (&group.series, group.volume, group.through)
            {
                volumes.entry(series.clone()).or_default().push(volume);
            }
            for (edition, candidates) in &group.editions {
                if candidates.iter().all(|c| c.joined_by.is_none()) {
                    let doc = document(group, Some(edition));
                    claims.insert(crate::identity::content_key(&doc)?, key.clone());
                }
            }
        }
        Ok(Self {
            holder: groups
                .iter()
                .flat_map(|(key, group)| group.paths().map(|path| (path.clone(), key.clone())))
                .collect(),
            bytes: groups
                .iter()
                .flat_map(|(key, group)| {
                    fill::held_files(group).map(|file| (file.sha256.clone(), key.clone()))
                })
                .collect(),
            claims,
            volumes,
            ranged: groups
                .values()
                .filter(|group| group.through.is_some())
                .flat_map(Group::paths)
                .cloned()
                .collect(),
            entries: groups
                .iter()
                .filter(|(key, _)| is_entry(key))
                .filter_map(|(key, group)| {
                    let series = group.series.clone()?;
                    Some(((series, group.entry_address.clone()), key.clone()))
                })
                .collect(),
            betweens: groups
                .iter()
                .filter(|(key, _)| is_between(key))
                .filter_map(|(key, group)| {
                    let series = group.series.clone()?;
                    let between = group.between?;
                    Some((
                        (
                            series,
                            canonical_bits(between.order),
                            between.extra,
                            between.end.map(canonical_bits),
                            group.entry_address.clone(),
                        ),
                        key.clone(),
                    ))
                })
                .collect(),
            families: runs::Families::read(conn, lost.map(|lost| lost.runs))?,
            lost,
            left: issues::Left::read(conn, groups)?,
        })
    }

    /// The key of the chapter entry group of `series` standing at `address`
    /// this derive.
    fn entry_at(&self, series: &str, address: Option<&str>) -> Option<&GroupKey> {
        self.entries
            .get(&(series.to_string(), address.map(str::to_string)))
    }

    /// The key of the between-volume group standing at `series`, place, and
    /// `address` this derive.
    fn between_at(
        &self,
        series: &str,
        order: f64,
        extra: bool,
        end: Option<f64>,
        address: Option<&str>,
    ) -> Option<&GroupKey> {
        self.betweens.get(&(
            series.to_string(),
            canonical_bits(order),
            extra,
            end.map(canonical_bits),
            address.map(str::to_string),
        ))
    }

    /// The key of every chapter entry group of `series` this derive.
    fn entries_of<'a>(&'a self, series: &'a str) -> impl Iterator<Item = &'a GroupKey> {
        (self.entries.range((series.to_string(), None)..))
            .take_while(move |((of, _), _)| of == series)
            .map(|(_, key)| key)
    }

    /// Whether a between-volume row of `series` at `(between, address)` is
    /// left to the group standing there rather than to `taker`, another group
    /// of the series.
    fn left_to_its_between_address(
        &self,
        taker: &GroupKey,
        series: Option<&str>,
        order: f64,
        extra: bool,
        end: Option<f64>,
        address: Option<&str>,
    ) -> bool {
        let (Some(series), Some(address)) = (series, address) else {
            return false;
        };
        taker.0.as_deref() == Some(series)
            && self
                .between_at(series, order, extra, end, Some(address))
                .is_some_and(|standing| standing != taker)
    }

    /// Whether a chapter entry row of `series` at `address` is left to the
    /// entry group standing there rather than to `taker`, another group of the
    /// series: that group takes the row by its address, with its readers, so
    /// no two groups write one row in turn. A row at an address no group
    /// stands at, or at none, is any entry's to take by its files: a deleted
    /// library's id is never reused (015), so no group stands at its address
    /// again.
    fn left_to_its_address(
        &self,
        taker: &GroupKey,
        series: Option<&str>,
        address: Option<&str>,
    ) -> bool {
        let (Some(series), Some(address)) = (series, address) else {
            return false;
        };
        taker.0.as_deref() == Some(series)
            && self
                .entry_at(series, Some(address))
                .is_some_and(|standing| standing != taker)
    }
}

/// The three things [`classify`] accumulates into, the directories this
/// derive reads frozen, those a library matching by content reaches, and the
/// chapter numbers members declare, gathered so it takes one argument rather
/// than seven.
///
/// `clippy::too_many_arguments` is on by default rather than merely pedantic
/// and refuses at eight, which is exactly what `classify` would take; a struct
/// of borrows is the shape `taiyaku-cli`'s `AlignWrite` already uses for the
/// same refusal, with shared borrows where these are mutable.
struct Sorting<'a> {
    staged: &'a mut Vec<Staged>,
    named_series: &'a mut BTreeSet<String>,
    report: &'a mut DeriveReport,
    frozen: &'a HashSet<i64>,
    /// [`Setup::matched`].
    matched: &'a HashSet<i64>,
    /// [`chapter_entry::declared_chapters`], which places a loose chapter.
    declared: &'a HashMap<String, f64>,
}

/// The `scan_entry` columns [`entry_of`] reads, first in a select and in order.
const ENTRY_COLUMNS: &str = "rel_path, format, pages, sha256, title, size, layout";

fn entry_of(r: &rusqlite::Row<'_>) -> rusqlite::Result<Entry> {
    Ok(Entry {
        rel_path: r.get(0)?,
        format: r.get(1)?,
        pages: r.get(2)?,
        sha256: r.get(3)?,
        title: r.get(4)?,
        size: u64::try_from(r.get::<_, i64>(5)?).unwrap_or(0),
        layout: r
            .get::<_, Option<String>>(6)?
            .as_deref()
            .and_then(Layout::from_column),
    })
}

/// Every `scan_entry` under one root, in path order.
fn entries(conn: &Connection, root_id: i64) -> Result<Vec<Entry>, String> {
    conn.prepare(&format!(
        "SELECT {ENTRY_COLUMNS} FROM scan_entry WHERE root_id = ?1 ORDER BY rel_path"
    ))
    .and_then(|mut stmt| stmt.query_map([root_id], entry_of)?.collect())
    .map_err(|e| format!("reading the facts for root {root_id}: {e}"))
}

/// The shape `entries` make, from rows the caller already holds, with
/// `within` ([`roots_within`]).
fn shape_of(entries: &[Entry], within: &[String]) -> Shape {
    Shape::of(
        entries.iter().map(|entry| {
            (
                entry.rel_path.as_str(),
                entry.format.as_deref(),
                entry.pages,
            )
        }),
        within,
    )
}

/// The shape a derive resolves a paused root's entries over: that of the
/// entries [`frozen_entries`] passes, so a file waiting for Scan moves no
/// frozen lone book into a series (O320). The readers of every row ask it for
/// a paused root, so they read each book's series as the derive does.
///
/// # Errors
///
/// If the store refuses a read.
pub(crate) fn frozen_shape(
    conn: &Connection,
    roots: &[Root],
    root: &Root,
) -> Result<Shape, String> {
    Ok(shape_of(
        &frozen_entries(conn, root)?,
        &roots_within(roots, root),
    ))
}

/// The shape a derive resolves `root`'s entries over, for a reader holding
/// `all`, its every row: [`frozen_shape`] where `paused` names it.
fn derived_shape(
    conn: &Connection,
    roots: &[Root],
    root: &Root,
    paused: &HashSet<i64>,
    all: &[Entry],
) -> Result<Shape, String> {
    if paused.contains(&root.id) {
        return frozen_shape(conn, roots, root);
    }
    Ok(shape_of(all, &roots_within(roots, root)))
}

/// Every `scan_entry` under a paused root, in path order, so a derive hashes
/// none of it and reads each held file by the reading its works hold (O320).
/// Held is each digest of a member whose `member_root` names the root, a copy's
/// and a spare's too. An entry whose held reading is held is read by it, a
/// loose chapter among them; else one whose digest is; else one of no pages.
/// Bytes that pass at a member's path pass there and at a spare's alone (O336).
/// Any other entry, a chapter added under the pause among them, waits for the
/// Scan. Its works can still change by a short walk, a rules save, or a join.
fn frozen_entries(conn: &Connection, root: &Root) -> Result<Vec<Entry>, String> {
    type Row = (
        Entry,
        Option<String>,
        Option<String>,
        Option<u32>,
        Option<String>,
        Option<String>,
    );
    let failed = |e: rusqlite::Error| format!("reading what root {}'s works hold: {e}", root.id);
    let held: HashSet<String> = conn
        .prepare(
            "SELECT m.sha256 FROM member m JOIN member_root mr ON mr.member_id = m.id
              WHERE mr.root_id = ?1
             UNION
             SELECT sha256 FROM spare WHERE root_id = ?1",
        )
        .and_then(|mut stmt| stmt.query_map([root.id], |r| r.get(0))?.collect())
        .map_err(failed)?;
    let rows: Vec<Row> = conn
        .prepare(&format!(
            "SELECT {ENTRY_COLUMNS}, held_sha256, held_format, held_pages, held_title,
                    held_layout
               FROM scan_entry WHERE root_id = ?1 ORDER BY rel_path"
        ))
        .and_then(|mut stmt| {
            stmt.query_map([root.id], |r| {
                Ok((
                    entry_of(r)?,
                    r.get(7)?,
                    r.get(8)?,
                    r.get(9)?,
                    r.get(10)?,
                    r.get(11)?,
                ))
            })?
            .collect()
        })
        .map_err(failed)?;
    let mut kept = Vec::with_capacity(rows.len());
    for (mut entry, held_sha256, format, pages, title, layout) in rows {
        match held_sha256.filter(|sha256| held.contains(sha256)) {
            // Before the digest: by the drop, a held reading the root holds
            // is what its works hold for this row, and bytes hashed since
            // may equal another member's.
            Some(sha256) => {
                (
                    entry.sha256,
                    entry.format,
                    entry.pages,
                    entry.title,
                    entry.layout,
                ) = (
                    Some(sha256),
                    format,
                    pages,
                    title,
                    layout.as_deref().and_then(Layout::from_column),
                );
            }
            None if entry
                .sha256
                .as_ref()
                .is_some_and(|sha256| held.contains(sha256)) => {}
            // After the held reading: a member truncated since its write
            // would pass at no pages, not the reading it was written from.
            None if holds_no_pages(&entry) => {}
            None => continue,
        }
        kept.push(entry);
    }
    // Two rows of one digest under one directory make a member and its spare,
    // or two members in a store from before copies until a derive rewrites it,
    // so a file moved and hashed before the pause would be read twice: by its
    // held reading at its old path and by its digest at the new one, as a
    // duplicate or a new volume until the Scan. Read only where a member of its
    // bytes sits, it stands where its works last held it, and a copy hashed
    // before the cancel waits for the Scan as a new file does (O336). A copy
    // passes at a member's path of its own, or where no member of its bytes sits.
    let homes = |sql: &str| -> Result<HashSet<(String, String)>, String> {
        conn.prepare(sql)
            .and_then(|mut stmt| {
                stmt.query_map([root.id], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .map_err(failed)
    };
    let members = homes(
        "SELECT m.path, m.sha256 FROM member m JOIN member_root mr ON mr.member_id = m.id
          WHERE mr.root_id = ?1",
    )?;
    // A spare passes at its own path too, or it would leave its edition while
    // paused. It houses nothing: where the directory holds the bytes only as a
    // copy beside a spare of them, that would set the copy aside.
    let spares = homes("SELECT path, sha256 FROM spare WHERE root_id = ?1")?;
    // Joined as `classify` joins a candidate's path.
    let at = |homes: &HashSet<(String, String)>, entry: &Entry| {
        entry.sha256.as_ref().is_some_and(|sha256| {
            let path = root.path.join(&entry.rel_path);
            homes.contains(&(path.to_string_lossy().into_owned(), sha256.clone()))
        })
    };
    let housed: HashSet<String> = kept
        .iter()
        .filter(|entry| at(&members, entry))
        .filter_map(|entry| entry.sha256.clone())
        .collect();
    kept.retain(|entry| {
        entry
            .sha256
            .as_ref()
            .is_none_or(|sha256| !housed.contains(sha256))
            || at(&members, entry)
            || at(&spares, entry)
    });
    Ok(kept)
}

/// One entry, resolved, if it is something derivation could make structure
/// out of at all: readable bytes, in a series or in none.
///
/// `Resolved::series` is moved out into its own field, so the rest of the
/// module reads the series from one place, its run's name where the title it
/// was read as splits ([`name_by_run`]). `None` is a book standing alone,
/// a chapter with no series directory to hold it, or a directory above such
/// entries, which [`read_input`] passes over.
struct Seen {
    entry: Entry,
    series: Option<String>,
    resolved: crate::rules::Resolved,
    /// Whether another root's directory is at or beneath this entry
    /// ([`roots_within`]).
    holds_a_root: bool,
    /// Whether it is an issue, or another book of a run, but for the rule for
    /// issues being off or an admin's rule numbering it.
    could_be_an_issue: bool,
    /// The title it has as an issue ([`issues::shown_titles`]), once every root
    /// is read.
    issue_title: Option<String>,
}

/// What one admitted entry makes of itself, once what is beneath it is known.
///
/// The three outcomes are exhaustive and each has a consequence: one of them
/// speaks for the subtree (so nothing under it is looked at again), and two
/// of them are counted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Produces {
    /// One member of one work. Speaks for its subtree.
    Member,
    /// Nothing, because something *inside* it does. A container of works is
    /// not itself a work. Counted as [`DeriveReport::suppressed`], and no
    /// material is lost: what it holds is described by the entries beneath
    /// it.
    Deferred,
    /// Nothing, because there is nothing there: no pages, or a container
    /// whose pages the walk could not count. [`classify`] reports it in
    /// [`DeriveReport::unreadable`], under [`Unreadable::no_pages`] or
    /// [`Unreadable::uncounted`].
    Nothing,
}

impl Seen {
    /// What this entry produces, given the entries beneath it that produce
    /// something — see [`Produces`].
    ///
    /// **"What will this entry produce", not "could it be a member".**
    ///
    /// The order of the tests is the whole rule:
    ///
    /// 1. No pages, no anything. A directory holding archives rather than
    ///    loose images gets `pages = Some(0)` from the walk, and
    ///    `builtin-volume` reads `v01` out of its *name* regardless. Taken as
    ///    a member, the page-less directory would suppress the archive that
    ///    actually held the pages, and `member_digest` over it is the digest
    ///    of nothing, the same hash for every such directory, so the groups
    ///    that survived would collide on `content_key` and land on one row.
    /// 2. **A container marking neither a volume nor a chapter defers to
    ///    whatever is inside it.** A rule marked nothing here, so this entry
    ///    is a name in a path and not a thing anybody released; if something
    ///    beneath it is a member, that is what the material is. Without this
    ///    clause the *container* would be taken as the member and everything
    ///    under it dropped: member order is page order, so one member of five
    ///    editions would be five works concatenated.
    /// 3. Otherwise a member — including a marked volume, which speaks for
    ///    its own chapter subdirectories even though they are members'
    ///    material. It is the one place a container *does* win:
    ///    `Series - v01/c001` is a piece of `v01`, not a work beside it, and
    ///    the rules said so by resolving a volume. A marked chapter speaks for
    ///    its subtree the same way (design §1): a chapter directory of image
    ///    directories is one chapter, and one holding chapter archives has no
    ///    pages of its own, so it stops at 1 and its archives are the chapters.
    ///
    /// **No series is asked for**: an entry in no series is a member of a work
    /// of its own ([`GroupKey`]), and a directory in no series claiming nothing
    /// is passed over by [`read_input`] uncounted.
    ///
    /// **What this does not consult is the digest**, which is the one place
    /// it is coarser than "became a member": an entry whose bytes have gone
    /// between the walk and now still speaks for its subtree. That is
    /// deliberate: the match pass needs to know what to fingerprint, and an
    /// unmounted share reports one missing volume rather than a missing volume
    /// and every chapter directory inside it.
    fn produces(&self, beneath: &BTreeSet<String>) -> Produces {
        if self.entry.pages.is_none_or(|pages| pages == 0) {
            return Produces::Nothing;
        }
        // A volume-less directory holding another root's directory contains it:
        // that root scans the files beneath, so a count of their pages here is
        // a walk's from before it, and as a member this would take its volumes
        // as copies. A volume directory still speaks for what it holds, a
        // nested root among its chapters (O246), and a chapter directory
        // what it holds.
        if self.resolved.volume.is_none()
            && !self.resolved.is_chapter()
            && (self.holds_a_root || any_beneath(beneath, &self.entry.rel_path))
        {
            return Produces::Deferred;
        }
        Produces::Member
    }

    /// Whether this entry speaks for everything beneath it, which is the test
    /// [`nested_in_claim`] applies to ancestors.
    fn claims_subtree(&self, beneath: &BTreeSet<String>) -> bool {
        self.produces(beneath) == Produces::Member
    }
}

/// Whether `claims` holds anything **strictly** beneath `rel_path`.
///
/// A range over the `rel_path/` prefix rather than a scan: a library is
/// hundreds of thousands of entries and this is asked once per admitted one.
///
/// The root's own `rel_path` is `""`, which has no prefix form — everything
/// is beneath it — so it is its own arm rather than a `"/"` that would match
/// nothing. **Strictly** is what that arm has to be careful about: the root's
/// own entry is in this set too once it has claimed, so `!claims.is_empty()`
/// would make the root defer to itself. It is also what keeps
/// [`claims_of`]'s two passes agreeing: the non-empty arm cannot match
/// `rel_path` itself, because a path does not start with itself followed by a
/// separator, and this arm must not either.
fn any_beneath(claims: &BTreeSet<String>, rel_path: &str) -> bool {
    if rel_path.is_empty() {
        return claims.iter().any(|held| !held.is_empty());
    }
    let prefix = format!("{rel_path}/");
    claims
        .range(prefix.clone()..)
        .next()
        .is_some_and(|first| first.starts_with(&prefix))
}

/// Which entries speak for their subtrees, decided **deepest first**, backwards
/// through `rel_path` order, because a container that defers
/// ([`Produces::Deferred`]) depends on its descendants' outcomes. With each
/// descendant decided first and nothing removed, [`Seen::produces`] re-asked
/// over the finished set agrees, so [`derive()`]'s second pass re-asks.
///
/// It starts from `unread`, the paths [`admit`] left unread: each claims its
/// subtree as a member would but never enters `seen`, so no deferring directory
/// above it, the root's included, makes a book of its pages.
fn claims_of(seen: &[Seen], unread: BTreeSet<String>) -> BTreeSet<String> {
    let mut claims = unread;
    for admitted in seen.iter().rev() {
        if admitted.claims_subtree(&claims) {
            claims.insert(admitted.entry.rel_path.clone());
        }
    }
    claims
}

/// Resolve one entry, or refuse it: unreadable bytes are counted and refused,
/// and so is an entry a rule left unread, Titletree's covers
/// ([`DeriveReport::titletree_thumbnails`]), before anything hashes or sizes
/// it; its path goes into `unread`, which [`claims_of`] starts from. An entry
/// no rule gave a series to is admitted in no series, so any other readable
/// file reaches [`classify`], a member or counted.
fn admit(
    engine: &Engine,
    root: &Root,
    shape: &Shape,
    within: &[String],
    entry: Entry,
    report: &mut DeriveReport,
    unread: &mut BTreeSet<String>,
) -> Option<Seen> {
    if !is_readable(entry.format.as_deref()) {
        let token = entry.format.unwrap_or_else(|| UNKNOWN_FORMAT.to_string());
        *report.unreadable.by_format.entry(token).or_default() += 1;
        return None;
    }
    let mut resolved = engine.resolve(root, shape, &entry.rel_path);
    if resolved.unread_by().is_some() {
        report.titletree_thumbnails += 1;
        unread.insert(entry.rel_path);
        return None;
    }
    let series = resolved.series.take();
    let holds_a_root = holds_a_root(within, &entry.rel_path);
    let could_be_an_issue =
        !resolved.has_no_volume() && crate::rules::has_no_volume(shape, &entry.rel_path);
    Some(Seen {
        entry,
        series,
        resolved,
        holds_a_root,
        could_be_an_issue,
        issue_title: None,
    })
}

/// Whether any ancestor of `rel_path` already speaks for it — see
/// [`Seen::claims_subtree`].
///
/// **Step 7b's rule: a directory is a member only if nothing above it is.**
/// The fact layer records a container and its children alike, so without this
/// a volume split into chapter subdirectories produces a member for the volume
/// *and* one per chapter — the volume's pages counted twice over, and three
/// chapters made editions of nothing. `inventory::decide` settles the same
/// question with a page threshold, which derivation has no equivalent of; the
/// rule layer gives a better one, and it needs nothing but `rel_path` prefixes.
///
/// A series directory holding volume directories claims nothing — the walk
/// gives it a recursive page total, so it *would* claim, but no rule reads a
/// volume from it and the volumes beneath it claim, so it defers to them
/// ([`Produces::Deferred`]). A volume directory does claim, so it
/// suppresses its own chapter subdirectories, whether those resolve a chapter
/// alone (which would otherwise place them in the chapter entry) or a volume
/// *and* a chapter, which is the layout that
/// actually double-counts: `Series - v01/Series - v01 - c001` joins the very
/// group its parent forms.
///
/// **The root's own entry — `rel_path` `""` — is walked to like any other
/// ancestor, and is reachable.** In no series it claims only as a root of
/// images, its one member. Any `set_series` rule broad enough to match `""`
/// gives it a series: an empty `prefix` rule is what `proposals::accept` writes.
/// The root then claims the subtree like any other container, which collapses
/// that library to one work and says so through `suppressed` — the honest
/// reading of a rule that says every path is one series.
fn nested_in_claim(claims: &BTreeSet<String>, rel_path: &str) -> bool {
    let mut at = rel_path;
    while !at.is_empty() {
        at = parent_of(at);
        if claims.contains(at) {
            return true;
        }
    }
    false
}

/// Whether [`classify`] reads this entry's bytes, unless the derive's report
/// already names it gone: it holds pages, and no digest is held for it. A loose
/// chapter is hashed as any member is, being one. A watched derive sums the
/// bytes to hash over the same test, so its count and its total cannot
/// disagree.
fn hashes(seen: &Seen) -> bool {
    seen.entry.pages.is_some_and(|pages| pages > 0) && seen.entry.sha256.is_none()
}

/// Whether an entry holds no pages: a container found empty or not counted,
/// or a file in a format nothing reads, which the walk gives no count. Such an
/// entry makes no structure: [`admit`] or [`classify`] counts it, nothing
/// hashes or writes it, and it claims nothing beneath it.
fn holds_no_pages(entry: &Entry) -> bool {
    entry.pages.is_none_or(|pages| pages == 0)
}

/// A loose chapter by its reading: one with no volume, or with one whose
/// directory a library matching by content reaches (`matched`), the volume then
/// only a hint. Even with matching off, extras and ranges stay in the entry, as
/// a name alone cannot join them to a volume (design §4, Delivery 3), and so
/// does a Titletree chapter no rule numbers
/// ([`crate::rules::Resolved::is_chapter`]): staged at its volume, unnumbered,
/// it would be that volume's own file and join itself by name. Other chapters
/// with a volume may join it by name ([`join_by_name`]).
fn is_loose(resolved: &crate::rules::Resolved, matched: bool, name: &str) -> bool {
    resolved.is_chapter()
        && (resolved.chapter.is_none()
            || resolved.volume.is_none()
            || matched
            || matches!(
                chapter_entry::place_of(name, None),
                Place::Numbered { extra: true, .. } | Place::Range { .. }
            ))
}

fn chapter_name<'a>(rel_path: &'a str, root: &'a Root) -> std::borrow::Cow<'a, str> {
    if rel_path.is_empty() {
        root.path.file_name().unwrap_or_default().to_string_lossy()
    } else {
        rel_path.rsplit('/').next().unwrap_or_default().into()
    }
}

/// Whether the walk recorded this entry as a folder, which its digest reads
/// page file by page file.
fn is_folder(entry: &Entry) -> bool {
    entry.format.as_deref() == taiyaku_read::Format::Dir.token()
}

/// The bytes [`digest`] reads for an entry [`hashes`] admits. An archive is
/// read whole, so its walked size counts. A folder is read page by page, so
/// the sizes of the page files `taiyaku_read::member_page_sizes` lists count:
/// it lists them as `member_digest` does, so the two cannot disagree. A folder
/// that cannot be listed counts 0, since its digest cannot read it either.
fn bytes_to_hash(conn: &Connection, root: &Root, entry: &Entry) -> u64 {
    if !is_folder(entry) {
        return entry.size;
    }
    #[cfg(test)]
    FOLDER_SIZINGS.with_borrow_mut(|sizings| sizings.push(entry.rel_path.clone()));
    let path = root.path.join(&entry.rel_path);
    crate::left_out::of_entry(conn, root.id, &entry.rel_path)
        .and_then(|left_out| {
            taiyaku_read::member_page_sizes(MemberAt::new(&path, left_out.as_ref()))
        })
        .map_or(0, |sizes| sizes.iter().sum())
}

/// Stage one admitted entry for [`place`], or count it as nothing at all. A
/// loose chapter is staged with its place in its series' chapter entry.
/// A file naming a volume and a chapter that no library matching by content
/// reaches is staged at its volume, with the place it takes in the entry should
/// [`join_by_name`] find that volume holding no file of its own.
fn classify(
    conn: &Connection,
    root: &Root,
    seen: Seen,
    into: &mut Sorting<'_>,
) -> Result<(), String> {
    let hashing = hashes(&seen);
    let loose = is_loose(
        &seen.resolved,
        into.matched.contains(&root.id),
        &chapter_name(&seen.entry.rel_path, root),
    );
    let Seen {
        entry,
        series,
        resolved,
        issue_title,
        ..
    } = seen;

    // Chapters that sit *inside* a volume never reach here as loose ones —
    // `nested_in_claim` dropped them, as pages of that volume. A loose one's
    // series gets a row whether or not it becomes a member; with no member the
    // row holds no work, and `proposals::raise` asks nothing about it.
    let unless_held = !loose && resolved.is_chapter();
    if loose && let Some(series) = &series {
        into.named_series.insert(series.clone());
    }

    // A readable container whose pages the walk could not count —
    // `pages_of` swallowed the refusal so one truncated download would not
    // leave a library unscanned, and `member.pages` is NOT NULL, so there is
    // nothing honest to write. Named, because it is one file with something
    // wrong with it: see [`Unreadable::uncounted`] for the two things that
    // can be.
    let Some(pages) = entry.pages else {
        into.report
            .unreadable
            .uncounted
            .push(root.path.join(&entry.rel_path).display().to_string());
        return Ok(());
    };
    // **And a container that listed cleanly and held no pages**, which is not
    // the same fact and reaches the same answer: a volume directory holding
    // `.cbz` files has `pages = Some(0)`, and a member of no pages is a
    // member of nothing — `member_digest` hashes it to the digest of nothing,
    // which is the same hash for every such directory, so writing it would
    // collide every one of them onto one work. The archives *inside* it are
    // the members, and [`Seen::claims_subtree`] is what stops this entry
    // suppressing them. Counted rather than named: this is a layout, not a
    // fault.
    if pages == 0 {
        into.report.unreadable.no_pages += 1;
        return Ok(());
    }
    // One the caller found gone is named already, and not opened again.
    if hashing
        && into
            .report
            .unreadable
            .vanished
            .contains(&vanished_name(root, &entry.rel_path))
    {
        return Ok(());
    }
    // Hashed only where `hashes` says, so no bytes are read that the total
    // left out. Past the tests above, an entry it passes over holds a digest.
    let held = if hashing {
        digest(conn, root, &entry)?
    } else {
        entry.sha256.clone()
    };
    let Some(sha256) = held else {
        into.report
            .unreadable
            .vanished
            .push(vanished_name(root, &entry.rel_path));
        return Ok(());
    };

    let path = root
        .path
        .join(&entry.rel_path)
        .to_string_lossy()
        .into_owned();
    let titled = resolved.title.clone();
    let part = entry
        .rel_path
        .rsplit('/')
        .next()
        .and_then(taiyaku_read::part_number);
    // By the name on disk, the root's own where the root is the chapter, as
    // `title_of` reads it; a number its member declares wins. Read after the
    // series' title only where that title reads a chapter of its own (any
    // other name is placed whole, the design's Goal 3) and the rules read the
    // chapter after it: they keep the whole name's chapter after a title
    // captured from the name with no volume after it. A name does not begin
    // with this series where O89 restored its directory's qualifier, a number
    // before it was dropped or it is a run's, so it is placed whole (O867).
    let entry_place = (loose || unless_held).then(|| {
        let name = chapter_name(&entry.rel_path, root);
        let after_title = series.as_deref().filter(|series| {
            taiyaku_read::chapter_number(series).is_some()
                && taiyaku_read::title_end(&name, series).is_some_and(|from| {
                    taiyaku_read::chapter_number_from(&name, from) == resolved.chapter
                })
        });
        chapter_entry::place_in(&name, after_title, into.declared.get(&sha256).copied())
    });
    let (place, unless_held) = if loose {
        (entry_place, None)
    } else {
        (None, entry_place)
    };
    let chapter = match &place {
        Some(place) => chapter_entry::number(place),
        None => resolved.chapter,
    };
    // A loose chapter's volume is no group's: the entry is its series' alone,
    // and the volume its name reads only breaks a tie of its pages.
    let (volume, through, volume_hint) = if loose {
        (None, None, resolved.volume)
    } else {
        (resolved.volume, resolved.through(), None)
    };
    // A series no capture decided came from a rule's literal `set_series`;
    // an entry in no series has no series to hold it in.
    let held_by_rule = series.is_some() && !resolved.series_was_captured;
    let issue = resolved.issue().cloned();
    let reading_place = resolved.reading_place();
    let no_volume = resolved.has_no_volume();
    into.staged.push(Staged {
        candidate: Candidate {
            path,
            rel_path: entry.rel_path,
            root_id: root.id,
            sha256,
            pages,
            // `admit` let in only a token naming a readable format.
            format: entry
                .format
                .as_deref()
                .and_then(taiyaku_read::Format::from_token)
                .unwrap_or(taiyaku_read::Format::Unknown),
            chapter,
            place,
            layout: entry.layout,
            part,
            title: resolved
                .title
                .map(CandidateTitle::Rule)
                .or_else(|| entry.title.map(CandidateTitle::File))
                .or_else(|| issue_title.map(CandidateTitle::Issue)),
            kind: resolved.kind,
            language: resolved.language,
            copies: Vec::new(),
            spares: Vec::new(),
            frozen: into.frozen.contains(&root.id),
            held_by_rule,
            series_rule: resolved
                .provenance
                .get(&crate::rules::Field::Series)
                .copied()
                .filter(|&rule| held_by_rule && !crate::rules::is_root_fallback(rule)),
            volume_hint,
            joined_by: None,
            beside: false,
        },
        series,
        volume,
        through,
        edition_key: resolved
            .edition_key
            .unwrap_or_else(|| DEFAULT_EDITION_KEY.to_string()),
        titled,
        unless_held,
        by_name: false,
        issue,
        reading_place,
        no_volume,
    });
    Ok(())
}

/// One entry [`classify`] admitted and hashed, with where its own directory's
/// rules file it. [`place`] decides whether it is a member or a copy.
struct Staged {
    candidate: Candidate,
    series: Option<String>,
    volume: Option<f64>,
    /// A range's last volume, read with `volume`.
    through: Option<f64>,
    edition_key: String,
    /// The title a rule captured, apart from the one the file declares that
    /// [`Candidate::title`] falls back to: only this one groups.
    titled: Option<String>,
    /// For a file naming a volume and a chapter that no library matching by
    /// content reaches, until [`join_by_name`] reads it: the place it takes in
    /// its series' chapter entry where its volume holds no file of its own.
    unless_held: Option<Place>,
    /// Whether [`join_by_name`] left it in its volume's group, by its name.
    by_name: bool,
    /// As [`Group`] holds them.
    issue: Option<crate::rules::shape::Issue>,
    reading_place: Option<f64>,
    no_volume: bool,
}

/// Eligible chapters join a volume by name only when a chapter-free primary
/// will be placed in that volume's group, unless a hand placement claims that
/// primary (`chapter_placements::read_all`). An alias follows its primary, so
/// its own volume number cannot hold a group or change what an early pass
/// awaits.
fn join_by_name(
    staged: &mut [Staged],
    is_copy: &[bool],
    hand_placed: &HashMap<String, crate::chapter_placements::HandPlacement>,
    waiting: &mut BTreeSet<GroupKey>,
    waiting_chapters: &BTreeSet<(GroupKey, Vec<i64>)>,
    reaching: &HashMap<i64, Vec<i64>>,
) {
    let key_of = |entry: &Staged| {
        own_key(
            entry.series.as_deref(),
            entry.volume,
            entry.through,
            entry.titled.as_deref(),
            None,
            entry.candidate.root_id,
            &entry.candidate.rel_path,
        )
    };
    let held: BTreeSet<GroupKey> = staged
        .iter()
        .zip(is_copy)
        .filter(|(_, copy)| !**copy)
        .map(|(entry, _)| entry)
        .filter(|entry| {
            entry.series.is_some() && entry.volume.is_some() && entry.candidate.chapter.is_none()
        })
        .map(key_of)
        .collect();
    // Where the whole volume is not staged yet, an unhashed chapter can add
    // pages to the series' entry, or an unhashed volume can take pages out.
    for (key, libraries) in waiting_chapters {
        if let (false, Some(series)) = (held.contains(key), &key.0) {
            waiting.insert(chapter_entry_key(series, libraries.clone()));
        }
    }
    for (entry, &copy) in staged.iter_mut().zip(is_copy) {
        if copy {
            continue;
        }
        let Some(place) = entry.unless_held.take() else {
            continue;
        };
        let key = key_of(entry);
        if held.contains(&key) && !hand_placed.contains_key(&entry.candidate.sha256) {
            entry.by_name = true;
        } else {
            if waiting.contains(&key)
                && let Some(series) = &entry.series
            {
                let libraries = reaching_of(reaching, entry.candidate.root_id);
                waiting.insert(chapter_entry_key(series, libraries.to_vec()));
            }
            entry.candidate.chapter = chapter_entry::number(&place);
            entry.candidate.place = Some(place);
            entry.volume = None;
            entry.through = None;
        }
    }
}

/// File every staged entry once every root has been walked. **A byte-identical
/// file is a copy or a spare, not more pages**, wherever its own rules would
/// file it (the ruling of 2026-11-04, and copies spec §1): as a member it
/// would show twice in one edition, or make a second group whose hub hashes
/// the same `content_key`, and two groups would write one row in turn, the
/// last one's directory holding it. The primary's rules name it. A volume
/// that shares only some of its files splits: the rest stay where their own
/// rules put them.
fn place(
    conn: &Connection,
    mut staged: Vec<Staged>,
    named_series: &mut BTreeSet<String>,
    waiting: &mut Waiting,
    waiting_chapters: &BTreeSet<(GroupKey, Vec<i64>)>,
    reaching: &HashMap<i64, Vec<i64>>,
    report: &mut DeriveReport,
) -> Result<BTreeMap<GroupKey, Group>, String> {
    let mut by_sha: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
    for (at, entry) in staged.iter().enumerate() {
        by_sha
            .entry(entry.candidate.sha256.as_str())
            .or_default()
            .push(at);
    }
    let mut copies: Vec<Vec<usize>> = vec![Vec::new(); staged.len()];
    let mut spares: Vec<Vec<usize>> = vec![Vec::new(); staged.len()];
    let mut is_copy = vec![false; staged.len()];
    for (sha256, mut at) in by_sha {
        if at.len() < 2 {
            continue;
        }
        // The primary is the first in walk order (roots by id) once held
        // copies, and within the first of their directories a member's own
        // path, are put first.
        // Under another directory the bytes are a copy, with a `member_root`
        // row of its own; under one already holding them they are a spare, as
        // a second row there would record nothing new.
        keep_primaries(conn, sha256, &staged, &mut at)?;
        let Some((&primary, rest)) = at.split_first() else {
            continue;
        };
        for &i in rest {
            let root = staged[i].candidate.root_id;
            let held_there = staged[primary].candidate.root_id == root
                || copies[primary]
                    .iter()
                    .any(|&k| staged[k].candidate.root_id == root);
            if held_there {
                spares[primary].push(i);
            } else {
                copies[primary].push(i);
            }
            is_copy[i] = true;
        }
    }

    // Before the join by name, so a chapter read as its volumes' series joins
    // them as one their own name would.
    let fold = series_fold::Fold::read(&staged, &waiting.volumes, reaching);
    report.folded_series = fold.apply(
        &mut staged,
        &is_copy,
        &placement::hand_entry_works(conn)?,
        &placement::held_entry_addresses(conn)?,
        &crate::matches::reach(conn)?,
        reaching,
    );
    let waiting_chapters = fold.hold_back(&mut waiting.keys, waiting_chapters);
    let hand_placed = crate::chapter_placements::read_all(conn)?;
    join_by_name(
        &mut staged,
        &is_copy,
        &hand_placed,
        &mut waiting.keys,
        &waiting_chapters,
        reaching,
    );
    let mut slots: Vec<Option<Staged>> = staged.into_iter().map(Some).collect();
    let mut groups: BTreeMap<GroupKey, Group> = BTreeMap::new();
    for at in 0..slots.len() {
        if is_copy[at] {
            continue;
        }
        let Some(Staged {
            mut candidate,
            series,
            volume,
            through,
            edition_key,
            titled,
            by_name,
            issue,
            reading_place,
            no_volume,
            ..
        }) = slots[at].take()
        else {
            continue;
        };
        for &k in &copies[at] {
            if let Some(copy) = slots[k].take() {
                candidate.copies.push(CopyAt {
                    root_id: copy.candidate.root_id,
                    path: copy.candidate.path,
                    rel_path: copy.candidate.rel_path,
                    frozen: copy.candidate.frozen,
                });
            }
        }
        for &k in &spares[at] {
            if let Some(spare) = slots[k].take() {
                candidate.spares.push(copy_sets::Spare {
                    candidate: spare.candidate,
                    how: crate::copies::How::Bytes,
                    pair: None,
                    unless_home: None,
                    pages_before: 0,
                    copy_chapter: None,
                    behind: false,
                });
            }
        }
        named_series.extend(series.clone());
        // A loose chapter files under its series' entry; any other volume-less
        // entry, or one in no series, is keyed to the title a rule gave it, or
        // else to itself. See [`GroupKey`].
        let key = own_key(
            series.as_deref(),
            volume,
            through,
            titled.as_deref(),
            candidate
                .place
                .is_some()
                .then(|| reaching_of(reaching, candidate.root_id)),
            candidate.root_id,
            &candidate.rel_path,
        );
        let entry = is_entry(&key);
        let entry_address = match &key.3 {
            Some(Alone::Chapters { libraries }) => {
                (!libraries.is_empty()).then(|| chapter_entry::address(libraries))
            }
            _ => None,
        };
        // A byte alias has no placement of its own. A named join does,
        // whether the copy pick shows that chapter or keeps it as a spare.
        // Placement by pages takes a chapter it moves out of the entry's
        // count (`placement::place_chapters`).
        report.chapters_in_entries += usize::from(entry);
        report.chapters_by_name += usize::from(by_name);
        let group = groups.entry(key).or_insert_with(|| Group {
            series,
            volume,
            through,
            issue,
            reading_place,
            no_volume,
            entry,
            between: None,
            entry_address,
            editions: BTreeMap::new(),
            shown_by: BTreeMap::new(),
            copy_of: BTreeMap::new(),
            automatic: BTreeMap::new(),
            hub_hint: None,
        });
        group
            .editions
            .entry(edition_key)
            .or_default()
            .push(candidate);
    }
    Ok(groups)
}

/// Whether `taiyaku-read` can read what this `scan_entry.format` token names,
/// as [`taiyaku_read::Format::is_readable`] answers for the token's format.
///
/// A NULL `format`, a file whose bytes matched no signature, names no format,
/// so it is not readable, the answer `Format::Unknown` gives.
fn is_readable(format: Option<&str>) -> bool {
    format
        .and_then(taiyaku_read::Format::from_token)
        .is_some_and(taiyaku_read::Format::is_readable)
}

/// The text [`Unreadable::vanished`] names a file by: its full path under
/// `root`. Every site that names a gone file or asks whether one is named
/// builds it here, so the two cannot disagree.
fn vanished_name(root: &Root, rel_path: &str) -> String {
    root.path.join(rel_path).display().to_string()
}

/// This member's digest, hashing it and writing the answer back onto
/// `scan_entry` if nothing has yet.
///
/// **`Ok(None)` is the file having gone**, not an error. An entry nothing has
/// ever hashed, whose bytes are no longer there to hash, is exactly what an
/// unmounted share and a deleted tree both look like, and neither must leave
/// the rest of the library underived. The count is the caller's.
///
/// The write-back is the whole of §2's claim in one statement: it is why the
/// *next* derive over this entry opens no file, and why editing a rule
/// re-derives a library that is no longer on disk.
fn digest(conn: &Connection, root: &Root, entry: &Entry) -> Result<Option<String>, String> {
    if let Some(held) = &entry.sha256 {
        return Ok(Some(held.clone()));
    }
    #[cfg(test)]
    DIGEST_OPENS.with_borrow_mut(|opens| opens.push(entry.rel_path.clone()));
    let Some(hash) = hash_and_keep(conn, root, entry, |member| {
        taiyaku_read::member_digest(member).ok()
    })?
    else {
        return Ok(None);
    };
    // Bytes equal to the held reading's make it the current one, so it goes
    // here, safely even if this derive is then cancelled: [`drop_held`] runs
    // only where the entry's work is written, which an unchanged reading
    // alone does not cause (O320).
    conn.execute(
        "UPDATE scan_entry
            SET held_sha256 = NULL, held_format = NULL, held_pages = NULL, held_title = NULL,
                held_layout = NULL, held_cover_entry = NULL, held_author = NULL
          WHERE root_id = ?1 AND rel_path = ?2 AND held_sha256 = ?3",
        rusqlite::params![root.id, entry.rel_path, hash],
    )
    .map_err(|e| format!("dropping the held reading of {}: {e}", entry.rel_path))?;
    Ok(Some(hash))
}

/// `entry`'s digest as `hash` takes it, written on its row unless that is gone;
/// `None` where `hash` could not read the file.
///
/// Taken again where another process walked a directory by other patterns
/// meanwhile: a work written under a digest no row holds would be read by a rule
/// it was not hashed by.
fn hash_and_keep(
    conn: &Connection,
    root: &Root,
    entry: &Entry,
    mut hash: impl FnMut(MemberAt<'_>) -> Option<String>,
) -> Result<Option<String>, String> {
    let rule = || {
        if is_folder(entry) {
            crate::left_out::of_entry(conn, root.id, &entry.rel_path)
        } else {
            Ok(None)
        }
    };
    let path = root.path.join(&entry.rel_path);
    let mut left_out = rule()?;
    loop {
        let Some(digest) = hash(MemberAt::new(&path, left_out.as_ref())) else {
            return Ok(None);
        };
        if keep_digest(conn, root.id, entry, left_out.as_ref(), &digest)? {
            return Ok(Some(digest));
        }
        let now = rule()?;
        if now == left_out {
            return Ok(Some(digest));
        }
        left_out = now;
    }
}

/// Write `hash` on `entry`'s row and say whether it was written: a directory's is
/// not where a walk has replaced `left_out`, the rule it was hashed by, as the
/// count and the rule there are of other pages.
fn keep_digest(
    conn: &Connection,
    root_id: i64,
    entry: &Entry,
    left_out: Option<&taiyaku_read::LeftOut>,
    hash: &str,
) -> Result<bool, String> {
    conn.execute(
        "UPDATE scan_entry SET sha256 = ?1 WHERE root_id = ?2 AND rel_path = ?3
            AND (kind = 'file' OR layout IS ?4)",
        rusqlite::params![
            hash,
            root_id,
            entry.rel_path,
            left_out.map(|left_out| &**left_out.rule())
        ],
    )
    .map(|written| written > 0)
    .map_err(|e| format!("recording the digest of {}: {e}", entry.rel_path))
}

/// The `rel_path` of the directory holding `rel_path`, or `""` for something
/// directly under the root — which is the root's own `rel_path`, so the two
/// agree rather than needing a separate case.
///
/// `pub(crate)` for `proposals::common_directory_pattern`, which needs the
/// exact same answer to derive `accept`'s rule pattern.
pub(crate) fn parent_of(rel_path: &str) -> &str {
    match rel_path.rfind('/') {
        Some(at) => &rel_path[..at],
        None => "",
    }
}

/// The `series` row for `sort_title`, reconciled rather than re-minted.
///
/// **`proposal.subject_id` points at these rows** — `003_scanner.sql` says so
/// in as many words — so deleting and re-inserting a series on every derive
/// would orphan every dismissal a person has made, and §6's "a dismissal has
/// to persist" would quietly stop being true.
///
/// **`sort_title` is the name the files gave the series, and a correction does
/// not move it — O114.** `librarydoc::set_series_titles` and `apply_series`'s
/// matched branch leave it alone: were either to move it, the next pass would
/// find nothing under the scanned name and mint a second series. Only
/// [`runs::carry`] moves it, where the files give its books another name.
///
/// **A `SELECT` then an `INSERT`, not `INSERT … ON CONFLICT DO NOTHING`.**
/// There is no unique constraint on `series.sort_title` — `001_initial.sql`
/// declares the column bare, and migrations here are append-only — so an
/// upsert would find no conflict to do nothing about and would insert a
/// duplicate row on every single derive, silently, while every query that
/// reads one back still found the first. The race that opens between the two
/// statements is not closed and does not need to be: `Library` hands out one
/// connection behind a `Mutex`, and the only other writer of this table
/// (`librarydoc::apply`) reaches it through the same one.
///
/// The `series_title` row is not decoration. `librarydoc::find_series_by_title`
/// looks a series up by it, and `series_fts` is fed from it by trigger, so a
/// `series` row without one is invisible to both — and a
/// `taiyaku.library.json` later applied over a scanned work would mint a
/// second series beside the derived one rather than finding it.
///
/// **Across the store.** The same title in two libraries is one series, so
/// a work with editions in both has one series to sit in (overlapping-libraries
/// spec §3.2). The row found is the oldest of that `sort_title`: the one whose
/// id a dismissed proposal and a reader's links already name, where more than
/// one exists.
fn reconcile_series(conn: &Connection, sort_title: &str) -> Result<i64, String> {
    let held = series_id_of(conn, sort_title)?;
    let series_id = if let Some(id) = held {
        id
    } else {
        conn.execute("INSERT INTO series (sort_title) VALUES (?1)", [sort_title])
            .map_err(|e| format!("inserting the series `{sort_title}`: {e}"))?;
        conn.last_insert_rowid()
    };
    // **Only onto a series holding no title — O114.** A correction through
    // `librarydoc::set_series_titles` replaces the whole set and may drop this
    // text; writing it back on every pass would return a removed spelling as a
    // second primary title. A series minted just above holds none. Asked
    // first, because the insert takes the write lock even where it inserts
    // nothing (O272).
    let titled = held.is_some()
        && conn
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM series_title WHERE series_id = ?1)",
                [series_id],
                |r| r.get::<_, bool>(0),
            )
            .map_err(|e| format!("reading the titles of series `{sort_title}`: {e}"))?;
    if !titled {
        conn.execute(
            "INSERT INTO series_title (series_id, title, is_primary)
             SELECT ?1, ?2, 1
              WHERE NOT EXISTS (SELECT 1 FROM series_title WHERE series_id = ?1)",
            rusqlite::params![series_id, sort_title],
        )
        .map_err(|e| format!("recording the title of series `{sort_title}`: {e}"))?;
    }
    Ok(series_id)
}

/// The series [`reconcile_series`] finds for `sort_title`, the oldest of that
/// `sort_title`, or `None` where it would mint one. Inserts nothing, so an
/// early pass can ask without taking the write lock.
///
/// # Errors
///
/// Returns an error if SQLite refuses the statement.
fn series_id_of(conn: &Connection, sort_title: &str) -> Result<Option<i64>, String> {
    conn.query_row(
        "SELECT id FROM series WHERE sort_title = ?1 ORDER BY id LIMIT 1",
        [sort_title],
        |r| r.get(0),
    )
    .optional()
    .map_err(|e| format!("looking up the series `{sort_title}`: {e}"))
}

/// The member `candidate` becomes.
fn member_of(candidate: &Candidate) -> Member {
    Member {
        path: candidate.path.clone(),
        sha256: candidate.sha256.clone(),
        pages: candidate.pages,
    }
}

/// The edition of `group` that `held`, the row [`held_work`] found for it,
/// has as its hub: the one its hub names or, once the hub's files took another
/// key, the one holding most of them, the first file's of two holding as many.
/// A pin counts the hub's blocks and a reader with no place opens the hub, so
/// it stays with its files, there and back. `None` where the group holds
/// neither; [`document`] passes over one a guest is in.
///
/// # Errors
///
/// Returns an error if SQLite refuses the statement.
fn held_hub(
    conn: &Connection,
    group: &Group,
    held: Option<&(i64, String, String)>,
) -> Result<Option<String>, String> {
    let Some((work, hub, _)) = held else {
        return Ok(None);
    };
    if group.is_own(hub) {
        return Ok(Some(hub.clone()));
    }
    let files: Vec<String> = conn
        .prepare_cached(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2 ORDER BY m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map(rusqlite::params![work, hub], |r| r.get(0))?
                .collect()
        })
        .map_err(|e| format!("reading the files of `{hub}`, work {work}'s hub: {e}"))?;
    let now: HashMap<&String, &String> = group
        .editions
        .iter()
        .flat_map(|(key, candidates)| {
            candidates
                .iter()
                .flat_map(Candidate::paths)
                .map(move |path| (path, key))
        })
        .collect();
    // Each key with how many of the files it holds, in the order of the first.
    let mut takers: Vec<(&String, usize)> = Vec::new();
    for key in files.iter().filter_map(|file| now.get(file)) {
        match takers.iter_mut().find(|(taker, _)| taker == key) {
            Some((_, holds)) => *holds += 1,
            None => takers.push((key, 1)),
        }
    }
    let most = takers.iter().map(|(_, holds)| *holds).max();
    Ok(takers
        .into_iter()
        .find(|(_, holds)| Some(*holds) == most)
        .map(|(key, _)| key.clone()))
}

/// The document [`write_work`] imports for one group, with `held_hub` the
/// edition [`held_hub`] found for the row it is written onto.
fn document(group: &Group, held_hub: Option<&str>) -> Sidecar {
    let mut editions = BTreeMap::new();
    for (key, candidates) in &group.editions {
        let ordered = in_page_order(candidates);
        let spreads = crate::layout::edition_spreads(
            &ordered
                .iter()
                .map(|c| (c.pages, c.layout.as_ref()))
                .collect::<Vec<_>>(),
        );
        editions.insert(
            key.clone(),
            Edition {
                // Neither a root nor a rule carries a display name for an
                // edition — there is no `set_label` column — so the key is
                // the only honest label. C4's root editor is where a better
                // one would come from.
                label: key.clone(),
                members: ordered.iter().copied().map(member_of).collect(),
                spreads,
                credits: Vec::new(),
            },
        );
    }

    // Only a genuinely new work chooses one, and then the choice is arbitrary
    // but permanent: its [`Group::hub_hint`], else the first key holding no
    // chapter, else the first key. **The hub is fixed when the work is
    // created** — `identity.rs`'s own doc says so, and it is load-bearing:
    // `content_key` is a hash over the hub edition's members, so a work whose
    // hub changed would get a different key, `import` would mint a second row,
    // and the reader's progress and notes would be orphaned on the first.
    //
    // Such a choice is stable only while the editions do not change, so it is
    // made once, and [`held_hub`] follows its files to another key. Once they
    // are gone, or a guest holds its key, the host's [`Group::hub_hint`], else
    // the key chosen below, is hashed instead, every derive alike; never a
    // guest's, whose files hash to its own work's key. The row [`held_work`]
    // found takes that key; a work is minted only where it found none.
    // A hub chosen here titles a new work and is the edition a reader opens
    // once the work takes it, so an edition with no chapter comes first: a
    // chapter joined to a volume by name is never shown in place of the
    // volume's own file (Delivery 3).
    let chapter_free = || {
        group
            .editions
            .iter()
            .find(|(_, candidates)| !candidates.iter().any(Candidate::is_chapter))
            .map(|(key, _)| key.clone())
    };
    let hub_key = held_hub
        .filter(|held| group.is_own(held))
        .or(group.hub_hint.as_deref())
        .filter(|held| editions.contains_key(*held))
        .map_or_else(
            || {
                chapter_free()
                    .or_else(|| editions.keys().next().cloned())
                    .expect("a group exists only once a member has been pushed into it")
            },
            str::to_string,
        );
    let title = title_of(group, &hub_key);

    Sidecar {
        taiyaku: taiyaku_core::VERSION,
        work: Work {
            title,
            // Neither `root` nor `rule` carries a direction to set (a rule
            // field for it is spec C4's business), so a PDF's own declaration
            // decides and anything else keeps manga's right to left (spec §8).
            // Only a new work takes it: `import::update_work` writes none
            // under a scan, as a held work's may be a person's.
            reading: crate::layout::reading_of(
                group
                    .editions
                    .values()
                    .flatten()
                    .map(|c| (c.format, c.layout.as_ref())),
            ),
        },
        editions,
        hub: hub_key,
        // **Empty because a walk has nothing to say here, and empty does not
        // mean deleted.** Solving is `taiyaku align`'s, not the scanner's, so
        // this document declares no correspondence — and `import::scanned`
        // reads that as silence rather than as an answer: it leaves the work's
        // `alignment`, `run` and `page_flag` rows exactly as they were. See
        // `import::scanned`'s own doc for the rule and for what it costs — an
        // edge naming an edition a later rule edit removed dangles, resolvably
        // rather than dangerously.
        alignments: Vec::new(),
    }
}

/// A held work [`write_work`] would leave as it stands.
struct Unchanged {
    work_id: i64,
    /// The hub its `content_key` is hashed over.
    hub: String,
    /// Its editions this derive does not name ([`DeriveReport::kept_editions`]).
    kept: usize,
}

/// The work `group` is already written as, or `None` where [`write_work`]
/// would change anything on it — read without the write lock, so a derive
/// takes none for a work it leaves as it stands (O272). Each check is one
/// of `write_work`'s writes with nothing left to do, and whatever is not
/// checked counts as a change, so a doubt costs a rewrite, never a skipped one.
/// Spreads are checked against [`spreads::wanted`], so a set a `taiyaku.json`
/// cleared is written back: an empty one cannot tell cleared by hand from
/// never measured.
fn unchanged(
    conn: &Connection,
    series_id: Option<i64>,
    group: &Group,
    placed: &Placed,
) -> Result<Option<Unchanged>, String> {
    // One read snapshot, so a save committing between two of these reads
    // cannot pair halves of two states. `None` inside a caller's transaction
    // (a rule preview), whose own view is already one state.
    let _snapshot = crate::one_snapshot(conn)
        .map_err(|e| format!("reading the held work of `{}`: {e}", group.named()))?;
    let held = held_work(conn, series_id, group, placed)?;
    let doc = document(group, held_hub(conn, group, held.as_ref())?.as_deref());
    let key = crate::identity::content_key(&doc)?;
    if held
        .as_ref()
        .is_some_and(|(_, _, held_key)| *held_key != key)
    {
        return Ok(None);
    }
    let Some(work_id) = crate::import::find_by_key(conn, &key)? else {
        return Ok(None);
    };

    let address: HeldAddress = conn
        .prepare_cached(
            "SELECT series_id, series_id_hand, volume, volume_hand, volume_end,
                    chapter_entry, entry_libraries, title_derived,
                    between_volume, between_side, between_order, between_extra, between_end,
                    issue_label, issue_title, issue_reading, sidecar_path IS NOT NULL
               FROM work WHERE id = ?1",
        )
        .and_then(|mut q| {
            q.query_row([work_id], |r| {
                Ok(HeldAddress {
                    series: r.get(0)?,
                    series_hand: r.get(1)?,
                    volume: r.get(2)?,
                    volume_hand: r.get(3)?,
                    volume_end: r.get(4)?,
                    entry: r.get(5)?,
                    entry_address: r.get(6)?,
                    title: r.get(7)?,
                    between_volume: r.get(8)?,
                    between_side: r.get(9)?,
                    between_order: r.get(10)?,
                    between_extra: r.get(11)?,
                    between_end: r.get(12)?,
                    issue_label: r.get(13)?,
                    issue_title: r.get(14)?,
                    issue_reading: r.get(15)?,
                    documented: r.get(16)?,
                })
            })
        })
        .map_err(|e| format!("reading work {work_id}: {e}"))?;
    let (between_volume, between_side, between_order, between_extra, between_end) =
        between_columns(group.between);
    // An entry's or between-volume work's title moves with the chapters it
    // holds, a hand number included, where nothing else here need change, and
    // an issue's with whether another file would have the same.
    if address.series != address.series_hand.or(series_id)
        || address.volume != address.volume_hand.or(group.volume)
        || address.volume_end != end_after(address.volume_hand, group.through)
        || address.entry != group.entry
        || address.entry_address != group.entry_address
        || address.between_volume != between_volume
        || address.between_side != between_side
        || address.between_order != between_order
        || address.between_extra != between_extra
        || address.between_end != between_end
        || address.issue_label.as_deref() != group.issue.as_ref().map(|i| i.number.as_str())
        || address.issue_title.as_ref() != group.issue.as_ref().map(|i| &i.title)
        || address.issue_reading != group.reading_place
        || ((group.entry
            || group.between.is_some()
            || (group.issue.is_some() && !address.documented))
            && address.title.as_deref() != Some(doc.work.title.as_str()))
        || stale_epub_title(conn, work_id, group, &doc.hub)?.is_some()
    {
        return Ok(None);
    }
    if !crate::migrate::absorbed(conn, work_id, crate::migrate::LIBRARY)?
        && !matches!(crate::hand::load(conn, work_id), Ok(None))
    {
        return Ok(None);
    }

    let held_editions = held_editions_of(conn, work_id)?;
    let held_members = held_members_of(conn, work_id)?;
    let held_spares = held_spares_of(conn, work_id)?;
    // A member's chapter is compared with what the import's restore by digest
    // (`crate::import::held_member_meta`) and then `write_chapters` leave.
    let restored = crate::import::held_member_meta(conn, work_id)?;
    let mut kept = 0;
    let mut named = 0;
    for edition in &held_editions {
        let members = held_members.iter().filter(|m| m.edition_id == edition.id);
        let Some(candidates) = group.editions.get(&edition.key) else {
            kept += 1;
            if !members
                .into_iter()
                .all(|m| chapter_after(m.chapter.clone(), None) == m.chapter)
            {
                return Ok(None);
            }
            continue;
        };
        named += 1;
        let metadata = resolved_metadata(candidates);
        let Some(label_derived) = &edition.label_derived else {
            return Ok(None);
        };
        if edition.label != *edition.label_hand.as_ref().unwrap_or(label_derived)
            || edition.kind != edition.kind_hand.clone().or(metadata.kind)
            || edition.language != edition.language_hand.clone().or(metadata.language)
            || edition.joined_by != joined_by(candidates)
            || edition.shown_by.as_deref() != group.shown_by.get(&edition.key).map(|by| by.as_str())
            || edition.copy_of.as_ref() != group.copy_of.get(&edition.key)
            || edition.automatic.as_ref() != group.automatic.get(&edition.key)
            || held_spares.get(&edition.id).map_or(&[][..], Vec::as_slice)
                != spare_rows(candidates).as_slice()
        {
            return Ok(None);
        }
        let copy_chapter = candidates.iter().any(Candidate::is_chapter);
        let members: Vec<&MemberRow> = members.collect();
        let ordered = in_page_order(candidates);
        if members.len() != ordered.len() {
            return Ok(None);
        }
        for (ordinal, (member, candidate)) in (0_i64..).zip(members.into_iter().zip(ordered)) {
            let directories: BTreeSet<i64> = std::iter::once(candidate.root_id)
                .chain(candidate.copies.iter().map(|k| k.root_id))
                .collect();
            if member.ordinal != ordinal
                || member.path != candidate.path
                || member.sha256 != candidate.sha256
                || member.pages != i64::from(candidate.pages)
                || member.root_id != Some(candidate.root_id)
                || member.directories != directories
                || member.copy_chapter != Some(copy_chapter)
                || chapter_after(
                    restored
                        .get(&member.sha256)
                        .map_or((None, None), crate::import::HeldMember::chapter),
                    candidate.chapter,
                ) != member.chapter
            {
                return Ok(None);
            }
        }
    }
    if named != group.editions.len()
        || spreads::differ(conn, work_id, &spreads::wanted(conn, work_id, &doc)?)?
    {
        return Ok(None);
    }
    Ok(Some(Unchanged {
        work_id,
        hub: doc.hub,
        kept,
    }))
}

/// A work's address and title columns, as [`unchanged`] compares them with a
/// group's.
struct HeldAddress {
    series: Option<i64>,
    series_hand: Option<i64>,
    volume: Option<f64>,
    volume_hand: Option<f64>,
    volume_end: Option<f64>,
    entry: bool,
    entry_address: Option<String>,
    title: Option<String>,
    between_volume: Option<f64>,
    between_side: Option<i8>,
    between_order: Option<f64>,
    between_extra: bool,
    between_end: Option<f64>,
    issue_label: Option<String>,
    issue_title: Option<String>,
    issue_reading: Option<f64>,
    /// Whether a `taiyaku.json` titles it (`work.sidecar_path`).
    documented: bool,
}

/// The paths of `work_id`'s members that a range's group holds this derive.
fn ranges_on(conn: &Connection, work_id: i64, placed: &Placed) -> Result<BTreeSet<String>, String> {
    let paths: Vec<String> = conn
        .prepare_cached(
            "SELECT m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1",
        )
        .and_then(|mut stmt| stmt.query_map([work_id], |r| r.get(0))?.collect())
        .map_err(|e| format!("reading the files of work {work_id}: {e}"))?;
    Ok(paths
        .into_iter()
        .filter(|path| placed.ranged.contains(path))
        .collect())
}

/// Titles `work_id` again by `title`, what its files derive to now. The
/// derived title is written whatever a person set and shown only where they
/// set none, as `import::update_work` writes a reimport's: a hand title
/// cleared later falls back to it (`librarydoc::apply`), so one left as it
/// was under a hand title would bring back a name the work has lost.
fn retitled(conn: &Connection, work_id: i64, title: &str) -> Result<(), String> {
    conn.execute(
        "UPDATE work SET title_derived = ?1, title = COALESCE(title_hand, ?1) WHERE id = ?2",
        rusqlite::params![title, work_id],
    )
    .map_err(|e| format!("retitling work {work_id}: {e}"))?;
    Ok(())
}

/// A scan can refresh an EPUB title on its own work. The document's hub can
/// stand in for a missing hub when hashing the work, but cannot then name it.
fn stale_epub_title<'a>(
    conn: &Connection,
    work_id: i64,
    group: &'a Group,
    hub_key: &str,
) -> Result<Option<&'a str>, String> {
    if group.entry || group.between.is_some() || group.through.is_some() {
        return Ok(None);
    }
    let Some(title) = first_hub_member(group, hub_key).epub_title() else {
        return Ok(None);
    };
    let stale: bool = conn
        .prepare_cached(
            "SELECT sidecar_path IS NULL AND hub = ?2 AND title_derived IS NOT ?3
               FROM work WHERE id = ?1",
        )
        .and_then(|mut q| q.query_row(rusqlite::params![work_id, hub_key, title], |r| r.get(0)))
        .map_err(|e| format!("checking the scanned title of work {work_id}: {e}"))?;
    Ok(stale.then_some(title))
}

/// The `work.volume_end` a derive leaves: the range's end, unless a person
/// set the volume by hand, which numbers the book as a later rule's volume
/// does and so ends the range ([`crate::rules::Resolved::through`]).
/// [`write_work`]'s `UPDATE` writes this rule in SQL; the two must agree, or
/// [`unchanged`] rewrites the work on every derive.
fn end_after(volume_hand: Option<f64>, through: Option<f64>) -> Option<f64> {
    through.filter(|_| volume_hand.is_none())
}

/// One `edition` row of a work, as [`unchanged`] compares it.
struct EditionRow {
    id: i64,
    key: String,
    label: String,
    label_hand: Option<String>,
    label_derived: Option<String>,
    kind: Option<String>,
    kind_hand: Option<String>,
    language: Option<String>,
    language_hand: Option<String>,
    joined_by: Option<i64>,
    shown_by: Option<String>,
    copy_of: Option<String>,
    automatic: Option<String>,
}

fn held_editions_of(conn: &Connection, work_id: i64) -> Result<Vec<EditionRow>, String> {
    let failed = |e: rusqlite::Error| format!("reading the editions of work {work_id}: {e}");
    conn.prepare_cached(
        "SELECT id, key, label, label_hand, label_derived, kind, kind_hand,
                language, language_hand, joined_by, shown_by, copy_of, automatic
           FROM edition WHERE work_id = ?1",
    )
    .map_err(failed)?
    .query_map([work_id], |r| {
        Ok(EditionRow {
            id: r.get(0)?,
            key: r.get(1)?,
            label: r.get(2)?,
            label_hand: r.get(3)?,
            label_derived: r.get(4)?,
            kind: r.get(5)?,
            kind_hand: r.get(6)?,
            language: r.get(7)?,
            language_hand: r.get(8)?,
            joined_by: r.get(9)?,
            shown_by: r.get(10)?,
            copy_of: r.get(11)?,
            automatic: r.get(12)?,
        })
    })
    .map_err(failed)?
    .collect::<Result<_, _>>()
    .map_err(failed)
}

/// One `member` row of a work, with its directories, as [`unchanged`]
/// compares it.
struct MemberRow {
    edition_id: i64,
    ordinal: i64,
    path: String,
    sha256: String,
    pages: i64,
    /// `(chapter_declared, chapter_source)`.
    chapter: (Option<f64>, Option<String>),
    root_id: Option<i64>,
    directories: BTreeSet<i64>,
    copy_chapter: Option<bool>,
}

/// Every member of a work in edition and page order, with its directories.
fn held_members_of(conn: &Connection, work_id: i64) -> Result<Vec<MemberRow>, String> {
    let failed = |e: rusqlite::Error| format!("reading the members of work {work_id}: {e}");
    let mut directories: BTreeMap<i64, BTreeSet<i64>> = BTreeMap::new();
    let rows = conn
        .prepare_cached(
            "SELECT member_root.member_id, member_root.root_id FROM member_root
               JOIN member ON member.id = member_root.member_id
               JOIN edition ON edition.id = member.edition_id
              WHERE edition.work_id = ?1",
        )
        .map_err(failed)?
        .query_map([work_id], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
        })
        .map_err(failed)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(failed)?;
    for (member_id, root_id) in rows {
        directories.entry(member_id).or_default().insert(root_id);
    }
    conn.prepare_cached(
        "SELECT member.id, member.edition_id, member.ordinal, member.path, member.sha256,
                member.pages, member.chapter_declared, member.chapter_source,
                member.root_id, member.copy_chapter
           FROM member JOIN edition ON edition.id = member.edition_id
          WHERE edition.work_id = ?1
          ORDER BY member.edition_id, member.ordinal",
    )
    .map_err(failed)?
    .query_map([work_id], |r| {
        Ok(MemberRow {
            directories: directories.remove(&r.get::<_, i64>(0)?).unwrap_or_default(),
            edition_id: r.get(1)?,
            ordinal: r.get(2)?,
            path: r.get(3)?,
            sha256: r.get(4)?,
            pages: r.get(5)?,
            chapter: (r.get(6)?, r.get(7)?),
            root_id: r.get(8)?,
            copy_chapter: r.get(9)?,
        })
    })
    .map_err(failed)?
    .collect::<Result<_, _>>()
    .map_err(failed)
}

/// One `spare` row, as [`write_spares`] writes it and [`unchanged`]
/// compares it.
#[derive(Debug, PartialEq, Eq)]
struct SpareAt {
    ordinal: i64,
    path: String,
    sha256: String,
    root_id: Option<i64>,
    pages: i64,
    how: String,
    pair_id: Option<i64>,
    pages_before: i64,
    copy_chapter: Option<bool>,
}

/// The `spare` rows of one edition's candidates, in the order [`held_spares_of`] reads them
/// back: one per path holding a spare's bytes, the path they are held at first, as
/// [`keep_primaries`] reads that row as where they are held, then its copies' paths, each at the
/// spare's place in pick order, which follows the files in page order. A path is written once, as
/// `spare` holds one row per path of an edition. Each counts the pages before it in its copy from
/// the edition's first page, so a spare a later file holds, its bytes again, stands where that
/// file does.
fn spare_rows(candidates: &[Candidate]) -> Vec<SpareAt> {
    let shown_chapter = candidates.iter().any(Candidate::is_chapter);
    let mut before = 0_u32;
    let spares = in_page_order(candidates).into_iter().flat_map(|candidate| {
        let start = before;
        before = before.saturating_add(candidate.pages);
        candidate.spares.iter().map(move |spare| (start, spare))
    });
    let mut seen = HashSet::new();
    let mut rows = Vec::new();
    for (ordinal, (start, spare)) in (0_i64..).zip(spares) {
        let file = &spare.candidate;
        let mut copies: Vec<(i64, &String)> =
            file.copies.iter().map(|k| (k.root_id, &k.path)).collect();
        copies.sort_by(|a, b| a.1.cmp(b.1));
        let at = std::iter::once((file.root_id, &file.path)).chain(copies);
        for (root_id, path) in at {
            if seen.insert(path) {
                rows.push(SpareAt {
                    ordinal,
                    path: path.clone(),
                    sha256: file.sha256.clone(),
                    root_id: Some(root_id),
                    pages: i64::from(file.pages),
                    how: spare.how.as_str().to_owned(),
                    pair_id: spare.pair.map(|(pair, _)| pair),
                    pages_before: i64::from(start.saturating_add(spare.pages_before)),
                    copy_chapter: Some(spare.copy_chapter.unwrap_or(shown_chapter)),
                });
            }
        }
    }
    rows
}

/// Every `spare` row of a work, by edition id, as [`spare_rows`] orders
/// them: [`write_spares`] inserts them in that order, so their ids keep it.
fn held_spares_of(conn: &Connection, work_id: i64) -> Result<BTreeMap<i64, Vec<SpareAt>>, String> {
    let failed = |e: rusqlite::Error| format!("reading the spares of work {work_id}: {e}");
    let rows = conn
        .prepare_cached(
            "SELECT s.edition_id, s.ordinal, s.path, s.sha256, s.root_id, s.pages, s.how, s.pair_id,
                    s.pages_before, s.copy_chapter
               FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE e.work_id = ?1
              ORDER BY s.edition_id, s.ordinal, s.id",
        )
        .map_err(failed)?
        .query_map([work_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                SpareAt {
                    ordinal: r.get(1)?,
                    path: r.get(2)?,
                    sha256: r.get(3)?,
                    root_id: r.get(4)?,
                    pages: r.get(5)?,
                    how: r.get(6)?,
                    pair_id: r.get(7)?,
                    pages_before: r.get(8)?,
                    copy_chapter: r.get(9)?,
                },
            ))
        })
        .map_err(failed)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(failed)?;
    let mut by_edition: BTreeMap<i64, Vec<SpareAt>> = BTreeMap::new();
    for (edition, row) in rows {
        by_edition.entry(edition).or_default().push(row);
    }
    Ok(by_edition)
}

/// Each edition whose shown copy a derive changed, by work and key.
type Changed = Vec<(i64, String)>;

/// Hand one group's document to [`crate::import::scanned_inserting`], then
/// write what it cannot carry (`work.series_id`, `work.volume`, a new row's
/// `work.slug`, and through [`write_chapters`] `member.chapter_declared`) and
/// apply a hand document at this work's address that nothing has absorbed. A
/// held work [`unchanged`] finds already written is left as it stands.
///
/// Returns the work it resolved, written or left, for [`superseded`]; the hub
/// its `content_key` is hashed over, for [`joins::move_left_behind`]; and
/// each edition whose shown copy changed, for [`joins::write_alignments`].
fn write_work(
    conn: &Connection,
    series_id: Option<i64>,
    group: &Group,
    placed: &Placed,
    documents: Documents,
    unread: &mut BTreeMap<i64, String>,
    report: &mut DeriveReport,
) -> Result<(i64, String, Changed), String> {
    report.editions += group.editions.len();
    report.members += group.editions.values().map(Vec::len).sum::<usize>();
    report.ranged += usize::from(group.through.is_some());
    report.issues += usize::from(group.issue.is_some());
    // **A work with nothing to write takes no write lock — O272.** Every pass
    // below would rewrite a held work's rows, and the `BEGIN IMMEDIATE` holds
    // the lock a page turn's save waits for, so a scan where no file changed
    // would hold it work by work for the whole derive.
    //
    // **Nor is a held reading dropped here**, which would take that lock
    // (O320). An entry hashed equal to its held reading had it cleared by
    // [`digest`].
    if let Some(held) = unchanged(conn, series_id, group, placed)? {
        report.kept_editions += held.kept;
        report.unrecognised_kinds += group
            .editions
            .values()
            .filter(|candidates| resolved_metadata(candidates).refused)
            .count();
        report.works += 1;
        return Ok((held.work_id, held.hub, Vec::new()));
    }
    // **One commit for the work, not one per statement — O210.** Every commit
    // waits for the disk. Everything below runs on `conn` inside this scope —
    // `Nested` is a state of the connection, not a second handle — and the
    // import's own `Nested`, like `librarydoc::apply`'s, nests in it as a
    // `SAVEPOINT`. Opened before `held_work` reads, so the address it finds is
    // the one the import writes over.
    let mut tx = crate::Nested::open(conn, "write_work")
        .map_err(|e| format!("starting to write a work of `{}`: {e}", group.named()))?;
    let held = held_work(conn, series_id, group, placed)?;
    // After that read, which finds the issue by what was put away.
    if let Some(((issue, ..), Some(other))) = placed.left.taking_back(conn, group)? {
        issues::put_back(conn, issue)?;
        issues::leave_its_key(conn, other, issue, documents)?;
    }
    let mut doc = document(group, held_hub(conn, group, held.as_ref())?.as_deref());
    // **Counted before the import, because afterwards the row already holds
    // the new key and the move is unobservable.** `content_key` is recomputed
    // here rather than returned from `import` — a sha256 over a handful of
    // hex digests, against `import::scanned_inserting`'s signature answering
    // three questions instead of two.
    //
    // **`rekeyed_from` is captured in the same breath, for
    // [`crate::hand::rename_from`] near the end of this function.**
    // `held_key` is this row's `content_key` before `import::scanned_inserting`
    // overwrites it — the only place that value is still readable — so it is
    // saved here rather than re-derived from `work.content_key` after the
    // fact, which is what a caller with no memory of `held` would have to do.
    let content_key = crate::identity::content_key(&doc)?;
    let mut rekeyed_from = None;
    if let Some((held_id, _, held_key)) = &held
        && *held_key != content_key
    {
        report.rekeyed += 1;
        rekeyed_from = Some((held_key.clone(), crate::hand::path_for(conn, *held_id)?));
    }
    if let Some((held_id, ..)) = held
        && let Some(issue) = crate::import::find_by_key(conn, &content_key)?
        && issues::waits_behind(conn, issue, held_id, group)?
    {
        issues::leave_its_key(conn, issue, held_id, documents)?;
    }
    // Before the import, which restores each held page flag by edition key and
    // page, onto the work it will resolve: by content, else at the address.
    let writes_onto = match crate::import::find_by_key(conn, &content_key)? {
        Some(id) => Some(id),
        None => held.as_ref().map(|(id, _, _)| *id),
    };
    let (mut changed, mut to_cut) = (Vec::new(), Vec::new());
    // The document of an issue at this address names that book alone, and the group goes
    // onto another by its bytes.
    if let Some((at, _, _)) = held.as_ref().filter(|(at, _, _)| Some(*at) != writes_onto)
        && issues::was_one(conn, *at)?
    {
        rekeyed_from = None;
    }
    if let Some(at) = writes_onto {
        issues::put_back(conn, at)?;
        let (dropped, keys) = drop_flags_off_old_copies(conn, at, group)?;
        // After the drop, which reads each flag by the files held, and before
        // the import, which restores each by its page number.
        let (lost, cut) = spreads::settle(conn, at, &mut doc, &keys)?;
        report.dropped_page_flags += dropped + lost;
        to_cut = cut;
        changed.extend(keys.into_iter().map(|key| (at, key)));
    }
    // The second identity probe: this work's address, for a work that has no
    // document to be addressed by. Without it, the changed files above would
    // mint a second row and leave the reader's progress on the first.
    let held_id = held.as_ref().map(|(id, _, _)| *id);
    let ranges_before = match held_id {
        Some(id) if !placed.ranged.is_empty() => ranges_on(conn, id, placed)?,
        _ => BTreeSet::new(),
    };
    let (work_id, inserted) = crate::import::scanned_inserting(conn, &doc, held_id)?;
    // After the import, which writes the pages and the flags they are cut by.
    spreads::recut(conn, work_id, &to_cut)?;
    // A derived title names the files its work holds. A ranged file leaving
    // for a book of its own takes its name with it (`v01-03` sorts before
    // `v01`), so the work is titled again from what it holds now, where a
    // scan keeps a derived title otherwise (`import::update_work`). An
    // entry's title names the chapter numbers it holds, which any derive can
    // move.
    if group.entry
        || group.between.is_some()
        || (held_id == Some(work_id)
            && !ranges_before.is_empty()
            && ranges_before != ranges_on(conn, work_id, placed)?)
    {
        retitled(conn, work_id, &doc.work.title)?;
    } else if !inserted && let Some(title) = stale_epub_title(conn, work_id, group, &doc.hub)? {
        retitled(conn, work_id, title)?;
    }
    // **Counted after the import, where `rekeyed` above had to be counted
    // before it.** The two are not the same shape: a `content_key` is
    // overwritten by the import, so the old value is gone once it returns,
    // while an edition it left standing is still standing — and the row it is
    // standing on is `work_id`, which content may have resolved to something
    // other than the `held` address probed above. Asking afterwards is
    // therefore both simpler and exact.
    report.kept_editions += kept_editions(conn, work_id, &doc)?;

    // **Before the read-back below.** `write_roots` only issues
    // `UPDATE member SET root_id = ?` from the group's own candidates, matched
    // on `(edition key, ordinal)` — `import::scanned_inserting`, just above, is the
    // only thing either depends on, so nothing here needs the guard or the
    // read-back to have run first. The read-back does need this to have run
    // first: on a work being minted for the first time, `member.root_id` would
    // still be NULL the moment `hand::load` calls `hand::path_for`, whose
    // `JOIN root ON root.id = member.root_id` would then match nothing —
    // `path_for` would answer `None`, `hand::load` `Ok(None)`, and a correction
    // sitting right beside the archives would be silently skipped until a
    // *second* derive. That would break the store spec §4.4 claim: losing the
    // database was supposed to cost one rescan, not two.
    //
    // **`write_chapters` stays below, and that is not an oversight.** It looks
    // like the same shape — another targeted update keyed on
    // `(edition key, ordinal)` from `import::scanned_inserting`'s own rows — but it
    // has a real ordering dependency the read-back's `apply` call creates:
    // `librarydoc::apply`'s `apply_members` clears *every* member's chapter for
    // this work unconditionally, then rewrites only the entries the hand
    // document names, by `sha256`. Running `write_chapters` before that guard
    // would have its scanner-derived chapters wiped right back to NULL for
    // every member the document does not mention. Running it after, as it
    // already does, lets it fill exactly those NULLs back in — its own
    // guard ([`chapter_after`]: only a number with no source or
    // `SCANNER_CHAPTER_SOURCE` moves) is what stops it from also overwriting a
    // member the document *did* set. `write_roots` has no such
    // interaction: nothing the guard or the read-back writes touches
    // `member.root_id`.
    write_roots(conn, work_id, group, report)?;
    // In the work's first scope, so it commits with the rows written from the
    // current readings and a cancel before this work keeps them held.
    drop_held(conn, group)?;

    // **The document follows the row here, after `write_roots` and after the
    // work's first commit — never inside it.** A rollback that left the file
    // renamed would strand it under a key the database never adopted: this
    // module's own defect, inverted, and harder to see, because
    // `hand::reconcile` would then read every root as clean. **So a rekeyed
    // work is the one that commits twice**: the import and `write_roots` here,
    // before the rename, and the rest of the work in a second scope after it,
    // so the read-back below still finds the document at the address the
    // rename gave it. Inside a caller's own transaction — a rule save's
    // derive runs in one — that first commit is a `RELEASE`.
    //
    // **Why here and not in `import_with`.** `hand::path_for` resolves a
    // work's address through `member.root_id`, and for the one member whose
    // bytes just changed — which, for a single-file volume, is every member
    // the hub edition has — `replace_editions`' delete-and-reinsert leaves
    // that column NULL: `held_member_meta` restores it by matching the old and
    // new rows on `sha256`, and a repacked archive's hash is exactly what
    // changed. `write_roots`, just above, is what restores it, by `(edition
    // key, ordinal)` instead — and it runs *after* `import::scanned_inserting`
    // returns, so it cannot have run yet at any point inside `import_with`.
    // Calling the rename there would, for a work with exactly one member, find
    // `path_for` answering `None` and leave the document unmoved, reported as
    // an orphan, which `a_repacked_volume_takes_its_document_with_it` catches.
    // Waiting until here is what lets one derive do what the store spec §4.4
    // asks of it.
    if let Some((old_key, held_at)) = rekeyed_from
        && documents == Documents::Reconcile
    {
        tx.commit()
            .map_err(|e| format!("committing work {work_id} before its rekey: {e}"))?;
        // The address before the import, when the document is there: a scan
        // that carried it into a nested directory (`scan::carry_documents`)
        // left it there, and this rekey can readdress the work back out.
        // Otherwise the old key in the directory the work is addressed in now,
        // where the document stays when a directory that keeps no documents
        // refused the carry.
        let old = match held_at.filter(|at| at.is_file()) {
            Some(at) => Some(at),
            None => crate::hand::path_for(conn, work_id)?
                .map(|now| now.with_file_name(crate::hand::file_name(&old_key))),
        };
        if let Some(old) = old {
            crate::hand::rename_from(conn, work_id, &old)?;
        }
        tx = crate::Nested::open(conn, "write_work")
            .map_err(|e| format!("resuming work {work_id} after its rekey: {e}"))?;
    }

    // The `work` columns the sidecar format has no field for, which are also
    // the two the hub lookup above reads back — and, for the same reason,
    // `edition.kind` and `edition.language`, which the format has no field for
    // either. See [`write_edition_metadata`], which is where that second pair's
    // own argument for being here lives. Written after the import rather than
    // before, because a brand-new work has no id until then.
    //
    // **Hand metadata survives a re-derivation.** `librarydoc::apply` —
    // reached through `migrate::work`, §4.4, or through the read-back below —
    // is the documented mechanism for setting `work.volume` and
    // `work.series_id` by hand, and `<stem>.library.json` exists precisely so
    // that hand metadata survives a re-derivation. `migrate::absorbed(…,
    // LIBRARY)` is the exact question `migrate.rs` already answers for the
    // same class of "has a hand document actually been applied here"
    // decision — reused rather than a second implementation of it. The
    // read-back below arms the marker itself, because a `.library.json` file
    // sits on disk with nothing in `migrated_document` yet to say so.
    //
    // **Content matching finds this row.** `import::scanned_inserting`'s own
    // `find_by_key` probes `content_key`, across the store, before
    // it ever falls back to the address `held_work` computed above, and
    // `content_key` is a hash over the hub edition's members — untouched by a
    // hand-set `series_id` or `volume`. So a work whose hand metadata has
    // moved its address away from what the rules currently resolve is still
    // reconciled onto the same row by its content, exactly as an ordinary
    // rescan is.
    //
    // **Hand values are kept per column — O80, migration 011.** The
    // provenance columns are `volume_hand`, `series_id_hand`, `language_hand`,
    // `kind_hand`, `series_title.hand` and `series.reading_hand`, with every
    // writer below using `COALESCE(<hand>, <what this pass derived>)`. So the
    // marker does not decide whether these columns may be written — only
    // whether the document has already been read back, which is the block
    // immediately following.
    //
    // **The document on disk, read back.** A fresh database has no marker for
    // a work it has just minted, so a correction sitting right beside the
    // archives is read here. `migrate::work`'s `Step::Apply` cannot do this
    // job (O53). This is the "real but different path" O53's own entry names.
    if !crate::migrate::absorbed(conn, work_id, crate::migrate::LIBRARY)? {
        match crate::hand::load(conn, work_id) {
            Ok(Some((path, doc))) => {
                let empty = doc.is_empty();
                match crate::librarydoc::apply(conn, work_id, &doc)
                    .map_err(|e| format!("{}: {e}", path.display()))
                {
                    // `!empty`, matching `hand::save`'s own rule: a
                    // hand-emptied document has nothing left to protect and
                    // derivation should resume. Arming the marker for it would
                    // freeze the cleared state permanently, since nothing calls
                    // `save` on this work again.
                    Ok(()) => crate::migrate::record_absorbed(
                        conn,
                        work_id,
                        crate::migrate::LIBRARY,
                        !empty,
                    )?,
                    Err(why) => {
                        unread.insert(work_id, why.clone());
                        report.unreadable_hand.push(why);
                    }
                }
            }
            Ok(None) => {}
            // **Reported, not raised.** `write_work` is called with `?` inside
            // the group loop and `derive` holds no transaction of its own, so a
            // `?` here would leave the library half-derived — works before this
            // one written, works after it untouched, and `superseded`/
            // `fold::absorb` and the proposals pass never reached — because one
            // file in someone's library would not parse. This module states the
            // opposite principle three times: *"one unmounted share or one
            // truncated download must not leave a whole library underived"*,
            // *"a scan that died because one work of thousands could not be
            // folded would be worse than a scan that folds nothing"*, and
            // `scan.rs`'s *"one unreadable file must not leave a library
            // unscanned"*. On a fresh database every work is marker-less, so
            // every document is read on that one pass — exactly when a single
            // bad file is most likely to be met.
            Err(why) => {
                unread.insert(work_id, why.clone());
                report.unreadable_hand.push(why);
            }
        }
    }
    // **No `absorbed` guard here — the provenance columns answer it per field
    // instead (O80).** Migration 011 gave each of `volume`, `series_id`,
    // `kind` and `language` a `_hand` column, so this pass can write what it
    // derived unconditionally and let `COALESCE` decide. A hand value wins;
    // everything else re-derives, every scan, as it does for a work nobody
    // has edited.
    let (between_volume, between_side, between_order, between_extra, between_end) =
        between_columns(group.between);
    conn.execute(
        // A work whose range changes is titled by what it is now (copies spec
        // §2): by its range where it gains an end or its end or first volume
        // moves, by its file where the end goes; so is a row that stops being
        // an entry or a between-volume work or an issue. An issue's neighbours
        // decide its title too. A hand title stands over the derived one, written
        // under it as [`retitled`] writes it, and the slug stays. Each `CASE`
        // reads the row as before this `UPDATE`, so only that derive retitles.
        "UPDATE work
            SET series_id  = COALESCE(series_id_hand, ?1),
                volume     = COALESCE(volume_hand, ?2),
                chapter_entry = ?6,
                entry_libraries = ?7,
                volume_end = CASE WHEN volume_hand IS NULL THEN ?3 END,
                between_volume = ?8,
                between_side = ?9,
                between_order = ?10,
                between_extra = ?11,
                between_end = ?12,
                issue_label = ?13,
                issue_title = ?14,
                issue_reading = ?15,
                title_derived = CASE WHEN (volume_hand IS NULL
                                           AND (volume_end IS NOT ?3
                                                OR (?3 IS NOT NULL AND volume IS NOT ?2)))
                                          OR (chapter_entry = 1 AND NOT ?6)
                                          OR (between_volume IS NOT NULL AND ?8 IS NULL)
                                          OR (sidecar_path IS NULL
                                              AND (?13 IS NOT NULL OR issue_label IS NOT NULL))
                                     THEN ?5 ELSE title_derived END,
                title = CASE WHEN (volume_hand IS NULL
                                   AND (volume_end IS NOT ?3
                                        OR (?3 IS NOT NULL AND volume IS NOT ?2)))
                                  OR (chapter_entry = 1 AND NOT ?6)
                                  OR (between_volume IS NOT NULL AND ?8 IS NULL)
                                  OR (sidecar_path IS NULL
                                      AND (?13 IS NOT NULL OR issue_label IS NOT NULL))
                             THEN COALESCE(title_hand, ?5) ELSE title END
          WHERE id = ?4",
        // `volume_end` is [`end_after`] in SQL.
        rusqlite::params![
            series_id,
            group.volume,
            group.through,
            work_id,
            doc.work.title,
            group.entry,
            group.entry_address,
            between_volume,
            between_side,
            between_order,
            between_extra,
            between_end,
            group.issue.as_ref().map(|issue| issue.number.as_str()),
            group.issue.as_ref().map(|issue| issue.title.as_str()),
            group.reading_place,
        ],
    )
    .map_err(|e| format!("attaching work {work_id} to `{}`: {e}", group.named()))?;
    // **The slug is minted here, and only for a row the import inserted
    // (O282).** The series and volume are final only after the read-back and
    // the `UPDATE` above. A row the import found keeps its slug whatever its
    // series or volume now say: the slug is the URL bookmarks and OPDS hold.
    if inserted {
        crate::import::mint_slug(conn, work_id)?;
    }
    write_edition_metadata(conn, work_id, group, report)?;
    write_joined_by(conn, work_id, group)?;
    write_spares(conn, work_id, group)?;
    write_chapters(conn, work_id, group)?;
    tx.commit()
        .map_err(|e| format!("committing work {work_id}: {e}"))?;
    report.works += 1;
    Ok((work_id, doc.hub, changed))
}

/// One member, one spare found by name or by bytes, or one copy this derive
/// read, as [`superseded`] reads it.
struct HeldDigest {
    /// The edition it sits on — needed to test whether this derive derived
    /// this row (see [`superseded`]'s condition 3), which `work_id` alone
    /// cannot answer: a work this derive derived can still hold an edition
    /// this pass never touched (`DeriveReport::kept_editions`).
    edition_key: String,
    /// Matched against a candidate's own path as well as its `sha256` — see
    /// [`superseded`]'s condition 2. Without it, a byte-identical file at an
    /// unrelated path anywhere in the library reads as evidence that this one
    /// moved.
    path: String,
    sha256: String,
    /// `None` fails condition 4 outright. When `Some`, it also joins the
    /// match key alongside `path` and `sha256` — see [`superseded`]'s
    /// condition 2. `scan::add_root` canonicalises and inserts with no
    /// containment check, so one absolute file can be walked under two
    /// registered roots at once, as two `scan_entry` rows with different
    /// `rel_path`s but the identical `path` and `sha256`; the rules can then
    /// resolve those two rows into two different works that share nothing but
    /// the file itself. `path`/`sha256` alone cannot tell that shape apart
    /// from a real fold, in which the candidate's member and its covering
    /// member descend from the very same `scan_entry` and so carry the same
    /// `root_id` by construction.
    root_id: Option<i64>,
}

/// Every work's members, by work id. One query rather than one per work: a
/// library of thousands is one pass here and thousands of round trips the
/// other way.
fn digests_by_work(conn: &Connection) -> Result<BTreeMap<i64, Vec<HeldDigest>>, String> {
    let mut statement = conn
        .prepare(
            "SELECT edition.work_id, edition.key, member.path, member.sha256, member.root_id
               FROM member JOIN edition ON edition.id = member.edition_id",
        )
        .map_err(|e| format!("preparing the digest read: {e}"))?;
    let rows = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, i64>(0)?,
                HeldDigest {
                    edition_key: row.get(1)?,
                    path: row.get(2)?,
                    sha256: row.get(3)?,
                    root_id: row.get(4)?,
                },
            ))
        })
        .map_err(|e| format!("reading member digests: {e}"))?;
    let mut by_work: BTreeMap<i64, Vec<HeldDigest>> = BTreeMap::new();
    for row in rows {
        let (work_id, digest) = row.map_err(|e| format!("reading a member digest: {e}"))?;
        by_work.entry(work_id).or_default().push(digest);
    }
    Ok(by_work)
}

/// Every spare found by name or by bytes, by work id, as [`digests_by_work`]
/// reads members: [`superseded`] holds one as it holds a member, so a rule
/// that files a volume where its copy is folds the old work onto the one
/// showing the copy, as any rule change does, and `fold::edition_map` maps
/// the old edition onto the one holding its file as a spare. Never a spare
/// found by content, whose work's rows stay on the old work (copies spec §4).
fn spares_by_work(conn: &Connection) -> Result<BTreeMap<i64, Vec<HeldDigest>>, String> {
    let failed = |e: rusqlite::Error| format!("reading spare digests: {e}");
    let rows: Vec<(i64, HeldDigest)> = conn
        .prepare(
            "SELECT e.work_id, e.key, s.path, s.sha256, s.root_id
               FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE s.how IN ('name', 'bytes')",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |row| {
                Ok((
                    row.get(0)?,
                    HeldDigest {
                        edition_key: row.get(1)?,
                        path: row.get(2)?,
                        sha256: row.get(3)?,
                        root_id: row.get(4)?,
                    },
                ))
            })?
            .collect()
        })
        .map_err(failed)?;
    let mut by_work: BTreeMap<i64, Vec<HeldDigest>> = BTreeMap::new();
    for (work_id, digest) in rows {
        by_work.entry(work_id).or_default().push(digest);
    }
    Ok(by_work)
}

/// Works whose every member is now held at the same `(root_id, path, sha256)`
/// by a work this derive derived, on an edition it derived, as a member, a
/// spare found by name or bytes or a copy it read, paired with that work.
/// Detection only ([`DeriveReport::emptied_works`]): moves and deletes nothing.
///
/// **The five conditions, and why each is needed.** A work qualifies when:
///
/// 1. this derive did not derive it;
/// 2. it holds at least one member, and *every* member's
///    `(root_id, path, sha256)` is also held by some one work this derive
///    *did* derive;
/// 3. that covering row sits on an edition of that work whose key is in
///    `written_editions`, not merely on the work;
/// 4. every one of its members carries a non-NULL `root_id`;
/// 5. across every one of its members, the intersection of the sets of
///    written works holding that member's key resolves to exactly one
///    work — the target.
///
/// **(2) matches on `path`, not `sha256` alone.** A live work can drop
/// material from `held` through at least three ordinary routes with nothing
/// wrong having happened — `scan::forget_unseen` deleting `scan_entry` rows
/// out from under a `member.root_id` that survives an unreadable subtree, a
/// rule edit that suppresses entries (`Produces::Deferred`, see
/// [`DeriveReport::suppressed`]), or a re-hash that fails and leaves the entry
/// dropped while the member keeps its old digest. A byte-identical file
/// sitting at an unrelated path anywhere else in the library would, on
/// `sha256` alone, read as proof that one of those routes was actually a fold.
/// It is not: the fold this function exists to detect never moves a file on
/// disk, it only reclassifies which work and edition an unchanged path belongs
/// to. So the superseded work's member and the covering member on the target
/// must name the identical path, exactly as O73's own reproduction does, or
/// there is no evidence of a fold at all.
///
/// **(2) also requires the covering member's `root_id` to equal the
/// candidate's own.** `scan::add_root` canonicalises and inserts with no
/// containment check, and `scan_entry` is unique on `(root_id, rel_path)`, so
/// registering `/srv/manga` and then `/srv/manga/Extras` walks everything
/// under `Extras` twice, as two rows with different `rel_path`s but identical
/// absolute `path` and `sha256`. A store from before copies can hold them as
/// two works, and either leaving `held` by a route above looks like a fold
/// over material that never moved, both roots present so condition 4 excludes
/// neither. O73's own reproduction has both members descend from one
/// `scan_entry`, so their ids are equal by construction ([`write_roots`] gives
/// the covering one an id). A copy this derive read under the second root
/// carries that root's id, so it covers such a work on purpose: one file is
/// one member however many roots walk it (overlapping-libraries spec §1).
///
/// **(3) requires the covering row to sit on an edition this derive
/// derived, not merely on a work it derived.** Such a work can still
/// be holding an edition this pass never touched —
/// [`DeriveReport::kept_editions`]'s own doc names exactly this shape, a work
/// "naming files the rules no longer place there". Treating such a stale row
/// as evidence would let a work be judged superseded on the strength of a
/// fact this derive did not establish.
///
/// **(4) is what keeps an imported work safe.** `006_member_root.sql` states
/// that NULL means "under no root", "which is exactly true of an imported
/// work" — so a hand-imported `taiyaku.json` naming the same archive is never
/// superseded by a scan. A member of a removed root that `scan::take_root`
/// found no copy of elsewhere reads NULL too (`ON DELETE SET NULL`), and its
/// work is likewise left alone: the safe direction of an ambiguity this
/// function must not resolve on its own.
///
/// **(2) is deliberately "every member", never "any".** A work half of whose
/// material moved is not emptied, and treating it as superseded would later
/// delete material nothing else holds.
///
/// **(5) chooses the target by intersecting, not by a first-write-wins
/// map.** For each member, the set of written works holding its exact
/// `(root_id, path, sha256)` as counted evidence is computed; a candidate is
/// covered only when the intersection of those sets, taken across every one
/// of its members, has exactly one work in it — that work is the target. A
/// map from digest to a single "owner" work is stricter than this and misses
/// a real target: with `written = {1, 5}`, work 1 holding `[A]`, work 5
/// holding `[A, B]`, and a candidate holding `[A, B]`, such a map assigns
/// `A → 1` and `B → 5` and refuses the candidate outright, even though work
/// 5 alone covers both of its members — the intersection `{1, 5} ∩ {5} =
/// {5}` finds it. Where the intersection holds more than one work, this
/// leaves the candidate standing rather than guessing which one is "the"
/// target.
///
/// # Errors
///
/// Returns an error if SQLite fails.
fn superseded(
    conn: &Connection,
    written: &BTreeSet<i64>,
    written_editions: &BTreeSet<(i64, String)>,
    copied: &BTreeMap<i64, Vec<HeldDigest>>,
) -> Result<Vec<(i64, i64)>, String> {
    if written.is_empty() {
        return Ok(Vec::new());
    }
    let held = digests_by_work(conn)?;
    let spared = spares_by_work(conn)?;

    // Borrowed once rather than cloning `edition_key` per member below: a
    // work id's written edition keys as `&str`, borrowed straight out of
    // `written_editions` instead of allocating a fresh `String` at every
    // membership test.
    //
    // Named `wrote_editions`, not `kept_editions`: that name is already taken
    // by [`DeriveReport::kept_editions`] and [`kept_editions`] (the
    // function), both of which mean editions this derive did *not* derive and
    // left standing. This map is the opposite — editions this derive *did*
    // derive — and a local shadowing that name would make the guard below
    // read backwards to anyone carrying the module's own vocabulary.
    let mut wrote_editions: BTreeMap<i64, BTreeSet<&str>> = BTreeMap::new();
    for (work_id, key) in written_editions {
        wrote_editions
            .entry(*work_id)
            .or_default()
            .insert(key.as_str());
    }

    // Every `(root_id, path, sha256)` held on an edition this derive derived,
    // mapped to the *set* of works in `written` that hold it — not to a
    // single "owner", which would be too strict (see this function's own
    // doc). A stale edition on a work in `written` (`DeriveReport::kept_editions`)
    // contributes nothing here, by construction: only rows whose `(work_id,
    // edition_key)` is in `written_editions` are counted as evidence at all.
    // `root_id` joins the key alongside `path` and `sha256` — see condition
    // 2's own doc above for why matching on the file alone is not enough.
    let mut digest_holders: BTreeMap<(i64, &str, &str), BTreeSet<i64>> = BTreeMap::new();
    for &work_id in written {
        let Some(editions) = wrote_editions.get(&work_id) else {
            continue;
        };
        // A copy this derive read is the file at that path, filed under a
        // member of its bytes on this work: a store from before copies holds
        // it as a work of its own, which a derive from scratch never makes
        // (copies spec §1), so that work folds here as one whose file became
        // a spare does.
        let evidence = held
            .get(&work_id)
            .into_iter()
            .chain(spared.get(&work_id))
            .chain(copied.get(&work_id))
            .flatten();
        for member in evidence {
            if !editions.contains(member.edition_key.as_str()) {
                continue;
            }
            // `write_roots` guarantees a written member carries one; if it
            // somehow did not, it could never equal a candidate's own
            // (condition 4 already refuses any candidate with a NULL), so it
            // would never be selected as evidence regardless.
            let Some(root_id) = member.root_id else {
                continue;
            };
            digest_holders
                .entry((root_id, member.path.as_str(), member.sha256.as_str()))
                .or_default()
                .insert(work_id);
        }
    }

    let mut found = Vec::new();
    for (&work_id, members) in &held {
        // `members.is_empty()` cannot occur: `held` is built from an inner
        // `JOIN`, so a work with zero members never produces a row and so
        // never becomes a key in this map at all. Kept as a guard anyway,
        // named here so a later reader does not have to rediscover that.
        if written.contains(&work_id)
            || members.is_empty()
            || members.iter().any(|m| m.root_id.is_none())
        {
            continue;
        }
        let mut candidates: Option<BTreeSet<i64>> = None;
        for member in members {
            // `.is_none()` was excluded for every member of this work above.
            let root_id = member
                .root_id
                .expect("checked above: every member here carries a root_id");
            let key = (root_id, member.path.as_str(), member.sha256.as_str());
            // Intersected in place against a borrowed holder set rather than
            // cloning one per member: only the first member that finds a
            // match needs to allocate an owned set at all.
            match &mut candidates {
                None => candidates = Some(digest_holders.get(&key).cloned().unwrap_or_default()),
                Some(current) => match digest_holders.get(&key) {
                    Some(holders) => current.retain(|w| holders.contains(w)),
                    None => current.clear(),
                },
            }
            if candidates.as_ref().is_some_and(BTreeSet::is_empty) {
                break;
            }
        }
        if let Some(target) = candidates.filter(|c| c.len() == 1) {
            let target = *target.iter().next().expect("len() == 1 checked above");
            found.push((work_id, target));
        }
    }
    // Ascending by superseded work id, and stated rather than left to
    // `BTreeMap` iteration order: `derive_with` iterates this list to delete,
    // and that order must not depend on an incidental property of `held`.
    found.sort_unstable();
    Ok(found)
}

/// What this derive filed as a spare, by path with the work and key it is
/// filed under, and wrote as a member of an edition, by digest and by path (a
/// copy's paths too), each path with the work and key it shows under, each
/// path of a copy it showed as an edition of its own beside its set's best, or
/// in one edition with the chosen copy, and each path a content move brought
/// with the key it left, which [`retire`] reads an edition left standing
/// against; and each copy it read under another directory, by work, which
/// [`superseded`] holds as it holds a member.
#[derive(Default)]
struct Wrote {
    spare_paths: HashMap<String, (i64, String)>,
    members: HashSet<String>,
    member_paths: HashMap<String, (i64, String)>,
    copy_paths: HashSet<String>,
    beside_paths: HashSet<String>,
    /// Each path of a spare behind another copy ([`copy_sets::Spare::behind`]).
    behind: HashSet<String>,
    /// The directories each edition's files, shown or spares, are read in.
    roots: HashMap<(i64, String), BTreeSet<i64>>,
    moved: HashMap<String, String>,
    /// Each edition the store held before the writes, by work and key, which
    /// tells [`retire`] a copy that goes back into one from a chapter given a
    /// new number.
    stood: BTreeSet<(i64, String)>,
    /// Each chapter's set of copies by number ([`placement::Placement`]).
    by_number: HashMap<String, usize>,
    copies: BTreeMap<i64, Vec<HeldDigest>>,
    /// The bytes of each file, shown or a spare, in a book that is no issue, with its
    /// work.
    no_issues: HashMap<String, i64>,
    /// Each work with no volume by the rule for issues.
    issues: BTreeSet<i64>,
    /// The path of each file in a group with no volume by the rule for issues, with
    /// its work, and its bytes.
    issue_paths: HashMap<String, i64>,
    issue_files: HashMap<String, i64>,
}

impl Wrote {
    /// The edition this derive filed `path` in, shown or as a spare.
    fn filed(&self, path: &str) -> Option<&(i64, String)> {
        self.member_paths
            .get(path)
            .or_else(|| self.spare_paths.get(path))
    }

    fn add(&mut self, work_id: i64, group: &Group) {
        for (key, candidate) in group
            .editions
            .iter()
            .flat_map(|(key, candidates)| candidates.iter().map(move |c| (key, c)))
        {
            self.members.insert(candidate.sha256.clone());
            let spares = candidate.spares.iter().map(|spare| &spare.candidate);
            if group.no_volume {
                self.issues.insert(work_id);
                let paths = candidate.paths().cloned();
                self.issue_paths.extend(paths.map(|path| (path, work_id)));
                self.issue_files.insert(candidate.sha256.clone(), work_id);
            }
            if group.issue.is_none() {
                let files = spares.clone().chain([candidate]);
                self.no_issues
                    .extend(files.map(|file| (file.sha256.clone(), work_id)));
            }
            self.roots
                .entry((work_id, key.clone()))
                .or_default()
                .extend(spares.chain([candidate]).map(|file| file.root_id));
            self.member_paths.extend(
                candidate
                    .paths()
                    .map(|path| (path.clone(), (work_id, key.clone()))),
            );
            if group.copy_of.contains_key(key) {
                self.copy_paths.extend(candidate.paths().cloned());
            }
            if candidate.beside {
                self.beside_paths.extend(candidate.paths().cloned());
            }
            for spare in &candidate.spares {
                self.spare_paths.extend(
                    spare
                        .candidate
                        .paths()
                        .map(|path| (path.clone(), (work_id, key.clone()))),
                );
                if spare.behind {
                    self.behind.extend(spare.candidate.paths().cloned());
                }
            }
            // A copy under a paused directory is its held reading, which this
            // derive did not read.
            for copy in candidate.copies.iter().filter(|copy| !copy.frozen) {
                self.copies.entry(work_id).or_default().push(HeldDigest {
                    edition_key: key.clone(),
                    path: copy.path.clone(),
                    sha256: candidate.sha256.clone(),
                    root_id: Some(copy.root_id),
                });
            }
        }
    }
}

/// What [`retire`] deleted.
#[derive(Default)]
struct Retired {
    /// The keys of the editions it deleted, by work.
    keys: BTreeMap<i64, Vec<String>>,
    /// The work and key of each whose readers' rows it had follow their pages.
    followed_off: Vec<(i64, String)>,
}

/// Delete each edition this derive did not write that, standing, would serve
/// a spare or show a file twice, and answer each work's retired keys: one
/// holding a file it filed as a spare, a `<key>-N` renumbered within its set
/// (copies spec §5), one a content move left on the mover's work, a chapter
/// edition written elsewhere, one of a work no group wrote whose files other
/// works hold, or one whose files it wrote under other keys of their work
/// (O709). Off the first and last, readers' rows follow their pages. One with a
/// file it cannot account for stands ([`DeriveReport::unretired_editions`]).
#[expect(clippy::too_many_arguments)]
fn retire(
    conn: &Connection,
    written_editions: &BTreeSet<(i64, String)>,
    wrote: &Wrote,
    hubs: &BTreeMap<i64, String>,
    to_empty: &issues::Emptied,
    spares_held: &HashMap<i64, Vec<(String, String)>>,
    documents: Documents,
    report: &mut DeriveReport,
) -> Result<Retired, String> {
    type Row = (
        i64,
        i64,
        String,
        String,
        bool,
        String,
        String,
        Option<i64>,
        bool,
    );
    type Held = (i64, bool, bool, bool, Vec<(String, String, Option<i64>)>);
    let mut retired = Retired::default();
    let mut carried = Carried::default();
    if !may_retire(conn, written_editions)? {
        return Ok(retired);
    }
    let failed = |e: rusqlite::Error| format!("reading which editions hold spares: {e}");
    let rows: Vec<Row> = conn
        .prepare(
            "SELECT e.id, e.work_id, e.key, w.hub, e.copy_of IS NOT NULL,
                    m.sha256, m.path, m.root_id, m.copy_chapter IS 1
               FROM edition e JOIN work w ON w.id = e.work_id
               JOIN member m ON m.edition_id = e.id
              ORDER BY e.work_id, e.key, m.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                    r.get(7)?,
                    r.get(8)?,
                ))
            })?
            .collect()
        })
        .map_err(failed)?;
    // Each edition this derive did not write, by `(work, key)`: its id,
    // whether it is its work's hub, whether it was stored as a copy shown as
    // an edition of its own, whether its every member is a chapter, and its
    // members' paths, digests and directories.
    let mut editions: BTreeMap<(i64, String), Held> = BTreeMap::new();
    // Each edition it did write, by work, but for a copy shown as an edition
    // of its own, which takes a row here only with the files of the row's key;
    // [`strays::send_home`] takes a row to one that shows its file.
    let mut standing: BTreeMap<i64, BTreeSet<(i64, String)>> = BTreeMap::new();
    for (id, work, key, hub, is_copy, sha256, path, root_id, is_chapter) in rows {
        if written_editions.contains(&(work, key.clone())) {
            if !is_copy {
                standing.entry(work).or_default().insert((work, key));
            }
            continue;
        }
        let is_hub = hub == key;
        let (_, _, _, chapters, members) = editions
            .entry((work, key))
            .or_insert_with(|| (id, is_hub, is_copy, true, Vec::new()));
        *chapters &= is_chapter;
        members.push((sha256, path, root_id));
    }
    // Each work no group wrote whose every file still scanned this derive
    // wrote as a member of other works, two or more, so `superseded` named
    // none to fold it into and each file would stand on two works, as no
    // derive from scratch leaves one. All its editions go, so its hub names
    // none beside one that stands; it stands with no edition, and with the
    // readers' rows that could not follow.
    let mut scanned = Scanned::new(conn)?;
    let mut held_elsewhere: BTreeMap<i64, Option<BTreeSet<i64>>> = BTreeMap::new();
    for ((work, _), (_, _, _, _, members)) in &editions {
        if hubs.contains_key(work) {
            continue;
        }
        let on = held_elsewhere
            .entry(*work)
            .or_insert_with(|| Some(BTreeSet::new()));
        for (_, path, root_id) in members {
            match (on.as_mut(), wrote.member_paths.get(path), root_id) {
                (Some(works), Some((at, _)), Some(_)) => {
                    works.insert(*at);
                }
                // A file gone from the scan is accounted, as the retirement
                // below counts it. A paused directory keeps its files scanned,
                // so one it holds keeps every edition standing.
                (Some(_), None, Some(root_id)) if scanned.gone(*root_id, path)? => {}
                _ => *on = None,
            }
        }
    }
    let scattered: BTreeSet<i64> = held_elsewhere
        .into_iter()
        .filter(|(_, on)| on.as_ref().is_some_and(|works| works.len() >= 2))
        .map(|(work, _)| work)
        .collect();
    for ((work, key), (id, is_hub, is_copy, chapters, members)) in editions {
        // By path: an edition serves a spare only by holding its file, and
        // one holding a file this derive shows, a spare's bytes or not, stands
        // as it would with no copy. A copy shown as an edition of its own
        // beside its set's best counts as the spare the switch off makes it,
        // so whether the switch or what made the copy came first does not
        // decide if its file stands on two works. A file under no directory
        // is outside what a scan derives, as an imported work's are.
        let spare = |(_, path, root_id): &(String, String, Option<i64>)| {
            root_id.is_some()
                && (wrote.copy_paths.contains(path)
                    || (wrote.spare_paths.contains_key(path)
                        && !wrote.member_paths.contains_key(path)))
        };
        // A copy keeps its key while it stays apart, and a gone copy's key
        // stays held ([`copy_sets::pick`]): only a file shown again under its
        // set's key or another of its copies' retires one.
        let in_its_set = |(at, shown): &(i64, String)| {
            *at == work
                && copy_set_of(&key)
                    .is_some_and(|set| shown == set || copy_set_of(shown) == Some(set))
        };
        let renumbered = members.iter().any(|(_, path, root_id)| {
            root_id.is_some() && wrote.member_paths.get(path).is_some_and(in_its_set)
        });
        // The edition a content move left on the mover's work, each of its
        // files now on another work's set (copies spec §4).
        let left = members.iter().all(|(_, path, root_id)| {
            root_id.is_some()
                && wrote.moved.get(path) == Some(&key)
                && wrote.filed(path).is_some_and(|(at, _)| *at != work)
        });
        // A chapter edition each of whose files this derive wrote as a member
        // of another work under its key, which on this work it would have
        // written: standing, it would show those chapters on two works, and
        // gone, its readers' rows follow them on this derive, below or in
        // [`reading::follow_chapters`]. A volume's stands (O243's ruling).
        // A file filed as a spare needs no reading here: `spare` above already
        // sends its edition to be retired.
        let chapters_left = chapters
            && members.iter().all(|(_, path, root_id)| {
                root_id.is_some()
                    && wrote
                        .member_paths
                        .get(path)
                        .is_some_and(|(_, shown)| *shown == key)
            });
        // A copy stands as an edition of its own only beside its set's best.
        // Once this derive wrote each of its files as a member elsewhere, as a
        // rule taking the copy out of its set does, it goes, as the spare it
        // is with the switch off goes; standing, it would leave its file on
        // two works or not by the order of the rule and the switch.
        let set_left = is_copy
            && members.iter().all(|(_, path, root_id)| {
                root_id.is_some() && wrote.member_paths.contains_key(path)
            });
        let spared = members.iter().any(spare);
        let another_case = renumbered
            || left
            || chapters_left
            || set_left
            || scattered.contains(&work)
            // The fold found one work holding every file, but this one must
            // stand to hold what the fold would have lost.
            || to_empty.works.contains_key(&work)
            || to_empty.editions.contains_key(&id)
            || spared;
        // One key change can part an entry's chapters between the entry and
        // the volumes they joined, so a chapter edition's files count on any
        // work; a volume's count on its own alone (O243's ruling). Only on a
        // work this derive wrote, which holds another edition, or one losing
        // them all as scattered: an entry whose fold was refused would be left
        // with none.
        let on_any_work = chapters && (hubs.contains_key(&work) || scattered.contains(&work));
        // The editions this derive wrote its files in, as a rule, a
        // directory's key or an accepted proposal rekeys them. It goes where
        // one file at least was written so and each other was or is gone from
        // the scan: with every file gone, nothing says its key changed. A file
        // on a work that does not count, placed nowhere or under no directory
        // keeps it.
        let mut onto: BTreeSet<&(i64, String)> = BTreeSet::new();
        let mut rekeyed = true;
        for (_, path, root_id) in &members {
            match (wrote.member_paths.get(path), root_id) {
                (Some(target), Some(_)) if target.0 == work || on_any_work => {
                    onto.insert(target);
                }
                (None, Some(root_id)) if scanned.gone(*root_id, path)? => {}
                _ => {
                    rekeyed = false;
                    break;
                }
            }
        }
        // Asked last, so only of an edition the rest would retire. The files
        // of a hub that parted no longer hold the blocks its work's pins count
        // under any one key; those of one whose new key holds another file too
        // do not once the key is taken back, as the hub stays on that file.
        let rekeyed = rekeyed && !onto.is_empty();
        let parted_hub = rekeyed
            && is_hub
            && match onto.first() {
                Some(taker) if onto.len() == 1 => holds_another_file(conn, taker, id)?,
                _ => true,
            };
        let rekeyed = rekeyed && !holds_hand_work(conn, work, Some((id, &key)), parted_hub)?;
        if let Some(why) = to_empty.standing.get(&id) {
            report.unmoved_editions += 1;
            report.unfoldable.push(why.clone());
            continue;
        }
        if !another_case && !rekeyed {
            continue;
        }
        let mut accounted = true;
        for member in &members {
            let (sha256, path, root_id) = member;
            let Some(root_id) = root_id else {
                accounted = false;
                break;
            };
            if !(spare(member)
                || wrote.members.contains(sha256)
                || wrote.member_paths.contains_key(path)
                || scanned.gone(*root_id, path)?)
            {
                accounted = false;
                break;
            }
        }
        if !accounted {
            report.unretired_editions += 1;
            continue;
        }
        // As the switch goes off, a copy set apart goes back into an edition
        // that stood, under or beside the copy its set shows, and its rows wait
        // on its key, which comes back with the switch (§5). One shown in that
        // copy's place has none to wait for, nor has a volume's only chapter
        // numbered anew as others arrive: its edition is one the writes added.
        let put_back = is_copy
            && members.iter().all(|(_, path, _)| {
                wrote
                    .filed(path)
                    .is_some_and(|into| in_its_set(into) && wrote.stood.contains(into))
                    && (wrote.beside_paths.contains(path) || !wrote.member_paths.contains_key(path))
            });
        // A spare main would show counts as shown below: a chapter that is one by
        // its pages alone, with no copy pair to a copy ahead of it. A volume's
        // chapters go where they go without it, so none of its spares is asked.
        let had = spares_held.get(&id).filter(|_| chapters);
        let had = had.map_or(&[][..], Vec::as_slice);
        let by_pages = had.iter().enumerate().filter(|&(at, (_, sha256))| {
            let shown = members.iter().map(|(sha256, _, _)| sha256);
            let mut ahead = shown.chain(had[..at].iter().map(|(_, sha256)| sha256));
            let set = wrote.by_number.get(sha256);
            set.is_none() || ahead.all(|of| wrote.by_number.get(of) != set)
        });
        // A file it showed is behind another copy, in an edition that stood or
        // holds another directory's files too. Its rows wait, all or none: once
        // the old key is back that edition stands, and no retirement carries rows
        // off it (O968). [`strays::send_home`] then takes each whose file is shown.
        // One the key change alone made goes with the key. A copy set apart that
        // goes back into its set is `put_back`'s to judge.
        let behind_another = members
            .iter()
            .map(|(_, path, _)| path)
            .chain(by_pages.map(|(_, (path, _))| path))
            .filter(|path| wrote.behind.contains(*path))
            .filter_map(|path| wrote.filed(path))
            .any(|into| {
                wrote.roots[into].len() > 1 || (wrote.stood.contains(into) && !in_its_set(into))
            });
        let follows = !put_back && !behind_another && (rekeyed || spared);
        // Where the readers' rows follow their pages, off an edition whose
        // files took another key or one of whose files became a spare: each
        // edition holding one of its files, shown or a spare, but not a
        // volume's on another work, whose rows stay with the mover's (§4). A
        // chapter that was its spare can now be shown on a work none of its
        // members is on, as an extra is once its pair with the volume goes.
        let onto: BTreeSet<&(i64, String)> = members
            .iter()
            .filter(|(_, _, root_id)| root_id.is_some())
            .map(|(_, path, _)| path)
            .chain(had.iter().map(|(path, _)| path))
            .filter(|_| follows)
            .filter_map(|path| wrote.filed(path))
            .filter(|(at, _)| *at == work || chapters)
            .collect();
        // A scan never writes `work.hub`, so a retired hub would leave its
        // work naming an edition it does not hold: it takes the hub this
        // derive hashed its `content_key` over, and its hand document follows,
        // as `joins::move_left_behind` moves one for a hub that moved.
        let given = hubs.get(&work).filter(|_| is_hub);
        let kept_aside = to_empty.works.get(&work) == Some(&true)
            || to_empty.editions.get(&id).is_some_and(|(_, kept)| *kept);
        let tx = crate::Nested::open(conn, "derive_retire")
            .map_err(|e| format!("starting to retire edition `{key}` of work {work}: {e}"))?;
        // Before the delete, while the hub edition that addresses the document
        // still stands.
        let held_at = match (given, documents) {
            (Some(_), Documents::Reconcile) => crate::hand::path_for(&tx, work)?,
            _ => None,
        };
        // What a person set on the edition (flags, credits) and its spare rows
        // go with it, counted as a fold counts what its delete takes; its
        // spread flags too, which no fold carries from here. One retired only
        // for its key holds nothing a person set, and the edition its files
        // went to has its own spreads. An issue's are kept with its work.
        if kept_aside {
            issues::put_away(&tx, work, id)?;
        } else if another_case {
            let spreads: i64 = tx
                .query_row(
                    "SELECT count(*) FROM page_flag WHERE edition_id = ?1 AND kind = 'spread'",
                    [id],
                    |r| r.get(0),
                )
                .map_err(|e| format!("counting the spread flags of `{key}` of work {work}: {e}"))?;
            report.discarded_rows += crate::fold::discarded(&tx, work, Some(&key))?
                + usize::try_from(spreads).unwrap_or(usize::MAX);
        }
        tx.execute("DELETE FROM edition WHERE id = ?1", [id])
            .map_err(|e| format!("retiring edition `{key}` of work {work}: {e}"))?;
        // The rows left wait on the work and key. In the delete's transaction:
        // a later derive looks at a volume's rows on a key its work no longer
        // holds only to send home one whose file is shown.
        if !onto.is_empty() {
            let as_onto = |(work_id, key): &(i64, String)| Onto {
                work_id: *work_id,
                key: key.clone(),
            };
            let beside: Vec<Onto> = standing
                .get(&work)
                .into_iter()
                .flatten()
                .filter(|edition| !onto.contains(edition))
                .map(as_onto)
                .collect();
            let onto: Vec<Onto> = onto.into_iter().map(as_onto).collect();
            let followed = follow_rekeyed(&tx, (work, &key), &onto, &beside, &mut carried)?;
            report.moved_positions += followed.positions;
            report.moved_notes += followed.notes;
            retired.followed_off.push((work, key.clone()));
        } else if behind_another {
            retired.followed_off.push((work, key.clone()));
        }
        if let Some(given) = given {
            tx.execute(
                "UPDATE work SET hub = ?2 WHERE id = ?1",
                rusqlite::params![work, given],
            )
            .map_err(|e| format!("giving work {work} a hub it holds: {e}"))?;
        }
        tx.commit().map_err(|e| {
            format!("committing the retirement of edition `{key}` of work {work}: {e}")
        })?;
        // After the commit, as `write_work` renames after a rekey, so a
        // rollback never strands the document.
        if let Some(old) = held_at {
            crate::hand::rename_from(conn, work, &old)?;
        }
        report.retired_editions += 1;
        // Counted kept by the write of a work this derive wrote, and no
        // longer standing.
        if hubs.contains_key(&work) {
            report.kept_editions = report.kept_editions.saturating_sub(1);
        }
        retired.keys.entry(work).or_default().push(key);
    }
    report.moved_positions -= carried.returned;
    Ok(retired)
}

/// Count in `report` the rows left on each work's keys of `followed_off`
/// ([`Retired::followed_off`]). Once every edition went, as retiring one can put a
/// place back on the key of another, and after [`reading::follow_runs`], which can
/// carry a row off one. [`reading::follow_chapters`] weighs those `chapters_read`
/// holds again, and counts them itself.
///
/// # Errors
///
/// As [`rows_weighed`].
fn count_waiting(
    conn: &Connection,
    followed_off: &[(i64, String)],
    chapters_read: &reading::Before,
    report: &mut DeriveReport,
) -> Result<(), String> {
    for (work, key) in followed_off {
        let again = chapters_read.weighs(conn, (*work, key))?;
        report.waiting_rows += rows_weighed(conn, (*work, key), None)? - again;
    }
    Ok(())
}

/// The path and digest of each spare an edition holds, by its id. Read before
/// [`clear_unwritten_spares`], for [`retire`], which runs after it.
fn spares_held(conn: &Connection) -> Result<HashMap<i64, Vec<(String, String)>>, String> {
    let mut held: HashMap<i64, Vec<(String, String)>> = HashMap::new();
    let failed = |e: rusqlite::Error| format!("reading each edition's spares: {e}");
    let mut stmt = conn
        .prepare("SELECT edition_id, path, sha256 FROM spare ORDER BY edition_id, ordinal")
        .map_err(failed)?;
    let rows = stmt
        .query_map([], |r| Ok((r.get(0)?, (r.get(1)?, r.get(2)?))))
        .map_err(failed)?;
    for row in rows {
        let (edition, spare) = row.map_err(failed)?;
        held.entry(edition).or_default().push(spare);
    }
    Ok(held)
}

/// Delete the spare rows of each edition this derive did not write on a work
/// it wrote, with the reason it showed its copy over them: an edition the
/// import keeps because the scan no longer names it, as a key the switch, a
/// pick or a rule took away leaves, holds what an earlier derive filed as its
/// spares, which may now be shown elsewhere or gone. Not under a paused
/// directory, whose files this derive does not read (O320), nor on a work it
/// did not write, which a fold places by its own spares.
fn clear_unwritten_spares(
    conn: &Connection,
    written: &BTreeSet<i64>,
    written_editions: &BTreeSet<(i64, String)>,
    frozen: &HashSet<i64>,
) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("clearing spares no derive wrote: {e}");
    let rows: Vec<(i64, i64, String, Option<i64>)> = conn
        .prepare(
            "SELECT e.id, e.work_id, e.key, s.root_id
               FROM spare s JOIN edition e ON e.id = s.edition_id
             UNION ALL
             SELECT e.id, e.work_id, e.key, m.root_id
               FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE EXISTS (SELECT 1 FROM spare s WHERE s.edition_id = e.id)",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                .collect()
        })
        .map_err(failed)?;
    let mut paused: BTreeMap<i64, bool> = BTreeMap::new();
    for (edition, work, key, root_id) in rows {
        if !written.contains(&work) || written_editions.contains(&(work, key)) {
            continue;
        }
        *paused.entry(edition).or_insert(false) |= root_id.is_some_and(|id| frozen.contains(&id));
    }
    for (edition, paused) in paused {
        if !paused {
            conn.execute("DELETE FROM spare WHERE edition_id = ?1", [edition])
                .map_err(failed)?;
            conn.execute(
                "UPDATE edition SET shown_by = NULL WHERE id = ?1",
                [edition],
            )
            .map_err(failed)?;
        }
    }
    Ok(())
}

/// Delete each spare row of a work no group wrote whose file is gone from the
/// scan, or this derive wrote as a member or a spare: such a work keeps the
/// rows of the derive that last wrote it, and standing they would list a file
/// the work does not hold, or one path as a member and a spare at once. An
/// edition left with no spare shows no copy over another. Not under a paused
/// directory (O320); a spare whose directory went (`root_id` NULL) only where
/// this derive wrote its path, as no scan can say it is gone.
fn clear_stale_spares(
    conn: &Connection,
    written: &BTreeSet<i64>,
    wrote: &Wrote,
    frozen: &HashSet<i64>,
) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("clearing the spares of works no group wrote: {e}");
    let rows: Vec<(i64, i64, i64, Option<i64>, String)> = conn
        .prepare(
            "SELECT s.id, s.edition_id, e.work_id, s.root_id, s.path
               FROM spare s JOIN edition e ON e.id = s.edition_id",
        )
        .and_then(|mut stmt| {
            stmt.query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })?
            .collect()
        })
        .map_err(failed)?;
    let mut scanned = Scanned::new(conn)?;
    let mut cleared: BTreeSet<i64> = BTreeSet::new();
    for (id, edition, work, root_id, path) in rows {
        if written.contains(&work) || root_id.is_some_and(|root| frozen.contains(&root)) {
            continue;
        }
        let stale = wrote.member_paths.contains_key(&path)
            || wrote.spare_paths.contains_key(&path)
            || match root_id {
                Some(root) => scanned.gone(root, &path)?,
                None => false,
            };
        if stale {
            conn.execute("DELETE FROM spare WHERE id = ?1", [id])
                .map_err(failed)?;
            cleared.insert(edition);
        }
    }
    for edition in cleared {
        conn.execute(
            "UPDATE edition SET shown_by = NULL
              WHERE id = ?1 AND shown_by IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM spare WHERE edition_id = ?1)",
            [edition],
        )
        .map_err(failed)?;
    }
    Ok(())
}

/// Whether [`retire`] has an edition to look for: the store holds one this
/// derive did not write. Asked first, so a library whose every edition was
/// written reads no member row.
fn may_retire(
    conn: &Connection,
    written_editions: &BTreeSet<(i64, String)>,
) -> Result<bool, String> {
    Ok(!stored_editions(conn)?.is_subset(written_editions))
}

/// Each edition the store holds, by work and key.
fn stored_editions(conn: &Connection) -> Result<BTreeSet<(i64, String)>, String> {
    conn.prepare("SELECT work_id, key FROM edition")
        .and_then(|mut stmt| {
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect()
        })
        .map_err(|e| format!("reading which editions the store holds: {e}"))
}

/// Whether edition `e` holds what a person set on it: SQL, for [`holds_hand_work`] and
/// for an issue's edition put away, so the two cannot differ on what is one's.
const HAND_ON_EDITION: &str = "(e.label_hand IS NOT NULL
      OR e.language_hand IS NOT NULL
      OR e.kind_hand IS NOT NULL
      OR e.custom_cover_sha256 IS NOT NULL
      OR EXISTS (SELECT 1 FROM credit WHERE edition_id = e.id)
      OR EXISTS (SELECT 1 FROM page_flag WHERE edition_id = e.id AND kind = 'credit')
      OR EXISTS (SELECT 1 FROM member
                  WHERE edition_id = e.id AND chapter_declared IS NOT NULL
                    AND chapter_source IS NOT 'filename'))";

/// Whether `edition` of work `work`, its id and key, or any where `None`, holds what
/// no derive could bring back: anything a person set on it, or credit pages, a
/// labelled page or a book pin under its key. So does one whose work has a
/// `taiyaku.json`, which would bring the edition back on its next import, and a
/// `parted_hub`, a hub whose files went to several keys or to one that
/// [`holds_another_file`], while any edition of its work is pinned, since a pin names
/// the other edition and counts the hub's blocks. [`retire`] leaves it standing after
/// a key change.
fn holds_hand_work(
    conn: &Connection,
    work: i64,
    edition: Option<(i64, &str)>,
    parted_hub: bool,
) -> Result<bool, String> {
    let set = conn
        .query_row(
            &format!(
                "SELECT EXISTS (SELECT 1 FROM edition e
                                 WHERE e.work_id = ?2 AND (?1 IS NULL OR e.id = ?1)
                                   AND {HAND_ON_EDITION})"
            ),
            rusqlite::params![edition.map(|(id, _)| id), work],
            |r| r.get(0),
        )
        .map_err(|e| format!("reading whether a person set anything on work {work}: {e}"))?;
    Ok(set || tied_to_its_key(conn, work, edition.map(|(_, key)| key), parted_hub)?)
}

/// Whether edition `key` of work `work`, or any where `None`, holds what names it by its
/// work and key, so that no other edition can have it: [`holds_hand_work`]'s answer but
/// for [`HAND_ON_EDITION`].
fn tied_to_its_key(
    conn: &Connection,
    work: i64,
    key: Option<&str>,
    parted_hub: bool,
) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM work WHERE id = ?1 AND sidecar_path IS NOT NULL)
             OR EXISTS (SELECT 1 FROM truth_page
                         WHERE work_id = ?1 AND (?2 IS NULL OR edition = ?2))
             OR EXISTS (SELECT 1 FROM book_pin
                         WHERE work_id = ?1 AND (?2 IS NULL OR edition = ?2 OR ?3))
             OR EXISTS (SELECT 1 FROM alignment a
                         WHERE a.work_id = ?1 AND (?2 IS NULL OR ?2 IN (a.from_key, a.to_key))
                           AND (a.by IS NOT 'solver'
                                OR EXISTS (SELECT 1 FROM run r
                                            WHERE r.alignment_id = a.id AND r.by = 'hand')))",
        rusqlite::params![work, key, parted_hub],
        |r| r.get(0),
    )
    .map_err(|e| format!("reading what names an edition of work {work}: {e}"))
}

/// Whether the edition `key` of `work` holds a file, shown or a spare, that
/// `edition` does not: neither its bytes, as a copy elsewhere holds them, nor
/// its path, as a file replaced since keeps it.
fn holds_another_file(
    conn: &Connection,
    (work, key): &(i64, String),
    edition: i64,
) -> Result<bool, String> {
    conn.query_row(
        "WITH own AS (SELECT sha256, path FROM member WHERE edition_id = ?3),
              held AS (SELECT edition_id, sha256, path FROM member
                       UNION ALL SELECT edition_id, sha256, path FROM spare)
         SELECT EXISTS (SELECT 1 FROM held
                         WHERE edition_id = (SELECT id FROM edition
                                              WHERE work_id = ?1 AND key = ?2)
                           AND sha256 NOT IN (SELECT sha256 FROM own)
                           AND path NOT IN (SELECT path FROM own))",
        rusqlite::params![work, key, edition],
        |r| r.get(0),
    )
    .map_err(|e| format!("reading what else `{key}` of work {work} holds: {e}"))
}

/// The key a copy's own key `<key>-N`, N from 2, was numbered from. N is
/// ASCII digits alone, as a derive writes it: `parse` would take `+2` too,
/// which no derive numbers a copy with.
fn copy_set_of(key: &str) -> Option<&str> {
    let (set, n) = key.rsplit_once('-')?;
    let digits = n.bytes().all(|b| b.is_ascii_digit());
    (!set.is_empty() && digits && n.parse::<u32>().is_ok_and(|n| n >= 2)).then_some(set)
}

/// Whether a member's file is gone from the scan: no `scan_entry` of its
/// directory at its path. Each directory's path is read once.
struct Scanned<'c> {
    conn: &'c Connection,
    roots: HashMap<i64, PathBuf>,
}

impl<'c> Scanned<'c> {
    fn new(conn: &'c Connection) -> Result<Self, String> {
        let roots = conn
            .prepare("SELECT id, path FROM root")
            .and_then(|mut stmt| {
                stmt.query_map([], |r| {
                    Ok((r.get::<_, i64>(0)?, PathBuf::from(r.get::<_, String>(1)?)))
                })?
                .collect()
            })
            .map_err(|e| format!("reading the directories: {e}"))?;
        Ok(Self { conn, roots })
    }

    /// A path outside its directory is not judged gone: what a scan cannot
    /// name, it cannot say is missing.
    fn gone(&mut self, root_id: i64, path: &str) -> Result<bool, String> {
        let Some(rel_path) = self
            .roots
            .get(&root_id)
            .and_then(|root| std::path::Path::new(path).strip_prefix(root).ok())
        else {
            return Ok(false);
        };
        self.conn
            .prepare_cached(
                "SELECT NOT EXISTS (SELECT 1 FROM scan_entry WHERE root_id = ?1 AND rel_path = ?2)",
            )
            .and_then(|mut stmt| {
                stmt.query_row(
                    rusqlite::params![root_id, rel_path.to_string_lossy()],
                    |r| r.get(0),
                )
            })
            .map_err(|e| format!("reading whether {path} is still scanned: {e}"))
    }
}

/// `why`, a refusal ending "nothing was moved and nothing was deleted", once
/// [`retire`] has deleted editions `keys` of the work it refused.
fn retired_after(why: &str, keys: &[String]) -> String {
    let retired = format!(
        "edition(s) `{}` were then retired, as their files are spares, shown elsewhere or \
         gone, and their readers' rows followed their pages or wait on the work",
        keys.join("`, `")
    );
    match why.strip_suffix("nothing was moved and nothing was deleted") {
        Some(head) => format!("{head}nothing was moved; {retired}"),
        None => format!("{why}; {retired}"),
    }
}

/// Give each host's copy that the shown copy's pair made a spare by content
/// back the way it was found, where the work `group` is written onto (by its
/// content, else its address, as [`write_work`] resolves it) already holds
/// it as a member or a spare by name or bytes: the set then sits on that
/// copy's own work and keeps its readers' rows, and a spare by content would
/// let a removal of the shown copy's directory take that work and its rows.
fn settle_brought(
    conn: &Connection,
    series_id: Option<i64>,
    group: &mut Group,
    placed: &Placed,
) -> Result<(), String> {
    let mut spares = group
        .editions
        .values()
        .flatten()
        .flat_map(|candidate| &candidate.spares);
    if !spares.any(|spare| spare.unless_home.is_some()) {
        return Ok(());
    }
    let held = held_work(conn, series_id, group, placed)?;
    let doc = document(group, held_hub(conn, group, held.as_ref())?.as_deref());
    let lands = match crate::import::find_by_key(conn, &crate::identity::content_key(&doc)?)? {
        Some(id) => Some(id),
        None => held.map(|(id, _, _)| id),
    };
    // By path or by digest, as a copy renamed or rewritten in place is still
    // the copy that work held; never by a spare by content, which is where the
    // set sitting on the mover's work keeps the host's copy.
    let files: Vec<(String, String)> = match lands {
        Some(work_id) => conn
            .prepare_cached(
                "SELECT m.path, m.sha256 FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE e.work_id = ?1
                 UNION
                 SELECT s.path, s.sha256 FROM spare s JOIN edition e ON e.id = s.edition_id
                  WHERE e.work_id = ?1 AND s.how IN ('name', 'bytes')",
            )
            .and_then(|mut stmt| {
                stmt.query_map([work_id], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect()
            })
            .map_err(|e| format!("reading the files work {work_id} holds: {e}"))?,
        None => Vec::new(),
    };
    let (paths, digests): (HashSet<String>, HashSet<String>) = files.into_iter().unzip();
    for spare in group
        .editions
        .values_mut()
        .flatten()
        .flat_map(|candidate| &mut candidate.spares)
    {
        if let Some(how) = spare.unless_home.take()
            && (digests.contains(&spare.candidate.sha256)
                || spare.candidate.paths().any(|path| paths.contains(path)))
        {
            spare.how = how;
            spare.pair = None;
        }
    }
    Ok(())
}

/// `ORDER BY` text putting a `work` row some directory holds — one with a
/// member under a root — before one none does. See [`probed_work`].
const HELD_FIRST: &str = "NOT EXISTS (SELECT 1 FROM edition held_e
                                     JOIN member held_m ON held_m.edition_id = held_e.id
                                    WHERE held_e.work_id = work.id
                                      AND held_m.root_id IS NOT NULL)";

/// The `work` row this group already sits on ([`probed_work`]), as the import
/// will resolve it. The import looks the group's content up before the row it
/// is handed, so a row whose key no group hashes to gives way to the one that
/// content names: two books can share an address, one of them missing, and
/// answering the other's row would hand its document and its typed title to
/// this book, and find something to write on every derive.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn held_work(
    conn: &Connection,
    series_id: Option<i64>,
    group: &Group,
    placed: &Placed,
) -> Result<Option<(i64, String, String)>, String> {
    #[cfg(test)]
    HELD_WORK_CALLS.with(|calls| calls.set(calls.get() + 1));
    if let Some((row, _)) = placed.left.taking_back(conn, group)? {
        return Ok(Some(row));
    }
    let Some(row) = probed_work(conn, series_id, group, placed)? else {
        return Ok(None);
    };
    // A series has two entries where its title stopped splitting, and either's key
    // can be one a group hashes to, so an entry's content is always looked up.
    if placed.claims.contains_key(&row.2) && !group.entry {
        return Ok(Some(row));
    }
    let doc = document(group, held_hub(conn, group, Some(&row))?.as_deref());
    let key = crate::identity::content_key(&doc)?;
    Ok(Some(match crate::import::find_by_key(conn, &key)? {
        Some(id) if id != row.0 && !issues::waits_behind(conn, id, row.0, group)? => {
            (id, doc.hub, key)
        }
        _ => row,
    }))
}

/// The `work` row this group already sits on, as `(id, hub, content_key)`, or
/// `None` for a group no derive has written.
///
/// **Looked up by address rather than by `content_key`**, which cannot be
/// computed until the hub is known — this is the one lookup that breaks that
/// circle. What the address *is* differs by group, and that is the whole of
/// this function:
///
/// **A group with a series and a volume is addressed by `(series_id, volume,
/// volume_end)`**, so a range and the volume it starts at never take each
/// other's row (`IS`, as a volume's `volume_end` is NULL). Where no row is
/// there, its files find one in no series: the book joining that series.
///
/// `ORDER BY … id`, first wins but for what the rows hold
/// ([`standing_at_the_address`]): two rows really can sit at one address, and
/// the one SQLite returned would depend on the page order of a b-tree. **A row
/// some directory holds wins over one none does**: taking the other, an imported
/// work placed here by hand, would leave the row these files were derived onto,
/// and its reader, with no file. Of two alike the oldest wins, with the reader.
///
/// **One derive can produce that state on its own**, content deciding before
/// the address: [`write_work`] can stamp a row with an address another holds
/// (`a_volume_replaced_by_a_copy_of_another_does_not_fail_the_derive`).
///
/// **A series' chapter entry is addressed by `(series_id, entry_libraries)`**,
/// so it keeps its row however its chapters change, and no other group takes
/// that row by an address, which would move its readers onto another book.
/// With none there, its files find one as a volume-less group's do.
///
/// **A group with no volume, or in no series, is found by its own files**:
/// `(series_id, NULL)` is not an address, because those groups are keyed
/// individually: a series holding `001`, `002`, `003` and `004` has four rows
/// matching `volume IS NULL`, and `ORDER BY id LIMIT 1` would hand every one
/// of those groups the first of them — so a work whose bytes changed, or a
/// work arriving later, would take the row of whichever volume-less work got
/// there first, with the reader's position on it.
///
/// So the probe asks what the group key already says: `rel_path` identifies
/// the group, `member.path` is that `rel_path` under a root, and the row
/// holding one of this group's member paths is the row this group is at. Every
/// path is tried, in a deterministic order, because a work present in two
/// roots is written with both and only one of them may have been there before:
/// `a_volume_less_work_still_matches_itself_on_the_next_derive`'s shape, where
/// probing only the first would mint a second work for it.
///
/// A path is probed in the row's hub edition first, then in any edition: the
/// second identity probe over any member that [`crate::import::scanned`]'s doc
/// refuses, as it would merge two works sharing a file. Here it is scoped to
/// the rows the first probe reads, for a row whose files held this derive are
/// this group's alone and whose document's key is no other row's.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn probed_work(
    conn: &Connection,
    series_id: Option<i64>,
    group: &Group,
    placed: &Placed,
) -> Result<Option<(i64, String, String)>, String> {
    if let Some(row) = renumbered_epub(conn, series_id, group, placed)? {
        return Ok(Some(row));
    }
    // Every statement orders by `HELD_FIRST`, so none can differ on which of
    // two rows at one address is this group's. A volume numbers a book only
    // within its series, so in none it is no address: two `1 - …` books
    // standing alone at two roots' tops are two works at volume 1.
    let mut joining: Option<GroupKey> = None;
    // `placed` is read from every group a derive places, this one's included,
    // so an entry's own key is always there; were it not, its address would
    // go unguarded and another entry could take its row.
    let entry: Option<&GroupKey> = match (group.entry, group.series.as_deref()) {
        (true, Some(series)) => Some(
            placed
                .entry_at(series, group.entry_address.as_deref())
                .ok_or_else(|| {
                    format!("no chapter entry of `{series}` is placed at its address")
                })?,
        ),
        _ => None,
    };
    if let (Some(mine), Some(series_id)) = (entry, series_id) {
        // Not a row another group's edition hashes to, as at a volume's
        // address: the import finds it by content for that group. Another
        // entry's group waits for this group to take it ([`waits_for`]). A
        // row at an address no group stands at is found only by its files.
        let rows: Vec<(i64, String, String)> = conn
            .prepare_cached(&format!(
                "SELECT id, hub, content_key FROM work
                  WHERE series_id IS ?1 AND chapter_entry = 1 AND entry_libraries IS ?2
                  ORDER BY {HELD_FIRST}, id"
            ))
            .and_then(|mut stmt| {
                let params = rusqlite::params![series_id, group.entry_address];
                stmt.query_map(params, |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .map_err(|e| format!("looking up the chapter entry of a series: {e}"))?;
        let series = group.series.as_deref();
        let address = group.entry_address.as_deref();
        let rows = rows.into_iter().filter(|row| {
            (placed.claims.get(&row.2))
                .is_none_or(|by| by == mine || placed.left_to_its_address(by, series, address))
        });
        if let Some(row) = standing_at_the_address(conn, group, mine, placed, rows)? {
            return Ok(Some(row));
        }
    }
    let between_mine: Option<&GroupKey> = match (group.between, group.series.as_deref()) {
        (Some(between), Some(series)) => Some(
            placed
                .between_at(
                    series,
                    between.order,
                    between.extra,
                    between.end,
                    group.entry_address.as_deref(),
                )
                .ok_or_else(|| {
                    format!("no between-volume work of `{series}` is placed at its address")
                })?,
        ),
        _ => None,
    };
    if let (Some(mine), Some(between), Some(series_id)) = (between_mine, group.between, series_id) {
        let rows: Vec<(i64, String, String)> = conn
            .prepare_cached(&format!(
                "SELECT id, hub, content_key FROM work
                  WHERE series_id IS ?1 AND between_volume IS NOT NULL
                    AND between_order IS ?2 AND between_extra = ?3
                    AND between_end IS ?4 AND entry_libraries IS ?5
                  ORDER BY {HELD_FIRST}, id"
            ))
            .and_then(|mut stmt| {
                let params = rusqlite::params![
                    series_id,
                    between.order,
                    between.extra,
                    between.end,
                    group.entry_address
                ];
                stmt.query_map(params, |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                    .collect()
            })
            .map_err(|e| format!("looking up a between-volume work of a series: {e}"))?;
        let series = group.series.as_deref();
        let address = group.entry_address.as_deref();
        let rows = rows.into_iter().filter(|row| {
            (placed.claims.get(&row.2)).is_none_or(|by| {
                by == mine
                    || placed.left_to_its_between_address(
                        by,
                        series,
                        between.order,
                        between.extra,
                        between.end,
                        address,
                    )
            })
        });
        if let Some(row) = standing_at_the_address(conn, group, mine, placed, rows)? {
            return Ok(Some(row));
        }
    }
    if let (Some(series_id), Some(volume)) = (series_id, group.volume) {
        // Not a row another group's edition hashes to ([`Placed::claims`]):
        // the import finds it by content for that group, and taking it here
        // would rekey it from under those files, leaving them on two works. A
        // follower's work is one once the volume it filled arrives. Nor the
        // entry's, which a hand number can put here: it is found by its series,
        // and its reader's place would move onto the volume's pages.
        let mine: GroupKey = (
            group.series.clone(),
            group.volume.map(f64::to_bits),
            group.through.map(f64::to_bits),
            None,
        );
        let rows: Vec<((i64, String, String), bool)> = conn
            .prepare_cached(&format!(
                "SELECT id, hub, content_key, series_id_hand IS NULL AND volume_hand IS NULL
                   FROM work
                  WHERE series_id IS ?1 AND volume IS ?2 AND volume_end IS ?3
                    AND chapter_entry = 0 AND between_volume IS NULL
                  ORDER BY {HELD_FIRST}, id"
            ))
            .and_then(|mut stmt| {
                stmt.query_map(rusqlite::params![series_id, volume, group.through], |r| {
                    Ok(((r.get(0)?, r.get(1)?, r.get(2)?), r.get(3)?))
                })?
                .collect()
            })
            .map_err(|e| format!("looking up an existing work at this volume: {e}"))?;
        let mut standing = Vec::new();
        for (row, derived) in rows {
            let takes = match placed.claims.get(&row.2) {
                None => true,
                Some(by) if *by == mine => true,
                Some(_) if derived => false,
                // A hand series or volume says where a row belongs, so it stays
                // the address's where that group stands in this series (a hand
                // volume renumbered the work within it) or where it names a
                // file of this group's (a work placed for files yet to arrive).
                // One moved by hand from another series is that group's: the
                // volume arriving here takes a work of its own.
                Some(by) if by.0 == group.series => true,
                Some(_) => holds_any(&files_of(conn, &row)?, group.paths()),
            };
            if takes {
                standing.push(row);
            }
        }
        if let Some(row) = standing_at_the_address(conn, group, &mine, placed, standing)? {
            return Ok(Some(row));
        }
        if let Some(row) = stitched_before_copies(conn, group)? {
            return Ok(Some(row));
        }
        joining = Some(mine);
    }
    // After a volume's address, a row its series holds was that probe's to
    // take or pass over: the files find only a row in no series, the book
    // joining it. `?1` is then NULL, so its arm is the "or none" arm.
    let (series, any) = match joining {
        Some(_) => (None, false),
        None => (series_id, series_id.is_none()),
    };
    // Joining a series, or in none, the files take no row another group's
    // edition hashes to, as the volume probe takes no derived one: the
    // import finds it by content for that group, so a book renamed as a new
    // file takes its old name keeps its row. In a series with no volume they
    // still take one, as a work placed at a path by hand takes the files that
    // appear there.
    let guarded = joining.is_some() || series_id.is_none();
    let foreign = |row: &(i64, String, String)| -> Result<bool, String> {
        if guarded {
            claimed_elsewhere(placed, group, &row.2)
        } else {
            Ok(false)
        }
    };
    // Another entry's or between-volume work's row is left to the group
    // standing at its address where one does. With none there the row goes
    // with its files and is stamped with this group's address, its readers
    // with it.
    let addressed_elsewhere =
        |entry_addr: Option<String>,
         between_addr: Option<(f64, bool, Option<f64>, Option<String>)>| {
            if entry.is_some_and(|mine| {
                placed.left_to_its_address(mine, group.series.as_deref(), entry_addr.as_deref())
            }) {
                return true;
            }
            between_mine.is_some_and(|mine| {
                between_addr.is_some_and(|(order, extra, end, addr)| {
                    placed.left_to_its_between_address(
                        mine,
                        group.series.as_deref(),
                        order,
                        extra,
                        end,
                        addr.as_deref(),
                    )
                })
            })
        };
    let read_fallback_row = |r: &rusqlite::Row<'_>| {
        let between_addr = match (r.get::<_, Option<f64>>(4)?, r.get::<_, Option<bool>>(5)?) {
            (Some(order), Some(extra)) => Some((order, extra, r.get(6)?, r.get(7)?)),
            _ => None,
        };
        Ok(((r.get(0)?, r.get(1)?, r.get(2)?), r.get(3)?, between_addr))
    };
    // Only an entry takes an entry's row (`?5`) and only a between-volume work
    // takes a between-volume work's row (`?6`): a file leaving either would
    // otherwise carry that row's readers onto a different work.
    //
    // A path in the row's hub edition, whose files its `content_key` hashes:
    // a rule titling part of a work apart splits one group into two that both
    // hold the row's files, and only the part holding the hub's may keep it,
    // or the two write over one row in turn.
    let is_between_group = group.between.is_some();
    let (in_hub, in_any) = held_by_path_statements();
    for path in group.paths() {
        // In the group's series or in none, and in any for a group in none, at
        // its own volume: a book leaving or joining a series on the derive its
        // bytes change is found by nothing else, as no content key names its
        // row then.
        let rows = conn
            .prepare_cached(&in_hub)
            .and_then(|mut stmt| {
                let params = rusqlite::params![
                    series,
                    path,
                    group.volume,
                    any,
                    group.entry,
                    is_between_group
                ];
                stmt.query_map(params, read_fallback_row)?
                    .collect::<Result<Vec<_>, _>>()
            })
            .map_err(|e| format!("looking up an existing work holding `{path}`: {e}"))?;
        for (row, addressed, between_addr) in rows {
            if !foreign(&row)? && !addressed_elsewhere(addressed, between_addr) {
                return Ok(Some(row));
            }
        }
        // One becoming an issue left its volume, and can have left its series.
        for row in placed.left.holding(conn, group, path, true)? {
            if !claimed_elsewhere(placed, group, &row.2)? {
                return Ok(Some(row));
            }
        }
    }

    // Else a path in any edition of a row whose files this derive holds
    // (`placed`) are this group's alone. No group holds its hub's files, so
    // none can claim it above, and there is no other part to split it from:
    // the translations left when a book's hub file goes keep the book's row,
    // with the reader's position, notes and pins. A row another group holds a
    // file of is left to neither, as giving it to one would be a guess.
    let failed = |e: rusqlite::Error| format!("looking up a work this group's files are on: {e}");
    let mut on = conn.prepare_cached(&in_any).map_err(failed)?;
    let mut files = conn
        .prepare_cached(
            "SELECT member.path FROM member JOIN edition ON edition.id = member.edition_id
              WHERE edition.work_id = ?1",
        )
        .map_err(failed)?;
    let own: HashSet<&String> = group.paths().collect();
    let mut asked = HashSet::new();
    for path in group.paths() {
        let rows = on
            .query_map(
                rusqlite::params![
                    series,
                    path,
                    group.volume,
                    any,
                    group.entry,
                    is_between_group
                ],
                read_fallback_row,
            )
            .map_err(failed)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(failed)?;
        let mut own_rows = Vec::new();
        for (row, addressed, between_addr) in rows {
            if !foreign(&row)? && !addressed_elsewhere(addressed, between_addr) {
                own_rows.push(row);
            }
        }
        for row in placed.left.holding(conn, group, path, false)? {
            if !claimed_elsewhere(placed, group, &row.2)? {
                own_rows.push(row);
            }
        }
        for row in own_rows {
            if !asked.insert(row.0) {
                continue;
            }
            let held: Vec<String> = files
                .query_map([row.0], |r| r.get(0))
                .map_err(failed)?
                .collect::<Result<_, _>>()
                .map_err(failed)?;
            if !held
                .iter()
                .all(|file| own.contains(file) || !placed.holder.contains_key(file))
            {
                continue;
            }
            // The import looks the document's key up before this address, so
            // the row is this group's only where that key names no other row:
            // a translation left that is byte for byte another work's hub is
            // that work's, and taking this row too would leave its key
            // unwritten, for every derive to rewrite again.
            let key = crate::identity::content_key(&document(
                group,
                held_hub(conn, group, Some(&row))?.as_deref(),
            ))?;
            if crate::import::find_by_key(conn, &key)?.is_none_or(|found| found == row.0) {
                return Ok(Some(row));
            }
        }
    }
    // Last, once its own series and the works in none hold no file of it.
    left_under_its_title(conn, group, placed)
}

/// Which of the `rows` at `group`'s address, in the order read, is the
/// group's, whose key is `mine`.
///
/// The first is where a group has its content. Else one holding a file the
/// group shows, here or under another name of the title, has the reader. With
/// none the address decides, for a book back under another name: its first row
/// still shown, as a missing one's reader waits for its own file. Never a row
/// whose files are, or were, another run's: a split gives one run the title's
/// row, and the other's works with it.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn standing_at_the_address(
    conn: &Connection,
    group: &Group,
    mine: &GroupKey,
    placed: &Placed,
    rows: impl IntoIterator<Item = (i64, String, String)>,
) -> Result<Option<(i64, String, String)>, String> {
    let shown = || group.editions.values().flatten().flat_map(Candidate::paths);
    let mut spare = None;
    let mut others: Vec<((i64, String, String), Vec<RowFile>)> = Vec::new();
    for row in rows {
        let claimed = placed.claims.contains_key(&row.2);
        if claimed && others.is_empty() {
            return Ok(Some(row));
        }
        let files = files_of(conn, &row)?;
        if !claimed {
            let holders = holders_of(&files, placed, group.entry);
            let series = group.series.as_deref();
            let of_another_run = if holders.is_empty() {
                series.is_some_and(|series| {
                    lost_run_of(&files, series, placed)
                        .is_some_and(|run| runs::of_one_title(run, series))
                })
            } else {
                // A chapter that became another run's volume, or a volume its
                // chapter, leaves the row behind and makes it no run's.
                let as_mine = |by: &GroupKey| is_entry(by) == is_entry(mine);
                !holders.contains(mine)
                    && (holders.iter()).any(|by| as_mine(by) && of_one_title(by, mine))
            };
            if of_another_run {
                continue;
            }
        }
        if holds_any(&files, shown()) {
            return Ok(Some(row));
        }
        // Only where no row holds a shown file: a book back with other bytes is
        // on its own work then, not that of the copy that stood there without it.
        if spare.is_none() && holds_any(&files, group.paths()) {
            spare = Some(row);
        } else {
            others.push((row, files));
        }
    }
    if spare.is_some() {
        return Ok(spare);
    }
    let mut first = 0;
    if others.len() > 1 {
        let missing = (others.iter())
            .map(|((id, ..), _)| is_missing(conn, *id))
            .collect::<Result<Vec<_>, _>>()?;
        first = missing.iter().position(|missing| !missing).unwrap_or(0);
    }
    let Some((row, files)) = others.into_iter().nth(first) else {
        return Ok(None);
    };
    let bytes: HashSet<&String> = files.iter().map(|file| &file.sha256).collect();
    if fill::held_files(group).any(|file| bytes.contains(&file.sha256)) {
        return Ok(Some(row));
    }
    let held = held_under_its_title(conn, group, placed)?;
    Ok(Some(held.unwrap_or(row)))
}

/// The row of `group`'s book in a series under another name of its series'
/// title: one that splits or stops, or whose number is read the other way, moves
/// its books to another series, and a book whose bytes change in the same scan is
/// found there by nothing else. The row holding a file of the group, else one
/// whose own files are gone.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn left_under_its_title(
    conn: &Connection,
    group: &Group,
    placed: &Placed,
) -> Result<Option<(i64, String, String)>, String> {
    match held_under_its_title(conn, group, placed)? {
        Some(row) => Ok(Some(row)),
        None => lost_under_its_title(conn, group, placed),
    }
}

/// The row [`left_under_its_title`] answers whose files are gone from the
/// directory of `group`'s run, at the group's volume: what its address would
/// find had the title not split. Never one whose file a scan still finds,
/// though no group holds it, and never for a book with no volume, which has no
/// address.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn lost_under_its_title(
    conn: &Connection,
    group: &Group,
    placed: &Placed,
) -> Result<Option<(i64, String, String)>, String> {
    let (Some(series), Some(volume)) = (group.series.as_deref(), group.volume) else {
        return Ok(None);
    };
    for id in placed.families.beside(series) {
        let rows: Vec<((i64, String, String), String)> = conn
            .prepare_cached(&format!(
                "SELECT work.id, work.hub, work.content_key, series.sort_title
                   FROM work JOIN series ON series.id = work.series_id
                  WHERE work.series_id = ?1 AND work.volume IS ?2 AND work.volume_end IS ?3
                    AND work.chapter_entry = 0 AND work.between_volume IS NULL
                  ORDER BY {HELD_FIRST}, work.id"
            ))
            .and_then(|mut stmt| {
                stmt.query_map(rusqlite::params![id, volume, group.through], |r| {
                    Ok(((r.get(0)?, r.get(1)?, r.get(2)?), r.get(3)?))
                })?
                .collect()
            })
            .map_err(|e| format!("looking for a lost work of `{series}`: {e}"))?;
        for (row, named) in rows {
            let files = files_of(conn, &row)?;
            if lost_run_of(&files, &named, placed) != Some(series)
                || claimed_elsewhere(placed, group, &row.2)?
            {
                continue;
            }
            let mut scanned = Scanned::new(conn)?;
            let mut gone = true;
            for file in &files {
                gone &= match file.root_id {
                    Some(root_id) => scanned.gone(root_id, &file.path)?,
                    None => false,
                };
            }
            if gone {
                return Ok(Some(row));
            }
        }
    }
    Ok(None)
}

/// The run of the files a row in `series` is keyed by, no group holding any of
/// its `files` ([`runs::Lost::run_of`]).
fn lost_run_of<'r>(files: &[RowFile], series: &str, placed: &Placed<'r>) -> Option<&'r str> {
    let lost = placed.lost?;
    (files.iter().filter(|file| file.keyed))
        .find_map(|file| lost.run_of(file.root_id?, &file.path, &file.edition, series))
}

/// The row holding one of `group`'s files, in a series under another name of its
/// series' title, at its own volume. By its path, and an entry's by its bytes
/// first, as [`holders_of`] says.
///
/// Not a row whose content another group has, which the import finds for that
/// group. Nor one that group's own address answers while it holds a file the
/// row is keyed by, or the two would write the row in turn.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn held_under_its_title(
    conn: &Connection,
    group: &Group,
    placed: &Placed,
) -> Result<Option<(i64, String, String)>, String> {
    let Some(series) = group.series.as_deref() else {
        return Ok(None);
    };
    let beside = placed.families.beside(series);
    if beside.is_empty() {
        return Ok(None);
    }
    let failed = |e: rusqlite::Error| {
        format!("looking for a work of `{series}` under another name of its title: {e}")
    };
    let mine = group.paths().find_map(|path| placed.holder.get(path));
    let bytes =
        (fill::held_files(group).filter(|_| group.entry)).map(|file| ("sha256", &file.sha256));
    let paths = group.paths().map(|path| ("path", path));
    for (column, file) in bytes.chain(paths) {
        for id in &beside {
            // The filters on kind mirror [`probed_work`]'s own by path: only an
            // entry takes an entry's row, and only a between-volume work one's.
            let rows = conn
                .prepare_cached(&format!(
                    "SELECT work.id, work.hub, work.content_key, series.sort_title,
                            work.chapter_entry, work.between_volume IS NOT NULL
                       FROM work JOIN series ON series.id = work.series_id
                      WHERE work.series_id = ?1 AND work.volume IS ?3
                        AND (?4 OR work.chapter_entry = 0)
                        AND (?5 OR work.between_volume IS NULL)
                        AND EXISTS (SELECT 1 FROM edition
                                      JOIN member ON member.edition_id = edition.id
                                     WHERE edition.work_id = work.id AND member.{column} = ?2)
                      ORDER BY {HELD_FIRST}, work.id"
                ))
                .and_then(|mut on| {
                    let between = group.between.is_some();
                    let params = rusqlite::params![id, file, group.volume, group.entry, between];
                    on.query_map(params, |r| {
                        let row = (r.get(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?);
                        let kind = (r.get::<_, bool>(4)?, r.get::<_, bool>(5)?);
                        Ok((row, r.get::<_, String>(3)?, kind))
                    })?
                    .collect::<Result<Vec<_>, _>>()
                })
                .map_err(failed)?;
            for (row, named, kind) in rows {
                if claimed_elsewhere(placed, group, &row.2)? {
                    continue;
                }
                let holders = holders_of(&files_of(conn, &row)?, placed, group.entry);
                let answered = holders.iter().any(|&by| {
                    by.0.as_deref() == Some(named.as_str())
                        && by.1 == group.volume.map(f64::to_bits)
                        && (is_entry(by), is_between(by)) == kind
                });
                if !answered && mine.is_some_and(|mine| holders.contains(mine)) {
                    return Ok(Some(row));
                }
            }
        }
    }
    Ok(None)
}

/// Whether work `id` is marked missing.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn is_missing(conn: &Connection, id: i64) -> Result<bool, String> {
    conn.prepare_cached("SELECT missing_since IS NOT NULL FROM work WHERE id = ?1")
        .and_then(|mut stmt| stmt.query_row([id], |r| r.get(0)))
        .map_err(|e| format!("reading whether work {id} is missing: {e}"))
}

/// A file of a `work` row, as its member holds it.
struct RowFile {
    path: String,
    sha256: String,
    /// The root it was in, unless that root was removed.
    root_id: Option<i64>,
    /// The key of its edition.
    edition: String,
    /// Whether the row's content key hashes that edition.
    keyed: bool,
}

/// The files the `row` of a work holds.
///
/// It is keyed by its hub, or by another edition once a derive found its hub's
/// files gone ([`document`]). The hub's name and its files stay then, and can
/// be another run's: a translation back after its title split.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn files_of(
    conn: &Connection,
    (id, hub, content_key): &(i64, String, String),
) -> Result<Vec<RowFile>, String> {
    let mut files: Vec<RowFile> = conn
        .prepare_cached(
            "SELECT member.path, member.sha256, member.root_id, edition.key
               FROM member JOIN edition ON edition.id = member.edition_id
              WHERE edition.work_id = ?1
              ORDER BY edition.key = ?2 DESC, edition.key, member.ordinal",
        )
        .and_then(|mut stmt| {
            stmt.query_map(rusqlite::params![id, hub], |r| {
                Ok(RowFile {
                    path: r.get(0)?,
                    sha256: r.get(1)?,
                    root_id: r.get(2)?,
                    edition: r.get(3)?,
                    keyed: false,
                })
            })?
            .collect()
        })
        .map_err(|e| format!("reading the files of work {id}: {e}"))?;
    let keyed = (files.chunk_by(|a, b| a.edition == b.edition))
        .find(|edition| {
            let digests = edition.iter().map(|file| file.sha256.as_str());
            crate::identity::key_over(digests) == *content_key
        })
        .map_or(hub, |edition| &edition[0].edition)
        .clone();
    for file in &mut files {
        file.keyed = file.edition == keyed;
    }
    Ok(files)
}

/// Whether any of `files` is at one of `paths`.
fn holds_any<'p>(files: &[RowFile], mut paths: impl Iterator<Item = &'p String>) -> bool {
    let held: HashSet<&String> = files.iter().map(|file| &file.path).collect();
    paths.any(|path| held.contains(path))
}

/// The groups holding this derive the files a row is keyed by, or its other
/// `files` where none of those is held.
///
/// Each of an `entry`'s is found by its bytes before its path: a chapter
/// renamed is still the row's, and what has its old name is not. A volume's is
/// found by its path alone: its row goes with its number, not with one of its
/// files that moved to another book, and the import finds it by its bytes.
fn holders_of<'p>(files: &[RowFile], placed: &'p Placed, entry: bool) -> BTreeSet<&'p GroupKey> {
    let held = |keyed: bool| -> BTreeSet<&GroupKey> {
        (files.iter())
            .filter(|file| file.keyed == keyed)
            .filter_map(|file| {
                let by_bytes = entry.then(|| placed.bytes.get(&file.sha256)).flatten();
                by_bytes.or_else(|| placed.holder.get(&file.path))
            })
            .collect()
    };
    let by_key = held(true);
    if by_key.is_empty() {
        held(false)
    } else {
        by_key
    }
}

/// Whether two groups are in two series of one title ([`runs::of_one_title`]).
fn of_one_title(a: &GroupKey, b: &GroupKey) -> bool {
    matches!((&a.0, &b.0), (Some(a), Some(b)) if runs::of_one_title(a, b))
}

/// [`probed_work`]'s two reads of the rows holding the path `?2`: in the row's
/// hub edition, then in any edition.
///
/// **Each starts from the members at the path** (`member_by_path`) and reads
/// those members' rows. Asked of each `work` row in turn, "does an edition of
/// this row hold the path" reads every work for each path asked, with no early
/// stop behind the `ORDER BY`.
fn held_by_path_statements() -> (String, String) {
    let rows = |holding: &str| {
        format!(
            "SELECT work.id, work.hub, work.content_key,
                    CASE WHEN work.chapter_entry = 1 THEN work.entry_libraries END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.between_order END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.between_extra END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.between_end END,
                    CASE WHEN work.between_volume IS NOT NULL THEN work.entry_libraries END
               FROM work
              WHERE (?4 OR work.series_id IS ?1 OR work.series_id IS NULL)
                AND work.volume IS ?3 AND (?5 OR work.chapter_entry = 0)
                AND (?6 OR work.between_volume IS NULL)
                AND {holding}
              ORDER BY {HELD_FIRST}, work.id"
        )
    };
    (
        rows(
            "work.id IN (SELECT edition.work_id FROM member
                           JOIN edition ON edition.id = member.edition_id
                           JOIN work hub_of ON hub_of.id = edition.work_id
                          WHERE member.path = ?2 AND edition.key = hub_of.hub)",
        ),
        rows(
            "work.id IN (SELECT edition.work_id FROM member
                           JOIN edition ON edition.id = member.edition_id
                          WHERE member.path = ?2)",
        ),
    )
}

/// A hand number can hide a work from its file-derived address. Treat a
/// same-path EPUB title change as an edit before probing that address, which
/// another work may now occupy. The shortcut needs one edition with one shown
/// member on both sides. If a group occupies the hand number, leave the row
/// to normal matching so two groups cannot write it in turn.
fn renumbered_epub(
    conn: &Connection,
    series_id: Option<i64>,
    group: &Group,
    placed: &Placed,
) -> Result<Option<(i64, String, String)>, String> {
    if group.entry || group.between.is_some() || group.through.is_some() {
        return Ok(None);
    }
    let mut editions = group.editions.iter();
    let (Some((hub, candidates)), None) = (editions.next(), editions.next()) else {
        return Ok(None);
    };
    let [book] = candidates.as_slice() else {
        return Ok(None);
    };
    if book.joined_by.is_some() || book.is_chapter() || book.epub_title().is_none() {
        return Ok(None);
    }
    let failed =
        |e: rusqlite::Error| format!("looking up a renumbered EPUB at `{}`: {e}", book.path);
    let old_digest: Option<String> = conn
        .prepare_cached(
            "SELECT held_sha256 FROM scan_entry
              WHERE root_id = ?1 AND rel_path = ?2 AND sha256 = ?3
                AND held_format = 'epub-reflow' AND held_sha256 IS NOT NULL
                AND title IS NOT held_title",
        )
        .and_then(|mut q| {
            q.query_row(
                rusqlite::params![book.root_id, book.rel_path, book.sha256],
                |r| r.get(0),
            )
            .optional()
        })
        .map_err(failed)?;
    let Some(old_digest) = old_digest else {
        return Ok(None);
    };
    let old_key = crate::identity::key_over([old_digest.as_str()]);
    let new_key = crate::identity::key_over([book.sha256.as_str()]);
    if placed.claims.contains_key(&old_key) || crate::import::find_by_key(conn, &new_key)?.is_some()
    {
        return Ok(None);
    }
    let work: Option<(i64, f64)> = conn
        .prepare_cached(
            "SELECT w.id, w.volume_hand FROM work w
               JOIN edition e ON e.work_id = w.id AND e.key = w.hub
               JOIN member m ON m.edition_id = e.id
              WHERE w.content_key = ?1 AND w.hub = ?2
                AND w.series_id IS ?3 AND w.volume IS NOT ?4 AND w.volume_hand IS NOT NULL
                AND w.sidecar_path IS NULL AND w.chapter_entry = 0 AND w.volume_end IS NULL
                AND w.between_volume IS NULL
                AND m.path = ?5 AND m.root_id = ?6 AND m.sha256 = ?7
                AND NOT EXISTS (SELECT 1 FROM edition other
                                 WHERE other.work_id = w.id AND other.id != e.id)
                AND NOT EXISTS (SELECT 1 FROM member other
                                 WHERE other.edition_id = e.id AND other.id != m.id)",
        )
        .and_then(|mut q| {
            q.query_row(
                rusqlite::params![
                    old_key,
                    hub,
                    series_id,
                    group.volume,
                    book.path,
                    book.root_id,
                    old_digest
                ],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
        })
        .map_err(failed)?;
    let Some((id, hand_volume)) = work else {
        return Ok(None);
    };
    let contested = group
        .series
        .as_ref()
        .and_then(|series| placed.volumes.get(series))
        .is_some_and(|volumes| volumes.contains(&hand_volume));
    Ok((!contested).then(|| (id, hub.clone(), old_key)))
}

/// The work a store from before copies wrote for `group`, whose hub holds
/// one of its editions' shown files and their spares, stitched in page order
/// as that store merged them (copies spec Checks 3: every work keeps its id).
/// No address that store wrote finds a range whose work has no end, nor a
/// volume a follow moved, and the key over the shown files alone names no
/// row. Not a guest's edition, whose files' old work is its own group's. No
/// other group hashes to that key: each digest is one group's.
fn stitched_before_copies(
    conn: &Connection,
    group: &Group,
) -> Result<Option<(i64, String, String)>, String> {
    for candidates in group.editions.values() {
        if candidates.iter().all(|c| c.spares.is_empty())
            || candidates.iter().any(|c| c.joined_by.is_some())
        {
            continue;
        }
        let mut files: Vec<&Candidate> = candidates
            .iter()
            .chain(
                candidates
                    .iter()
                    .flat_map(|c| c.spares.iter().map(|spare| &spare.candidate)),
            )
            .collect();
        files.sort_by(|a, b| page_order(a, b));
        let key = crate::identity::key_over(files.iter().map(|c| c.sha256.as_str()));
        // Never an entry, which no store before copies wrote: a volume whose
        // files an entry held, a chapter as a spare, can hash to its key.
        let row = conn
            .query_row(
                "SELECT id, hub, content_key FROM work
                  WHERE content_key = ?1 AND chapter_entry = 0",
                [&key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(|e| format!("looking up a work a store before copies stitched: {e}"))?;
        if row.is_some() {
            return Ok(row);
        }
    }
    Ok(None)
}

/// The key of the group `taker` is written after: where the import would
/// find, by content, a standing chapter entry's or between-volume work's row
/// of its series left to the group standing at that address
/// ([`Placed::left_to_its_address`], [`Placed::left_to_its_between_address`]).
/// That group takes the row by its address and rekeys it, so `taker`'s import
/// then finds no row by content and mints one. Written first, `taker` would
/// take the row and its readers with it: while the row holds the key, unique
/// across the store, no other row can.
///
/// # Errors
///
/// Returns an error if SQLite refuses a statement.
fn waits_for(
    conn: &Connection,
    series_id: Option<i64>,
    taker: &GroupKey,
    group: &Group,
    placed: &Placed,
) -> Result<Option<GroupKey>, String> {
    let (Some(series), Some(series_id)) = (group.series.as_deref(), series_id) else {
        return Ok(None);
    };
    let has_other_entry = placed.entries_of(series).any(|standing| standing != taker);
    let has_other_between = placed
        .betweens
        .iter()
        .any(|((of, ..), standing)| of == series && standing != taker);
    if !has_other_entry && !has_other_between {
        return Ok(None);
    }
    let held = held_work(conn, Some(series_id), group, placed)?;
    let doc = document(group, held_hub(conn, group, held.as_ref())?.as_deref());
    let key = crate::identity::content_key(&doc)?;
    if has_other_entry {
        let address: Option<Option<String>> = conn
            .prepare_cached(
                "SELECT entry_libraries FROM work
                  WHERE content_key = ?1 AND chapter_entry = 1 AND series_id IS ?2",
            )
            .and_then(|mut stmt| {
                stmt.query_row(rusqlite::params![key, series_id], |r| r.get(0))
                    .optional()
            })
            .map_err(|e| {
                format!(
                    "looking up the entry holding `{}`'s content: {e}",
                    group.named()
                )
            })?;
        if let Some(standing) = address
            .flatten()
            .filter(|address| placed.left_to_its_address(taker, Some(series), Some(address)))
            .and_then(|address| placed.entry_at(series, Some(&address)).cloned())
        {
            return Ok(Some(standing));
        }
    }
    if has_other_between {
        let row: Option<(f64, bool, Option<f64>, Option<String>)> = conn
            .prepare_cached(
                "SELECT between_order, between_extra, between_end, entry_libraries FROM work
                  WHERE content_key = ?1 AND between_volume IS NOT NULL AND series_id IS ?2",
            )
            .and_then(|mut stmt| {
                stmt.query_row(rusqlite::params![key, series_id], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })
                .optional()
            })
            .map_err(|e| {
                format!(
                    "looking up the between-volume work holding `{}`'s content: {e}",
                    group.named()
                )
            })?;
        if let Some(standing) = row.and_then(|(order, extra, end, address)| {
            let address = address?;
            placed
                .left_to_its_between_address(taker, Some(series), order, extra, end, Some(&address))
                .then(|| {
                    placed
                        .between_at(series, order, extra, end, Some(&address))
                        .cloned()
                })
                .flatten()
        }) {
            return Ok(Some(standing));
        }
    }
    Ok(None)
}

/// Whether `key`, a row's `content_key`, is what another group of this
/// derive hashes an edition to ([`Placed::claims`]), not one of `group`'s.
fn claimed_elsewhere(placed: &Placed, group: &Group, key: &str) -> Result<bool, String> {
    if !placed.claims.contains_key(key) {
        return Ok(false);
    }
    for (edition, candidates) in &group.editions {
        if candidates.iter().all(|c| c.joined_by.is_none())
            && crate::identity::content_key(&document(group, Some(edition)))? == key
        {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Put first, among one digest's staged entries in walk order, those whose directory the store
/// holds them under for the entry's own key, and within the first such directory the held path;
/// [`place`] makes the first the primary. Held is a member of that key's edition or a copy
/// edition of it, or the bytes' first spare row in an edition, the path [`spare_rows`] writes
/// first, so a file keeps its place as a spare or another edition's. **Sticky** because
/// `hand::path_for` resolves through the hub's first `member.root_id`, and the primary's rules
/// name the work: another file of the bytes would move the document's address and rename or
/// refile the work. Read by the bytes across the store, so a work a hand value moved keeps it.
fn keep_primaries(
    conn: &Connection,
    sha256: &str,
    staged: &[Staged],
    at: &mut [usize],
) -> Result<(), String> {
    let mut stmt = conn
        .prepare_cached(
            "SELECT member.root_id, member.path FROM member
               JOIN edition ON edition.id = member.edition_id
              WHERE (edition.key = ?1 OR edition.copy_of = ?1) AND member.sha256 = ?2
                AND member.root_id IS NOT NULL
             UNION
             SELECT spare.root_id, spare.path FROM spare
               JOIN edition ON edition.id = spare.edition_id
              WHERE (edition.key = ?1 OR edition.copy_of = ?1) AND spare.sha256 = ?2
                AND spare.root_id IS NOT NULL AND spare.how <> 'bytes'
                AND spare.id = (SELECT o.id FROM spare o
                                 WHERE o.edition_id = spare.edition_id AND o.sha256 = ?2
                                 ORDER BY o.ordinal, o.id LIMIT 1)",
        )
        .map_err(|e| format!("reading where the store holds a copy: {e}"))?;
    let mut held: BTreeMap<&str, Vec<(i64, String)>> = BTreeMap::new();
    for &i in at.iter() {
        let key = staged[i].edition_key.as_str();
        if held.contains_key(key) {
            continue;
        }
        let members = stmt
            .query_map(rusqlite::params![key, sha256], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .and_then(Iterator::collect::<Result<Vec<_>, _>>)
            .map_err(|e| format!("reading where the store holds `{sha256}`: {e}"))?;
        held.insert(key, members);
    }
    let held_root = |i: usize| {
        let entry = &staged[i];
        held[entry.edition_key.as_str()]
            .iter()
            .any(|(root, _)| *root == entry.candidate.root_id)
    };
    let first = at
        .iter()
        .filter(|&&i| held_root(i))
        .map(|&i| staged[i].candidate.root_id)
        .min();
    // Stable, so walk order decides among the held and among the rest. A
    // held path ranks only in the primary's directory: a store from
    // before copies can hold a member of the bytes under another too, which
    // this derive folds, and walk order there makes the pick the next derive
    // makes, with no member left to rank (copies spec §1).
    at.sort_by_key(|&i| {
        let entry = &staged[i];
        let root = entry.candidate.root_id;
        let own_path = held[entry.edition_key.as_str()]
            .iter()
            .any(|(_, path)| *path == entry.candidate.path);
        (
            !held_root(i),
            held_root(i).then_some(root),
            !(own_path && Some(root) == first),
        )
    });
    Ok(())
}

/// How many editions of `work_id` this derive did not derive — see
/// [`DeriveReport::kept_editions`].
///
/// Read back rather than diffed against what was there before: the keys this
/// derive wrote are `doc.editions`, and every other edition on the row is by
/// definition one [`crate::import::scanned_inserting`] left standing.
fn kept_editions(conn: &Connection, work_id: i64, doc: &Sidecar) -> Result<usize, String> {
    let mut stmt = conn
        .prepare("SELECT key FROM edition WHERE work_id = ?1")
        .map_err(|e| format!("reading the editions of work {work_id}: {e}"))?;
    let keys = stmt
        .query_map([work_id], |r| r.get::<_, String>(0))
        .map_err(|e| format!("reading the editions of work {work_id}: {e}"))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("reading the editions of work {work_id}: {e}"))?;
    Ok(keys
        .iter()
        .filter(|key| !doc.editions.contains_key(*key))
        .count())
}

fn first_hub_member<'a>(group: &'a Group, hub_key: &str) -> &'a Candidate {
    group
        .editions
        .get(hub_key)
        .and_then(|candidates| {
            candidates
                .iter()
                .min_by(|a, b| taiyaku_read::natural_cmp(&a.rel_path, &b.rel_path))
        })
        .expect("the hub key names one of this group's own editions")
}

/// What to call this work.
///
/// A rule's `title` capture, the file's own (a book's `dc:title`), an issue's,
/// or the name of the thing the **hub** edition holds — the hub rather than
/// whichever edition sorts first, so a second edition arriving in another root
/// cannot rename a work someone has already bookmarked.
///
/// There is no formatting of the series and volume into a title here: what is
/// on disk is a name a person chose, and `Go-Toubun no Hanayome - v01 (2019)`
/// says more than `Go-Toubun no Hanayome 1` reconstructed from two columns.
///
/// **The whole `rel_path` when it holds no `/`**: a member directly under
/// the root (`Series - v01.cbz`, which seeded rule 4 gives a series). Its own
/// arm, because [`parent_of`] answers `""` there and would take the title's
/// first character off with it.
///
/// **And the root's own directory name when the `rel_path` is empty**: the
/// root itself became the member, through a `set_series` rule matching `""`
/// (`proposals::accept` writes an empty `prefix`). It is read off the
/// member's absolute [`Candidate::path`], the only name that entry has.
///
/// **A name from disk loses one archive extension (O284)**: the extension
/// names the container, not the book, and the title is what every tile, the
/// reader and OPDS show. A rule's capture is a person's choice and is kept
/// as written.
fn title_of(group: &Group, hub_key: &str) -> String {
    // An entry by every chapter it holds, under every key: no one file names
    // it, and its chapters come and go.
    if group.entry {
        return chapter_entry::entry_title(
            group
                .editions
                .values()
                .flatten()
                .filter_map(|candidate| candidate.place.as_ref()),
        );
    }
    if let Some(between) = group.between {
        let place = match between.end {
            Some(last) => Place::Range {
                first: between.order,
                last,
            },
            None => Place::Numbered {
                number: between.order,
                extra: between.extra,
            },
        };
        if let Some(title) = chapter_entry::between_title(&place) {
            return title;
        }
    }
    // A range by its range, before all of those: its name on disk reads as
    // volume 1. A whole `f64` prints with no fraction, so `1.0` reads `1`.
    if let (Some(volume), Some(through)) = (group.volume, group.through) {
        return format!("Volumes {volume}–{through}");
    }
    let first = first_hub_member(group, hub_key);
    if let Some(
        CandidateTitle::Rule(title) | CandidateTitle::File(title) | CandidateTitle::Issue(title),
    ) = &first.title
    {
        return title.clone();
    }
    let name = if first.rel_path.is_empty() {
        // `root.path.join("")` leaves a trailing separator, which
        // `Path::file_name` steps over — it reads components, not bytes. The
        // fallback is for a root that genuinely has no final component, `/`
        // being the one that does.
        std::path::Path::new(&first.path).file_name().map_or_else(
            || first.path.clone(),
            |name| name.to_string_lossy().into_owned(),
        )
    } else {
        match first.rel_path.rfind('/') {
            Some(at) => first.rel_path[at + 1..].to_string(),
            None => first.rel_path.clone(),
        }
    };
    match crate::import::archive_stem(&name) {
        Some(stem) if !stem.is_empty() => stem.to_string(),
        _ => name,
    }
}

/// Write the chapter numbers the rules resolved onto the member rows
/// `import::scanned_inserting` just wrote, each as [`chapter_after`] settles it, and
/// only onto a row it changes: every member of the work, an edition this
/// derive did not name included.
///
/// **A number this derive wrote is cleared when the rules stop resolving
/// one.** A rule edit that stops resolving a chapter must not leave the
/// number a previous derive wrote standing — `replace_editions` carries
/// `chapter_declared` across its own wholesale replace, so nothing else would
/// remove it. **Only a number this derive owns moves**: one with no source,
/// or one sourced [`SCANNER_CHAPTER_SOURCE`]. A number a person entered by
/// hand, or one a `comicinfo` document supplied, is not this derive's to
/// recover if it turns out wrong, and a member whose filename still parses —
/// exactly the member someone corrects a chapter on, since `builtin-chapter`
/// is a seeded rule — would otherwise have its hand or `comicinfo` value
/// reverted to the filename's answer on the very next re-derive,
/// `chapter_source` included.
///
/// Matched on `(edition key, ordinal)`, which is where the members this call
/// just described actually landed: `replace_editions` inserts them in document
/// order counting from 0, and `project.rs` reads them back `ORDER BY ordinal`.
fn write_chapters(conn: &Connection, work_id: i64, group: &Group) -> Result<(), String> {
    let mut resolved: HashMap<(&str, i64), f64> = HashMap::new();
    for (key, candidates) in &group.editions {
        // `(0_i64..).zip(…)` rather than `enumerate()`, so the ordinal is the
        // `i64` the column wants without a `usize as i64` cast on the way.
        for (ordinal, candidate) in (0_i64..).zip(in_page_order(candidates)) {
            if let Some(chapter) = candidate.chapter {
                resolved.insert((key.as_str(), ordinal), chapter);
            }
        }
    }
    let failed = |e: rusqlite::Error| format!("reading the chapters of work {work_id}: {e}");
    let held = conn
        .prepare(
            "SELECT member.id, edition.key, member.ordinal, member.chapter_declared,
                    member.chapter_source
               FROM member JOIN edition ON edition.id = member.edition_id
              WHERE edition.work_id = ?1",
        )
        .map_err(failed)?
        .query_map([work_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, Option<f64>>(3)?,
                r.get::<_, Option<String>>(4)?,
            ))
        })
        .map_err(failed)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(failed)?;
    for (member_id, key, ordinal, declared, source) in held {
        let chapter = resolved.get(&(key.as_str(), ordinal)).copied();
        let held = (declared, source);
        let after = chapter_after(held.clone(), chapter);
        if after == held {
            continue;
        }
        conn.execute(
            "UPDATE member SET chapter_declared = ?1, chapter_source = ?2 WHERE id = ?3",
            rusqlite::params![after.0, after.1, member_id],
        )
        .map_err(|e| {
            format!("recording the chapter of `{key}` member {ordinal} on work {work_id}: {e}")
        })?;
    }
    Ok(())
}

/// A member's `(chapter_declared, chapter_source)` once [`write_chapters`]
/// has written `resolved`, the chapter the rules resolved for it, over what it
/// held. One rule for that function and for [`unchanged`], so the check that
/// skips a work cannot disagree with the write it skips.
fn chapter_after(
    (declared, source): (Option<f64>, Option<String>),
    resolved: Option<f64>,
) -> (Option<f64>, Option<String>) {
    let (declared, source) = if source.as_deref() == Some(SCANNER_CHAPTER_SOURCE) {
        (None, None)
    } else {
        (declared, source)
    };
    match resolved {
        Some(chapter) if source.is_none() => {
            (Some(chapter), Some(SCANNER_CHAPTER_SOURCE.to_string()))
        }
        _ => (declared, source),
    }
}

/// Write each member's root and `member_root` rows onto `import::scanned_inserting`'s.
///
/// **The same shape as [`write_chapters`], and for the same reason**: the
/// sidecar format has no field for a root and must not gain one, because a
/// scanned work has no document at all. `derive` writes what the document
/// cannot carry, as a targeted update after the import — see this module's
/// own header for the rule.
///
/// **Unconditional, where [`write_chapters`] is scoped by `chapter_source`.**
/// A chapter number can have been entered by hand and must survive a
/// re-derive; a root is a fact about where a file was walked from, and
/// nothing but a scan can know it. So every member of every edition this
/// derive wrote is rewritten, which is what makes a member that moved between
/// roots stop claiming the old one.
///
/// Matched on `(edition key, ordinal)`, which is where the members this call
/// just described actually landed: `replace_editions` inserts them in
/// document order counting from 0, and `project.rs` reads them back
/// `ORDER BY ordinal`.
///
/// **A member whose root vanished between `group` being built and this write
/// running does not fail the derive.** `group`'s root ids were read before
/// this call, and `derive_with` holds no transaction of its own (see that
/// function's own doc) — so a concurrent [`crate::scan::remove_root`]
/// committing in that window deletes a `root` row the `UPDATE` of
/// `member.root_id` or an `INSERT` into `member_root` is about to name, and
/// the foreign key refuses it. Caught specifically, by
/// [`is_foreign_key_violation`]: the column becomes the `NULL` migration 6's
/// `ON DELETE SET NULL` writes, a copy's row is skipped, and either is counted
/// in [`DeriveReport::root_removed_mid_derive`] rather than propagated. Any
/// other error from these statements — a locked database, a genuinely
/// malformed statement — propagates unchanged.
fn write_roots(
    conn: &Connection,
    work_id: i64,
    group: &Group,
    report: &mut DeriveReport,
) -> Result<(), String> {
    for (key, candidates) in &group.editions {
        let ordered = in_page_order(candidates);
        for (ordinal, candidate) in (0_i64..).zip(ordered) {
            let failed = |e: rusqlite::Error| {
                format!("recording the root of `{key}` member {ordinal} on work {work_id}: {e}")
            };
            let Some(member_id) = conn
                .query_row(
                    "SELECT member.id FROM member
                       JOIN edition ON edition.id = member.edition_id
                      WHERE edition.work_id = ?1 AND edition.key = ?2 AND member.ordinal = ?3",
                    rusqlite::params![work_id, key, ordinal],
                    |r| r.get::<_, i64>(0),
                )
                .optional()
                .map_err(failed)?
            else {
                continue;
            };
            let primary = match conn.execute(
                "UPDATE member SET root_id = ?1 WHERE id = ?2",
                rusqlite::params![candidate.root_id, member_id],
            ) {
                Ok(_) => Some(candidate.root_id),
                Err(e) if is_foreign_key_violation(&e) => {
                    conn.execute(
                        "UPDATE member SET root_id = NULL WHERE id = ?1",
                        [member_id],
                    )
                    .map_err(|e| {
                        format!(
                            "clearing the vanished root of `{key}` member {ordinal} \
                             on work {work_id}: {e}"
                        )
                    })?;
                    report.root_removed_mid_derive += 1;
                    None
                }
                Err(e) => return Err(failed(e)),
            };
            // Exactly the primary's directory and each copy's, written after
            // the column rather than left to migration 018's triggers:
            // `member_root_on_update` drops the old directory's row when the
            // primary moves though a copy may still sit there, and the
            // import's restore may have put back one that holds no copy now.
            conn.execute("DELETE FROM member_root WHERE member_id = ?1", [member_id])
                .map_err(failed)?;
            for root_id in primary
                .into_iter()
                .chain(candidate.copies.iter().map(|k| k.root_id))
            {
                match conn.execute(
                    "INSERT INTO member_root (member_id, root_id) VALUES (?1, ?2)",
                    rusqlite::params![member_id, root_id],
                ) {
                    Ok(_) => {}
                    // A copy's directory removed mid-pass, as for the primary.
                    Err(e) if is_foreign_key_violation(&e) => report.root_removed_mid_derive += 1,
                    Err(e) => return Err(failed(e)),
                }
            }
        }
    }
    Ok(())
}

/// Drop the held reading of each entry `group` was read from, a copy's and a
/// spare's too, once its work is written from their current readings (O320):
/// a later frozen derive would otherwise read the work by a reading it no
/// longer holds. Per work, so a cancel between two works keeps the readings
/// of the one not written. An entry whose directory this derive reads frozen
/// keeps its own, and so does one another process's scan read again meanwhile:
/// what its row holds may be the very reading the work was written from.
fn drop_held(conn: &Connection, group: &Group) -> Result<(), String> {
    let mut stmt = conn
        .prepare_cached(
            "UPDATE scan_entry
                SET held_sha256 = NULL, held_format = NULL, held_pages = NULL, held_title = NULL,
                    held_layout = NULL, held_cover_entry = NULL, held_author = NULL
              WHERE root_id = ?1 AND rel_path = ?2 AND held_sha256 IS NOT NULL
                AND sha256 = ?3",
        )
        .map_err(|e| format!("dropping the held readings of `{}`: {e}", group.named()))?;
    let files = group
        .editions
        .values()
        .flatten()
        .flat_map(|c| std::iter::once(c).chain(c.spares.iter().map(|spare| &spare.candidate)));
    for candidate in files {
        let primary = (candidate.root_id, &candidate.rel_path, candidate.frozen);
        let copies = candidate
            .copies
            .iter()
            .map(|k| (k.root_id, &k.rel_path, k.frozen));
        for (root_id, rel_path, frozen) in std::iter::once(primary).chain(copies) {
            if frozen {
                continue;
            }
            stmt.execute(rusqlite::params![root_id, rel_path, candidate.sha256])
                .map_err(|e| format!("dropping the held reading of {rel_path}: {e}"))?;
        }
    }
    Ok(())
}

/// Whether SQLite refused a statement because it would have written a value
/// with no matching row on the other end of a foreign key — [`write_roots`]'s
/// own use is the only one: a root deleted out from under an in-flight derive.
fn is_foreign_key_violation(e: &rusqlite::Error) -> bool {
    matches!(
        e,
        rusqlite::Error::SqliteFailure(err, _)
            if err.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_FOREIGNKEY
    )
}

/// Hash each entry a member names that [`classify`] left without a digest,
/// through [`digest`] as `classify` does. A scan writes none (§3), so the
/// entry of a member these rules make no member of, such as one a directory
/// nested in the one that derived it took over and reads as a chapter with no
/// volume, would keep none for good. The mark holds such a member by its
/// path whatever its digest ([`crate::browse::held_by`]), but
/// `scan::reads_as_one_volume` finds a folder member's entry by its digest
/// alone, to refuse a directory added inside it (O91).
fn digest_held_members(
    conn: &Connection,
    roots: &[Root],
    frozen: &HashSet<i64>,
    watch: &dyn Watch,
    unreadable: &mut Unreadable,
) -> Result<(), String> {
    // A frozen root's changed files wait for Scan, hashed by no derive (O320).
    for root in roots.iter().filter(|root| !frozen.contains(&root.id)) {
        let failed = |e: rusqlite::Error| format!("reading the members of root {}: {e}", root.id);
        let held: HashSet<String> = conn
            .prepare(
                "SELECT m.path FROM member m JOIN member_root mr ON mr.member_id = m.id
                  WHERE mr.root_id = ?1",
            )
            .and_then(|mut stmt| stmt.query_map([root.id], |r| r.get(0))?.collect())
            .map_err(failed)?;
        let undigested: Vec<Entry> = conn
            .prepare(&format!(
                "SELECT {ENTRY_COLUMNS} FROM scan_entry WHERE root_id = ?1 AND sha256 IS NULL"
            ))
            .and_then(|mut stmt| stmt.query_map([root.id], entry_of)?.collect())
            .map_err(failed)?;
        for entry in undigested {
            // Joined as `classify` joins a candidate's path.
            let path = root.path.join(&entry.rel_path);
            if !held.contains(path.to_string_lossy().as_ref()) {
                continue;
            }
            // Its entry holds the work by path until the next walk forgets it,
            // so the report is the one place its going shows; `classify` or
            // [`derive_in`]'s caller has named it already where either found it
            // gone. Asked before the digest: each open of a gone file on a
            // dropped share can wait out the mount's timeout.
            let gone = vanished_name(root, &entry.rel_path);
            if unreadable.vanished.contains(&gone) {
                continue;
            }
            watch.reading(conn, Some(root.id));
            if digest(conn, root, &entry)?.is_none() {
                unreadable.vanished.push(gone);
            }
        }
    }
    watch.reading(conn, None);
    Ok(())
}

/// A work none of whose members any directory still holds, over the
/// statement's own `work` row: it has a member, since no scan could find a
/// work with none; every member has a `member_root` row, since one without is
/// imported (O54) and no scan is the authority for it; and no directory its
/// `member_root` rows name holds a member ([`crate::browse::held_by`]), so a
/// missing work has nothing to read at its path and no copy of its bytes
/// there. Every such directory is asked, not only the primary's, so O243's
/// unfolded works read present while a copy is held.
fn missing() -> String {
    format!(
        "EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                  WHERE e.work_id = work.id)
         AND NOT EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                          WHERE e.work_id = work.id
                            AND NOT EXISTS (SELECT 1 FROM member_root mr
                                             WHERE mr.member_id = m.id))
         AND NOT EXISTS (SELECT 1 FROM edition e JOIN member m ON m.edition_id = e.id
                           JOIN member_root mr ON mr.member_id = m.id
                          WHERE e.work_id = work.id AND {})",
        crate::browse::held_by("m", "mr")
    )
}

/// Give each member the block offsets of the newest scan row of its digest
/// (O132).
///
/// One digest is one set of bytes, so its rows agree; the newest was counted by
/// the current reader. Here, not where a member is written, because a book
/// counted again under its digest leaves its member as it is ([`unchanged`]).
/// A read decides first: even an `UPDATE` matching nothing takes the write lock
/// a derive over unchanged files must not take (O272).
fn refresh_block_starts(conn: &Connection) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("giving the books their block offsets: {e}");
    let (owed, write) = block_starts_statements();
    let owed: bool = conn.query_row(&owed, [], |r| r.get(0)).map_err(failed)?;
    if !owed {
        return Ok(());
    }
    conn.execute(&write, []).map(|_| ()).map_err(failed)
}

/// [`refresh_block_starts`]'s read and its write.
///
/// The row is chosen the same way by both statements, by an order that names
/// one row: if two rows of a digest held different offsets, a choice that moved
/// would leave a member owed a write at every derive. `scan_entry_by_block_starts`
/// serves the lookup and its order, so a derive costs one seek per member.
/// Nothing is materialized: a temporary table of every member would copy every
/// book's offsets on a derive that finds nothing owed.
fn block_starts_statements() -> (String, String) {
    const OWED: &str = "WITH chosen AS (
            SELECT m.id AS id, m.block_starts AS have,
                   (SELECT e.block_starts FROM scan_entry AS e
                     WHERE e.block_starts IS NOT NULL AND e.sha256 = m.sha256
                     ORDER BY e.last_seen DESC, e.root_id, e.rel_path
                     LIMIT 1) AS want
              FROM member AS m)
        SELECT id, want FROM chosen WHERE want IS NOT NULL AND have IS NOT want";
    (
        format!("SELECT EXISTS ({OWED})"),
        format!(
            "UPDATE member SET block_starts = owed.want
               FROM ({OWED}) AS owed WHERE member.id = owed.id"
        ),
    )
}

/// Mark every work [`missing`] holds of, and clear the mark on every marked
/// work it no longer holds of: the works marked, then the works cleared,
/// each its statement's own changes, which leave out the triggers' writes.
///
/// **Only rows whose mark changes are written.** Every `UPDATE` of `work`
/// re-indexes its title (`work_au`) and bumps `structure_version`
/// (`structure_work_upd`, which has no `WHEN`), so without the `IS NULL` and
/// `IS NOT NULL` guards every derive would re-index each missing work's title
/// and tell every live registry the structure moved when nothing did.
pub(crate) fn mark_missing(conn: &Connection) -> Result<(usize, usize), String> {
    let missing = missing();
    // Read first, in one statement and so one snapshot, and no write scope
    // where no mark would change: a derive over unchanged files then takes no
    // write lock here either (O272).
    let moves: bool = conn
        .query_row(
            &format!(
                "SELECT EXISTS (SELECT 1 FROM work WHERE missing_since IS NULL AND {missing})
                     OR EXISTS (SELECT 1 FROM work
                                 WHERE missing_since IS NOT NULL AND NOT ({missing}))"
            ),
            [],
            |row| row.get(0),
        )
        .map_err(|e| format!("reading which works no directory holds: {e}"))?;
    if !moves {
        return Ok((0, 0));
    }
    // One scope, so a scan another process commits between the two cannot
    // have one work marked and cleared, and counted in both, in one pass.
    let tx = crate::Nested::open(conn, "mark_missing")
        .map_err(|e| format!("starting the missing-works pass: {e}"))?;
    let marked = tx
        .execute(
            &format!(
                "UPDATE work SET missing_since = datetime('now')
                  WHERE missing_since IS NULL AND {missing}"
            ),
            [],
        )
        .map_err(|e| format!("marking the works no directory holds: {e}"))?;
    // The mark's condition negated, not "a member is held again": a marked
    // work that comes to have a member under no directory is cleared and
    // shown, as an imported work is.
    let found = tx
        .execute(
            &format!(
                "UPDATE work SET missing_since = NULL
                  WHERE missing_since IS NOT NULL AND NOT ({missing})"
            ),
            [],
        )
        .map_err(|e| format!("clearing the mark of the works a directory holds again: {e}"))?;
    tx.commit()
        .map_err(|e| format!("committing the missing-works pass: {e}"))?;
    Ok((marked, found))
}

/// One edition's candidates in page order.
///
/// **Member order is page order** — `Edition::pages` calls it normative, and
/// every offset in every alignment after the first member is computed from
/// it. `natural_cmp` rather than SQL's `ORDER BY`, because `c10` sorts before
/// `c9` as text.
///
/// One function rather than the same two lines at each call site, because
/// they are not four independent sorts: [`write_work`] writes the members in
/// this order, [`write_chapters`] and [`write_roots`] then address those very
/// rows by the ordinal it produced, and [`write_edition_metadata`] settles a
/// disagreement by it. Four copies would be four chances for one of them to
/// disagree about which member is `ordinal` 0.
fn in_page_order(candidates: &[Candidate]) -> Vec<&Candidate> {
    let mut ordered: Vec<&Candidate> = candidates.iter().collect();
    ordered.sort_by(|a, b| page_order(a, b));
    ordered
}

/// The order [`in_page_order`] sorts by, which [`copy_sets`] reads as well
/// to name a copy's first file: the member that takes its spares. Two loose
/// chapters go by their places (`chapter_entry::place_order`): an extra, a
/// range or a hand number is ordered by its number, which its name's text
/// does not give.
fn page_order(a: &Candidate, b: &Candidate) -> std::cmp::Ordering {
    match (&a.place, &b.place) {
        (Some(x), Some(y)) => chapter_entry::place_order(x, &a.rel_path, y, &b.rel_path),
        _ => taiyaku_read::natural_cmp(&a.rel_path, &b.rel_path),
    }
}

/// Write the edition kind and language the rules resolved onto the `edition`
/// rows [`crate::import::scanned_inserting`] just wrote.
///
/// # Why these two do not join the never-overwrite list
///
/// A scan must not write over what a person established, which is why
/// `import::update_work` leaves `work.title`, `work.reading` and `work.hub`
/// alone on a row that already holds them, and why `import::replace_editions`
/// keeps a held `edition.label`. **What forces that rule on those four is an
/// absence**: nothing records whether the value there came from a person or
/// from an earlier derive, so never writing is the only rule available that
/// cannot destroy the answer.
///
/// This pair does not share the absence. `librarydoc::apply` is the only other
/// production writer of a *value* into `edition.kind`/`edition.language` —
/// `replace_editions`' `UPDATE` puts back what the row already held, across its
/// own delete-and-reinsert — and it sets `kind_hand` and `language_hand` with
/// them, which the `UPDATE` below keeps over the rules' answer. So these join
/// `work.series_id` and `work.volume` instead of joining a list whose reason
/// does not reach them; see [`write_work`]'s comment on the provenance columns.
///
/// **Unconditional within `COALESCE`, and that is the point.** Editing a rule
/// changes what the next scan writes, including back to NULL once no rule
/// resolves one — the same shape [`write_chapters`] gives a chapter number
/// this module wrote itself. Filling only a NULL would have been the safer
/// looking rule and would have made C3's Edition Kind control work exactly
/// once per edition.
///
/// **A kind outside the closed set is not written, and is counted.**
/// `edition.kind` is `raw | official | fan` (`001_initial.sql`), which is the
/// set `librarydoc::parse_edition_kind` reads and refuses against — a stored
/// value outside it makes `librarydoc::of` fail for that work, so writing one
/// would turn a typo in a rule into a work that cannot be described or
/// exported. It is reachable: `rule.set_kind` is a bare `TEXT` column, and
/// C3's accept route takes the field as free text. Filtered here rather than
/// refused where a rule is written, because this is the one place every
/// source of a rule arrives at, and counted as
/// [`DeriveReport::unrecognised_kinds`] rather than dropped in silence.
/// `language` is free text in the schema and in `librarydoc` alike, so there
/// is nothing to filter it against.
///
/// **Where one edition's entries disagree, the first in page order that
/// resolved anything decides, per field.** The rules resolve per path and an
/// edition can gather paths from more than one root, so the disagreement is
/// reachable; nothing reconciles it and nothing reports it. Per field rather
/// than per entry because that is how the rules themselves resolve — a later
/// rule overrides only the fields it sets. The alternative, writing nothing
/// unless every entry agrees, would throw away a root's `default_kind`
/// because a file from a differently-configured root sorted first.
fn write_edition_metadata(
    conn: &Connection,
    work_id: i64,
    group: &Group,
    report: &mut DeriveReport,
) -> Result<(), String> {
    for (key, candidates) in &group.editions {
        let ResolvedMetadata {
            kind,
            language,
            refused,
        } = resolved_metadata(candidates);
        if refused {
            report.unrecognised_kinds += 1;
        }
        conn.execute(
            // `COALESCE(<hand>, <derived>)` — O80, migration 011. See
            // `write_work`'s note on why there is no `absorbed` guard.
            "UPDATE edition
                SET kind     = COALESCE(kind_hand, ?1),
                    language = COALESCE(language_hand, ?2)
              WHERE work_id = ?3 AND key = ?4",
            rusqlite::params![kind, language, work_id, key],
        )
        .map_err(|e| {
            format!("recording the kind and language of `{key}` on work {work_id}: {e}")
        })?;
    }
    Ok(())
}

/// Write the pair that joined each edition ([`joins::apply`]) onto the
/// `edition` rows the import just wrote, and none onto an edition no join
/// brought in, so an edition a Split sends home loses its mark.
fn write_joined_by(conn: &Connection, work_id: i64, group: &Group) -> Result<(), String> {
    for (key, candidates) in &group.editions {
        conn.execute(
            "UPDATE edition SET joined_by = ?1 WHERE work_id = ?2 AND key = ?3",
            rusqlite::params![joined_by(candidates), work_id, key],
        )
        .map_err(|e| format!("recording what joined `{key}` on work {work_id}: {e}"))?;
    }
    Ok(())
}

/// Write each edition's spares ([`spare_rows`]), why it shows the copy it
/// does, the key its set keeps where it is a copy apart, and the copy the
/// automatic order would show where a pick orders its set, onto the rows the
/// import just wrote, replacing what an earlier derive wrote there: each is
/// derive's output, rewritten as the members are (copies spec §1). An edition of one copy shows it for no reason, and one
/// whose paused copy kept the copy shown keeps the reason stored, so either
/// may write NULL. A directory removed mid-derive leaves a spare no
/// directory, as it leaves a member.
fn write_spares(conn: &Connection, work_id: i64, group: &Group) -> Result<(), String> {
    let failed = |e: rusqlite::Error| format!("recording the spares of work {work_id}: {e}");
    // The import reinserts each edition it names, which takes its spares with
    // it; cleared here all the same, so no row of an earlier derive outlives
    // this one's whatever the import keeps.
    let mut clear = conn
        .prepare_cached(
            "DELETE FROM spare
              WHERE edition_id = (SELECT id FROM edition WHERE work_id = ?1 AND key = ?2)",
        )
        .map_err(failed)?;
    let mut insert = conn
        .prepare_cached(
            "INSERT INTO spare
               (edition_id, sha256, root_id, path, pages, how, pair_id, ordinal, pages_before,
                copy_chapter)
             SELECT e.id, ?3, (SELECT id FROM root WHERE id = ?4), ?5, ?6, ?7, ?8, ?9, ?10, ?11
               FROM edition e WHERE e.work_id = ?1 AND e.key = ?2",
        )
        .map_err(failed)?;
    let mut members = conn
        .prepare_cached(
            "UPDATE member SET copy_chapter = ?3
              WHERE edition_id = (SELECT id FROM edition WHERE work_id = ?1 AND key = ?2)",
        )
        .map_err(failed)?;
    let mut shown = conn
        .prepare_cached(
            "UPDATE edition SET shown_by = ?1, copy_of = ?4, automatic = ?5
              WHERE work_id = ?2 AND key = ?3",
        )
        .map_err(failed)?;
    for (key, candidates) in &group.editions {
        members
            .execute(rusqlite::params![
                work_id,
                key,
                candidates.iter().any(Candidate::is_chapter)
            ])
            .map_err(failed)?;
        clear
            .execute(rusqlite::params![work_id, key])
            .map_err(failed)?;
        for row in spare_rows(candidates) {
            insert
                .execute(rusqlite::params![
                    work_id,
                    key,
                    row.sha256,
                    row.root_id,
                    row.path,
                    row.pages,
                    row.how,
                    row.pair_id,
                    row.ordinal,
                    row.pages_before,
                    row.copy_chapter,
                ])
                .map_err(failed)?;
        }
        shown
            .execute(rusqlite::params![
                group.shown_by.get(key).map(|by| by.as_str()),
                work_id,
                key,
                group.copy_of.get(key),
                group.automatic.get(key)
            ])
            .map_err(failed)?;
    }
    Ok(())
}

/// Drop each page flag of work `work_id` that sat on a page an edition of
/// `group` no longer shows from the same file at the same place, where the
/// copy that edition shows changes ([`copy_sets::shown_copy_changed`]): how
/// many, and each such edition's key. A flag measures one file's page, so none
/// goes by page number onto another copy (copies spec §6): that copy takes the
/// spreads its own scan read in [`spreads::settle`], which moves a spread whose
/// file stays too, and `taiyaku credits --write` measures its credits again.
#[expect(
    clippy::similar_names,
    reason = "spared holds what the spares statement reads, as held does for members"
)]
fn drop_flags_off_old_copies(
    conn: &Connection,
    work_id: i64,
    group: &Group,
) -> Result<(usize, Vec<String>), String> {
    let failed = |e: rusqlite::Error| format!("reading the page flags of work {work_id}: {e}");
    let mut members = conn
        .prepare_cached(
            "SELECT m.sha256, m.pages, m.path FROM member m JOIN edition e ON e.id = m.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2
              ORDER BY m.ordinal",
        )
        .map_err(failed)?;
    let mut spares = conn
        .prepare_cached(
            "SELECT s.sha256, s.path FROM spare s JOIN edition e ON e.id = s.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2",
        )
        .map_err(failed)?;
    let mut flags = conn
        .prepare_cached(
            "SELECT f.edition_id, f.kind, f.page FROM page_flag f JOIN edition e ON e.id = f.edition_id
              WHERE e.work_id = ?1 AND e.key = ?2
              ORDER BY f.kind, f.page",
        )
        .map_err(failed)?;
    let mut forget = conn
        .prepare_cached("DELETE FROM page_flag WHERE edition_id = ?1 AND kind = ?2 AND page = ?3")
        .map_err(failed)?;
    let (mut dropped, mut changed) = (0, Vec::new());
    for (key, candidates) in &group.editions {
        let held: Vec<(String, i64, String)> = members
            .query_map(rusqlite::params![work_id, key], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .and_then(Iterator::collect)
            .map_err(failed)?;
        let spared: Vec<(String, String)> = spares
            .query_map(rusqlite::params![work_id, key], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .and_then(Iterator::collect)
            .map_err(failed)?;
        let files: Vec<(&str, &str)> = held
            .iter()
            .map(|(digest, _, path)| (digest.as_str(), path.as_str()))
            .collect();
        let spared: Vec<(&str, &str)> = spared
            .iter()
            .map(|(digest, path)| (digest.as_str(), path.as_str()))
            .collect();
        if !copy_sets::shown_copy_changed(group, key, &files, &spared) {
            continue;
        }
        changed.push(key.clone());
        let files: Vec<Member> = in_page_order(candidates)
            .into_iter()
            .map(member_of)
            .collect();
        let stays = spreads::staying(conn, work_id, key, &files)?;
        let shown: Vec<(&str, i64)> = in_page_order(candidates)
            .into_iter()
            .map(|candidate| (candidate.sha256.as_str(), i64::from(candidate.pages)))
            .collect();
        let held: Vec<(&str, i64)> = held
            .iter()
            .map(|(digest, pages, _)| (digest.as_str(), *pages))
            .collect();
        let standing: Vec<(i64, String, i64)> = flags
            .query_map(rusqlite::params![work_id, key], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .and_then(Iterator::collect)
            .map_err(failed)?;
        for (edition, kind, page) in standing {
            let was = page_of(&held, page);
            let moves = kind == "spread" && was.is_some_and(|(file, _)| stays.contains(file));
            if was != page_of(&shown, page) && !moves {
                forget
                    .execute(rusqlite::params![edition, kind, page])
                    .map_err(failed)?;
                dropped += 1;
            }
        }
    }
    Ok((dropped, changed))
}

/// The file, and the page of it, that page `page` of an edition of `files`
/// (each a digest and its page count, in page order) shows, as
/// `Edition::locate` reads one; `None` past the last.
fn page_of<'f>(files: &[(&'f str, i64)], page: i64) -> Option<(&'f str, i64)> {
    let mut first = 0;
    for &(digest, pages) in files {
        if (first..first + pages).contains(&page) {
            return Some((digest, page - first));
        }
        first += pages;
    }
    None
}

/// The pair that joined an edition: every file of one moves together, so the
/// first in page order speaks for it.
fn joined_by(candidates: &[Candidate]) -> Option<i64> {
    in_page_order(candidates)
        .first()
        .and_then(|candidate| candidate.joined_by)
}

/// The kind and language the rules resolved for one edition, settled as
/// [`write_edition_metadata`]'s doc says: the first entry in page order that
/// resolved each field decides it.
struct ResolvedMetadata {
    kind: Option<String>,
    language: Option<String>,
    /// A kind was resolved and is outside the closed set, so `kind` is `None`
    /// ([`DeriveReport::unrecognised_kinds`]).
    refused: bool,
}

fn resolved_metadata(candidates: &[Candidate]) -> ResolvedMetadata {
    let ordered = in_page_order(candidates);
    let language = ordered.iter().find_map(|c| c.language.clone());
    match ordered.iter().find_map(|c| c.kind.clone()) {
        Some(kind) if crate::librarydoc::parse_edition_kind(&kind).is_ok() => ResolvedMetadata {
            kind: Some(kind),
            language,
            refused: false,
        },
        resolved => ResolvedMetadata {
            kind: None,
            language,
            refused: resolved.is_some(),
        },
    }
}

/// A loose chapter: an entry the rules read as a chapter, by a number or by
/// Titletree's layout, that no volume holds and no entry above it claims.
/// Derive makes it a member of its series' chapter entry; the match pass
/// matches it by content.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Loose {
    pub root_id: i64,
    pub rel_path: String,
    /// The series a derive files it under, its run's among them; `None` in none.
    pub series: Option<String>,
    /// Its `scan_entry.sha256`, which a derive or a fingerprint pass records.
    pub sha256: Option<String>,
}

/// Every loose chapter across every root, by root and then path: each entry
/// [`is_loose`] reads as one. Joining a volume by name needs the primaries
/// [`place`] finds, which this walk lacks; no match pass reads such a chapter.
///
/// It walks with [`derive()`]'s own [`entries`], [`admit`],
/// [`Seen::claims_subtree`] and [`nested_in_claim`]: a restated suppression
/// that drifted would match a volume's chapter subdirectories as loose. Sharing
/// them is why `claims_subtree` reads no digest: "became a member" would need
/// hashing before the match pass picks what to fingerprint.
///
/// # Errors
///
/// Returns an error under the same conditions [`derive()`] does: the rules or
/// roots cannot be read, or a `scan_entry` row will not project.
pub(crate) fn loose_chapters(conn: &Connection) -> Result<Vec<Loose>, String> {
    let (engine, _complaints) = Engine::load(conn)?;
    let roots = crate::scan::roots(conn)?;
    let paused = crate::scan::paused(conn)?;
    let matched: HashSet<i64> = crate::matches::reach(conn)?.into_keys().collect();
    let mut loose = Vec::new();

    for (root, Walked { seen, claims }) in walk_store(conn, &engine, &roots, &paused)? {
        for admitted in seen {
            if nested_in_claim(&claims, &admitted.entry.rel_path) {
                continue;
            }
            if is_loose(
                &admitted.resolved,
                matched.contains(&root.id),
                &chapter_name(&admitted.entry.rel_path, root),
            ) {
                loose.push(Loose {
                    root_id: root.id,
                    rel_path: admitted.entry.rel_path,
                    series: admitted.series,
                    sha256: admitted.entry.sha256,
                });
            }
        }
    }
    Ok(loose)
}

/// One entry a derive claims: it speaks for everything beneath it, and
/// nothing above it speaks for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Claimed {
    pub root_id: i64,
    pub rel_path: String,
    pub format: Option<String>,
    pub pages: Option<u32>,
    pub sha256: Option<String>,
}

/// Every claimed entry across every root, by root and then path: the files and
/// directories a fingerprint pass reads.
///
/// Asked with the helpers `loose_chapters` shares with [`derive()`],
/// so a pass reads exactly the entries the derive takes as members or as
/// loose chapters, in a series or in none, a paused directory's rows read
/// as they were walked; and a rule edit that moves a claim moves what is read.
///
/// # Errors
///
/// Returns an error under the same conditions [`derive()`] does: the rules or
/// roots cannot be read, or a `scan_entry` row will not project.
pub fn claimed_units(conn: &Connection) -> Result<Vec<Claimed>, String> {
    let (engine, _complaints) = Engine::load(conn)?;
    let roots = crate::scan::roots(conn)?;
    let paused = crate::scan::paused(conn)?;
    let mut report = DeriveReport::default();
    let mut units = Vec::new();

    for root in &roots {
        let read = entries(conn, root.id)?;
        let shape = derived_shape(conn, &roots, root, &paused, &read)?;
        let within = roots_within(&roots, root);
        let mut seen = Vec::new();
        let mut unread = BTreeSet::new();
        for entry in read {
            if let Some(admitted) = admit(
                &engine,
                root,
                &shape,
                &within,
                entry,
                &mut report,
                &mut unread,
            ) {
                seen.push(admitted);
            }
        }
        let claims = claims_of(&seen, unread);
        for admitted in seen {
            if !admitted.claims_subtree(&claims)
                || nested_in_claim(&claims, &admitted.entry.rel_path)
            {
                continue;
            }
            let Entry {
                rel_path,
                format,
                pages,
                sha256,
                ..
            } = admitted.entry;
            units.push(Claimed {
                root_id: root.id,
                rel_path,
                format,
                pages,
                sha256,
            });
        }
    }
    Ok(units)
}

/// The series, the volume's bits and a range's last volume's bits a file's own
/// name gives it: the part of its [`GroupKey`] that numbers it in a series.
pub(crate) type NamedVolume = (Option<String>, Option<u64>, Option<u64>);

/// Each hashed file's [`NamedVolume`], by digest, as [`grouped`] files it: by
/// the rules alone, before a copy link, a join or a follow moves it, and
/// whatever a person set on its work. It is what `copy_sets::by_content`
/// compares of two copies, which the stored work cannot say once its file has
/// moved. In [`Mode::Early`], so it hashes and writes nothing.
///
/// # Errors
///
/// As [`derive()`]'s: the rules, the roots or a `scan_entry` row cannot be
/// read.
pub(crate) fn named_volumes(conn: &Connection) -> Result<HashMap<String, NamedVolume>, String> {
    let setup = setup(conn, &[])?;
    let (grouped, _) = grouped_unwritten(conn, &setup)?;
    let mut named = HashMap::new();
    for ((series, volume, through, _), group) in grouped.groups {
        for file in group.editions.into_values().flatten() {
            named.insert(file.sha256, (series.clone(), volume, through));
        }
    }
    Ok(named)
}

/// [`grouped`] in [`Mode::Early`] without its one write, for a reader: a
/// listing's connection refuses one, and nothing but a derive may rename a
/// series. Each group is named as the next derive names it. With them, whether
/// that derive would first write such a name ([`runs::waits_to_carry`]): what
/// looks a series up by its row answers for that derive only where it would not.
fn grouped_unwritten(conn: &Connection, setup: &Setup) -> Result<(Grouped, bool), String> {
    let Setup {
        engine,
        roots,
        frozen,
        ..
    } = setup;
    let mut report = DeriveReport::default();
    let input = read_input(conn, engine, roots, frozen, &Unwatched, &mut report, false)?;
    let (to_classify, mut runs) = finished(input)?;
    let is_named_later = runs::waits_to_carry(conn, roots, &mut runs)?;
    let input = (to_classify, runs);
    let grouped = grouped_from(conn, setup, &Unwatched, Mode::Early, input, &mut report)?;
    Ok((finished(grouped)?, is_named_later))
}

/// What an unwatched step of the grouping answers, which nothing cancels.
fn finished<T>(outcome: Outcome<T>) -> Result<T, String> {
    match outcome {
        Outcome::Done(done) => Ok(done),
        Outcome::Cancelled(step) => Err(format!("the grouping stopped while {}", step.as_str())),
    }
}

/// The path of each file that `rule`, once saved, would take out of the volume
/// it is in. Derive's own steps answer it, as things stand and then under the
/// rule, so whatever moves a file there (a join undone, a copy set parted, a
/// directory no longer followed) moves it here. The rule is rolled back. In
/// [`Mode::Early`], so it opens no file: `None` where one waits to be hashed,
/// as only the derive that reads it can say where it goes.
///
/// # Errors
///
/// As [`derive()`]'s, or if the store refuses the rule or its rollback.
pub(crate) fn moved_by_rule(
    conn: &Connection,
    rule: &crate::rules::NewRule,
) -> Result<Option<BTreeSet<String>>, String> {
    let filed = before_and_under(conn, rule, volumes_filed)?;
    Ok(filed.map(|(before, after)| {
        before
            .difference(&after)
            .map(|(path, _)| path.clone())
            .collect()
    }))
}

/// The title that is split into runs as things stand and that `rule`, once
/// saved, would make one series again. The rule is rolled back. Read from the
/// names alone, so a file that waits to be hashed withholds nothing.
///
/// Not [`moved_by_rule`]: a rule that ends no split can move files too, as a
/// key it frees lets one join another volume.
///
/// # Errors
///
/// As [`moved_by_rule`]'s.
pub(crate) fn split_ended_by(
    conn: &Connection,
    rule: &crate::rules::NewRule,
) -> Result<Option<String>, String> {
    let titles = before_and_under(conn, rule, |conn| {
        let setup = setup(conn, &[])?;
        let runs = runs_of_store(conn, &setup.engine, &setup.roots, &setup.frozen)?;
        let split: BTreeSet<String> = runs.split().keys().cloned().collect();
        Ok(Some(split))
    })?;
    Ok(titles.and_then(|(before, after)| before.difference(&after).next().cloned()))
}

/// What `ask` answers as things stand and then under `rule`, which is rolled
/// back with whatever `ask` wrote. `None` where either answer is.
fn before_and_under<T>(
    conn: &Connection,
    rule: &crate::rules::NewRule,
    ask: impl Fn(&Connection) -> Result<Option<T>, String>,
) -> Result<Option<(T, T)>, String> {
    let failed = |e: rusqlite::Error| format!("trying a rule on `{}`: {e}", rule.pattern);
    let tx = rusqlite::Transaction::new_unchecked(conn, rusqlite::TransactionBehavior::Immediate)
        .map_err(failed)?;
    let Some(before) = ask(&tx)? else {
        return Ok(None);
    };
    crate::rules::create(&tx, rule)?;
    let after = ask(&tx)?;
    tx.rollback().map_err(failed)?;
    Ok(after.map(|after| (before, after)))
}

/// The path of each file a derive would file in a volume, shown or a spare,
/// and that volume. `None` where a file waits to be hashed, which is in no
/// group. It names series' rows as a derive does ([`runs::carry`]), so its
/// caller rolls back.
fn volumes_filed(conn: &Connection) -> Result<Option<BTreeSet<(String, GroupKey)>>, String> {
    let setup = setup(conn, &[])?;
    let mut report = DeriveReport::default();
    let grouped = grouped(conn, &setup, &Unwatched, Mode::Early, &mut report)?;
    let Grouped {
        groups,
        waiting,
        runs,
        ..
    } = finished(grouped)?;
    if !waiting.entries.is_empty() || !waiting.keys.is_empty() {
        return Ok(None);
    }
    let picked = copy_sets::pick(
        conn,
        groups,
        &setup.frozen,
        &Unwatched,
        Mode::Early,
        &mut report,
    )?;
    let lost = Some(runs::Lost {
        runs: &runs,
        roots: &setup.roots,
    });
    let (groups, _) = joins::apply(conn, picked.groups, &picked.moved, lost, &mut report)?;
    let placed =
        placement::place_chapters(conn, groups, &setup, &Unwatched, Mode::Early, &mut report)?;
    let mut filed = BTreeSet::new();
    for (key, group) in &placed.groups {
        if group.volume.is_none() {
            continue;
        }
        for shown in group.editions.values().flatten() {
            let spares = shown.spares.iter().map(|spare| &spare.candidate);
            for file in std::iter::once(shown).chain(spares) {
                filed.insert((file.path.clone(), key.clone()));
            }
        }
    }
    Ok(Some(filed))
}

/// What derive would refuse of each of `pairs` were it accepted alone, from
/// one reading of the library for all of them. Where nothing waits for a
/// derive it is the refusal a preview names; a pair left out joins, or a set
/// of copies to measure first could change its answer
/// ([`joins::Heights::waits`]). In [`Mode::Early`], so it hashes, measures
/// and writes nothing and needs no lease. `None` where a file waits to be
/// hashed, which only a derive reads, or a series for the name of its run,
/// which only a derive writes.
///
/// # Errors
///
/// As [`derive()`]'s.
pub fn refused_if_accepted(
    conn: &Connection,
    pairs: &[i64],
) -> Result<Option<HashMap<i64, RefusedJoin>>, String> {
    let failed = |e: rusqlite::Error| format!("reading what derive would refuse: {e}");
    let _snapshot = crate::one_snapshot(conn).map_err(failed)?;
    let setup = setup(conn, &[])?;
    let (grouped, is_named_later) = grouped_unwritten(conn, &setup)?;
    let Grouped {
        groups,
        waiting,
        runs,
        ..
    } = grouped;
    if !waiting.entries.is_empty() || !waiting.keys.is_empty() || is_named_later {
        return Ok(None);
    }
    let lost = runs::Lost {
        runs: &runs,
        roots: &setup.roots,
    };
    let stored = crate::matches::pairs(conn)?;
    let asked: Vec<crate::matches::Pair> = stored
        .iter()
        .filter(|pair| pairs.contains(&pair.id))
        .cloned()
        .map(|mut pair| {
            pair.decision = Some(crate::matches::Decision::Accepted);
            pair
        })
        .collect();
    // Every pick below starts from `groups`, so what one looks up of them
    // serves the next.
    let mut standings = joins::Standings::default();
    let mut pick = |accepting| {
        let groups = groups.clone();
        copy_sets::pick_accepting(conn, groups, &setup.frozen, accepting, &mut standings)
    };
    let (picked, _) = pick(None)?;
    let heights = joins::Heights::read(conn, &picked, &stored)?;
    let mut asking = joins::Asked::read(conn, &picked.groups, &stored, lost)?;
    let linking = copy_sets::linking(conn, &groups, &asked)?;
    let mut refused = HashMap::new();
    for pair in &asked {
        // A lone file is never measured, so a set this pair alone would make
        // stays unmeasured while the pair is open, and a file that does not
        // read stays so for good: neither may hide the other pairs' answers.
        // A pair that links two copies changes the pick, so it takes its own.
        let why = if linking.contains(&pair.id) {
            let (picked, unlinked) = pick(Some(pair.id))?;
            if joins::Heights::read(conn, &picked, &stored)?.waits(pair) {
                None
            } else if let Some(why) = unlinked.into_iter().find(|one| one.pair == pair.id) {
                Some(why)
            } else {
                joins::Asked::read(conn, &picked.groups, &stored, lost)?.refused(conn, pair)?
            }
        } else if heights.waits(pair) {
            None
        } else {
            asking.refused(conn, pair)?
        };
        refused.extend(why.map(|why| (pair.id, why)));
    }
    Ok(Some(refused))
}

/// Every `(root id, rel_path)`, across every root, that the rules currently
/// resolve to `series`, a run's name where its title splits: every
/// `scan_entry` there [`admit`] would place in this series, with unreadable
/// entries refused by that function and an entry in no series in no answer.
///
/// **Shared with `proposals::accept` so rule previews use the derive's
/// inputs.** Reading the series' own `sort_title` as the answer to "which paths
/// belong to this series" rests on reasoning that the directory rule names a
/// series after the directory holding a book, so the title *is* that name.
/// **False whenever a higher-ordinal rule decides the series first** — seeded
/// rule 4 exists precisely because a filename sometimes repeats the series
/// where the directory does not. Reading `admit`'s own resolution here, rather
/// than re-deriving "which series does this path belong to" a second way in
/// `proposals.rs`, is what keeps this answer and `derive`'s own from being able
/// to disagree.
///
/// **The root id travels with the path** so `proposals::accept` can scope the
/// rule it writes to the one root the subject's own material actually lives
/// under — a `prefix` rule with `root_id` NULL applies to every root
/// forever, including one added after the accept, sharing nothing with the
/// subject beyond a directory name that happens to match.
///
/// Every admitted path counts, since `accept` needs to know where the series'
/// material lives even when an entry did not become a member.
///
/// **Across every library.** A subject spread over two libraries' directories
/// is answered with both, so `proposals::common_directory_pattern` refuses it.
///
/// # Errors
///
/// Returns an error under the same conditions [`derive()`] does: the rules or
/// roots cannot be read, or a `scan_entry` row will not project.
pub(crate) fn rel_paths_for_series(
    conn: &Connection,
    series: &str,
) -> Result<Vec<(i64, String)>, String> {
    Ok(rel_paths_by_series(conn, &BTreeSet::from([series]))?
        .remove(series)
        .unwrap_or_default())
}

#[cfg(test)]
thread_local! {
    /// How many times [`rel_paths_by_series`] has run **on the calling
    /// thread**, in this test process. The one-sweep guarantee its own doc
    /// describes is checked by counting calls, not by a signature:
    /// `proposals::side` holds a `Connection` and `proposals::offered_rule`
    /// holds a `Connection` and a `&str`, and either could call
    /// [`rel_paths_for_series`] again with no signature change at all.
    ///
    /// Thread-local, not a shared `static`, because libtest runs `#[test]`
    /// functions concurrently on a thread pool: a single process-wide
    /// counter would also count another test's `evidence`/`preview` landing
    /// inside the same reset-then-read window on a different thread. Nothing
    /// here calls `rel_paths_by_series` from a second thread, so a
    /// thread-local count is exact for whichever test resets and reads it,
    /// regardless of what else the suite is doing.
    pub(crate) static REL_PATHS_BY_SERIES_CALLS: std::cell::Cell<usize> =
        const { std::cell::Cell::new(0) };
}

// Thread-local for the reason `REL_PATHS_BY_SERIES_CALLS` gives.
#[cfg(test)]
thread_local! {
    /// The rel_path of each file [`digest`] opens, on the calling thread.
    pub(crate) static DIGEST_OPENS: std::cell::RefCell<Vec<String>> =
        const { std::cell::RefCell::new(Vec::new()) };
    /// The rel_path of each folder [`bytes_to_hash`] lists, on the calling thread.
    pub(crate) static FOLDER_SIZINGS: std::cell::RefCell<Vec<String>> =
        const { std::cell::RefCell::new(Vec::new()) };
    /// How many times [`held_work`] has run on the calling thread.
    pub(crate) static HELD_WORK_CALLS: std::cell::Cell<usize> =
        const { std::cell::Cell::new(0) };
}

/// What [`rel_paths_by_series`] answers: each title asked about, with the
/// `(root id, rel_path)` of every entry that resolves to it.
pub(crate) type RelPathsBySeries = BTreeMap<String, Vec<(i64, String)>>;

/// [`rel_paths_for_series`] for several series in **one** pass.
///
/// Each series is asked about by title, and is answered from every root.
/// Every title asked about is a key of the answer, holding an empty `Vec`
/// where nothing resolved to it — "no entries" is an answer here, not an
/// absence.
///
/// **The pass is what costs, not the filter.** Each call compiles every rule
/// in the library ([`Engine::load`]), reads every root, `SELECT`s every
/// `scan_entry` row under each, and resolves every one of them; deciding
/// whether the series that came back is one of two rather than one of one is
/// free beside it. `proposals::evidence` asks about both ends of a proposal
/// at once, so it pays for the whole sweep once rather than twice.
pub(crate) fn rel_paths_by_series(
    conn: &Connection,
    series: &BTreeSet<&str>,
) -> Result<RelPathsBySeries, String> {
    #[cfg(test)]
    REL_PATHS_BY_SERIES_CALLS.with(|c| c.set(c.get() + 1));
    let (engine, _complaints) = Engine::load(conn)?;
    let roots = crate::scan::roots(conn)?;
    let paused = crate::scan::paused(conn)?;
    let mut found: RelPathsBySeries = series
        .iter()
        .map(|title| ((*title).to_string(), Vec::new()))
        .collect();

    for (root, Walked { seen, .. }) in walk_store(conn, &engine, &roots, &paused)? {
        for admitted in seen {
            if let Some(series) = &admitted.series
                && let Some(paths) = found.get_mut(series)
            {
                paths.push((root.id, admitted.entry.rel_path));
            }
        }
    }
    for paths in found.values_mut() {
        paths.sort();
    }
    Ok(found)
}

pub use fill::{Cadence, derive_filling, derive_filling_at};

pub(crate) mod copy_sets;
#[cfg(test)]
pub(crate) use copy_sets::WORKS_HOLDING_FILES;
mod fill;
pub mod issues;
pub(crate) mod joins;
mod placement;
mod reading;
mod runs;
mod series_fold;
pub(crate) mod spreads;
mod strays;

#[cfg(test)]
mod chapter_tests;
// What the copies list's tests of a chapter placed by its pages are built on,
// so they read placement's own fixture and pair rather than copies of them.
#[cfg(test)]
pub(crate) use chapter_tests::{matching_off, shelved_in};
#[cfg(test)]
pub(crate) use placement::tests::{
    beside_its_volume, copies_in_entry, copy_anchored, copy_pair, partly_paired, span_at,
    two_copies_of_v01, volume_pair,
};
#[cfg(test)]
mod rekey_tests;
#[cfg(test)]
pub(crate) mod tests;
#[cfg(test)]
mod titletree_tests;
