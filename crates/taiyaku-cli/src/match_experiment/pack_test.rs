//! Pack cuts, part A: a range-named pack of several volumes cut into its
//! volumes by content, measured over a scanned copy's store
//! (`docs/superpowers/specs/2026-11-22-content-matching-pack-cuts-design.md`).
//!
//! The store is opened read-only and its files listed as the match pass
//! lists them ([`listing`]). A store or a recorded table that names a
//! held-out pack is refused by path before a print or a score in it is read.
//!
//! - `TAIYAKU_PACK_STORE`: the scanned copy's `library.db`.
//! - `TAIYAKU_PACK_RECORDED`: the c2 `scores.tsv` of the print fix's dev
//!   run (`docs/superpowers/specs/2026-12-06-print-fix-design.md`).
//! - `TAIYAKU_MATCH_EVIDENCE`: the directory the runs write into.
//!
//! `TAIYAKU_PACK_STORE` unset skips. A variable set to anything but an
//! absolute path to an existing file, or for the evidence an existing
//! directory, panics, for the reason [`material`] gives.
//!
//! The packs' truth is drafted from their pages' names in the test library
//! ([`draft_pack_truth`]), and each dev pack's cut is predicted by hand
//! from that truth and the names before the finder runs (spec, "Checks that
//! prove it", 3): `pack_test/dev_truth.json` and
//! `pack_test/dev_prediction.json`.
//!
//! - `TAIYAKU_MATCH_LIBRARY`: the alias view of the test library the
//!   manifest's paths are under, with `TAIYAKU_MATCH_EVIDENCE` as
//!   [`material`] requires.
//! - `TAIYAKU_PACK_DRAFT`: `dev` or `held-out`, which packs to draft.
//!
//! The committed paths use aliases for some names, the held-out packs' among
//! them, so `TAIYAKU_MATCH_LIBRARY` and the held-out run's
//! `TAIYAKU_PACK_STORE` must carry the alias names. [`material`] refuses a
//! library that is no alias view, and the held-out run refuses a store without
//! one of its packs. `TAIYAKU_PACK_RECORDED` must name its files as the store
//! does, and nothing refuses one that does not: [`pack_c_is_the_recorded_c`]
//! leaves out a row naming a file the store does not hold, says so only in
//! what it prints, and passes if the rows left agree.
//!
//! [`pack_dev`] then runs the finder ([`find`]) on each dev pack and sets
//! its cut beside the prediction and the truth.
//!
//! [`held_out::pack_held_out`] runs it once on the held-out packs, against
//! the prediction committed in `pack_test/held_out_prediction.json` (spec,
//! "Checks that prove it", 4).
//!
//! [`material`]: super::material

use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt::Write as _;
use std::path::{Component, Path, PathBuf};

use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use taiyaku_library::pack_cut::{Cut, Piece, Stretch, Whole, cut};
use taiyaku_read::{member_page_names, volume_number_marked, volume_range_marked};
use taiyaku_serve::fingerprint::VERSION;
use taiyaku_serve::pack_match::{Listing, listed, pack_leaders, stretches};
use taiyaku_serve::volume_match::{Slots, score};

use super::manifest::{Kind, Manifest, Split};
use super::print_test::rescore::{SCORES_COLUMNS, read_head};
use super::{material, put, refuse_unusable, stamp};
use crate::fingerprint::variant::Variant;

mod held_out;
mod tests;

/// The name of the held-out packs' directory, which lies in one named
/// [`RAW_DIR`] wherever a store is rooted.
const HELD_OUT_DIR: &str = "Kobayashi-san Chi no Meidoragon";
const RAW_DIR: &str = "Raw";

/// A recorded pack row: its a, its b and its score.
type PackRow = (String, String, f64);

/// A member's path as the recorded tables name it: its root directory's
/// name, `/`, and its path under that root. The member's path is taken
/// absolute, as a scan stores it, or relative to the root.
fn library_path(root: &Path, member_path: &str) -> Option<String> {
    let name = root.file_name()?.to_str()?;
    let path = Path::new(member_path);
    let under = if path.is_absolute() {
        path.strip_prefix(root).ok()?
    } else {
        path
    };
    Some(format!("{name}/{}", under.to_str()?))
}

/// Whether the member at `member_path` under `root` may be a held-out
/// file, failing closed: its path runs through [`RAW_DIR`] then
/// [`HELD_OUT_DIR`] wherever its store is rooted, or it lies outside its
/// root, where nothing says which directory holds it.
fn held_out(root: &Path, member_path: &str) -> bool {
    library_path(root, member_path).is_none() || held_out_path(root.join(member_path))
}

/// Whether `path` holds [`RAW_DIR`] then [`HELD_OUT_DIR`] as two
/// consecutive components, anywhere in it.
fn held_out_path(path: impl AsRef<Path>) -> bool {
    let parts: Vec<Component<'_>> = path.as_ref().components().collect();
    (parts.windows(2))
        .any(|pair| pair[0].as_os_str() == RAW_DIR && pair[1].as_os_str() == HELD_OUT_DIR)
}

