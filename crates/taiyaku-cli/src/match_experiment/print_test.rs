//! Whether a print other than today's brings more true pairs to the content
//! bars without letting a wrong pair reach them
//! (`docs/superpowers/specs/2026-12-06-print-fix-design.md`).
//!
//! Every line already scored is read back from the evidence its measurement
//! recorded, with that line's own classes, and scored again under one print
//! per run. This module reads that evidence and the new material and decides
//! nothing a product runs: the server keeps its print and bars until a later
//! change points it at the files this module freezes.
//!
//! - `TAIYAKU_MATCH_RECORDED`: the directory the recorded evidence
//!   directories below sit in. Unset is `None`; set to anything but an
//!   absolute path to a directory panics, for the reason [`material`] gives.
//! - `TAIYAKU_MATCH_PRINT`: the print `print_dev` runs, read once by the
//!   entry point before any page is read. `today` is the shipped print, C′,
//!   so a table recorded under the control, the print before it, is
//!   reproduced only by a checkout before O776's server change.
//!
//! [`material`]: super::material

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use taiyaku_serve::fingerprint::tight_strip_runs;

use super::chapter_test::members::manifest as five_a_manifest;
use super::chapter_test::run::read_verdicts;
use super::lookup::edition_paths;
use super::manifest::{Adjudication, Manifest};
use super::volume_test::members::{committed as o340_members, to_manifest};
use super::volume_test::run::git_facts;
use super::{git, material, refuse_unusable, stamp};
use crate::fingerprint::variant::{Variant, page_size};
use held_out::NewMember;
use lines::{
    Reader, Source, five_a_pairs, o340_pairs, o767_not_in_five_a, o767_pairs, o767_readers,
    pr1_pairs, readers,
};
use rescore::Tables;

mod choose;
pub(in crate::match_experiment) mod freeze;
pub(in crate::match_experiment) mod held_out;
mod lines;
pub(in crate::match_experiment) mod rescore;
mod tests;

/// The first measurement's evidence: `dev/` and `held-out/` each hold a
/// `scores.tsv`.
const RECORDED_PR1: &str = "content-matching-evidence";
/// O340's evidence: its one `scores.tsv`.
const RECORDED_O340: &str = "content-matching-o340-evidence";
/// 5a's evidence: `dev/` and `held-out/` each hold a `scores.tsv`.
const RECORDED_5A: &str = "content-chapters-test-evidence";
/// O767's evidence, whose base figures `o767_pairs.json` holds.
const RECORDED_O767: &str = "2026-12-05-o767-prints/evidence";

/// O767's pairs with the C and slots it recorded, copied from its evidence.
const O767_PAIRS: &str = include_str!("print_test/o767_pairs.json");

/// `TAIYAKU_MATCH_RECORDED`, the root the recorded tables are read under.
fn recorded() -> Option<PathBuf> {
    let root = std::env::var("TAIYAKU_MATCH_RECORDED").ok()?;
    refuse_unusable("TAIYAKU_MATCH_RECORDED", &root);
    Some(PathBuf::from(root))
}

/// Each member of `m` in the direction `m` reads it.
fn readers_of(m: &Manifest) -> Vec<Reader> {
    (m.members.iter())
        .map(|member| Reader {
            path: member.path.clone(),
            ltr: member.ltr,
        })
        .collect()
}

