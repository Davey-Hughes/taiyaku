//! Where a work's hand-fixed metadata lives on disk, and how it is found
//! again. Build design §12.
//!
//! `<stem>.library.json` beside a sidecar is the store spec §4.4's answer, and
//! it answers only for a work that has a sidecar. `import::scanned` leaves
//! `sidecar_path` NULL **by design** — one `taiyaku.json` per work directory
//! cannot describe fourteen volumes sitting beside each other
//! (`derive::Candidate::path`'s own doc comment) — so a scanned work would have
//! nowhere at all to keep the part nothing can re-derive. That is what this
//! module gives it:
//!
//! ```text
//! <root>/.taiyaku/<content_key>.library.json
//! ```
//!
//! **Dotted, so the scanner never has to be taught to ignore it.**
//! `scan.rs`'s `measure_dir` skips every entry whose name begins with `.`, and
//! `watch.rs`'s own probe file already relies on that. An exclusion list would
//! have been a second thing to keep in step with this one.
//!
//! **Inside a root**, because the claim being kept is the store spec §4.4's:
//! losing the database costs a rescan rather than costing the organisational
//! work. A file that lives with the machine rather than with the library does
//! not keep that claim.
//!
//! **Keyed by `content_key`**, per §4.1 — identity is content, path is a hint.
//! [`crate::identity::content_key`] hashes the hub edition's members alone,
//! and its own doc comment records that the hub is fixed when the work is
//! created *so that* adding an edition does not change a work's identity. So
//! this address survives every file being renamed, the library being remounted
//! somewhere else, and editions being added — which is the whole list of
//! things that actually happen to a library.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use rusqlite::{Connection, OptionalExtension};

/// The directory, inside a root, that holds documents taiyaku owns.
pub(crate) const DIR: &str = ".taiyaku";

/// Where this work's `<content_key>.library.json` belongs, or `None` when the
/// work has no member under any root.
///
/// **The hub edition's first member that still names a root decides the
/// root** — not simply its first member. A `Group` collects entries across
/// every root of one library, so "which root" has a single answer only at
/// member level — the same reasoning `member.root_id`'s own comment in
/// migration 6 gives for that column existing. `member.root_id` is `ON DELETE SET NULL`, so a hub
/// edition can mix members with a root and members without one, and the
/// query orders by ordinal and skips rootless members rather than assuming
/// the first member by ordinal always has one.
///
/// `None` is the ordinary answer for a work imported from a sidecar: it has a
/// `sidecar_path`, so `<stem>.library.json` beside it is already its home and
/// `export::work` already writes it.
///
/// # Errors
///
/// Returns an error if `work_id` names no work, or if SQLite fails.
pub fn path_for(conn: &Connection, work_id: i64) -> Result<Option<PathBuf>, String> {
    let content_key: String = conn
        .query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [work_id],
            |row| row.get(0),
        )
        .map_err(|e| format!("reading the content key of work {work_id}: {e}"))?;

    let root: Option<String> = conn
        .query_row(
            "SELECT root.path
               FROM member
               JOIN edition ON edition.id = member.edition_id
               JOIN work    ON work.id    = edition.work_id
               JOIN root    ON root.id    = member.root_id
              WHERE work.id = ?1 AND edition.key = work.hub
              ORDER BY member.ordinal
              LIMIT 1",
            [work_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| format!("reading the root of work {work_id}: {e}"))?;

    Ok(root.map(|root| PathBuf::from(root).join(DIR).join(file_name(&content_key))))
}

/// The name of the document kept under `content_key`, inside a root's
/// `.taiyaku`.
pub(crate) fn file_name(content_key: &str) -> String {
    format!("{content_key}.library.json")
}

/// Whether the root this work's hub edition sits under keeps documents.
///
/// `None` when no member of the hub edition names a root — the same condition
/// [`path_for`] answers `None` for, and for the same reason: there is no root
/// to ask. Resolved by the same "first member by ordinal that still names a
/// root" rule, so the two functions cannot disagree about which root a work
/// belongs to.
///
/// **A second query rather than widening [`path_for`]'s return type**, which
/// would have moved every one of its call sites to answer a question only
/// `save` asks: `reconcile` already holds a `Root` and reads
/// `Root::keeps_documents` off it directly.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn root_keeps_documents(conn: &Connection, work_id: i64) -> Result<Option<bool>, String> {
    conn.query_row(
        "SELECT root.keeps_documents
           FROM member
           JOIN edition ON edition.id = member.edition_id
           JOIN work    ON work.id    = edition.work_id
           JOIN root    ON root.id    = member.root_id
          WHERE work.id = ?1 AND edition.key = work.hub
          ORDER BY member.ordinal
          LIMIT 1",
        [work_id],
        |row| row.get::<_, bool>(0),
    )
    .optional()
    .map_err(|e| format!("reading whether work {work_id}'s root keeps documents: {e}"))
}