/// The store at `path`, opened as `Library::open_read` opens a reader:
/// read-only, and `query_only` besides.
fn open_store(path: &Path) -> Connection {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(path, flags)
        .unwrap_or_else(|e| panic!("opening {} read-only: {e}", path.display()));
    conn.pragma_update(None, "query_only", 1)
        .unwrap_or_else(|e| panic!("{}: setting query_only: {e}", path.display()));
    conn
}

/// Every member's digest, with each root that reaches it and its path. The
/// roots are `member_root`'s, the links `participants` reads a member by.
fn store_paths(conn: &Connection) -> Vec<(String, PathBuf, String)> {
    let failed = |e: rusqlite::Error| -> ! { panic!("listing the store's members: {e}") };
    let mut stmt = conn
        .prepare(
            "SELECT m.sha256, r.path, m.path
               FROM member m
               JOIN member_root mr ON mr.member_id = m.id
               JOIN root r ON r.id = mr.root_id
              ORDER BY m.sha256, r.path",
        )
        .unwrap_or_else(|e| failed(e));
    (stmt.query_map([], |row| {
        let root: String = row.get(1)?;
        Ok((row.get(0)?, PathBuf::from(root), row.get(2)?))
    }))
    .and_then(Iterator::collect)
    .unwrap_or_else(|e| failed(e))
}

/// A store any of whose members is held out, refused naming only how many,
/// so the refusal prints nothing of them.
fn refuse_held_out(paths: &[(String, PathBuf, String)]) -> Result<(), String> {
    let held = (paths.iter())
        .filter(|(_, root, path)| held_out(root, path))
        .count();
    if held == 0 {
        return Ok(());
    }
    Err(format!(
        "{held} of the store's member paths are held out: a dev run reads a store without them"
    ))
}

/// The store's participants at this build's print, through the match pass's
/// own participant step ([`listed`]). It refuses nothing; a dev run reads
/// through [`dev_listing`].
fn listing(conn: &Connection) -> Listing {
    let participants =
        taiyaku_library::matches::participants(conn, VERSION).unwrap_or_else(|why| panic!("{why}"));
    listed(participants)
}

/// [`listing`], once the store is found to hold no held-out member, in one
/// read so the refusal and the listing see the same store.
fn dev_listing(conn: &Connection) -> Listing {
    let _snapshot = taiyaku_library::one_snapshot(conn)
        .unwrap_or_else(|e| panic!("starting a read of the store: {e}"));
    if let Err(why) = refuse_held_out(&store_paths(conn)) {
        panic!("{why}");
    }
    listing(conn)
}

/// The pack line's rows of a c2 `scores.tsv` as (a, b, score), `score`
/// being its C′ re-score, and how many were left out as held out. A row is
/// left out on its paths alone, before its score is parsed.
///
/// # Errors
///
/// If the file does not open as a c2 `scores.tsv`, or a row kept is not
/// one of its rows.
fn recorded_pack_rows(text: &str) -> Result<(Vec<PackRow>, usize), String> {
    let (variant, rows) = read_head(text, SCORES_COLUMNS)?;
    if variant != Variant::JoinOnly {
        return Err(format!("written under print {}, not c2", variant.name()));
    }
    let columns = SCORES_COLUMNS.split('\t').count();
    let mut kept = Vec::new();
    let mut held = 0;
    for (k, row) in rows.enumerate() {
        let at = |why: String| format!("row {}: {why}", k + 1);
        let cells: Vec<&str> = row.split('\t').collect();
        if cells.first() != Some(&"pack") {
            continue;
        }
        let (Some(a), Some(b)) = (cells.get(2), cells.get(3)) else {
            return Err(at("no a and b".to_owned()));
        };
        if held_out_path(a) || held_out_path(b) {
            held += 1;
            continue;
        }
        if cells.len() != columns {
            return Err(at(format!("{} cells, not {columns}", cells.len())));
        }
        let score = (cells[7].parse())
            .map_err(|_| at(format!("the score {:?} is not a number", cells[7])))?;
        kept.push(((*a).to_owned(), (*b).to_owned(), score));
    }
    Ok((kept, held))
}

/// Why `value` cannot be used for `var`, a file's path, or `None` when it
/// can: [`super::unusable`] for a file.
fn unusable_file(var: &str, value: &str, is_file: bool) -> Option<String> {
    if Path::new(value).is_absolute() && is_file {
        return None;
    }
    Some(format!(
        "{var}={value} is not an absolute path to an existing file. cargo runs each \
         package's tests from that package's own directory, so a relative path resolves \
         under crates/taiyaku-cli/ and finds nothing. Pass an absolute path."
    ))
}

