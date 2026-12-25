//! Spec C3 §6: the one feature that writes to the user's library.
//!
//! Designed in
//! `docs/superpowers/specs/2026-09-07-comicinfo-write-back-design.md`, whose
//! gates are the store spec's §13.2. Every decision that matters is recorded
//! there; what is here is the order they run in.
//!
//! **A plan is computed by reading, not remembered in a column.** Reading each
//! archive's existing document stays true across a database rebuild and across
//! a hand-edit, neither of which a column survives. §1.3.

use std::collections::BTreeMap;
use std::path::PathBuf;

use rusqlite::{Connection, OptionalExtension as _};

/// The entry a stamp writes. Matched case-insensitively when replacing, and
/// written under exactly this spelling.
pub const DOCUMENT: &str = "ComicInfo.xml";

/// One archive a stamp would rewrite, as the person confirming it sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Planned {
    pub member_id: i64,
    pub edition_key: String,
    /// Absolute, resolved the way `download::member_paths` resolves one.
    pub path: PathBuf,
    /// The archive as it is now — the number on the confirmation.
    pub bytes: u64,
}

/// Which of this work's archives would change, and nothing else.
///
/// Reads each zip member's existing `ComicInfo.xml` and keeps the member only
/// when those bytes differ from what [`crate::comicinfo::xml`] renders now. A
/// re-stamp after a one-field edit therefore names the archives that edit
/// reached, and a stamp with nothing to do costs a central-directory read per
/// member rather than a copy of the whole work.
///
/// **`rar` and `7z` never appear**, per C3 §6 — only zip is written, and the
/// feature is absent rather than disabled for the rest. The test is what a
/// member *is*, not which two names it is not.
///
/// **The format is sniffed here rather than joined back to `scan_entry`**;
/// a member row holds none (O69). `proposals.rs`'s `edition_formats`
/// answers it by joining `scan_entry` on `(root_id, rel_path)`, and **this
/// deliberately does not**, because the two are answering different
/// questions. That function reports to a panel: a walk's token while the
/// file has the size and mtime that walk saw, and nothing for a member with
/// no root, which is right for a report. This function is deciding whether
/// to **rewrite the file it is looking at**, so what the bytes are *now* is
/// the only answer that can be trusted: an unmoved size and mtime are no
/// proof, and an imported work (`root_id` NULL by design, per
/// `schema/006_member_root.sql`) must not be silently unstampable.
/// [`taiyaku_read::sniff`] is the same measurement the scanner makes, made at
/// the moment it matters. It is not the suffix guess `edition_formats`
/// rejects: `format.rs`'s own opening line is that `scan_entry.format` is
/// sniffed, never derived from a suffix.
///
/// The cost is one open per member, which this function was already paying to
/// read the existing document.
///
/// **`PageCount` is the member's own page count**, not the edition's total. A
/// `ComicInfo.xml` describes the archive it sits in, so an edition split
/// across three archives gets three different counts. The download's own call
/// passes the count of the single file it is generating, which is the same
/// rule and not the same number.
///
/// # Errors
///
/// Returns an error if the rows cannot be read or a zip will not open; a
/// member that cannot be read, or is held under more than one directory, is
/// skipped.
pub fn plan(conn: &Connection, work_id: i64) -> Result<Vec<Planned>, String> {
    type Row = (i64, String, u32, String, String, Option<String>);
    // A member held under more than one directory is left out, as an
    // unreadable one is: a stamp rewrites the file at `member.path` only, so
    // the copies would differ and the next derive would split the one member
    // into two. [`copied`] is how a caller says so.
    let mut stmt = conn
        .prepare(
            "SELECT m.id, m.path, m.pages, e.key, w.slug, r.path
               FROM member m
               JOIN edition e ON e.id = m.edition_id
               JOIN work w    ON w.id = e.work_id
               LEFT JOIN root r ON r.id = m.root_id
              WHERE e.work_id = ?1
                AND (SELECT count(*) FROM member_root c WHERE c.member_id = m.id) <= 1
              ORDER BY e.key, m.ordinal",
        )
        .map_err(|e| format!("preparing this work's members: {e}"))?;

    let rows: Vec<Row> = stmt
        .query_map([work_id], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
            ))
        })
        .map_err(|e| format!("reading this work's members: {e}"))?
        .collect::<rusqlite::Result<_>>()
        .map_err(|e| format!("reading this work's members: {e}"))?;

    let mut planned = Vec::new();
    for (member_id, member_path, pages, edition_key, slug, root) in rows {
        let path = resolve(&member_path, root.as_deref());
        // **A member whose bytes cannot be read is skipped, not fatal.** A
        // sniff opens the file, so one member gone from disk (O62's case)
        // would fail the plan for the whole work — including for the archives
        // beside it that are perfectly stampable. A rar that vanished is not
        // a reason the zip next to it cannot carry its metadata.
        //
        // It is not silent: `member_paths` returns every member, and the
        // route's `skipped_formats` reports an unreadable one as `unreadable`
        // beside the `rar` and `7z` it names — so the screen still says the
        // work has an archive this will not touch, and why.
        let Ok(format) = taiyaku_read::sniff(&path) else {
            continue;
        };
        if format != taiyaku_read::Format::Zip {
            continue;
        }

        let rendered = {
            let info = crate::comicinfo::read(conn, &slug, &edition_key, pages)?;
            crate::comicinfo::xml(&info).into_bytes()
        };
        if taiyaku_read::member_entry(&path, DOCUMENT)?.as_deref() == Some(rendered.as_slice()) {
            continue;
        }

        let bytes = std::fs::metadata(&path)
            .map_err(|e| format!("{}: {e}", path.display()))?
            .len();

        planned.push(Planned {
            member_id,
            edition_key,
            path,
            bytes,
        });
    }
    Ok(planned)
}