/// What [`save`] did.
///
/// `path` is `None` for either of two unrelated reasons — see
/// [`Self::keeps_documents`] for how a caller tells them apart. One is a work
/// with no address at all: an imported work, whose document belongs beside
/// its sidecar and is written by [`crate::export::work`]. The other is a
/// scanned work whose root has declined to keep documents at all — there is
/// an address `path_for` could name, but nothing is owed at it. `persisted`
/// is `false` when an address existed and the write did not land (a read-only
/// root, or a newer document left as it is), which is not an error: see [`save`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Saved {
    pub path: Option<PathBuf>,
    pub persisted: bool,
    /// Why the document did not reach the disk, when it did not — the
    /// `io::Error`'s own message, naming the path, or that a newer taiyaku wrote it.
    ///
    /// **A bool alone would not be honest enough.**
    /// `taiyaku_read::atomic::write` is built to distinguish a staging
    /// failure from a rename failure and to name the exact path (its O29
    /// comment); collapsing that to `false` would throw away the only thing a
    /// caller could act on. Not failing the edit is what a read-only root
    /// requires — discarding the reason is not.
    pub why: Option<String>,
    /// Whether the root this work sits under keeps documents at all —
    /// **three states, and the third is why this is not a `bool`.**
    ///
    /// `Some(true)` is a root that keeps them; `Some(false)` is one that
    /// declined, so nothing was owed and [`Self::persisted`] is `true` with
    /// no [`Self::why`]; `None` is a work with no rooted member, an imported
    /// work whose document belongs beside its sidecar and whose [`Self::path`]
    /// is `None` for that entirely different reason.
    ///
    /// A plain `bool` would have made the third case read as the first, which
    /// is the conflation `path`'s own `None` already carries two of.
    pub keeps_documents: Option<bool>,
}

/// Project this work's hand-fixed metadata and write it to [`path_for`]'s
/// address — unless the root declines documents, so nothing is written, or a
/// newer taiyaku wrote the document there, so it is left as it is (O264) —
/// then record the `LIBRARY` marker, except over that newer document.
///
/// **Bar a newer document in a root that keeps documents, the marker is
/// recorded whether or not the file lands, deliberately, even with no address.**
/// It is the same marker `derive::write_work`'s own read-back arms, and it
/// means one thing only: **this work's document has been read back from disk,
/// so do not read it again.** Migration 011 answers "do not overwrite" per
/// field, with a `_hand` column each, so the marker carries none of it (O80).
///
/// An edit made against a read-only root is still an edit the next scan must
/// not revert; so is one made against an imported work, whose sidecar leaves
/// [`path_for`] answering `None` — [`Saved::path`] is `None` there too, but the
/// marker is recorded regardless. What is lost in both cases is durability,
/// and [`Saved::persisted`] is how a caller reports that rather than
/// discovering it later.
///
/// A root that has declined to keep documents produces a third `None` path,
/// for a reason neither of those two share: nothing was owed, so nothing is
/// lost, and [`Saved::persisted`] is `true` rather than reporting a
/// durability failure that never happened — see the branch below and
/// [`Saved::keeps_documents`] for why a caller can still tell it apart from
/// the other two.
///
/// A document that projects empty removes the file instead of writing an empty
/// one, matching `export::work`'s own write-or-remove decision. There is
/// nothing to remove when there is no address either, so an unedited work
/// with no address takes neither branch below and simply records no marker,
/// same as an unedited work that has one.
///
/// # Errors
///
/// Returns an error if `work_id` names no work, if projecting the document
/// fails, or if recording the marker fails. **Not** if the write fails: that
/// is `persisted: false`.
///
/// # Panics
///
/// Panics if an address [`path_for`] answers has no parent directory. It
/// cannot: each is a file name joined onto the root's `DIR`.
pub fn save(conn: &Connection, work_id: i64) -> Result<Saved, String> {
    let keeps_documents = root_keeps_documents(conn, work_id)?;
    let doc = crate::librarydoc::of(conn, work_id)?;

    // **A root that keeps no documents is not a failed write.** Nothing was
    // owed, so nothing is missing: `persisted` is `true` and `why` is `None`,
    // and the caller tells this apart from a write that landed by
    // `keeps_documents` rather than by guessing from `path`. Reporting
    // `persisted: false` here was the alternative — literally true, since
    // there is no file — and it was rejected because it makes every save on a
    // default install carry the "not durable" note, turning a real signal
    // into permanent furniture.
    //
    // The marker below is still recorded. It means "this work's document has
    // been absorbed", which stays true when there was never one to absorb,
    // and `derive::write_work`'s read-back guard reads it before deciding
    // whether to call `load` at all.
    //
    // `path_for` is resolved below this return, not above it: a default
    // install takes this branch on every save, and an address this branch
    // never reads is wasted work, not caution.
    if keeps_documents == Some(false) {
        crate::migrate::record_absorbed(conn, work_id, crate::migrate::LIBRARY, !doc.is_empty())?;
        return Ok(Saved {
            path: None,
            persisted: true,
            why: None,
            keeps_documents,
        });
    }

    let path = path_for(conn, work_id)?;

    // **A newer taiyaku's document is left as it is** (O264): this build would
    // rewrite or remove it from rows, dropping every field it has no column
    // for, so the guard comes before both. The rows keep the edit and `why`
    // says the file did not. Returning before the marker leaves it as the
    // read-back left it, so this build goes on reporting the document in
    // `DeriveReport::unreadable_hand` and a build that can read it reads it
    // back.
    if let Some(path) = &path
        && let Some(declared) = crate::migrate::declared_version(path, "taiyaku_library")
        && declared > u64::from(crate::librarydoc::VERSION)
    {
        return Ok(Saved {
            path: Some(path.clone()),
            persisted: false,
            why: Some(format!(
                "{}: a newer taiyaku wrote this document (taiyaku_library {declared}; this build \
                 writes {}), so it was left as it is",
                path.display(),
                crate::librarydoc::VERSION
            )),
            keeps_documents,
        });
    }

    let (persisted, why) = match &path {
        // No address to write to at all — an imported work, whose document
        // already lives beside its sidecar rather than under a root's
        // `.taiyaku`. Nothing here is durable, and there is no path to name a
        // failure against, so `why` stays `None` — see `edit_work`'s own doc
        // comment in `taiyaku-serve` for the asymmetry that leaves in the
        // answer a caller sees.
        None => (false, None),
        Some(path) if doc.is_empty() => match std::fs::remove_file(path) {
            Ok(()) => (true, None),
            // **Nothing there is the ordinary case, not a failure**, and it is
            // the common one: every work that has never been hand-edited takes
            // this branch. `export::work` draws the same line for the same
            // reason — "nothing there is the ordinary case […] and is not a
            // removal to report" — and reporting `persisted: false` for it
            // would tell a caller the library is not durable whenever there
            // was simply nothing to do.
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => (true, None),
            Err(e) => (false, Some(format!("{}: {e}", path.display()))),
        },
        Some(path) => {
            // The parent is created here rather than at root registration: a
            // root that never holds a hand edit never grows a `.taiyaku`
            // directory, and a directory nothing writes into is a directory
            // that reads as unexplained the first time someone finds it in
            // their library.
            let parent = path.parent().expect("an address always has a directory");
            match std::fs::create_dir_all(parent)
                .map_err(|e| format!("{}: {e}", parent.display()))
                .and_then(|()| taiyaku_read::atomic::write(path, doc.to_json().as_bytes(), "json"))
            {
                Ok(()) => (true, None),
                Err(why) => (false, Some(why)),
            }
        }
    };

    // **`!doc.is_empty()`, not `persisted`.** The marker answers "has this
    // library absorbed this document", and it has: the rows are written
    // whether or not the file reached the disk — or whether there was ever a
    // disk to reach — and the guard must be armed either way. Passing
    // `persisted` here would leave a read-only root's edit, or a no-address
    // work's edit, unprotected, which is the exact case this function's own
    // doc comment promises it is not. The empty document is the one that
    // records `false` — there is nothing left to protect, so derivation
    // should resume, which is the same write-or-remove symmetry
    // `export::work` keeps.
    crate::migrate::record_absorbed(conn, work_id, crate::migrate::LIBRARY, !doc.is_empty())?;

    Ok(Saved {
        path,
        persisted,
        why,
        keeps_documents,
    })
}