/// `var`'s file, or `None` when it is unset; panics when it is set to
/// anything [`unusable_file`] refuses.
fn file_var(var: &str) -> Option<PathBuf> {
    let value = std::env::var(var).ok()?;
    if let Some(why) = unusable_file(var, &value, Path::new(&value).is_file()) {
        panic!("{why}");
    }
    Some(PathBuf::from(value))
}

/// The store and the evidence directory of a run, or `None` when
/// `TAIYAKU_PACK_STORE` is unset; panics when either is set to anything
/// unusable, or the store is set alone.
fn store_and_evidence() -> Option<(PathBuf, PathBuf)> {
    let Some(store) = file_var("TAIYAKU_PACK_STORE") else {
        eprintln!("TAIYAKU_PACK_STORE unset; skipping");
        return None;
    };
    let evidence = std::env::var("TAIYAKU_MATCH_EVIDENCE")
        .unwrap_or_else(|_| panic!("TAIYAKU_PACK_STORE is set but TAIYAKU_MATCH_EVIDENCE is not"));
    refuse_unusable("TAIYAKU_MATCH_EVIDENCE", &evidence);
    Some((store, PathBuf::from(evidence)))
}

/// Two C's the same to six places, as the recorded tables compare them. A
/// NaN is the same as nothing.
fn same_c(server: f64, recorded: f64) -> bool {
    (server - recorded).abs() < 5e-7
}

/// Checks 1 (spec, "Checks"): the server's C over each recorded pack row
/// whose two files take part in the store is the C′ the print fix's dev run
/// recorded. Writes `<EVIDENCE>/checks1.tsv`, the rows compared.
#[test]
fn pack_c_is_the_recorded_c() {
    let Some((store, evidence)) = store_and_evidence() else {
        return;
    };
    let recorded = file_var("TAIYAKU_PACK_RECORDED")
        .unwrap_or_else(|| panic!("TAIYAKU_PACK_STORE is set but TAIYAKU_PACK_RECORDED is not"));
    let stamp = stamp("pack_c_is_the_recorded_c");

    let text = std::fs::read_to_string(&recorded)
        .unwrap_or_else(|e| panic!("{}: {e}", recorded.display()));
    let (rows, held) =
        recorded_pack_rows(&text).unwrap_or_else(|why| panic!("{}: {why}", recorded.display()));
    drop(text);

    let conn = open_store(&store);
    let listing = dev_listing(&conn);
    let paths = store_paths(&conn);
    let at_key: HashMap<&str, usize> = (listing.entries.iter().enumerate())
        .map(|(at, entry)| (entry.key.as_str(), at))
        .collect();
    let unprinted = unprinted(&conn);
    let listed_unprinted = (unprinted.iter())
        .filter(|digest| at_key.contains_key(digest.as_str()))
        .count();
    println!(
        "listing: {} files of {} member paths; {} members without a whole print at version \
         {VERSION}, {listed_unprinted} of them listed",
        listing.entries.len(),
        paths.len(),
        unprinted.len(),
    );
    assert_eq!(
        listed_unprinted, 0,
        "a file without a whole print takes no part"
    );

    let digest_of: HashMap<String, &str> = (paths.iter())
        .filter_map(|(digest, root, path)| Some((library_path(root, path)?, digest.as_str())))
        .collect();
    let side = |path: &str| {
        digest_of
            .get(path)
            .and_then(|digest| at_key.get(digest))
            .copied()
    };
    let slots = |at: usize| Slots {
        hashes: listing.entries[at].slots.clone(),
        table: listing.tables[at].clone(),
    };

    let mut out = format!("{stamp}\na\tb\trecorded\tserver\n");
    let (mut absent, mut differ, mut packs) = (0, Vec::new(), BTreeSet::new());
    // Why each file of a row not compared is absent, so a path the join
    // misses shows as one not in the store rather than hiding in the count.
    let mut unmet: BTreeMap<&str, &str> = BTreeMap::new();
    let mut compared = 0;
    for (a, b, recorded_c) in &rows {
        let (Some(x), Some(y)) = (side(a), side(b)) else {
            absent += 1;
            for path in [a, b].into_iter().filter(|path| side(path).is_none()) {
                let why = if digest_of.contains_key(path.as_str()) {
                    "takes no part"
                } else {
                    "not in the store"
                };
                unmet.insert(path, why);
            }
            continue;
        };
        let (kx, ky) = (&listing.entries[x].key, &listing.entries[y].key);
        let c = score((kx, &slots(x)), (ky, &slots(y))).c;
        compared += 1;
        for (at, path) in [(x, a), (y, b)] {
            if listing.entries[at].volume_end.is_some() {
                packs.insert(path.as_str());
            }
        }
        let _ = writeln!(out, "{a}\t{b}\t{recorded_c}\t{c}");
        if !same_c(c, *recorded_c) {
            differ.push(format!("{a}\t{b}\trecorded {recorded_c}\tserver {c}"));
        }
    }
    put(&evidence.join("checks1.tsv"), &out);
    println!(
        "pack rows compared: {compared} (over {} packs), absent: {absent}, held out: {held}",
        packs.len()
    );
    for (path, why) in &unmet {
        println!("absent, {why}: {path}");
    }
    for line in &differ {
        println!("differs: {line}");
    }
    assert!(
        compared > 0,
        "no recorded pack row's two files take part in the store"
    );
    assert!(
        differ.is_empty(),
        "{} of {compared} rows differ",
        differ.len()
    );
}