/// Every line's pairs from the tables recorded under `root`, the members
/// those pairs read, each in the direction its manifest reads it, and the
/// file each table came from. A member no pair reads is left unprinted: its
/// print could only stop the run.
fn dev_tables(root: &Path) -> Result<Tables, String> {
    let file = |dir: &str, name: &str| root.join(dir).join(name);
    let files = BTreeMap::from([
        (Source::Pr1Dev, file(RECORDED_PR1, "dev/scores.tsv")),
        (
            Source::Pr1HeldOut,
            file(RECORDED_PR1, "held-out/scores.tsv"),
        ),
        (Source::O340, file(RECORDED_O340, "scores.tsv")),
        (Source::FiveADev, file(RECORDED_5A, "dev/scores.tsv")),
        (
            Source::FiveAHeldOut,
            file(RECORDED_5A, "held-out/scores.tsv"),
        ),
    ]);
    let text = |source: Source| {
        let file = &files[&source];
        std::fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))
    };
    let pr1: Manifest = serde_json::from_str(include_str!("manifest.json"))
        .map_err(|e| format!("manifest.json: {e}"))?;
    let o340 = o340_members();
    let o340_verdicts: Vec<Adjudication> =
        serde_json::from_str(include_str!("volume_test/verdicts.json"))
            .map_err(|e| format!("volume_test/verdicts.json: {e}"))?;
    let five_a = five_a_manifest();
    let five_a_verdicts = read_verdicts(include_str!("chapter_test/verdicts.json"))?;

    let mut pairs = pr1_pairs(&pr1, &text(Source::Pr1Dev)?, &text(Source::Pr1HeldOut)?)?;
    pairs.extend(o340_pairs(&o340, &text(Source::O340)?, &o340_verdicts)?);
    let chapters = five_a_pairs(
        &five_a,
        &text(Source::FiveADev)?,
        &text(Source::FiveAHeldOut)?,
        &five_a_verdicts,
    )?;
    let o767 = o767_not_in_five_a(o767_pairs(O767_PAIRS)?, &chapters);
    pairs.extend(chapters);
    pairs.extend(o767);

    let mut readers = readers(&[
        readers_of(&pr1),
        readers_of(&to_manifest(&o340)),
        readers_of(&five_a),
        o767_readers(O767_PAIRS)?,
    ])?;
    let read: BTreeSet<&str> = (pairs.iter())
        .flat_map(|pair| [pair.a.as_str(), pair.b.as_str()])
        .collect();
    readers.retain(|reader| read.contains(reader.path.as_str()));
    let mut files: BTreeMap<Source, String> = (files.into_iter())
        .map(|(source, file)| (source, file.display().to_string()))
        .collect();
    let o767 = root.join(RECORDED_O767);
    files.insert(
        Source::O767,
        format!("print_test/o767_pairs.json, from {}", o767.display()),
    );
    Ok(Tables {
        pairs,
        readers,
        files,
    })
}

/// One print's dev run ([`rescore::dev`]) into `<EVIDENCE>/<print>/`, the
/// print `TAIYAKU_MATCH_PRINT` names.
#[test]
fn print_dev() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let variant = Variant::selected().unwrap_or_else(|why| panic!("{why}"));
    let Some(root) = recorded() else {
        panic!("TAIYAKU_MATCH_LIBRARY is set but TAIYAKU_MATCH_RECORDED is not");
    };
    let tables = dev_tables(&root).unwrap_or_else(|why| panic!("{why}"));
    let out = material.evidence.join(variant.name());
    if let Err(why) = rescore::dev(
        &material.library,
        &out,
        &tables,
        variant,
        &stamp("print_dev"),
    ) {
        panic!("{why}");
    }
}

/// The choice ([`choose::choice`]) from the four dev runs under
/// `<EVIDENCE>`, written to `<EVIDENCE>/choice.txt`.
#[test]
fn print_choice() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let choice = choose::choice(&material.evidence, &stamp("print_choice"))
        .unwrap_or_else(|why| panic!("{why}"));
    println!("{choice:?}");
}

fn print_source() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("src/match_experiment/print_test")
}

/// Freezes the chosen print from `<EVIDENCE>`, with the committed member names.
#[test]
fn freeze_print_bars() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let out = print_source();
    let members = read_members(&members_file(&out)).unwrap_or_else(|why| panic!("{why}"));
    freeze::write(&material.evidence, &out, &members).unwrap_or_else(|why| panic!("{why}"));
}

/// Lists pairs that still need truth, from the member manifest alone.
#[test]
fn print_held_out_waiting() {
    let Some(_) = held_evidence() else {
        return;
    };
    let members =
        read_members(&members_file(&print_source())).unwrap_or_else(|why| panic!("{why}"));
    let waiting = held_out::waiting(&members).unwrap_or_else(|why| panic!("{why}"));
    println!("{} pairs waiting for truth", waiting.len());
    for pair in waiting {
        println!("{}: {} and {}", pair.line.name(), pair.a, pair.b);
    }
}

/// Scores the new material once into `<EVIDENCE>` under the frozen print.
#[test]
fn score_print_held_out() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let variant = Variant::selected().unwrap_or_else(|why| panic!("{why}"));
    let (report, _) = with_held_checkout(|checkout| {
        if !owner_verdicts()?.is_empty() {
            return Err("verdicts.json holds verdicts before the first held-out report".to_owned());
        }
        held_out::measure(
            &material.library,
            &material.evidence,
            checkout,
            variant,
            &stamp("score_print_held_out"),
        )
    })
    .unwrap_or_else(|why| panic!("{why}"));
    print!("{report}");
}