/// Read the document at this work's address, if there is one there.
///
/// `Ok(None)` for a work with no address and for an address with no file —
/// both are the ordinary case and neither is a failure. A file that exists and
/// cannot be read or parsed **is** an error: it is somebody's organisational
/// work, and silently deriving over it is the outcome this whole module exists
/// to prevent.
///
/// **The path comes back with the document.** `derive::write_work`'s
/// read-back applies what this returns and may fail doing so —
/// `librarydoc::apply`'s own errors name a `work_id` and a `series_id`, never
/// a file — so the caller needs the address to report an apply failure the
/// same way it reports a read or parse failure. Handing it back here, where
/// it was already computed, is what lets both arms be formatted identically;
/// the alternative, re-deriving the address at the report site, would make a
/// message's honesty depend on two call sites agreeing.
///
/// # Errors
///
/// Returns an error if `work_id` names no work, if the file exists and cannot
/// be read, or if it is not a readable library document.
pub fn load(
    conn: &Connection,
    work_id: i64,
) -> Result<Option<(PathBuf, crate::librarydoc::LibraryDoc)>, String> {
    let Some(path) = path_for(conn, work_id)? else {
        return Ok(None);
    };
    if !path.is_file() {
        return Ok(None);
    }
    let text = std::fs::read_to_string(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = crate::librarydoc::LibraryDoc::from_json(&text)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(Some((path, doc)))
}

/// Refuse, in [`taiyaku_core::refuse_newer`]'s words and naming the file, when
/// the document at this work's address declares a version above the one this
/// build writes. A stamp asks before it moves the digests the document keys
/// members by: [`save`] leaves such a document as it is, naming the old ones,
/// and so does a root that declines documents, so it asks whatever the root.
///
/// # Errors
///
/// Returns that refusal, or an error if the work's address cannot be read.
pub(crate) fn refuse_newer(conn: &Connection, work_id: i64) -> Result<(), String> {
    let Some(path) = path_for(conn, work_id)? else {
        return Ok(());
    };
    if let Some(declared) = crate::migrate::declared_version(&path, "taiyaku_library") {
        // Past `u32` is newer than any build, so it is named at the largest.
        let declared = u32::try_from(declared).unwrap_or(u32::MAX);
        taiyaku_core::refuse_newer("taiyaku_library", declared, crate::librarydoc::VERSION)
            .map_err(|why| format!("{}: {why}", path.display()))?;
    }
    Ok(())
}

/// Re-key the hand document at `path` in place: each member it names by an
/// old digest in `moved` takes the new one and nothing else changes, so an
/// edit made in the file survives (O44 leaves that to the person). Answers
/// whether the re-keyed document was written. A file that is missing, is not
/// a library document this build reads, or names no moved digest is left as
/// it is. Whatever the root: a rebuilt library reads the file either way.
pub(crate) fn rekey(path: &Path, moved: &BTreeMap<String, String>) -> bool {
    let Ok(text) = std::fs::read_to_string(path) else {
        return false;
    };
    if crate::librarydoc::LibraryDoc::from_json(&text).is_err() {
        return false;
    }
    let Ok(mut doc) = serde_json::from_str::<serde_json::Value>(&text) else {
        return false;
    };
    let mut renamed = Vec::new();
    let members = doc
        .get_mut("members")
        .and_then(serde_json::Value::as_array_mut);
    for member in members.into_iter().flatten() {
        let Some(sha256) = member.get_mut("sha256") else {
            continue;
        };
        let Some(old) = sha256.as_str().map(str::to_owned) else {
            continue;
        };
        if let Some(new) = moved.get(&old) {
            *sha256 = serde_json::Value::String(new.clone());
            renamed.push((old, new.clone()));
        }
    }
    if renamed.is_empty() {
        return false;
    }
    // The file's own text with only those strings replaced keeps its layout
    // and key order, so it diffs as the one change; where that text reads as
    // anything else (a digest quoted elsewhere), the document is written whole.
    let mut patched = text;
    for (old, new) in &renamed {
        patched = patched.replace(&format!("\"{old}\""), &format!("\"{new}\""));
    }
    let reread = serde_json::from_str::<serde_json::Value>(&patched).ok();
    let out = if reread.as_ref() == Some(&doc) {
        patched
    } else {
        match serde_json::to_string_pretty(&doc) {
            Ok(whole) => whole,
            Err(_) => return false,
        }
    };
    taiyaku_read::atomic::write(path, out.as_bytes(), "json").is_ok()
}

/// Move the document at `old` to this work's address, after the change that
/// moved the address commits: a rollback that left the file moved would
/// strand it where the database never pointed. **Never overwrites:** a file
/// already there stays, as does the one at `old`, which [`reconcile`] reports
/// while it lies under a root and a removal reports once it does not. A move
/// into another directory needs that directory's root to keep documents, so a
/// root that declined them is given no `.taiyaku`; a rename within one
/// directory, as most rekeys are, creates nothing and needs none.
///
/// # Errors
///
/// Returns an error if SQLite fails resolving the new address. **Not** if the
/// work is gone, nor if the rename fails: what stays is left where it was, for
/// the caller to report.
pub fn rename_from(conn: &Connection, work_id: i64, old: &Path) -> Result<bool, String> {
    // A hand-back's derive can fold the work away before this runs, and
    // `path_for` refuses a work that is not there.
    let exists = conn
        .query_row("SELECT 1 FROM work WHERE id = ?1", [work_id], |_| Ok(()))
        .optional()
        .map_err(|e| format!("reading work {work_id}: {e}"))?
        .is_some();
    if !exists {
        return Ok(false);
    }
    let Some(new_path) = path_for(conn, work_id)? else {
        return Ok(false);
    };
    let Some(dir) = new_path.parent() else {
        return Ok(false);
    };
    if !old.is_file() || new_path.exists() {
        return Ok(false);
    }
    if old.parent() != Some(dir) {
        if root_keeps_documents(conn, work_id)? != Some(true) {
            return Ok(false);
        }
        if std::fs::create_dir_all(dir).is_err() {
            return Ok(false);
        }
    }
    Ok(std::fs::rename(old, &new_path).is_ok())
}

/// Remove the document at this work's address where the root keeps documents: the root
/// `or_at` is in, for a work that has no file. The rows hold what it says, so [`reconcile`] writes it again if
/// the change that moves the address is rolled back. One a newer taiyaku wrote stays
/// (O264), as does one that cannot be removed.
///
/// # Errors
///
/// Returns an error if SQLite fails resolving the address.
pub(crate) fn withdraw(conn: &Connection, work_id: i64, or_at: i64) -> Result<(), String> {
    let keeps = match root_keeps_documents(conn, work_id)? {
        Some(keeps) => Some(keeps),
        None => root_keeps_documents(conn, or_at)?,
    };
    if keeps != Some(true) {
        return Ok(());
    }
    let key: String = conn
        .query_row(
            "SELECT content_key FROM work WHERE id = ?1",
            [work_id],
            |row| row.get(0),
        )
        .map_err(|e| format!("reading the content key of work {work_id}: {e}"))?;
    let beside = match path_for(conn, work_id)? {
        Some(path) => Some(path),
        None => path_for(conn, or_at)?,
    };
    if let Some(path) = beside.map(|path| path.with_file_name(file_name(&key)))
        && crate::migrate::declared_version(&path, "taiyaku_library")
            .is_some_and(|declared| declared <= u64::from(crate::librarydoc::VERSION))
    {
        // What stays is reported by [`reconcile`].
        let _ = std::fs::remove_file(path);
    }
    Ok(())
}

/// The title the document at `path` carries, for an [`Orphan`]: `None` where
/// it carries none or cannot be read, since the file is reported either way.
pub(crate) fn title_in(path: &Path) -> Option<String> {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|text| crate::librarydoc::LibraryDoc::from_json(&text).ok())
        .and_then(|doc| doc.title)
}