/// The dev packs' directories under [`RAW_DIR`] (spec, "Checks that prove
/// it", 3).
const DEV_DIRS: [&str; 2] = [
    "Kaguya-sama wa Kokurasetai - Tensai-tachi no Ren'ai Zunosen",
    "[Oshi no Ko]",
];

/// One subdirectory of a pack: its name, the volume its name reads, and its
/// pages, `first` counted from the pack's first page. One that holds its
/// volume twice is split by hand into two parts of its name, since a seam
/// pairs one piece with one part.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Part {
    name: String,
    volume: Option<f64>,
    first: u32,
    pages: u32,
}

/// A pack's truth: the range its name reads, its page count, and its parts
/// in page order.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Truth {
    path: String,
    range: (f64, f64),
    pages: u32,
    parts: Vec<Part>,
}

/// A truth file as [`draft_pack_truth`] writes it; `note` also says by what
/// rules it was then edited by hand.
#[derive(Debug, Serialize, Deserialize)]
struct TruthFile {
    stamp: String,
    note: String,
    packs: Vec<Truth>,
}

/// A pack's predicted cut, written before the finder runs: `"cut"` with
/// each piece's volume, first page and last page, or `"whole"` with no
/// pieces. A piece's last page is the page before the next piece's first,
/// the last piece's the pack's last; it is reported, not judged (spec,
/// "Checks that prove it", 4).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Predicted {
    path: String,
    outcome: String,
    why: String,
    pieces: Vec<(f64, u32, u32)>,
}

/// A prediction file: how it was written, then a prediction per pack.
#[derive(Debug, Serialize, Deserialize)]
struct PredictionFile {
    note: String,
    packs: Vec<Predicted>,
}

/// This module's committed files' directory, read at run time so the crate
/// builds before a draft writes them.
fn pack_source() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("src/match_experiment/pack_test")
}

/// A page index as a `u32`, as the store counts pages.
fn page_index(n: usize) -> u32 {
    u32::try_from(n).unwrap_or_else(|_| panic!("{n} pages is more than a u32 holds"))
}

/// Why a pack's truth does not read.
#[derive(Debug)]
struct Unread {
    /// Names no pack and no file, so a held-out draft can print it.
    cause: &'static str,
    detail: String,
}

/// [`read_truth`], panicking with the pack's name where it does not read.
fn truth_of(library: &Path, pack: &str) -> Truth {
    read_truth(library, pack).unwrap_or_else(|why| panic!("{pack}: {} ({})", why.cause, why.detail))
}

/// The truth of the pack at `pack` under `library`, from its pages' names
/// alone, in the server's page order: one part per first path component,
/// with the volume its name reads where a marker says so. A page directly
/// under the pack falls in a part named `""`, which reads no volume.
///
/// # Errors
///
/// If the pack's name reads no range, its pages do not list, or a
/// subdirectory's pages do not sit together in the page order, which a part's
/// first page and count cannot say.
fn read_truth(library: &Path, pack: &str) -> Result<Truth, Unread> {
    let unread = |cause, detail: &str| Unread {
        cause,
        detail: detail.to_owned(),
    };
    let name = pack.rsplit('/').next().unwrap_or(pack);
    let range = volume_range_marked(name).ok_or_else(|| unread("its name reads no range", name))?;
    let pages = member_page_names(&library.join(pack))
        .map_err(|why| unread("its pages do not list", &why))?;
    let mut parts: Vec<Part> = Vec::new();
    for (at, page) in pages.iter().enumerate() {
        let dir = page.split_once('/').map_or("", |(dir, _)| dir);
        if let Some(part) = parts.last_mut().filter(|part| part.name == dir) {
            part.pages += 1;
            continue;
        }
        if parts.iter().any(|part| part.name == dir) {
            return Err(unread("a subdirectory's pages are not together", dir));
        }
        parts.push(Part {
            name: dir.to_owned(),
            volume: volume_number_marked(dir),
            first: page_index(at),
            pages: 1,
        });
    }
    Ok(Truth {
        path: pack.to_owned(),
        range,
        pages: page_index(pages.len()),
        parts,
    })
}

