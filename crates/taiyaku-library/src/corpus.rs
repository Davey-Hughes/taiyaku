//! Standing checks against the real corpus. Gated on `TAIYAKU_CORPUS` and
//! skipping cleanly without it.
//!
//! Neither of these two opens a file the scanner itself would not:
//! `scan::scan_root` and `derive::derive` are called exactly as `taiyaku
//! library scan` calls them, over the real corpus tree rather than a
//! hand-built fixture.

/// Every corpus sidecar survives import and projection **byte for byte**.
///
/// The honest bar, and it is what makes the four-slot-column and
/// never-read-verdict-back decisions testable at all: a projection that loses a
/// field passes semantic equality and fails this.
///
/// What it does not exercise: this corpus snapshot carries no `credits` list,
/// no `by: "hand"` run and no `note` field on any of its documents — every
/// edition, alignment and run here is machine-produced. Those three fields are
/// not untested, just not tested here; they are covered by the hand-written
/// fixtures in `import/tests.rs` instead.
#[test]
fn every_corpus_sidecar_survives_a_round_trip() {
    let Some(root) = std::env::var_os("TAIYAKU_CORPUS") else {
        eprintln!("TAIYAKU_CORPUS not set; skipping");
        return;
    };
    let root = std::path::PathBuf::from(root);

    let mut checked = 0usize;
    for entry in std::fs::read_dir(&root).expect("corpus root reads") {
        let dir = entry.expect("entry").path();
        let path = dir.join("taiyaku.json");
        if !path.is_file() {
            continue;
        }

        let text = std::fs::read_to_string(&path).expect("sidecar reads");
        let parsed = taiyaku_core::Sidecar::from_json(&text)
            .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        let canonical = parsed.to_json();

        let library = crate::Library::open_in_memory().expect("library");
        let conn = library.conn();
        let id = crate::import::sidecar(&conn, &parsed, &path)
            .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        let projected = crate::project::sidecar(&conn, id)
            .unwrap_or_else(|e| panic!("{}: {e}", path.display()));

        assert_eq!(
            projected.to_json(),
            canonical,
            "{} did not survive the round trip",
            path.display()
        );
        checked += 1;
    }
    assert!(
        checked >= 12,
        "expected at least twelve corpus works, saw {checked}"
    );
}