/// Rewrites `<EVIDENCE>/report.txt` with the owner verdicts and saved scores.
#[test]
fn rejudge_print_held_out() {
    let Some(out) = held_evidence() else {
        return;
    };
    let (report, _) = with_held_checkout(|checkout| {
        held_out::rejudge(
            &out,
            checkout,
            &owner_verdicts()?,
            &stamp("rejudge_print_held_out"),
        )
    })
    .unwrap_or_else(|why| panic!("{why}"));
    print!("{report}");
}

fn held_evidence() -> Option<PathBuf> {
    let Ok(root) = std::env::var("TAIYAKU_MATCH_EVIDENCE") else {
        eprintln!("TAIYAKU_MATCH_EVIDENCE unset; skipping");
        return None;
    };
    refuse_unusable("TAIYAKU_MATCH_EVIDENCE", &root);
    Some(PathBuf::from(root))
}

fn with_held_checkout<T>(
    work: impl FnOnce(&held_out::Checkout<'_>) -> Result<T, String>,
) -> Result<T, String> {
    let dir = print_source();
    let text = |name| {
        let path = dir.join(name);
        std::fs::read_to_string(&path).map_err(|e| format!("{}: {e}", path.display()))
    };
    let bars = text("bars.json")?;
    let prediction = text("prediction.json")?;
    let members = read_members(&members_file(&dir))?;
    let bars_facts = git_facts(git, "src/match_experiment/print_test/bars.json");
    let prediction_facts = git_facts(git, "src/match_experiment/print_test/prediction.json");
    work(&held_out::Checkout {
        bars: &bars,
        prediction: &prediction,
        facts: [&bars_facts, &prediction_facts],
        members: &members,
    })
}

fn owner_verdicts() -> Result<Vec<Adjudication>, String> {
    let file = print_source().join("verdicts.json");
    match std::fs::read_to_string(&file) {
        Ok(text) => read_verdicts(&text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(format!("{}: {e}", file.display())),
    }
}

/// The new material's members, as `draft_print_members` drafts them and
/// `print_truth_by_names` gives them their truth from page names; the
/// committed `print_test/members.json` is copied from it.
fn members_file(evidence: &Path) -> PathBuf {
    evidence.join("members.json")
}

fn read_members(file: &Path) -> Result<Vec<NewMember>, String> {
    let text = std::fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))?;
    serde_json::from_str(&text).map_err(|e| format!("{}: {e}", file.display()))
}

fn write_members(file: &Path, members: &[NewMember]) -> Result<(), String> {
    let json = serde_json::to_string_pretty(members).map_err(|e| e.to_string())?;
    std::fs::write(file, json + "\n").map_err(|e| format!("{}: {e}", file.display()))
}

/// Every file under `library` by its path from there, in natural order,
/// hidden entries left out. Every file is listed, not only those under a
/// row's directory, so a name no row places is named rather than missed.
fn library_files(library: &Path) -> Result<Vec<String>, String> {
    let mut files = Vec::new();
    let mut dirs = vec![library.to_path_buf()];
    while let Some(dir) = dirs.pop() {
        let fail = |e: std::io::Error| format!("{}: {e}", dir.display());
        for entry in std::fs::read_dir(&dir).map_err(fail)? {
            let path = entry.map_err(fail)?.path();
            let relative = path.strip_prefix(library).unwrap_or(&path);
            let Some(relative) = relative.to_str() else {
                return Err(format!("{}: not UTF-8", path.display()));
            };
            if relative
                .rsplit('/')
                .next()
                .is_some_and(|name| name.starts_with('.'))
            {
                continue;
            }
            if path.is_dir() {
                dirs.push(path);
            } else {
                files.push(relative.to_owned());
            }
        }
    }
    files.sort_by(|a, b| taiyaku_read::natural_cmp(a, b));
    Ok(files)
}

/// One archive of the strip check: its entries, the tightened strip join's
/// runs among them, and the pages they make once joined.
#[derive(Debug, PartialEq, Eq)]
struct StripRow {
    path: String,
    family: String,
    entries: usize,
    runs: usize,
    pages: usize,
}