/// A document under `<root>/.taiyaku` that **nothing in the library
/// addresses**: a rekey left it behind at the old `content_key`, a fold
/// absorbed the work it belonged to, or a removal could not carry it out of a
/// removed directory's `.taiyaku`, which no root's [`reconcile`] reads.
///
/// **Not** a document a live work still addresses whose root has simply
/// declined to keep it — that is [`Declined`]. `expected.get(&path)` answers
/// `Some` for exactly that case: a work stays marked `absorbed = 1` after its
/// root's `keeps_documents` is turned off, so the file is still addressed by a
/// real `work_id`, and it is the file `hand::load` — deliberately not gated on
/// `keeps_documents`, so a rebuilt database can still read it back — reads its
/// title from on the very same pass. Migration 012 defaults every existing
/// root's `keeps_documents` off, so classifying such a file here would report
/// *every* hand document in the library as an orphan on the first derive after
/// upgrading. "No work owes it" reads as "stranded, act on it" in a project
/// where an orphan means exactly that, and the plausible action is deleting
/// the only copy of a person's organisational work outside the database.
/// `reconcile` therefore branches on `expected.get(&path)` rather than gating
/// the lookup on `root.keeps_documents`, so a file something still addresses
/// can never reach this arm merely because its root opted out.
///
/// **The title travels with the path because the path is a hash.** The
/// filename is the `content_key` the document was written under, which no
/// person reads a work from; and a title-only document — the common case,
/// and the one the metadata editor's single control produces — carries no
/// series, no volume and no member digests either (O80). So there is no route
/// back to a work from the file's contents, and the title is the one thing in
/// a report a person can act on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Orphan {
    pub path: PathBuf,
    /// `None` for a document that carries no title — one correcting only a
    /// series or an edition label. Reported anyway: the file is still
    /// somebody's work and still unreachable.
    pub title: Option<String>,
    /// The work that absorbed the one this document belonged to, when a fold
    /// is why it is orphaned.
    ///
    /// **Named, never moved.** `fold::absorb` could instead have carried the
    /// orphaned document itself onto the target — but the target work may
    /// already hold its own hand document, and a fold has no basis for
    /// deciding whose correction is right; `fold::absorb`'s own doc comment
    /// refuses a colliding note id for the identical reason, "the id is one
    /// the reader's own sidecar names, and rewriting it silently is worse
    /// than declining." A hand-set title is the same kind of thing. So this
    /// carries only where to look — `reconcile` cannot fill it in, because it
    /// runs per root and never sees a fold; only [`crate::derive::derive`]
    /// watches both the fold and the sweep, and it is what sets this field.
    pub absorbed_into: Option<Absorbed>,
}