/// What one stamp changed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Applied {
    /// `(member id, its new sha256)`, in the order the plan named them.
    pub members: Vec<(i64, String)>,
    /// `Some` when the hub edition moved and the work's identity with it.
    pub content_key: Option<String>,
    /// What [`crate::hand::rename_from`] answered.
    pub document_moved: bool,
    /// Whether this work's hand document was re-keyed in place, so it names
    /// each member this stamp rewrote by its new digest (`hand::rekey`).
    /// `false` where there is no such file, where it is not a library document
    /// this build reads, where it names no member this stamp rewrote, where
    /// the write failed, and where the rename was refused (O81): the copy then
    /// re-keyed is the one left at the old key, not the work's.
    pub document_rewritten: bool,
    /// Whether the file at the work's `sidecar_path` was rewritten, taken
    /// from what the export wrote. `false` for a scanned work, which has
    /// none, and for a sidecar not named `<stem>.json`, such as
    /// `taiyaku.sidecar`: the export writes `taiyaku.json` beside it instead.
    pub sidecar_rewritten: bool,
}

/// Rewrite this work's planned archives and bring the database up to them.
///
/// **`expected` is compared field for field against a freshly derived plan,
/// and a mismatch refuses.** Not a count and not a set of member ids: the
/// case this guard exists for is an archive that grew between the plan and
/// the confirmation, which is the same member at the same path, and whose
/// size is the number the person read before agreeing. C3 §3's principle —
/// the server writes what the client was shown — applied to the one route
/// in this product that rewrites files.
///
/// **Stage one, rename one, then one transaction.** Peak extra disk is one
/// archive rather than the whole work, on a machine chosen for being small.
/// The cost is a window: a crash after some renames leaves those files stamped
/// and their rows stale, which is exactly what `member.sha256` exists to
/// detect — the scanner reports the work stale and a rescan reconciles it. The
/// design's §1.4 records why the two alternatives lost.
///
/// **The file steps cannot join the transaction, and this does not pretend
/// otherwise.** §13.2 asks that the new `sha256`, the sidecar and
/// `content_key` move "in one transaction, or the write does not happen". The
/// database half does. A rename is not a SQLite statement.
///
/// **The sidecar is rewritten only when there is one, and a newer document
/// beside it refuses the stamp first** (see Errors). `export::work` fails
/// when `work.sidecar_path` is NULL and no directory is given, its own
/// documented behaviour, and a *scanned* work's is always NULL. Re-exporting
/// unconditionally would make the stamp fail on exactly the works the scanner
/// produces, most of a real library. A scanned work's hand document, where it
/// has one, records digests instead, and `hand::rekey` brings it in line.
///
/// # Errors
///
/// Returns an error if the plan no longer holds, if a document the export
/// would write or remove, or the work's hand document, declares a version
/// newer than this build writes (`export::refuse_newer_in_place` and
/// `hand::refuse_newer`; no archive is touched then), if any archive cannot
/// be rewritten, or if the transaction fails. **An error after archives have
/// been renamed and before the transaction commits says how many**, because
/// those files are stamped and their rows are not: the database is behind the
/// disk until a rescan, and a message that did not say so would leave no trace
/// of it. One from moving the hand document after the commit says the stamp
/// is recorded and where the document stayed.
pub fn apply(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    expected: &[Planned],
) -> Result<Applied, String> {
    let current = plan(conn, work_id)?;
    if current.as_slice() != expected {
        return Err(format!(
            "this work's archives have changed since the plan was made \
             ({} then, {} now); nothing was written",
            expected.len(),
            current.len()
        ));
    }

    // **Nothing to do is done, not performed.** An empty plan matches an empty
    // confirmation and is accepted rather than refused — "this work is already
    // stamped" is a success — but everything below writes, and there is
    // nothing here to write about. Falling through would re-export the sidecar
    // and its siblings on every repeat, and `export::work` is scoped to the
    // acting user, so a no-op stamp would republish one person's view of the
    // work's documents each time it was pressed.
    if current.is_empty() {
        return Ok(Applied {
            members: Vec::new(),
            content_key: None,
            document_moved: false,
            document_rewritten: false,
            sidecar_rewritten: false,
        });
    }

    let (old_key, sidecar_path, slug): (String, Option<String>, String) = conn
        .query_row(
            "SELECT content_key, sidecar_path, slug FROM work WHERE id = ?1",
            [work_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .map_err(|e| format!("reading work {work_id}: {e}"))?;
    // Before any archive is renamed, so a refusal leaves the work as it was.
    crate::export::refuse_newer_in_place(conn, work_id)?;
    crate::hand::refuse_newer(conn, work_id)?;
    // Where the hand document is while the rows still name the old key.
    let document_was = crate::hand::path_for(conn, work_id)?;

    // Every row read before the first rename, so an archive's rewrite is the
    // one step between two renames that can fail, and its error says how
    // many archives were stamped before it.
    let mut prepared: Vec<(&Planned, String, Vec<u8>)> = Vec::with_capacity(current.len());
    for item in &current {
        let (pages, old): (u32, String) = conn
            .query_row(
                "SELECT pages, sha256 FROM member WHERE id = ?1",
                [item.member_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(|e| format!("reading member {}: {e}", item.member_id))?;
        let info = crate::comicinfo::read(conn, &slug, &item.edition_key, pages)?;
        prepared.push((item, old, crate::comicinfo::xml(&info).into_bytes()));
    }

    let mut written: Vec<(i64, String)> = Vec::new();
    // Each rewritten member's archive as a walk reads it, before and after.
    let mut walked: BTreeMap<i64, (Walked, Walked)> = BTreeMap::new();
    // Each rewritten member's digest before and after, for the hand document.
    let mut moved: BTreeMap<String, String> = BTreeMap::new();
    for (item, old, document) in prepared {
        let Rewritten { digest, was, now } = match rewrite_one(&item.path, &document) {
            Ok(rewritten) => rewritten,
            Err(e) => {
                // The archives renamed so far are stamped whatever the rows
                // say, and a rescan records their digests, so the document
                // follows the files now, where it was.
                if let Some(at) = &document_was {
                    crate::hand::rekey(at, &moved);
                }
                return Err(rows_behind(&e, written.len()));
            }
        };
        moved.insert(old, digest.clone());
        written.push((item.member_id, digest));
        walked.insert(item.member_id, (was, now));
    }

    // Every error from here on comes after the renames, so the document
    // follows the files as on a cut. `record` has not moved it then.
    let (moved_key, document_moved, document_at) = match record(
        conn,
        work_id,
        &old_key,
        &written,
        &walked,
        document_was.as_deref(),
    ) {
        Ok(recorded) => recorded,
        Err(e) => {
            if let Some(at) = &document_was {
                crate::hand::rekey(at, &moved);
            }
            return Err(e);
        }
    };
    let rekeyed = document_at.is_some_and(|at| crate::hand::rekey(&at, &moved));
    // Only the document at the work's address counts: when the rename was
    // refused (O81), the copy re-keyed is the one left at the old key, which
    // the screen's line, naming the work's document, would misdescribe.
    let document_rewritten = rekeyed && (document_moved || moved_key.is_none());
    let sidecar_rewritten = rewrite_sidecar(conn, work_id, user_id, sidecar_path.as_deref())?;

    Ok(Applied {
        members: written,
        content_key: moved_key,
        document_moved,
        document_rewritten,
        sidecar_rewritten,
    })
}

/// Record a stamp's digests and the work's key in one transaction, then move
/// the hand document from `document_was` to the work's new address. Answers
/// the moved key, whether the document moved, and where it is now. On an
/// error the document has not moved: the transaction rolls back, and every
/// step after the commit that can fail comes before the rename. An error up to
/// the commit says the archives are stamped and their rows are not; one after
/// it says the stamp is recorded and where the document stayed.
fn record(
    conn: &Connection,
    work_id: i64,
    old_key: &str,
    written: &[(i64, String)],
    walked: &BTreeMap<i64, (Walked, Walked)>,
    document_was: Option<&std::path::Path>,
) -> Result<(Option<String>, bool, Option<PathBuf>), String> {
    let moved_key = record_rows(conn, work_id, old_key, written, walked)
        .map_err(|e| rows_behind(&e, written.len()))?;

    // These project the rows just committed, so they run after the commit.
    let (Some(_), Some(old)) = (&moved_key, document_was) else {
        return Ok((
            moved_key,
            false,
            document_was.map(std::path::Path::to_path_buf),
        ));
    };
    let (now_at, document_moved) = move_document(conn, work_id, old).map_err(|e| {
        format!(
            "{e} — the stamp itself is recorded, but this work's hand document, if it \
             has one, was not moved to its new key and stays at {}, where the next scan \
             reports it as an orphan",
            old.display()
        )
    })?;
    // A refused rename leaves the document at `old`, where it is re-keyed, so
    // a file already at the new address is never written over (O81).
    let document_at = if document_moved {
        now_at
    } else {
        Some(old.to_path_buf())
    };
    Ok((moved_key, document_moved, document_at))
}

/// The work's address now, and whether [`crate::hand::rename_from`] moved the
/// document from `old` to it. Every error here comes before the rename, which
/// is what lets [`record`] say the document stayed at `old`.
fn move_document(
    conn: &Connection,
    work_id: i64,
    old: &std::path::Path,
) -> Result<(Option<PathBuf>, bool), String> {
    let now_at = crate::hand::path_for(conn, work_id)?;
    Ok((now_at, crate::hand::rename_from(conn, work_id, old)?))
}

/// [`record`]'s transaction: each stamped member's new digest, on the member,
/// on its archive's directory row and on an admin's pick of it, the rows
/// anchored on the members of the editions it holds and the aliases of their
/// old digests ([`rekey_anchors`]), and the work's key where the hub's digests
/// moved it. Answers that moved key.
fn record_rows(
    conn: &Connection,
    work_id: i64,
    old_key: &str,
    written: &[(i64, String)],
    walked: &BTreeMap<i64, (Walked, Walked)>,
) -> Result<Option<String>, String> {
    let tx = conn
        .unchecked_transaction()
        .map_err(|e| format!("starting the transaction for this stamp: {e}"))?;
    // Read before the members' own updates: the anchors name the digests the
    // members hold now.
    for (key, members) in stamped_editions(&tx, written)? {
        rekey_anchors(&tx, work_id, &key, &members, written)?;
    }
    for (member_id, digest) in written {
        // The row takes the new file's size and mtime with its digest, or the
        // next walk would read a changed file, clear the digest and have the
        // derive hash the archive again. Only where it held those of the file
        // the stamp read: a row behind that file describes other bytes, which
        // the walk must still read. Each `CASE` below reads the row as it was,
        // and with no stamps to compare, as NULL, leaves it so.
        let (was, now): (Option<Walked>, Option<Walked>) = walked.get(member_id).copied().unzip();

        // The archive's directory row too, or the next derive would put the
        // old digest back on the member (O270). Found by path, never by
        // digest: two copies under one directory share one. A held reading of
        // the digest replaced moves with it, since the works now hold the new
        // one. It is compared with the member's digest, not the row's, which
        // the walk cleared; so this runs before the member's own update. The
        // other held fields stay: a stamp keeps a zip's format, adds no page
        // and gives no title.
        tx.execute(
            "UPDATE scan_entry SET sha256 = ?1,
                    held_sha256 = CASE WHEN held_sha256 =
                                           (SELECT sha256 FROM member WHERE id = ?2)
                                       THEN ?1 ELSE held_sha256 END,
                    size = CASE WHEN size = ?3 AND mtime = ?4 THEN ?5 ELSE size END,
                    mtime = CASE WHEN size = ?3 AND mtime = ?4 THEN ?6 ELSE mtime END
              WHERE (root_id, rel_path) = (
                    SELECT r.id, substr(m.path, length(r.path) + 2)
                      FROM member m JOIN root r ON r.id = m.root_id
                     WHERE m.id = ?2
                       AND substr(m.path, 1, length(r.path) + 1) = r.path || '/')",
            rusqlite::params![
                digest,
                member_id,
                was.map(|file| file.size),
                was.map(|file| file.mtime),
                now.map(|file| file.size),
                now.map(|file| file.mtime),
            ],
        )
        .map_err(|e| format!("recording the new digest of member {member_id}'s file: {e}"))?;
        // A pick names bytes, and the stamp changed them without changing the
        // pages, so the copy picked stays picked (copies spec §7). A pick
        // already on the new digest names these bytes and stands; the old
        // row is then left, as derive leaves a pick no copy holds, rather than
        // failing a stamp whose archives are already written.
        tx.execute(
            "UPDATE OR IGNORE copy_pick SET sha256 = ?1
              WHERE sha256 = (SELECT sha256 FROM member WHERE id = ?2)",
            rusqlite::params![digest, member_id],
        )
        .map_err(|e| format!("moving the pick of member {member_id}: {e}"))?;
        tx.execute(
            "UPDATE member SET sha256 = ?1 WHERE id = ?2",
            rusqlite::params![digest, member_id],
        )
        .map_err(|e| format!("recording the new digest of member {member_id}: {e}"))?;
    }

    // Derived from the rows just written, so the hash lives in
    // `identity::content_key` alone and is not restated here.
    let new_key = crate::identity::content_key(&crate::project::sidecar(&tx, work_id)?)?;
    let moved_key = (new_key != old_key).then(|| new_key.clone());
    if moved_key.is_some() {
        tx.execute(
            "UPDATE work SET content_key = ?1 WHERE id = ?2",
            rusqlite::params![new_key, work_id],
        )
        .map_err(|e| format!("recording the new content key of work {work_id}: {e}"))?;
    }
    tx.commit()
        .map_err(|e| format!("committing this stamp: {e}"))?;
    Ok(moved_key)
}

/// An edition's members as `(id, digest)`, in member order.
type Members = Vec<(i64, String)>;

/// Each edition holding one of `written`'s members: its key and its members,
/// the stamped ones among them.
fn stamped_editions(
    tx: &Connection,
    written: &[(i64, String)],
) -> Result<Vec<(String, Members)>, String> {
    let mut editions = BTreeMap::new();
    for (member_id, _) in written {
        let (edition_id, key): (i64, String) = tx
            .query_row(
                "SELECT e.id, e.key FROM member m JOIN edition e ON e.id = m.edition_id
                  WHERE m.id = ?1",
                [member_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(|e| format!("reading the edition of member {member_id}: {e}"))?;
        editions.insert(edition_id, key);
    }
    editions
        .into_iter()
        .map(|(edition_id, key)| {
            let members = tx
                .prepare("SELECT id, sha256 FROM member WHERE edition_id = ?1 ORDER BY ordinal")
                .and_then(|mut statement| {
                    statement
                        .query_map([edition_id], |row| Ok((row.get(0)?, row.get(1)?)))?
                        .collect::<rusqlite::Result<Vec<_>>>()
                })
                .map_err(|e| format!("reading the members of edition `{key}`: {e}"))?;
            Ok((key, members))
        })
        .collect()
}

/// Each member's `(digest, occurrence)`, the pair an anchor names it by: the
/// occurrence counts the members before it with its digest, from 0, as
/// `Edition::member_page` counts them.
fn occurrences(members: &[(i64, String)]) -> Vec<(String, u32)> {
    let mut seen: BTreeMap<&str, u32> = BTreeMap::new();
    members
        .iter()
        .map(|(_, digest)| {
            let nth = seen.entry(digest.as_str()).or_default();
            let pair = (digest.clone(), *nth);
            *nth += 1;
            pair
        })
        .collect()
}

/// Move the positions and notes on edition `key` of `work_id` from each
/// member's `(digest, occurrence)` before the stamp to its pair after it
/// (O244): a stamp keeps every page byte for byte, so the page is still
/// there. `members` is the edition's members before the stamp. A copy the
/// stamp does not rewrite moves too when a copy before it leaves its digest.
/// Then [`remember_moves`] keeps the moves, for a tab read before it (O240).
fn rekey_anchors(
    tx: &Connection,
    work_id: i64,
    key: &str,
    members: &[(i64, String)],
    written: &[(i64, String)],
) -> Result<(), String> {
    let after: Vec<(i64, String)> = members
        .iter()
        .map(|(id, digest)| {
            let now = written
                .iter()
                .find(|(stamped, _)| stamped == id)
                .map_or(digest, |(_, new)| new);
            (*id, now.clone())
        })
        .collect();
    let moves: BTreeMap<(String, u32), (String, u32)> = occurrences(members)
        .into_iter()
        .zip(occurrences(&after))
        .filter(|(was, now)| was != now)
        .collect();
    let failed =
        |e: rusqlite::Error| format!("moving the rows on `{key}` to their new digests: {e}");

    // Every row is read before any moves: the pair one copy leaves can be the
    // pair another takes, and a row moved onto it must not move again.
    let positions: Vec<(i64, (String, u32))> = tx
        .prepare(
            "SELECT user_id, at_sha256, at_nth FROM progress
              WHERE work_id = ?1 AND edition = ?2 AND at_sha256 IS NOT NULL",
        )
        .and_then(|mut statement| {
            statement
                .query_map(rusqlite::params![work_id, key], |row| {
                    Ok((row.get(0)?, (row.get(1)?, row.get(2)?)))
                })?
                .collect()
        })
        .map_err(failed)?;
    let notes: Vec<(i64, String, (String, u32))> = tx
        .prepare(
            "SELECT user_id, id, at_sha256, at_nth FROM note
              WHERE work_id = ?1 AND edition = ?2 AND at_sha256 IS NOT NULL",
        )
        .and_then(|mut statement| {
            statement
                .query_map(rusqlite::params![work_id, key], |row| {
                    Ok((row.get(0)?, row.get(1)?, (row.get(2)?, row.get(3)?)))
                })?
                .collect()
        })
        .map_err(failed)?;

    for (user_id, at) in positions {
        if let Some((digest, nth)) = moves.get(&at) {
            tx.execute(
                "UPDATE progress SET at_sha256 = ?1, at_nth = ?2
                  WHERE user_id = ?3 AND work_id = ?4 AND edition = ?5",
                rusqlite::params![digest, nth, user_id, work_id, key],
            )
            .map_err(failed)?;
        }
    }
    // A note's id is one account's on one work (migration 005), so another
    // account or work can hold the same id on a page this move does not name.
    for (user_id, id, at) in notes {
        if let Some((digest, nth)) = moves.get(&at) {
            tx.execute(
                "UPDATE note SET at_sha256 = ?1, at_nth = ?2
                  WHERE user_id = ?3 AND work_id = ?4 AND id = ?5",
                rusqlite::params![digest, nth, user_id, work_id, id],
            )
            .map_err(failed)?;
        }
    }
    remember_moves(tx, work_id, key, &moves)
}

/// Remember one stamp's `moves` on `edition` of `work_id`, each `(digest,
/// occurrence)` before it and after, for a save that names the old pair
/// (O240). A stored alias whose target moves follows it, so one lookup
/// reaches the member as it is now; an alias back to its own source is
/// dropped, as a member holds that pair again. The moves are not composed
/// with each other, as in [`rekey_anchors`]. Run on the stamp's transaction,
/// so a stamp that rolls back leaves no alias; `pub` so serve's tests can
/// shape a stamp as [`record_rows`] makes one.
///
/// # Errors
///
/// Returns an error if the edition's aliases cannot be read or written.
pub fn remember_moves(
    conn: &Connection,
    work_id: i64,
    edition: &str,
    moves: &BTreeMap<(String, u32), (String, u32)>,
) -> Result<(), String> {
    let failed =
        |e: rusqlite::Error| format!("remembering the digests the stamp moved on `{edition}`: {e}");
    let stored: Vec<((String, u32), (String, u32))> = conn
        .prepare(
            "SELECT was_sha256, was_nth, now_sha256, now_nth FROM stamp_alias
              WHERE work_id = ?1 AND edition = ?2",
        )
        .and_then(|mut statement| {
            statement
                .query_map(rusqlite::params![work_id, edition], |row| {
                    Ok(((row.get(0)?, row.get(1)?), (row.get(2)?, row.get(3)?)))
                })?
                .collect()
        })
        .map_err(failed)?;
    let mut aliases: BTreeMap<(String, u32), (String, u32)> = stored
        .into_iter()
        .map(|(was, now)| {
            let now = moves.get(&now).cloned().unwrap_or(now);
            (was, now)
        })
        .collect();
    aliases.extend(moves.iter().map(|(was, now)| (was.clone(), now.clone())));
    aliases.retain(|was, now| was != now);

    conn.execute(
        "DELETE FROM stamp_alias WHERE work_id = ?1 AND edition = ?2",
        rusqlite::params![work_id, edition],
    )
    .map_err(failed)?;
    let mut insert = conn
        .prepare(
            "INSERT INTO stamp_alias
               (work_id, edition, was_sha256, was_nth, now_sha256, now_nth)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        )
        .map_err(failed)?;
    for ((was, was_nth), (now, now_nth)) in &aliases {
        insert
            .execute(rusqlite::params![
                work_id, edition, was, was_nth, now, now_nth
            ])
            .map_err(failed)?;
    }
    Ok(())
}

/// The `(digest, occurrence)` the stamps on `edition` of `work_id` moved
/// `(sha256, nth)` to, or `None` where no stamp moved it ([`remember_moves`]).
///
/// # Errors
///
/// Returns an error if the alias cannot be read.
pub fn alias_of(
    conn: &Connection,
    work_id: i64,
    edition: &str,
    sha256: &str,
    nth: u32,
) -> Result<Option<(String, u32)>, String> {
    conn.query_row(
        "SELECT now_sha256, now_nth FROM stamp_alias
          WHERE work_id = ?1 AND edition = ?2 AND was_sha256 = ?3 AND was_nth = ?4",
        rusqlite::params![work_id, edition, sha256, nth],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
    .optional()
    .map_err(|e| format!("reading what the stamps on `{edition}` moved `{sha256}` to: {e}"))
}

/// `e`, saying that `rewritten` of the work's archives are stamped and their
/// rows are not: the database is behind the disk until a rescan, and a message
/// that did not say so would leave no trace of it.
fn rows_behind(e: &str, rewritten: usize) -> String {
    format!(
        "{e} — {rewritten} of this work's archives were rewritten before this and \
         their rows are now stale; a rescan reconciles them"
    )
}

/// Export an imported work's documents in place and answer whether the file
/// at `sidecar_path` itself was written. The export keeps one a newer taiyaku
/// wrote, and the screen tells the person their sidecar records the new
/// digests only when this answers `true`. `None` exports nothing, for
/// [`apply`]'s reason.
fn rewrite_sidecar(
    conn: &Connection,
    work_id: i64,
    user_id: i64,
    sidecar_path: Option<&str>,
) -> Result<bool, String> {
    let Some(sidecar_path) = sidecar_path else {
        return Ok(false);
    };
    let exported = crate::export::work(conn, work_id, user_id, None)?;
    Ok(exported.written.contains(&PathBuf::from(sidecar_path)))
}

/// Rewrite one archive with `document` in place of any `ComicInfo.xml` it
/// holds, and answer the new file's sha256 and stamps.
///
/// **Every other entry is `raw_copy_file`d**, so its stored bytes and its
/// compression method survive untouched. Two reasons, and neither is
/// tidiness: re-encoding would rewrite every page of a file the user owns,
/// and `STORE` — which `cbz.rs` chose for the *generated* download so that
/// `Content-Length` is exact before the first byte — would inflate most of
/// this corpus's entries, turning a metadata edit into a size increase across
/// the library.
///
/// **The document is matched case-insensitively and written under
/// [`DOCUMENT`]'s spelling.** An archive carrying `comicinfo.xml` has one
/// document, not a different file that would leave two after a rewrite —
/// `taiyaku-cli`'s `credits.rs` already reads it with `eq_ignore_ascii_case`,
/// so this is that module's existing answer rather than a second one.
///
/// **Staged as a sibling, synced, and renamed**, so the replacement is atomic
/// and a crash leaves either the old archive or the new one, never a
/// half-written file. The sibling shares the target's own directory
/// deliberately: staging under a temp directory elsewhere would put the rename
/// across a filesystem boundary, where it stops being atomic and becomes a
/// copy.
///
/// **The sync is O104.** The rename can reach the journal before the staged
/// bytes reach the disk, and a crash in between leaves the archive's path
/// naming data that was never written — the one file in this tree nothing can
/// regenerate. So the staged archive is synced before the rename and its
/// directory after it, the same ordering `taiyaku_read::atomic::write` keeps.
///
/// # Errors
///
/// Returns an error if the archive cannot be read, written, given the
/// original's mode or synced, if what is at the staging name cannot be
/// removed, if the rename fails, or if syncing the directory after the rename
/// fails. On any error before the rename the staging file is removed and the
/// original is left exactly as it was; the last error arrives with the new
/// archive already in place, and says so.
fn rewrite_one(path: &std::path::Path, document: &[u8]) -> Result<Rewritten, String> {
    use std::io::Read as _;

    let staged = staging_path(path);

    let result = (|| -> Result<Rewritten, String> {
        let (was, now) = {
            let source =
                std::fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
            let original = source
                .metadata()
                .map_err(|e| format!("{}: {e}", path.display()))?;
            let mut archive =
                zip::ZipArchive::new(source).map_err(|e| format!("{}: {e}", path.display()))?;

            let out = open_staged(&staged, &original)
                .map_err(|e| format!("{}: {e}", staged.display()))?;
            let mut writer = zip::ZipWriter::new(out);

            for i in 0..archive.len() {
                let entry = archive
                    .by_index_raw(i)
                    .map_err(|e| format!("{}: {e}", path.display()))?;
                let name = entry
                    .name()
                    .map_err(|e| format!("{}: {e}", path.display()))?;
                if name.eq_ignore_ascii_case(DOCUMENT) {
                    continue;
                }
                writer
                    .raw_copy_file(entry)
                    .map_err(|e| format!("{}: {e}", staged.display()))?;
            }

            writer
                .start_file(DOCUMENT, zip::write::SimpleFileOptions::default())
                .map_err(|e| format!("{}: {e}", staged.display()))?;
            std::io::Write::write_all(&mut writer, document)
                .map_err(|e| format!("{}: {e}", staged.display()))?;
            let out = writer
                .finish()
                .map_err(|e| format!("{}: {e}", staged.display()))?;
            keep_mode_and_owner(&out, &original)
                .and_then(|()| out.sync_all())
                .map_err(|e| format!("{}: {e}", staged.display()))?;
            // From the handle written through, so it is this file's, which
            // the rename moves whole: a `stat` of the path after it could
            // read a later change, and pass it off under this digest.
            let rewritten = out
                .metadata()
                .map_err(|e| format!("{}: {e}", staged.display()))?;
            (Walked::of(&original), Walked::of(&rewritten))
        };

        let digest = {
            let mut file =
                std::fs::File::open(&staged).map_err(|e| format!("{}: {e}", staged.display()))?;
            let mut hasher = <sha2::Sha256 as sha2::Digest>::new();
            let mut buffer = vec![0u8; 64 * 1024];
            loop {
                let read = file
                    .read(&mut buffer)
                    .map_err(|e| format!("{}: {e}", staged.display()))?;
                if read == 0 {
                    break;
                }
                sha2::Digest::update(&mut hasher, &buffer[..read]);
            }
            sha2::Digest::finalize(hasher)
                .iter()
                .fold(String::new(), |mut hex, b| {
                    use std::fmt::Write as _;
                    let _ = write!(hex, "{b:02x}");
                    hex
                })
        };

        std::fs::rename(&staged, path)
            .map_err(|e| format!("renaming {} onto {}: {e}", staged.display(), path.display()))?;
        taiyaku_read::atomic::sync_directory_of(path).map_err(|e| {
            format!(
                "{}: renamed into place, but syncing its directory failed: {e}",
                path.display()
            )
        })?;
        Ok(Rewritten { digest, was, now })
    })();

    if result.is_err() {
        let _ = std::fs::remove_file(&staged);
    }
    result
}

/// What [`rewrite_one`] made of an archive.
struct Rewritten {
    /// The new file's sha256.
    digest: String,
    /// The archive the rewrite read, as a walk would have recorded it.
    was: Walked,
    /// The new file, as the next walk finds it.
    now: Walked,
}

/// A file's size and mtime as `scan_entry` holds them, which is all a walk
/// compares to tell whether to read the file again (`scan::due`).
#[derive(Clone, Copy)]
struct Walked {
    size: i64,
    mtime: i64,
}

impl Walked {
    fn of(meta: &std::fs::Metadata) -> Self {
        Self {
            size: i64::try_from(meta.len()).unwrap_or(i64::MAX),
            mtime: crate::scan::mtime_secs(meta),
        }
    }
}

/// A new, empty file at the staging name, which is never an existing one, at a
/// mode no wider than the `original`'s while it is written.
///
/// **`create_new`, as `watch.rs` opens its probe**: the name is predictable,
/// and on a share another account can leave a link at it. `File::create`
/// would follow the link, write the archive over the file it names, and the
/// rename would then put the link where the archive was. What is at the name
/// is removed first, the link itself and not its target: a cut stamp's
/// leftover is the only thing this module leaves there (O185).
fn open_staged(
    staged: &std::path::Path,
    original: &std::fs::Metadata,
) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};

    match std::fs::remove_file(staged) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(original.permissions().mode() & 0o777)
        .open(staged)
}

/// Give the staged archive the mode and owner of the `original` it replaces.
///
/// The rename puts a new file where the user's was. Left as made, it is the
/// server's, at a mode the server's umask cut down: a group that could write
/// the archive no longer can, and on a share its owner can lose the right to
/// change it. The owner is best-effort, as `lease::take_the_stores_owner` is:
/// only a privileged process may give a file away, and any other can set the
/// group alone, to one it belongs to. A refused mode fails the stamp only
/// where the file would be left open to more than the original was.
fn keep_mode_and_owner(
    staged: &std::fs::File,
    original: &std::fs::Metadata,
) -> std::io::Result<()> {
    use std::os::unix::fs::MetadataExt as _;

    let made = staged.metadata()?;
    if made.permissions() != original.permissions()
        && let Err(refused) = staged.set_permissions(original.permissions())
        && opens_more(made.mode(), original.mode())
    {
        return Err(refused);
    }
    let uid = nameable(original.uid(), "uid").unwrap_or(made.uid());
    let gid = nameable(original.gid(), "gid").unwrap_or(made.gid());
    if (made.uid(), made.gid()) != (uid, gid)
        && std::os::unix::fs::fchown(staged, Some(uid), Some(gid)).is_err()
    {
        let _ = std::os::unix::fs::fchown(staged, None, Some(gid));
    }
    Ok(())
}

/// Whether `mode` allows anything `original` does not.
fn opens_more(mode: u32, original: u32) -> bool {
    mode & !original & 0o7777 != 0
}

/// `id`, a file's `kind` ("uid" or "gid"), unless it is only the kernel's
/// stand-in for an owner this process's user namespace does not map.
fn nameable(id: u32, kind: &str) -> Option<u32> {
    let read = |path: String| std::fs::read_to_string(path).unwrap_or_default();
    let map = read(format!("/proc/self/{kind}_map"));
    let stand_in = read(format!("/proc/sys/kernel/overflow{kind}"));
    (!stands_in(id, &map, &stand_in)).then_some(id)
}

/// Whether `id` is the `stand_in` under a namespace's `map`. A rootless
/// container maps 65,536 ids, the stand-in's number among them, so giving a
/// file to it succeeds, and hands the file to an id no one on the host has.
/// The host's own map, or none, stands in for no one.
fn stands_in(id: u32, map: &str, stand_in: &str) -> bool {
    !map.is_empty()
        && map.split_whitespace().ne(["0", "0", "4294967295"])
        && stand_in.trim().parse() == Ok(id)
}

/// Where one archive is staged while it is being rewritten: `v01.cbz` stages
/// as `.v01.cbz.taiyaku-stamp`. Beside the target, so the rename that follows
/// is a rename, not a cross-filesystem copy, and O104's syncs stand. A dot
/// name, so both places the walk asks, `scan::measure_dir` and
/// `Excluder::keeps_out` (`KeptOut::DotName`), skip a cut stamp's leftover
/// (O185). The suffix follows the whole name, so `v01.cbz` and `v01.cbr`
/// cannot collide on it the way `with_extension` would make them.
fn staging_path(path: &std::path::Path) -> PathBuf {
    let mut name = std::ffi::OsString::from(".");
    name.push(path.file_name().unwrap_or_default());
    name.push(".taiyaku-stamp");
    path.with_file_name(name)
}

/// Whether any member of this work is held under more than one directory,
/// which [`plan`] leaves out.
///
/// # Errors
///
/// Returns an error if the rows cannot be read.
pub fn copied(conn: &Connection, work_id: i64) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM member m
                          JOIN edition e ON e.id = m.edition_id
                         WHERE e.work_id = ?1
                           AND (SELECT count(*) FROM member_root c WHERE c.member_id = m.id) > 1)",
        [work_id],
        |row| row.get(0),
    )
    .map_err(|e| format!("reading where this work's members are held: {e}"))
}

/// Every member path of a work, whether or not a stamp would touch it.
///
/// [`plan`] answers only the archives that would change; a caller that needs
/// to say what was *left out* — and why — needs the whole set. **Here rather
/// than in `taiyaku-serve`:** a copy there would re-derive [`resolve`]'s
/// root-join independently, so the two could disagree about which file a
/// member names and the screen could report a format for an archive the plan
/// had resolved somewhere else entirely.
///
/// # Errors
///
/// Returns an error if the rows cannot be read.
pub fn member_paths(conn: &Connection, work_id: i64) -> Result<Vec<PathBuf>, String> {
    let mut stmt = conn
        .prepare(
            "SELECT m.path, r.path FROM member m
               JOIN edition e ON e.id = m.edition_id
               LEFT JOIN root r ON r.id = m.root_id
              WHERE e.work_id = ?1
              ORDER BY e.key, m.ordinal",
        )
        .map_err(|e| format!("preparing this work's members: {e}"))?;
    let rows = stmt
        .query_map([work_id], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .map_err(|e| format!("reading this work's members: {e}"))?;
    rows.map(|row| {
        row.map(|(member, root)| resolve(&member, root.as_deref()))
            .map_err(|e| format!("reading this work's members: {e}"))
    })
    .collect()
}

/// A member's absolute path: its root joined to it.
///
/// **Both stored shapes are real** — `download::member_paths`'s own comment
/// records the second: an imported document may name a member relatively,
/// and a scanned work has no document, so its member paths are stored absolute.
///
/// **And `Path::join` already tells them apart, so there is no guard here.**
/// Joining an absolute path onto a base discards the base — `/shelf` joined
/// with `/elsewhere/v01.cbz` is `/elsewhere/v01.cbz` — which is exactly the
/// answer the absolute case wants. A guard on `path.is_relative()` would
/// compute the same value on both of its branches for every input, so it
/// would state a distinction `join` has already made.
fn resolve(member_path: &str, root: Option<&str>) -> PathBuf {
    let path = std::path::Path::new(member_path);
    match root {
        Some(root) => std::path::Path::new(root).join(path),
        None => path.to_path_buf(),
    }
}

#[cfg(test)]
mod tests;