/// The manifest's `dev` packs directly in one of `dirs` under [`RAW_DIR`],
/// in the manifest's order.
fn packs_in(manifest: &Manifest, dirs: &[&str]) -> Vec<String> {
    let in_dirs = |path: &str| {
        let parent = Path::new(path).parent();
        dirs.iter()
            .any(|dir| parent == Some(Path::new(RAW_DIR).join(dir).as_path()))
    };
    (manifest.members.iter())
        .filter(|m| m.split == Split::Dev && m.kind == Kind::Pack && in_dirs(&m.path))
        .map(|m| m.path.clone())
        .collect()
}

/// The dev packs, chosen by directory since the manifest's dev packs include
/// the held-out ones; panics on any path under [`HELD_OUT_DIR`].
fn dev_packs(manifest: &Manifest) -> Vec<String> {
    let packs = packs_in(manifest, &DEV_DIRS);
    let held = packs.iter().filter(|path| held_out_path(path)).count();
    assert_eq!(held, 0, "{held} of the dev packs chosen are held out");
    packs
}

/// The held-out packs. The manifest marks them `dev` too, so only their
/// directory tells them from the packs [`dev_packs`] chooses.
fn held_out_packs(manifest: &Manifest) -> Vec<String> {
    packs_in(manifest, &[HELD_OUT_DIR])
}

/// The truth of each of the seven held-out `packs`.
///
/// # Errors
///
/// If `packs` are not seven, or one's truth does not read. The error names
/// no pack and no file, only a pack's place in `packs`, since it is printed.
fn held_out_truths(library: &Path, packs: &[String]) -> Result<Vec<Truth>, String> {
    if packs.len() != 7 {
        return Err(format!("{} held-out packs chosen, not 7", packs.len()));
    }
    (packs.iter().enumerate())
        .map(|(at, pack)| {
            read_truth(library, pack)
                .map_err(|why| format!("held-out pack {} of 7: {}", at + 1, why.cause))
        })
        .collect()
}

fn committed_manifest() -> Manifest {
    serde_json::from_str(include_str!("manifest.json")).expect("manifest.json parses")
}

/// Writes `text` to a new file at `path`, refusing one that exists so a
/// draft never replaces a truth already edited by hand.
fn write_new(path: &Path, text: &str) {
    use std::io::Write as _;
    let mut file = std::fs::File::create_new(path)
        .unwrap_or_else(|e| panic!("{}: {e}; a draft writes only a new file", path.display()));
    file.write_all(text.as_bytes())
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()));
}

/// Drafts the packs' truth from their pages' names ([`truth_of`]).
/// `TAIYAKU_PACK_DRAFT=dev` writes the dev packs' to `dev_truth.json` beside
/// this module. `held-out` writes the held-out packs' to
/// `<EVIDENCE>/held-out-truth.json` and prints nothing of them: their
/// committed prediction carries their truth, so a second copy stays out of
/// the source tree.
#[test]
fn draft_pack_truth() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let Ok(mode) = std::env::var("TAIYAKU_PACK_DRAFT") else {
        eprintln!("TAIYAKU_PACK_DRAFT unset; skipping");
        return;
    };
    let manifest = committed_manifest();
    // Each mode refuses a selection of another size than the plan's (Global
    // Constraints), so one that reaches a pack it should not writes nothing.
    let (truths, out) = match mode.as_str() {
        "dev" => {
            let packs = dev_packs(&manifest);
            assert_eq!(packs.len(), 29, "the dev packs chosen");
            let truths: Vec<Truth> = (packs.iter())
                .map(|pack| truth_of(&material.library, pack))
                .collect();
            for truth in &truths {
                let unread: Vec<&str> = (truth.parts.iter())
                    .filter(|part| part.volume.is_none())
                    .map(|part| part.name.as_str())
                    .collect();
                println!(
                    "{}: {} pages, {} parts, reading no volume: {unread:?}",
                    truth.path,
                    truth.pages,
                    truth.parts.len()
                );
            }
            (truths, pack_source().join("dev_truth.json"))
        }
        "held-out" => {
            let truths = held_out_truths(&material.library, &held_out_packs(&manifest))
                .unwrap_or_else(|why| panic!("{why}"));
            (truths, material.evidence.join("held-out-truth.json"))
        }
        other => panic!("TAIYAKU_PACK_DRAFT={other} is neither dev nor held-out"),
    };
    let file = TruthFile {
        stamp: stamp("draft_pack_truth"),
        note: "Drafted by draft_pack_truth from the packs' page names alone.".to_owned(),
        packs: truths,
    };
    let json = serde_json::to_string_pretty(&file).expect("a truth serialises") + "\n";
    write_new(&out, &json);
    println!("{} packs written to {}", file.packs.len(), out.display());
}