/// The work an orphaned document's own work folded into — see
/// [`Orphan::absorbed_into`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Absorbed {
    /// What a person types to go and look: `work.slug`, which is stable
    /// across a rescan the way the folded work's own `content_key` was not.
    pub slug: String,
    /// What a person recognises: `work.title`, printed alongside the slug
    /// because a slug alone does not say which volume this was.
    pub title: String,
}

/// A document at a work's own, correct address, whose root has simply
/// declined to keep it — `root.keeps_documents` is off, so nothing is owed
/// here, but a live work still addresses the file. Distinct from an
/// [`Orphan`]: nothing here is stranded, unreachable, or disagreeing with the
/// database — the address is exactly right, and the only thing wrong is that
/// this root does not keep what lives at it. See [`Orphan`]'s own doc comment
/// for why the two are kept apart.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Declined {
    pub path: PathBuf,
    /// `None` for a document that carries no title — see [`Orphan::title`]
    /// for why it is still worth reporting without one.
    pub title: Option<String>,
}

/// What one root's `.taiyaku` directory and the works that owe it documents
/// had to say about each other.
///
/// Four states, four answers, and only one of them is a repair — see the
/// design's §2 for why the stale case resolves to nothing. `repaired` and
/// `unwritable` partition the gaps; `orphans`, `declined` and `stale` are
/// reported and touched by nothing.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Reconciled {
    /// Gaps closed on this pass: a marked work whose document was missing and
    /// has now been written.
    pub repaired: usize,
    /// Gaps that could not be closed, each carrying the `io::Error`'s own
    /// message naming the path — [`Saved::why`]'s shape, for the same reason.
    ///
    /// **A permanently read-only root reports the same list every scan, and
    /// that is correct rather than noisy**: the condition really is still
    /// true, and the alternative — reporting it once and going quiet — would
    /// leave a library whose corrections are not durable looking like one
    /// whose corrections are.
    pub unwritable: Vec<String>,
    /// Documents nothing in the library addresses. See [`Orphan`] for the two
    /// ways that happens and why each still carries a title.
    ///
    /// **Never a document a live work still addresses.** That is
    /// [`Self::declined`], and keeping the two apart is the point — see
    /// [`Orphan`]'s own doc comment for why.
    pub orphans: Vec<Orphan>,
    /// Documents at a work's own address whose root has declined to keep
    /// them. See [`Declined`].
    pub declined: Vec<Declined>,
    /// Documents that exist at a work's address and disagree with the
    /// database. **Reported and not resolved**: the database is not
    /// automatically right, since O44 records this as the one document this
    /// project designs for hand-editing.
    ///
    /// **Always empty for a root that keeps no documents.** Computing
    /// "stale" means comparing a file against the database, and the walk
    /// below only makes that comparison on the branch gated by
    /// `root.keeps_documents` — an off root's addressed files fall to
    /// [`Self::declined`] instead, and its unaddressed files to
    /// [`Self::orphans`]. That is not a gap in coverage: a file nothing
    /// maintains cannot disagree with anything, and grading it stale as well
    /// would say the same file is two contradictory things at once. See
    /// `an_off_root_reports_an_addressed_document_as_declined_not_orphaned`
    /// for the pinned assertion.
    pub stale: Vec<String>,
}