/// A standing check over the scanner itself — the walk, the rules and
/// derivation — against real material.
///
/// **Scoped to the corpus's *settled* material, one root per
/// `<series>-vNN/` directory, and `incoming/` is not walked at all.**
/// `corpus/README.md` draws this boundary itself: the top level is
/// "settled material used for regression", while `incoming/` is "whatever a
/// particular investigation needed and has not been tidied". `incoming/`'s many
/// unrelated investigations — `bocchi`, `chainsawman`, `onepiece`,
/// `tongari`… — and the loose files beside them share no rule beyond the
/// seeded defaults, which nobody fitted to that dump: how those rules group
/// it is a fact of the fixture, not a regression, and a standing check must
/// not fail on it. Each settled directory becoming its own `root_id` also
/// makes the cross-root checks exact rather than a path-prefix guess: two
/// works can share a root only if their own material genuinely does.
///
/// **What it asserts**, each message naming the shape it guards: a work
/// derived, no zero-page member, an entry's members reached by the one set of
/// libraries its row is addressed by (O837's rulings), no work in two roots,
/// entries included (each root is its own library), and an entry holding chapters only.
///
/// # Panics
///
/// On any of those, and also — rather than skipping — if `TAIYAKU_CORPUS` is
/// set but reading it, a walk or a derive returns an `Err`: a scanner that
/// cannot even *run* over real material must not read as "unset; skipping".
#[test]
fn scanning_and_deriving_the_corpus_produces_real_structure() {
    let Some(root) = std::env::var_os("TAIYAKU_CORPUS") else {
        eprintln!("TAIYAKU_CORPUS not set; skipping");
        return;
    };
    let root = std::path::PathBuf::from(root)
        .canonicalize()
        .unwrap_or_else(|e| panic!("TAIYAKU_CORPUS: {e}"));

    let library = crate::Library::open_in_memory().expect("library");
    let conn = library.conn();

    // One root per settled `<series>-vNN/` directory — see this test's own
    // doc comment for why `incoming/` is excluded rather than walked and
    // filtered after the fact.
    let mut settled: Vec<std::path::PathBuf> = std::fs::read_dir(&root)
        .unwrap_or_else(|e| panic!("reading {root:?}: {e}"))
        .map(|entry| {
            entry
                .unwrap_or_else(|e| panic!("reading an entry of {root:?}: {e}"))
                .path()
        })
        .filter(|path| path.is_dir())
        .filter(|path| path.file_name().and_then(|n| n.to_str()) != Some("incoming"))
        .collect();
    settled.sort();
    assert!(
        !settled.is_empty(),
        "expected at least one settled `<series>-vNN/` directory under {root:?}"
    );

    // `(root_id, its directory)`, so the checks below can ask "which of the
    // roots this test itself added does `path` sit under" without guessing
    // at a directory boundary from the path alone.
    let mut roots: Vec<(i64, std::path::PathBuf)> = Vec::with_capacity(settled.len());
    for dir in settled {
        let scanned_root =
            crate::scan::add_root(&conn, &dir).unwrap_or_else(|e| panic!("adding {dir:?}: {e}"));
        let scan_report = crate::scan::scan_root(&conn, &scanned_root)
            .unwrap_or_else(|e| panic!("scanning {dir:?}: {e}"));
        assert!(
            scan_report.refused.is_none(),
            "{dir:?} must not be refused as empty: {:?}",
            scan_report.refused
        );
        roots.push((scanned_root.id, dir));
    }
    let report = crate::derive::derive(&conn).unwrap_or_else(|e| panic!("deriving {root:?}: {e}"));

    assert!(
        report.works > 0,
        "the corpus must derive at least one work, or this check measures nothing"
    );

    let zero_page_members: i64 = conn
        .query_row("SELECT count(*) FROM member WHERE pages <= 0", [], |r| {
            r.get(0)
        })
        .expect("counting zero-page members");
    assert_eq!(
        zero_page_members, 0,
        "every member must hold at least one page — a zero-page member is C1's own shape, \
         a container standing in for the archive suppressed beneath it"
    );

    // One row per member, with what derive recorded about its work and copy,
    // and the libraries reaching its directory, the set O837's rulings file it by.
    struct Held {
        work: i64,
        entry: bool,
        path: String,
        copy_chapter: Option<bool>,
        numbered: bool,
        libraries: Vec<i64>,
        address: Option<String>,
    }
    let reaching = crate::reach::libraries_reaching_each(
        &crate::scan::roots(&conn).unwrap_or_else(|e| panic!("reading the roots: {e}")),
    );
    let mut stmt = conn
        .prepare(
            "SELECT w.id, w.chapter_entry, m.path, m.copy_chapter, \
                    m.chapter_declared IS NOT NULL, m.root_id, w.entry_libraries \
               FROM member m \
               JOIN edition e ON m.edition_id = e.id \
               JOIN work w ON e.work_id = w.id \
              ORDER BY w.id",
        )
        .expect("preparing the members");
    let members: Vec<Held> = stmt
        .query_map([], |r| {
            let root: Option<i64> = r.get(5)?;
            Ok(Held {
                work: r.get(0)?,
                entry: r.get(1)?,
                path: r.get(2)?,
                copy_chapter: r.get(3)?,
                numbered: r.get(4)?,
                libraries: (root.and_then(|id| reaching.get(&id)))
                    .cloned()
                    .unwrap_or_default(),
                address: r.get(6)?,
            })
        })
        .expect("querying the members")
        .collect::<Result<_, _>>()
        .expect("collecting the members");
    drop(stmt);
    let mut stmt = conn
        .prepare(
            "SELECT w.id, s.path, s.copy_chapter FROM spare s \
               JOIN edition e ON s.edition_id = e.id \
               JOIN work w ON e.work_id = w.id \
              WHERE w.chapter_entry = 1 \
              ORDER BY w.id",
        )
        .expect("preparing the entries' spares");
    let entry_spares: Vec<(i64, String, Option<bool>)> = stmt
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .expect("querying the entries' spares")
        .collect::<Result<_, _>>()
        .expect("collecting the entries' spares");
    drop(stmt);

    let settled_dir = |path: &str| {
        let at = std::path::Path::new(path);
        roots
            .iter()
            .find(|(_, dir)| at.starts_with(dir))
            .map_or_else(
                || format!("(no known settled root: {path})"),
                |(_, dir)| dir.display().to_string(),
            )
    };
    let mut dirs_per_work: std::collections::BTreeMap<i64, std::collections::BTreeSet<String>> =
        std::collections::BTreeMap::new();
    let mut sets_per_entry: std::collections::BTreeMap<i64, std::collections::BTreeSet<Vec<i64>>> =
        std::collections::BTreeMap::new();
    let mut misaddressed: std::collections::BTreeSet<(i64, Option<String>, Vec<i64>)> =
        std::collections::BTreeSet::new();
    for held in &members {
        if held.entry {
            sets_per_entry
                .entry(held.work)
                .or_default()
                .insert(held.libraries.clone());
            let address = (!held.libraries.is_empty())
                .then(|| crate::chapter_entry::address(&held.libraries));
            if held.address != address {
                misaddressed.insert((held.work, held.address.clone(), held.libraries.clone()));
            }
        }
        dirs_per_work
            .entry(held.work)
            .or_default()
            .insert(settled_dir(&held.path));
    }

    // As with `report.works` above: with no entry formed, the set, address and
    // chapters-only checks below hold by checking nothing.
    assert!(
        !sets_per_entry.is_empty(),
        "the corpus must form at least one chapter entry, or the checks on chapter entries \
         measure nothing"
    );

    // Ahead of the one-root check, which here fails on the same entries, so a
    // library left out of the entry's key is reported as the ruling's shape.
    let spanning: Vec<(i64, Vec<Vec<i64>>)> = sets_per_entry
        .into_iter()
        .filter(|(_, sets)| sets.len() > 1)
        .map(|(id, sets)| (id, sets.into_iter().collect()))
        .collect();
    assert!(
        spanning.is_empty(),
        "chapter entr(ies) hold members of directories reached by different sets of libraries, \
         where O837's rulings key an entry by the set of libraries reaching its directories: \
         {spanning:?}"
    );
    // The next derive finds an entry's row by this address (`derive::held_work`).
    assert!(
        misaddressed.is_empty(),
        "chapter entr(ies) addressed by other than the libraries reaching their members' \
         directories, as (work, `work.entry_libraries`, those libraries): {misaddressed:?}"
    );

    let mixed: Vec<(i64, Vec<String>)> = dirs_per_work
        .into_iter()
        .filter(|(_, dirs)| dirs.len() > 1)
        .map(|(id, dirs)| (id, dirs.into_iter().collect()))
        .collect();
    assert!(
        mixed.is_empty(),
        "work(s) hold members from more than one settled directory, which is C3's shape twice \
         over — a rule or a suppression bug swallowing material across series: {mixed:?}"
    );

    // A pack's number is never stored (`chapter_entry::number`), so its name
    // is what says it is a chapter; a volume has no number and is no pack.
    let not_chapters: Vec<(i64, &str)> = members
        .iter()
        .filter(|held| held.entry)
        .filter(|held| {
            let name = std::path::Path::new(&held.path)
                .file_name()
                .and_then(|name| name.to_str())
                .unwrap_or_default();
            let pack = matches!(
                crate::chapter_entry::place_of(name, None),
                crate::chapter_entry::Place::Range { .. }
            );
            held.copy_chapter != Some(true) || !(held.numbered || pack)
        })
        .map(|held| (held.work, held.path.as_str()))
        .chain(
            entry_spares
                .iter()
                .filter(|(_, _, copy_chapter)| *copy_chapter != Some(true))
                .map(|(work, path, _)| (*work, path.as_str())),
        )
        .collect();
    assert!(
        not_chapters.is_empty(),
        "chapter entr(ies) hold a member or spare that is not a chapter — a volume filed into \
         its series' entry: {not_chapters:?}"
    );
}