/// The members with no `whole` print at [`VERSION`], by digest: the files
/// the listing must leave out (plan, Global Constraints).
fn unprinted(conn: &Connection) -> BTreeSet<String> {
    let failed = |e: rusqlite::Error| -> ! { panic!("listing the unprinted members: {e}") };
    let mut stmt = conn
        .prepare(
            "SELECT m.sha256 FROM member m
              WHERE NOT EXISTS (SELECT 1 FROM fingerprint f WHERE f.sha256 = m.sha256
                                   AND f.version = ?1 AND f.outcome = 'whole')",
        )
        .unwrap_or_else(|e| failed(e));
    (stmt.query_map([VERSION], |row| row.get(0)))
        .and_then(Iterator::collect)
        .unwrap_or_else(|e| failed(e))
}

/// One of this module's committed JSON files, read at run time.
fn committed(name: &str) -> String {
    let file = pack_source().join(name);
    std::fs::read_to_string(&file).unwrap_or_else(|e| panic!("{}: {e}", file.display()))
}

/// The dev packs' truth, as committed.
fn dev_truth() -> TruthFile {
    serde_json::from_str(&committed("dev_truth.json"))
        .unwrap_or_else(|e| panic!("dev_truth.json: {e}"))
}

/// The dev packs' prediction, as committed.
fn dev_prediction() -> PredictionFile {
    serde_json::from_str(&committed("dev_prediction.json"))
        .unwrap_or_else(|e| panic!("dev_prediction.json: {e}"))
}

/// The seam finder on the range pack `listing.entries[pack]`: the stretches
/// of each file it is scored against, leader by leader, and the cut they give.
fn find(listing: &Listing, pack: usize) -> (Vec<Stretch>, Cut) {
    let entry = &listing.entries[pack];
    let range = (entry.volume.zip(entry.volume_end))
        .unwrap_or_else(|| panic!("{} is no range pack", entry.key));
    let found: Vec<Stretch> = (pack_leaders(&listing.entries, pack).into_iter())
        .flat_map(|at| {
            let volume = (listing.entries[at].volume).expect("a leader is a single volume");
            stretches(volume, listing.side(at), listing.side(pack))
        })
        .collect();
    let cut = cut(range, listing.pages[pack], &found);
    (found, cut)
}

/// Pages of a pack read as one volume's: a piece of its cut, a part of its
/// truth or a predicted piece.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Span {
    volume: Option<f64>,
    first: u32,
    pages: u32,
}

impl Span {
    fn of_piece(piece: &Piece) -> Span {
        Span {
            volume: Some(piece.volume),
            first: piece.first,
            pages: piece.pages,
        }
    }

    fn of_part(part: &Part) -> Span {
        Span {
            volume: part.volume,
            first: part.first,
            pages: part.pages,
        }
    }

    fn of_predicted(&(volume, first, last): &(f64, u32, u32)) -> Span {
        Span {
            volume: Some(volume),
            first,
            pages: last + 1 - first,
        }
    }

    /// The pages both hold, 0 where they read different volumes or either
    /// reads none.
    fn shared(&self, other: &Span) -> u32 {
        let same = (self.volume.zip(other.volume)).is_some_and(|(x, y)| x.total_cmp(&y).is_eq());
        if !same {
            return 0;
        }
        (self.first + self.pages)
            .min(other.first + other.pages)
            .saturating_sub(self.first.max(other.first))
    }
}

/// The part each piece pairs with, one to one, by its place in `parts`: of
/// the pieces and parts of one volume that share pages, the pair sharing most
/// first, the earlier piece and then the earlier part on a tie. So each piece
/// of a volume printed twice meets its own copy, and a piece of the second
/// copy alone meets that one. No tolerance is read, so one can be measured
/// from the pairs.
fn paired(pieces: &[Span], parts: &[Span]) -> Vec<Option<usize>> {
    let mut shared: Vec<(u32, usize, usize)> = (pieces.iter().enumerate())
        .flat_map(|(p, piece)| {
            (parts.iter().enumerate()).map(move |(t, part)| (piece.shared(part), p, t))
        })
        .filter(|&(pages, ..)| pages > 0)
        .collect();
    shared.sort_by_key(|&(pages, p, t)| (Reverse(pages), p, t));
    let mut met = vec![None; pieces.len()];
    let mut taken = vec![false; parts.len()];
    for (_, p, t) in shared {
        if met[p].is_none() && !taken[t] {
            met[p] = Some(t);
            taken[t] = true;
        }
    }
    met
}

/// How a piece of a cut stands against the pack's truth.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Verdict {
    Right,
    /// No part of its volume is left to pair with it.
    WrongVolume,
    /// Its part opens `by` pages away, more than the tolerance.
    PastTolerance {
        by: u32,
    },
}