/// Reconcile one root's `.taiyaku` directory against the works that owe it a
/// document.
///
/// **One `read_dir` per root, and it runs inside `derive`** — which already
/// walks every work and already calls [`load`] per work, so this adds one
/// directory listing to a pass that is hashing archives.
///
/// **`absorbed = 1` is the register of works that owe a document**, not the
/// presence of a file: `save` records the marker whether or not the write
/// landed, which is exactly what makes a gap detectable at all.
///
/// # Errors
///
/// Returns an error if the root's directory cannot be listed for a reason
/// other than its absence or a non-directory occupying its name, or if SQLite
/// fails. **Not** if a document cannot be written — that is
/// [`Reconciled::unwritable`].
pub fn reconcile(conn: &Connection, root: &crate::scan::Root) -> Result<Reconciled, String> {
    let mut found = Reconciled::default();
    let dir = root.path.join(DIR);

    // Every work that owes a document, with the address it owes it at.
    // Addresses outside this root belong to another root's pass — a work
    // spans roots by design, and `path_for` answers with exactly one of them.
    let mut expected: std::collections::HashMap<PathBuf, i64> = std::collections::HashMap::new();
    let mut owed: Vec<i64> = Vec::new();
    {
        let mut stmt = conn
            .prepare(
                "SELECT work_id FROM migrated_document
                  WHERE document = ?1 AND absorbed = 1
                  ORDER BY work_id",
            )
            .map_err(|e| format!("preparing the marked-work query: {e}"))?;
        let rows = stmt
            .query_map([crate::migrate::LIBRARY], |row| row.get::<_, i64>(0))
            .map_err(|e| format!("reading marked works: {e}"))?;
        for row in rows {
            owed.push(row.map_err(|e| format!("reading a marked work: {e}"))?);
        }
    }
    for work_id in owed {
        let Some(path) = path_for(conn, work_id)? else {
            // No address at all — a sidecar-imported work, whose document
            // lives beside its sidecar and is `export::work`'s to write. Out
            // of scope by design; see the design's §7.
            continue;
        };
        if path.parent() == Some(dir.as_path()) {
            expected.insert(path, work_id);
        }
    }

    // What is actually on disk under `.taiyaku`, and the orphans among it.
    //
    // **`NotFound` and `NotADirectory` both mean "nothing is listable here,"
    // not "reconcile cannot proceed" — so both fall through to the
    // gap-repair loop below with `present` left empty, rather than an early
    // return**, which would skip the gap-repair loop entirely and be wrong
    // for a root whose obstruction has just been cleared — see
    // `a_gap_is_written_on_the_next_pass`. A root that has never taken a hand
    // edit has no `.taiyaku` at all — the ordinary case, since `save` creates
    // it on first write. A plain file occupying that name — this module's own
    // fixture for a root that cannot take a document — cannot contain a
    // document either, by construction: nothing was ever able to write
    // beneath a name that is not a directory. It is `save`'s own attempt
    // below, not this listing, that discovers and names the real failure for
    // that case. Any other error (permission denied, and so on) is genuinely
    // unexpected and is not folded in the same way: swallowing it would let
    // the loop below "repair" — overwrite — a document this listing merely
    // failed to see.
    let mut present: std::collections::HashSet<PathBuf> = std::collections::HashSet::new();
    match std::fs::read_dir(&dir) {
        Ok(entries) => {
            for entry in entries {
                let entry = entry.map_err(|e| format!("{}: {e}", dir.display()))?;
                let path = entry.path();
                if !path.to_string_lossy().ends_with(".library.json") {
                    continue;
                }
                present.insert(path.clone());
                // **Gated on `root.keeps_documents`, and that gate decides
                // only whether this file is *compared*, never whether it is
                // *addressed*.** `expected.get(&path)` answers that on its
                // own merits just below, regardless of this gate. A work
                // stays marked `absorbed = 1` after its root's
                // `keeps_documents` is turned off, so `expected` still maps
                // this path to a real `work_id`, and folding that answer into
                // the gate would report every such file as stranded rather
                // than merely declined — see [`Orphan`]'s own doc comment.
                // What this gate alone protects is the comparison against
                // the database below: an off root's document is not
                // maintained, so nothing about it can meaningfully "agree"
                // or "disagree" with anything, and running the comparison
                // anyway would manufacture staleness out of a setting rather
                // than a person's edit.
                if root.keeps_documents
                    && let Some(&work_id) = expected.get(&path)
                {
                    // Present and addressed. The remaining question is
                    // whether it agrees with the database.
                    //
                    // **`updated` is normalised before the comparison, and
                    // must be.** `librarydoc::of`'s own doc comment records
                    // that it is stamped with the time the projection was
                    // taken and that nothing in the schema holds it — so
                    // comparing it would call every reachable document
                    // stale, including one written a moment ago.
                    //
                    // A file that cannot be read or parsed is **not**
                    // stale: it is already `DeriveReport::unreadable_hand`'s,
                    // which the read-back populates and this does not
                    // duplicate.
                    let Ok(text) = std::fs::read_to_string(&path) else {
                        continue;
                    };
                    let Ok(mut on_disk) = crate::librarydoc::LibraryDoc::from_json(&text) else {
                        continue;
                    };
                    let mut projected = crate::librarydoc::of(conn, work_id)?;
                    on_disk.updated.clone_from(&projected.updated);

                    // **`members` excludes `ChapterSource::Filename` before
                    // the comparison, or every scan would manufacture a
                    // false disagreement.** `derive::write_chapters`'s own
                    // UPDATE is scoped `WHERE chapter_source = 'filename'`
                    // (its own doc comment names that clause) — it writes a
                    // fresh `Filename` chapter from every member's name on
                    // every scan, and never touches a `Hand` or `Comicinfo`
                    // row. Comparing an unfiltered `Filename` chapter would
                    // report that routine derivation — a work simply gaining
                    // a chapter, or having its filename-derived numbering
                    // shift — as a person's disagreement, on the most
                    // ordinary thing a library does.
                    //
                    // `Hand` and `Comicinfo` both stay in the comparison:
                    // a re-derive is scoped never to overwrite either one —
                    // `taiyaku-serve/src/metadata.rs` states this directly,
                    // "'hand' and 'comicinfo' are the ones a re-derive is
                    // scoped never to overwrite" — so neither can churn the
                    // way `Filename` does. Excluding `Comicinfo` too would be
                    // wrong: a person can hand-write
                    // `"chapter_source": "comicinfo"` into the document
                    // directly — precisely the hand-editing this module
                    // exists to serve — and that would leave it diverging
                    // from the database with nothing ever reporting it stale.
                    //
                    // Excluding `Filename`, not dropping `members` outright:
                    // dropping the `members` block from the comparison
                    // entirely was the other option, and it loses the one
                    // case this module exists to catch — a hand-set chapter
                    // that really was overwritten must still be reported, not
                    // silently lost.
                    //
                    // This narrows the comparison; it does not fix the
                    // cause. That `of` projects derived chapters into the
                    // document at all is unfinished business left open by
                    // O80, and is deliberately not addressed here.
                    let not_filename = |m: &crate::librarydoc::MemberMeta| {
                        !matches!(
                            m.chapter_source,
                            Some(crate::librarydoc::ChapterSource::Filename)
                        )
                    };
                    on_disk.members.retain(not_filename);
                    projected.members.retain(not_filename);

                    if on_disk != projected {
                        found.stale.push(path.display().to_string());
                    }
                    continue;
                }
                // Reached for every file the branch above did not `continue`
                // out of: either the root does not keep documents, or it
                // does and this path simply addresses no marked work. Read
                // the title out of it if we can either way; a document we
                // cannot parse still has to be reported, just with less to
                // say.
                let title = title_in(&path);
                // **Branch on `expected`, not on `root.keeps_documents`
                // again.** A path `expected` still names is addressed by a
                // live work no matter what this root has decided about
                // keeping documents, so it cannot be stranded — an off root
                // reports it as [`Declined`] instead, and only a path
                // `expected` does not name at all falls through to
                // [`Self::orphans`] below.
                if expected.contains_key(&path) {
                    // Addressed, but declined: a live work owes nothing
                    // here, yet nothing is stranded either — see
                    // [`Declined`].
                    found.declined.push(Declined { path, title });
                    continue;
                }
                // **Always `None` here.** This function runs per root and
                // never sees a fold — [`crate::derive::derive`] is the only
                // place both the fold and this sweep are in view, and it
                // fills the field in afterwards. Changing that would mean
                // `reconcile` learning about folds, which its own signature
                // is not allowed to.
                found.orphans.push(Orphan {
                    path,
                    title,
                    absorbed_into: None,
                });
            }
        }
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::NotADirectory
            ) => {}
        Err(e) => return Err(format!("{}: {e}", dir.display())),
    }

    // **This guard does not stop a write — `save` already refuses one, one
    // layer down, for a declined root** (see the branch at the top of `save`
    // gated on `keeps_documents == Some(false)`).
    //
    // **Two independent refusals, and that is deliberate:** this one and
    // `save`'s, so that removing either one alone does not start writing files.
    // The failure mode this guards against is someone relaxing one of the two
    // while believing the other is still the backstop.
    //
    // **A wrapped loop, not an early return.** An early return here would also
    // skip the sort below, and `orphans` and `declined` are the two lists that
    // can be non-empty for an off root (the walk above still runs regardless of
    // this gate). `read_dir` order is stable for an unchanged directory, so
    // skipping the sort would be invisible until the first insertion — on
    // exactly the list a repeated, unchanged scan is meant to print
    // identically for years.
    if root.keeps_documents {
        for (path, work_id) in &expected {
            if present.contains(path) {
                continue;
            }
            // **A gap, and this is the retry O82 says does not exist.**
            // Written through `save` rather than a second writer, so the
            // marker, the empty-document removal and the failure shape are
            // all the ones the PATCH routes already produce.
            let saved = save(conn, *work_id)?;
            // **Counted against `saved.keeps_documents`, the live answer —
            // never against the `root.keeps_documents` this loop is already
            // gated on, which is a snapshot.** `roots` is read once, near the
            // top of `derive()`, before this function is ever called; `save`
            // re-reads `root.keeps_documents` itself, off the same row,
            // seconds later. A PATCH landing mid-derive is exactly when a
            // background scan is running this loop. If the column goes from
            // on to off in that gap, the outer gate above (already read as
            // `true`) still admits this iteration, `save` sees the new value
            // and refuses the write — `persisted: true`,
            // `keeps_documents: Some(false)` — and counting that `persisted`
            // as a repair would be the identical false claim the outer gate's
            // own comment already guards against, one layer further down: a
            // person told "N document(s) written" for a pass that wrote none.
            if saved.persisted && saved.keeps_documents != Some(false) {
                // **`persisted` alone is not "written".** `save`'s
                // remove-file branch answers `persisted: true` for
                // `ErrorKind::NotFound` too — "nothing there is the ordinary
                // case, not a failure", by that branch's own doc comment —
                // and a marked work whose projection has since gone empty
                // takes exactly that branch here: this loop only runs for a
                // `path` absent from `present`, so there was never a file
                // for `remove_file` to find, and `persisted: true` reports a
                // no-op rather than a write. Counting it as a repair would
                // print "N document(s) written" for a pass that wrote
                // none — a false claim in a feature whose whole point is
                // honest reporting.
                //
                // Re-projecting is the narrowest correct check: `save`'s
                // internal `match` only reaches its write arm for a
                // non-empty document, so `!doc.is_empty()` is exactly the
                // condition that arm already required. Checking
                // `path.is_file()` after the fact was the alternative and
                // would answer the same question less directly — through a
                // second filesystem read of something this function already
                // knows from the database.
                if !crate::librarydoc::of(conn, *work_id)?.is_empty() {
                    found.repaired += 1;
                }
            } else if !saved.persisted {
                found.unwritable.push(
                    saved
                        .why
                        .unwrap_or_else(|| format!("{}: could not be written", path.display())),
                );
            }
            // else: `saved.persisted && saved.keeps_documents == Some(false)`
            // — the race above. Nothing was owed by the time `save` actually
            // ran, so nothing was written and nothing failed; not a repair,
            // not a failure, and correctly silent.
        }
    }

    // **Sorted, all four, before this returns.** `expected` is a `HashMap`,
    // and Rust reseeds its SipHash key every process start, so `unwritable` —
    // built by iterating `&expected` above — would print a root's gaps in a
    // different order on every scan, even one where nothing had changed.
    // `orphans`, `declined` and `stale` already come out in `read_dir`'s order,
    // which is arbitrary but stable for an unchanged directory; sorting them
    // too costs little against a pass that is already hashing archives, and it
    // is what the one thing a person actually does with two scans — diff their
    // output — needs: identical text for an unchanged library, rather than a
    // reordering that reads as a change nothing made.
    found.unwritable.sort();
    found.orphans.sort_by(|a, b| a.path.cmp(&b.path));
    found.declined.sort_by(|a, b| a.path.cmp(&b.path));
    found.stale.sort();

    Ok(found)
}

#[cfg(test)]
mod tests;