/// Each member's archives through [`tight_strip_runs`] on the sizes their
/// entries' headers give, decoding nothing: the sealed material is read no
/// further than its image sizes. C′'s rule, not A's and B's, since the check
/// reads material against the print under test.
fn strip_rows(library: &Path, members: &[NewMember]) -> Result<Vec<StripRow>, String> {
    let mut rows = Vec::new();
    for member in members {
        for archive in edition_paths(&library.join(&member.path))? {
            let pages = taiyaku_read::read_edition(std::slice::from_ref(&archive))?;
            let sizes = (pages.iter())
                .map(|page| {
                    page_size(&page.bytes)
                        .map_err(|e| format!("{}: {}: {e}", archive.display(), page.name))
                })
                .collect::<Result<Vec<_>, String>>()?;
            let runs = tight_strip_runs(&sizes);
            let joined: usize = runs.iter().map(|run| run.len() - 1).sum();
            let path = archive.strip_prefix(library).unwrap_or(&archive);
            rows.push(StripRow {
                path: path.to_string_lossy().into_owned(),
                family: member.family.clone(),
                entries: sizes.len(),
                runs: runs.len(),
                pages: sizes.len() - joined,
            });
        }
    }
    Ok(rows)
}

const STRIPS_HEADER: &str = "path\tfamily\tentries\truns\tpages";

/// `strips.tsv`: the stamp, a row per archive, then per family how many
/// archives were checked and how many hold a strip run.
fn strips_tsv(stamp: &str, rows: &[StripRow]) -> String {
    let mut out = format!("{stamp}\n{STRIPS_HEADER}\n");
    let mut families: BTreeMap<&str, (usize, usize)> = BTreeMap::new();
    for row in rows {
        let _ = writeln!(
            out,
            "{}\t{}\t{}\t{}\t{}",
            row.path, row.family, row.entries, row.runs, row.pages
        );
        let (archives, stripped) = families.entry(&row.family).or_default();
        *archives += 1;
        *stripped += usize::from(row.runs > 0);
    }
    for (family, (archives, stripped)) in families {
        let _ = writeln!(
            out,
            "# {family}: {archives} archives, {stripped} with a strip run"
        );
    }
    out
}

/// Drafts the new material's members from names alone ([`held_out::draft`])
/// into [`members_file`], printing each row's count, each omnibus's singles
/// and every name it could not read.
#[test]
fn draft_print_members() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let paths = library_files(&material.library).unwrap_or_else(|why| panic!("{why}"));
    let (members, unread) = held_out::draft(&paths);
    for row in held_out::ROWS {
        let n = (members.iter())
            .filter(|m| {
                m.path
                    .rsplit_once('/')
                    .is_some_and(|(dir, _)| dir == row.dir)
            })
            .count();
        println!("{n:5}  {}", row.dir);
    }
    println!("{:5}  in all", members.len());
    for omnibus in members.iter().filter(|m| !m.holds.is_empty()) {
        println!("{} holds {}", omnibus.path, omnibus.holds.join(", "));
    }
    println!("{} names could not be read:", unread.len());
    for why in &unread {
        println!("  {why}");
    }
    let file = members_file(&material.evidence);
    write_members(&file, &members).unwrap_or_else(|why| panic!("{why}"));
}

/// Gives each chapter of [`members_file`] the volume whose page names carry
/// its number ([`held_out::truth_by_names`]), listing each English volume's
/// entry names alone, writes the file back, and prints what it refused.
#[test]
fn print_truth_by_names() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let file = members_file(&material.evidence);
    let mut members = read_members(&file).unwrap_or_else(|why| panic!("{why}"));
    let library = &material.library;
    let refused = held_out::truth_by_names(&mut members, |path| {
        taiyaku_read::member_page_names(&library.join(path))
    })
    .unwrap_or_else(|why| panic!("{why}"));
    let placed = (members.iter())
        .filter(|m| m.truth.as_deref() == Some("name"))
        .count();
    println!("{placed} chapters placed by page names");
    println!("{} refused:", refused.len());
    for why in &refused {
        println!("  {why}");
    }
    write_members(&file, &members).unwrap_or_else(|why| panic!("{why}"));
}

/// The tightened strip join over every archive of [`members_file`]
/// ([`strip_rows`]), into `<EVIDENCE>/strips.tsv`.
#[test]
fn print_strip_check() {
    let Some(material) = material() else {
        eprintln!("TAIYAKU_MATCH_LIBRARY unset; skipping");
        return;
    };
    let file = members_file(&material.evidence);
    let members = read_members(&file).unwrap_or_else(|why| panic!("{why}"));
    let rows = strip_rows(&material.library, &members).unwrap_or_else(|why| panic!("{why}"));
    let text = strips_tsv(&stamp("print_strip_check"), &rows);
    let out = material.evidence.join("strips.tsv");
    std::fs::write(&out, &text).unwrap_or_else(|e| panic!("{}: {e}", out.display()));
    for line in text.lines().skip(1).filter(|line| line.starts_with("# ")) {
        println!("{line}");
    }
}