/// Each piece of `cut` against the part of `truth` it pairs with
/// ([`paired`]), in page order; none for a pack kept whole.
fn right_pieces(truth: &Truth, cut: &Cut, tolerance: u32) -> Vec<Verdict> {
    let Cut::Pieces(pieces) = cut else {
        return Vec::new();
    };
    let spans: Vec<Span> = pieces.iter().map(Span::of_piece).collect();
    let parts: Vec<Span> = truth.parts.iter().map(Span::of_part).collect();
    (paired(&spans, &parts).into_iter().zip(&spans))
        .map(|(part, piece)| {
            let Some(part) = part else {
                return Verdict::WrongVolume;
            };
            let by = piece.first.abs_diff(parts[part].first);
            if by <= tolerance {
                Verdict::Right
            } else {
                Verdict::PastTolerance { by }
            }
        })
        .collect()
}

/// The parts of `truth` on whose first page no piece of `cut` opens, within
/// `tolerance`: a copy a piece swallowed, or a volume's own part behind an
/// extras part of its number. It is told, not judged, and a pack kept whole
/// opens on nothing and lists none.
fn unopened(truth: &Truth, cut: &Cut, tolerance: u32) -> Vec<Span> {
    let Cut::Pieces(pieces) = cut else {
        return Vec::new();
    };
    let pieces: Vec<Span> = pieces.iter().map(Span::of_piece).collect();
    let opened = |part: &Span| {
        (pieces.iter())
            .any(|piece| piece.shared(part) > 0 && piece.first.abs_diff(part.first) <= tolerance)
    };
    (truth.parts.iter().map(Span::of_part))
        .filter(|part| !opened(part))
        .collect()
}

/// Why a pack stays whole, in words.
fn whole_because(why: &Whole) -> String {
    match why {
        Whole::NoStretch { volume, best_c } => {
            let best = best_c.map_or("none".to_owned(), |c| c.to_string());
            format!("no stretch of {volume} at the bar, best C {best}")
        }
        Whole::OutsideRange { volume, partner } => {
            format!("a stretch of {volume}, outside the range, from {partner}")
        }
        Whole::Overlap { first, second } => format!("{first} and {second} share a page"),
    }
}

/// `first..=last` as volume `volume`'s, for a table's cell.
fn span_cell(span: &Span) -> String {
    let volume = span.volume.map_or("-".to_owned(), |v| v.to_string());
    format!("{volume}:{}-{}", span.first, span.first + span.pages - 1)
}

/// A cut's outcome as a prediction writes it, why a pack stays whole, and the
/// pieces it has.
fn outcome_of(cut: &Cut) -> (&'static str, String, Vec<Span>) {
    match cut {
        Cut::Pieces(pieces) => (
            "cut",
            String::new(),
            pieces.iter().map(Span::of_piece).collect(),
        ),
        Cut::Whole(why) => ("whole", whole_because(why), Vec::new()),
    }
}

/// `spans` in one table cell.
fn span_cells(spans: &[Span]) -> String {
    let cells: Vec<String> = spans.iter().map(span_cell).collect();
    cells.join(" ")
}

const STRETCH_COLUMNS: &str = "pack\tcandidate\tvolume\tc\tfirst\tlast";
const SEAM_COLUMNS: &str = "pack\toutcome\twhy\tpieces";

/// Each digest's path as the recorded tables name it ([`library_path`]), its
/// first root's where several reach it.
fn paths_by_digest(paths: &[(String, PathBuf, String)]) -> HashMap<&str, String> {
    let mut path_of = HashMap::new();
    for (digest, root, path) in paths {
        if let Some(named) = library_path(root, path) {
            path_of.entry(digest.as_str()).or_insert(named);
        }
    }
    path_of
}

/// `pack`'s rows of `stretches.tsv`, under [`STRETCH_COLUMNS`]. A candidate
/// with no path is named by its digest.
fn stretch_rows(pack: &str, found: &[Stretch], path_of: &HashMap<&str, String>) -> String {
    found.iter().fold(String::new(), |mut rows, s| {
        let candidate = (path_of.get(s.partner.as_str())).unwrap_or(&s.partner);
        let _ = writeln!(
            rows,
            "{pack}\t{candidate}\t{}\t{}\t{}\t{}",
            s.volume, s.c, s.first, s.last
        );
        rows
    })
}

/// The dev run (spec, "Checks that prove it", 3): [`find`] on each dev pack,
/// beside its prediction and its truth. Writes under `<EVIDENCE>/dev/`
/// `stretches.tsv` (each stretch found), `seams.tsv` (each pack's cut, or why
/// it has none), `compare.tsv` (each outcome and piece beside the predicted
/// one) and `offsets.tsv` (each piece paired with a part, and how many pages
/// after the part it opens). A dev pack that takes no part in the store is
/// named with the reason, in the log and in `seams.tsv`.
#[test]
fn pack_dev() {
    let Some((store, evidence)) = store_and_evidence() else {
        return;
    };
    let stamp = stamp("pack_dev");
    println!("{stamp}");

    let conn = open_store(&store);
    let listing = dev_listing(&conn);
    let paths = store_paths(&conn);
    let at_key: HashMap<&str, usize> = (listing.entries.iter().enumerate())
        .map(|(at, entry)| (entry.key.as_str(), at))
        .collect();
    let digest_of: HashMap<String, &str> = (paths.iter())
        .filter_map(|(digest, root, path)| Some((library_path(root, path)?, digest.as_str())))
        .collect();
    let path_of = paths_by_digest(&paths);
    let predictions: HashMap<String, Predicted> = (dev_prediction().packs.into_iter())
        .map(|predicted| (predicted.path.clone(), predicted))
        .collect();

    let mut stretched = format!("{stamp}\n{STRETCH_COLUMNS}\n");
    let mut seams = format!("{stamp}\n{SEAM_COLUMNS}\n");
    let mut compare = format!("{stamp}\npack\tof\tpredicted\tfound\tseam\n");
    let mut offsets = format!("{stamp}\npack\tvolume\tpiece\tpart\toffset\tname\n");
    let (mut cut_packs, mut whole_packs, mut absent) = (0, 0, 0);
    let mut verdicts: Vec<(String, Verdict)> = Vec::new();
    for truth in &dev_truth().packs {
        let pack = &truth.path;
        let digest = digest_of.get(pack);
        let Some(&at) = digest.and_then(|digest| at_key.get(digest)) else {
            let why = if digest.is_some() {
                "takes no part"
            } else {
                "not a member of the store"
            };
            absent += 1;
            println!("absent, {why}: {pack}");
            let _ = writeln!(seams, "{pack}\tabsent\t{why}\t");
            continue;
        };
        let (found, cut) = find(&listing, at);
        stretched.push_str(&stretch_rows(pack, &found, &path_of));

        match &cut {
            Cut::Pieces(_) => cut_packs += 1,
            Cut::Whole(_) => whole_packs += 1,
        }
        let (outcome, why, spans) = outcome_of(&cut);
        let cells = span_cells(&spans);
        println!("{outcome}: {pack} {why}{cells}");
        let _ = writeln!(seams, "{pack}\t{outcome}\t{why}\t{cells}");

        let predicted = &predictions[pack];
        let _ = writeln!(
            compare,
            "{pack}\toutcome\t{}\t{outcome}\t",
            predicted.outcome
        );
        let foreseen: Vec<Span> = predicted.pieces.iter().map(Span::of_predicted).collect();
        let met = paired(&spans, &foreseen);
        for (piece, of) in spans.iter().zip(&met) {
            let (predicted, seam) = of.map_or(("none".to_owned(), String::new()), |of| {
                let seam = i64::from(piece.first) - i64::from(foreseen[of].first);
                (span_cell(&foreseen[of]), format!("{seam:+}"))
            });
            let _ = writeln!(
                compare,
                "{pack}\tpiece\t{predicted}\t{}\t{seam}",
                span_cell(piece)
            );
        }
        for (at, piece) in foreseen.iter().enumerate() {
            if !met.contains(&Some(at)) {
                let _ = writeln!(compare, "{pack}\tpiece\t{}\tnone\t", span_cell(piece));
            }
        }

        let parts: Vec<Span> = truth.parts.iter().map(Span::of_part).collect();
        for (piece, part) in spans.iter().zip(paired(&spans, &parts)) {
            let Some(part) = part else { continue };
            let offset = i64::from(piece.first) - i64::from(parts[part].first);
            let _ = writeln!(
                offsets,
                "{pack}\t{}\t{}\t{}\t{offset:+}\t{}",
                piece.volume.expect("a piece has a volume"),
                piece.first,
                parts[part].first,
                truth.parts[part].name
            );
        }
        verdicts.extend(
            right_pieces(truth, &cut, 0)
                .into_iter()
                .map(|v| (pack.clone(), v)),
        );
    }

    let dir = evidence.join("dev");
    for (name, text) in [
        ("stretches.tsv", &stretched),
        ("seams.tsv", &seams),
        ("compare.tsv", &compare),
        ("offsets.tsv", &offsets),
    ] {
        put(&dir.join(name), text);
    }
    let wrong = (verdicts.iter())
        .filter(|(_, verdict)| *verdict == Verdict::WrongVolume)
        .count();
    let exact = (verdicts.iter())
        .filter(|(_, verdict)| *verdict == Verdict::Right)
        .count();
    println!(
        "packs: {cut_packs} cut, {whole_packs} whole, {absent} absent; pieces: {}, {exact} \
         opening on their part's first page, {wrong} of a volume no part left to pair",
        verdicts.len()
    );
    let widest = (verdicts.iter())
        .filter_map(|(pack, verdict)| match verdict {
            Verdict::PastTolerance { by } => Some((*by, pack)),
            Verdict::Right | Verdict::WrongVolume => None,
        })
        .max();
    match widest {
        Some((by, pack)) => println!("the widest offset: {by} pages, in {pack}"),
        None => println!("the widest offset: 0 pages"),
    }
    assert!(
        cut_packs + whole_packs > 0,
        "no dev pack takes part in the store"
    );
}
