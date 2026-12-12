//! The chapters test's runs: each member a split may read fingerprinted
//! once, the lookup over those prints, every pair [`pairs::pairs`] names
//! aligned, and the two tables the run leaves, `scores.tsv` and
//! `lookup.tsv`; then the reports and the owner's rounds, read from them.
//!
//! The dev split fingerprints dev members alone, the lookup's index
//! included, and the held-out run starts only once [`preflight`] finds the
//! bars frozen and no held-out member read: no held-out page may be read
//! before the bars are frozen.

use std::collections::{BTreeSet, HashMap};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use rayon::prelude::*;

use super::super::features::{aligned, containment_score, oriented, volume_score};
use super::super::held_out::{frozen_file, one_commit, provenance_of};
use super::super::lookup::{
    LEADERS, Print, at, edition_paths, lookup_all, print_all, print_member, unreadable_line,
};
use super::super::manifest::{Adjudication, Manifest, Member, Split, label, split_of};
use super::super::rule::label_name;
use super::super::score::{ROUND, Shown, ToJudge, sheet_pages, split_name};
use super::super::sheet::{SheetPair, pairing_sheet};
use super::super::volume_test::bar::number;
use super::super::volume_test::run::{
    GitFacts, all_committed, git_facts, no_code_since_the_freeze,
};
use super::super::{Log, put, stamp};
use super::bars::{Frozen, derive, read_frozen, standing};
use super::judge::{Tables, report_text, to_judge};
use super::pairs::{Family, chapter_kind, copy_class, pairs, volume_kind};
use crate::fingerprint::variant::Variant;

/// The columns `scores_text` writes. Rows are read by position, so a table
/// of any other shape would put one column's number in another's place.
const SCORES_COLUMNS: &str = "a\tb\tsplit\tfamilies\tlabel\tcopy\ta_slots\tb_slots\tlong_paired\t\
     span_b\tC\tV\truns\tverdict";

const LOOKUP_COLUMNS: &str = "member\tranked";

/// One scored pair. `a` is the side with fewer slots. `label` is the pair's
/// label by names and the first measurement's verdicts, `copy` line 3's
/// class of two chapters (`-` for any other pair), and `verdict` the
/// solver's.
#[derive(Debug, Clone, PartialEq)]
pub(in crate::match_experiment) struct PairRow {
    pub a: String,
    pub b: String,
    pub split: Split,
    pub families: String,
    pub label: String,
    pub copy: String,
    pub a_slots: u32,
    pub b_slots: u32,
    pub long_paired: u32,
    pub span_b: u32,
    pub c: f64,
    pub v: f64,
    pub runs: usize,
    pub verdict: String,
}

/// What the lookup says of one member: a chapter's top [`LEADERS`] volumes,
/// packs and omnibuses by votes, or a volume's chapters in vote order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct LookupLine {
    pub member: String,
    pub ranked: Vec<String>,
}

/// Line 3's class of members `i` and `j` as `scores.tsv` writes it.
pub(in crate::match_experiment) fn copy_cell(m: &Manifest, i: usize, j: usize) -> String {
    if chapter_kind(m.members[i].kind) && chapter_kind(m.members[j].kind) {
        format!("{:?}", copy_class(m, i, j))
    } else {
        "-".to_owned()
    }
}

fn pair_row(
    m: &Manifest,
    pair: (usize, usize),
    families: &BTreeSet<Family>,
    prints: (&Print, &Print),
) -> PairRow {
    let path = |k: usize| m.members[k].path.as_str();
    let [short, long] = oriented(
        (path(pair.0), prints.0.slots.as_slice()),
        (path(pair.1), prints.1.slots.as_slice()),
    );
    let (first, second) = if short.0 == path(pair.0) {
        pair
    } else {
        (pair.1, pair.0)
    };
    let (features, runs) = aligned(short.1, long.1);
    let (one, other) = (&m.members[first], &m.members[second]);
    let families: Vec<String> = families.iter().map(|f| format!("{f:?}")).collect();
    PairRow {
        a: one.path.clone(),
        b: other.path.clone(),
        split: split_of(one, other),
        families: families.join(","),
        label: label_name(label(m, one, other)),
        copy: copy_cell(m, first, second),
        a_slots: features.a_slots,
        b_slots: features.b_slots,
        long_paired: features.long_paired,
        span_b: features.span_b,
        c: features.containment,
        v: features.volume,
        runs: runs.len(),
        verdict: format!("{:?}", features.verdict),
    }
}

/// Fingerprints into `<ev>/fp-cache` the members `split` may read, every one
/// for held out and the dev members alone for dev; ranks each one's lookup;
/// aligns the split's pairs; and writes `<ev>/<split>/lookup.tsv`. A member
/// that cannot be read whole stops the run, as a pair left unscored could be
/// the negative a bar stands on.
pub(super) fn score(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    split: Split,
    log: &mut Log,
) -> Result<(Vec<PairRow>, Vec<LookupLine>), String> {
    let stamped = stamp(&format!(
        "score_chapter_{}",
        split_name(split).replace('-', "_")
    ));
    let readable: Vec<usize> = (0..m.members.len())
        .filter(|&i| split == Split::HeldOut || m.members[i].split == Split::Dev)
        .collect();
    let indexed = Manifest {
        members: readable.iter().map(|&i| m.members[i].clone()).collect(),
        adjudications: Vec::new(),
    };
    let (prints, read) = print_all(&ev.join("fp-cache"), library, &indexed, Variant::Today);
    let printed = prints.iter().flatten().count();
    let held_out = (prints.iter().zip(&indexed.members))
        .filter(|(print, x)| print.is_some() && x.split == Split::HeldOut)
        .count();
    let answered: Vec<&Member> = (read.iter().zip(&indexed.members))
        .filter(|(row, _)| row.cache.is_some_and(|(hits, _)| hits > 0))
        .map(|(_, x)| x)
        .collect();
    log.line(&format!(
        "members: {}, fingerprinted: {printed}, unreadable: {}, answered from the cache: {}",
        read.len(),
        read.len() - printed,
        answered.len()
    ));
    // The held-out run reads the dev members' prints the dev run left. Its
    // own split's can only be answered by an entry this run wrote, as
    // `preflight` found none before it.
    let (own, from_dev): (Vec<&Member>, Vec<&Member>) =
        answered.iter().partition(|x| x.split == split);
    if split == Split::HeldOut {
        log.line(&format!(
            "dev members answered from the dev run's cache: {}",
            from_dev.len()
        ));
    }
    for x in &own {
        log.line(&format!(
            "answered from the cache, sharing another member's bytes: {}",
            x.path
        ));
    }
    log.line(&format!("held-out members printed: {held_out}"));
    for line in read.iter().filter_map(unreadable_line) {
        log.line(&line);
    }
    if let Some(error) = read.iter().find_map(|row| row.error.as_ref()) {
        return Err(format!(
            "{} members could not be read: {error}",
            read.len() - printed
        ));
    }

    let (lookups, _) = lookup_all(&prints);
    let mut leaders = vec![Vec::new(); m.members.len()];
    let mut lines = Vec::new();
    for (k, lookup) in lookups.iter().enumerate() {
        let (Some(lookup), x) = (lookup, &indexed.members[k]) else {
            continue;
        };
        let voted = lookup.votes.iter().map(|&(member, _)| at(member));
        let kind = |t: usize| indexed.members[t].kind;
        let ranked: Vec<usize> = if chapter_kind(x.kind) {
            voted
                .filter(|&t| volume_kind(kind(t)))
                .take(LEADERS)
                .collect()
        } else if volume_kind(x.kind) {
            voted.filter(|&t| chapter_kind(kind(t))).collect()
        } else {
            continue;
        };
        if chapter_kind(x.kind) {
            leaders[readable[k]] = ranked.iter().map(|&t| readable[t]).collect();
        }
        lines.push(LookupLine {
            member: x.path.clone(),
            ranked: (ranked.iter())
                .map(|&t| indexed.members[t].path.clone())
                .collect(),
        });
    }

    let mut print_of: Vec<Option<&Print>> = vec![None; m.members.len()];
    for (k, print) in prints.iter().enumerate() {
        print_of[readable[k]] = print.as_ref();
    }
    let rows = (pairs(m, &leaders, split).par_iter())
        .map(|((i, j), families)| match (print_of[*i], print_of[*j]) {
            (Some(x), Some(y)) => Ok(pair_row(m, (*i, *j), families, (x, y))),
            _ => Err(format!(
                "{} and {}: a pair of the split with a member it did not print",
                m.members[*i].path, m.members[*j].path
            )),
        })
        .collect::<Result<Vec<_>, String>>()?;
    put(
        &ev.join(split_name(split)).join("lookup.tsv"),
        &lookup_text(&stamped, &lines),
    );
    log.line(&format!("pairs scored: {}", rows.len()));
    Ok((rows, lines))
}

/// Refuses a fingerprint cache that exists at all, empty or not. The
/// held-out run shows no held-out member was read before the freeze by
/// finding none of them in this cache, which holds only while every entry in
/// it was written by this run.
pub(super) fn unused_cache(dir: &Path) -> Result<(), String> {
    match std::fs::symlink_metadata(dir) {
        Ok(_) => Err(format!(
            "{} exists: the dev run starts with no fingerprint cache",
            dir.display()
        )),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(format!("{}: {e}", dir.display())),
    }
}

/// The dev run, each step finished before the next begins. A used cache is
/// refused before the log is opened, as opening it replaces an earlier
/// run's, and no page is read until `control` has shown the code still gives
/// the first measurement's scores.
pub(super) fn dev(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    stamped: &str,
    control: impl FnOnce(&mut Log) -> Result<(), String>,
) -> Result<Vec<PairRow>, String> {
    unused_cache(&ev.join("fp-cache"))?;
    let mut log = Log::create(&ev.join("logs/chapter-dev.log"), stamped);
    if let Err(why) = control(&mut log) {
        log.line(&format!("control failed: {why}"));
        return Err(why);
    }
    let rows = match score(library, ev, m, Split::Dev, &mut log) {
        Ok((rows, _)) => rows,
        Err(why) => {
            log.line(&format!("the run stopped: {why}"));
            return Err(why);
        }
    };
    put(&ev.join("dev/scores.tsv"), &scores_text(stamped, &rows));
    Ok(rows)
}

/// `scores.tsv`: a row for every pair, the stamp and the columns first.
pub(in crate::match_experiment) fn scores_text(stamp: &str, rows: &[PairRow]) -> String {
    let mut out = format!("{stamp}\n{SCORES_COLUMNS}\n");
    for r in rows {
        let _ = writeln!(
            out,
            "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{:.6}\t{:.6}\t{}\t{}",
            r.a,
            r.b,
            split_name(r.split),
            r.families,
            r.label,
            r.copy,
            r.a_slots,
            r.b_slots,
            r.long_paired,
            r.span_b,
            r.c,
            r.v,
            r.runs,
            r.verdict
        );
    }
    out
}

/// One row back from the table. C and V are taken from the integers: each
/// printed cell is rounded, and a pair just under a bar could print as at it.
fn read_row(line: &str) -> Result<PairRow, String> {
    let cells: Vec<&str> = line.split('\t').collect();
    let &[
        a,
        b,
        split,
        families,
        label,
        copy,
        a_slots,
        b_slots,
        long_paired,
        span_b,
        c_cell,
        v_cell,
        runs,
        verdict,
    ] = cells.as_slice()
    else {
        return Err(format!("{} cells in the row {line:?}", cells.len()));
    };
    let pair = format!("{a} and {b}");
    let split = match split {
        "dev" => Split::Dev,
        "held-out" => Split::HeldOut,
        other => return Err(format!("{pair}: no split {other:?}")),
    };
    let a_slots = number(&pair, "a_slots", a_slots)?;
    let b_slots = number(&pair, "b_slots", b_slots)?;
    let long_paired = number(&pair, "long_paired", long_paired)?;
    let span_b = number(&pair, "span_b", span_b)?;
    let c = containment_score(long_paired, a_slots, span_b);
    let v = volume_score(long_paired, a_slots, b_slots);
    for (name, cell, value) in [("C", c_cell, c), ("V", v_cell, v)] {
        let printed = format!("{value:.6}");
        if cell != printed {
            return Err(format!(
                "{pair}: {name} is printed as {cell} but its integers give {printed}"
            ));
        }
    }
    Ok(PairRow {
        a: a.to_owned(),
        b: b.to_owned(),
        split,
        families: families.to_owned(),
        label: label.to_owned(),
        copy: copy.to_owned(),
        a_slots,
        b_slots,
        long_paired,
        span_b,
        c,
        v,
        runs: number(&pair, "runs", runs)?,
        verdict: verdict.to_owned(),
    })
}

/// The stamp and every row of `scores.tsv`.
pub(in crate::match_experiment) fn read_scores(
    text: &str,
) -> Result<(String, Vec<PairRow>), String> {
    let mut lines = text.lines();
    let stamp = (lines.next())
        .filter(|line| line.starts_with("# "))
        .ok_or_else(|| "scores.tsv does not open with a run's stamp".to_owned())?;
    if lines.next() != Some(SCORES_COLUMNS) {
        return Err("scores.tsv's columns are not the ones the run writes".to_owned());
    }
    let rows = lines.map(read_row).collect::<Result<Vec<_>, _>>()?;
    Ok((stamp.to_owned(), rows))
}

/// `lookup.tsv`: each member, then what it ranks, one cell each.
pub(super) fn lookup_text(stamp: &str, lines: &[LookupLine]) -> String {
    let mut out = format!("{stamp}\n{LOOKUP_COLUMNS}\n");
    for line in lines {
        out.push_str(&line.member);
        for ranked in &line.ranked {
            out.push('\t');
            out.push_str(ranked);
        }
        out.push('\n');
    }
    out
}

/// The stamp and every line of `lookup.tsv`.
pub(super) fn read_lookups(text: &str) -> Result<(String, Vec<LookupLine>), String> {
    let mut lines = text.lines();
    let stamp = (lines.next())
        .filter(|line| line.starts_with("# "))
        .ok_or_else(|| "lookup.tsv does not open with a run's stamp".to_owned())?;
    if lines.next() != Some(LOOKUP_COLUMNS) {
        return Err("lookup.tsv's columns are not the ones the run writes".to_owned());
    }
    let read = (lines.map(|line| {
        let mut cells = line.split('\t').map(str::to_owned);
        let member = cells.next().unwrap_or_default();
        let ranked: Vec<String> = cells.collect();
        if member.is_empty() || ranked.iter().any(String::is_empty) {
            return Err(format!("an empty cell in the line {line:?}"));
        }
        Ok(LookupLine { member, ranked })
    }))
    .collect::<Result<Vec<_>, String>>()?;
    Ok((stamp.to_owned(), read))
}

/// Where the frozen bars live, relative to this package, as git is asked
/// about them.
pub(super) const BARS_FILE: &str = "src/match_experiment/chapter_test/bars.json";

/// The owner's verdicts, from the repository's top: the one file under
/// `crates/` a commit may touch after the freeze, as recording a ruling is
/// the step that follows the scoring.
pub(super) const VERDICTS_PATH: &str =
    "crates/taiyaku-cli/src/match_experiment/chapter_test/verdicts.json";

/// What the held-out run leaves in `<ev>/held-out`. Finding one means the
/// split has been scored, and writing it again would replace the record of
/// what the rules said before the owner ruled on a held-out pair.
const SCORING_FILES: [&str; 3] = ["scores.tsv", "report-first.txt", "report.txt"];

/// The checkout as the held-out run reads it: `bars.json` as it stands,
/// `None` where there is none; `verdicts.json`; and what git says of both.
pub(super) struct Checkout<'a> {
    pub bars: Option<&'a str>,
    pub verdicts: &'a str,
    pub facts: &'a GitFacts,
}

/// What git says of the checkout, asked about this test's `bars.json`.
pub(super) fn checkout_facts(ask: impl Fn(&[&str]) -> Option<String>) -> GitFacts {
    git_facts(ask, BARS_FILE)
}

pub(in crate::match_experiment) fn read_verdicts(text: &str) -> Result<Vec<Adjudication>, String> {
    serde_json::from_str(text).map_err(|e| format!("verdicts.json: {e}"))
}

fn read_file(file: &Path) -> Result<String, String> {
    std::fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))
}

/// The bars a held-out judgement reads, and the log's lines on their
/// commit. They are refused unless one commit froze them, HEAD commits them
/// as they stand, the dev scores and verdicts still derive them byte for
/// byte, nothing but the owner's verdicts has been committed under
/// `crates/` since, and nothing is left uncommitted: a bar or code that
/// moved after a held-out score would judge nothing, and a report from code
/// no commit holds could not be traced to it.
fn frozen_bars(ev: &Path, m: &Manifest, c: &Checkout) -> Result<(Frozen, Vec<String>), String> {
    let Some(text) = c.bars else {
        return Err("bars.json does not exist, so no bar is frozen".to_owned());
    };
    frozen_file("bars.json", text, c.facts.committed.as_deref())?;
    let touched = one_commit("bars.json", c.facts.touching.as_deref())?;
    let scores = read_file(&ev.join("dev/scores.tsv"))?;
    if derive(m, &scores, c.verdicts)?.text() != text {
        return Err("bars.json is not what the dev scores and the dev verdicts derive".to_owned());
    }
    no_code_since_the_freeze(c.facts.later.as_deref(), &[VERDICTS_PATH])?;
    all_committed(c.facts.status.as_deref())?;
    let provenance = provenance_of("bars.json", c.facts.commit.as_deref());
    Ok((read_frozen(text)?, vec![provenance, touched]))
}

/// Refuses a verdict on a held-out pair before the first report, which
/// records what the rules said before anyone ruled on one.
fn no_held_out_verdict(m: &Manifest, verdicts: &[Adjudication]) -> Result<(), String> {
    let at: HashMap<&str, &Member> = m.members.iter().map(|x| (x.path.as_str(), x)).collect();
    for v in verdicts {
        let (Some(a), Some(b)) = (at.get(v.a.as_str()), at.get(v.b.as_str())) else {
            return Err(format!("{} and {}: a verdict naming no member", v.a, v.b));
        };
        if split_of(a, b) == Split::HeldOut {
            return Err(format!(
                "{} and {}: a verdict on a held-out pair before the held-out run",
                v.a, v.b
            ));
        }
    }
    Ok(())
}

/// Refuses a held-out split already scored: the test is scored once.
fn not_yet_scored(dir: &Path) -> Result<(), String> {
    for name in SCORING_FILES {
        let file = dir.join(name);
        match std::fs::symlink_metadata(&file) {
            Ok(_) => {
                return Err(format!(
                    "{} exists: the held-out split is scored once",
                    file.display()
                ));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("{}: {e}", file.display())),
        }
    }
    Ok(())
}

/// The held-out members `cache` already holds a fingerprint of. The cache
/// keys each archive an edition reads by its `taiyaku_read::member_digest`,
/// as `<digest>.json` (`cache.rs`'s `entry_path`), so the digest finds an
/// entry without decoding a page: fingerprinting here would write the very
/// entries looked for.
pub(super) fn cached_held_out(
    cache: &Path,
    library: &Path,
    m: &Manifest,
) -> Result<Vec<String>, String> {
    let mut found = Vec::new();
    for x in m.members.iter().filter(|x| x.split == Split::HeldOut) {
        for archive in edition_paths(&library.join(&x.path))? {
            let entry = cache.join(format!("{}.json", taiyaku_read::member_digest(&archive)?));
            match std::fs::symlink_metadata(&entry) {
                Ok(_) => {
                    found.push(x.path.clone());
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(format!("{}: {e}", entry.display())),
            }
        }
    }
    Ok(found)
}

/// How many archives the held-out members read, each listed, and why each
/// that cannot be listed cannot. A run that stops on an unreadable archive
/// has printed the rest into the cache, after which `preflight` refuses
/// every run, so an archive that will not list must stop the run before any
/// print. A listing reads an archive's directory, never a page.
fn unlisted_held_out(library: &Path, m: &Manifest) -> Result<(usize, Vec<String>), String> {
    let (mut listed, mut unlisted) = (0, Vec::new());
    for x in m.members.iter().filter(|x| x.split == Split::HeldOut) {
        for archive in edition_paths(&library.join(&x.path))? {
            match taiyaku_read::member_pages(&archive) {
                Ok(_) => listed += 1,
                Err(why) => unlisted.push(format!("{}: {why}", x.path)),
            }
        }
    }
    Ok((listed, unlisted))
}

/// Whether the held-out run may start, and the log's opening lines if it
/// may. Every refusal comes before a held-out page is read, the cache's and
/// the listing's last, as only they read the held-out members' bytes: a
/// cached held-out member shows a page of it was read before this run, and
/// its scores could not be told from a prediction's.
pub(super) fn preflight(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    c: &Checkout,
) -> Result<(Frozen, Vec<String>), String> {
    let (frozen, mut lines) = frozen_bars(ev, m, c)?;
    no_held_out_verdict(m, &read_verdicts(c.verdicts)?)?;
    not_yet_scored(&ev.join(split_name(Split::HeldOut)))?;
    let cached = cached_held_out(&ev.join("fp-cache"), library, m)?;
    if !cached.is_empty() {
        return Err(format!(
            "the fingerprint cache already holds {} held-out members, so a page of each was \
             read before this run: {}",
            cached.len(),
            cached.join(", ")
        ));
    }
    let (listed, unlisted) = unlisted_held_out(library, m)?;
    if !unlisted.is_empty() {
        return Err(format!(
            "{} held-out archives cannot be listed, so the run would stop part way: {}",
            unlisted.len(),
            unlisted.join("; ")
        ));
    }
    lines.push(format!("held-out archives listed: {listed}"));
    lines.push(format!("held-out cache hits: {}", cached.len()));
    Ok((frozen, lines))
}

/// A split's `scores.tsv` and `lookup.tsv`, with the scores' stamp and
/// text. A row of the other split is refused, as each split is judged alone.
pub(super) fn tables(
    ev: &Path,
    split: Split,
) -> Result<(String, String, Vec<PairRow>, Vec<LookupLine>), String> {
    let dir = ev.join(split_name(split));
    let (scores, lookups) = (dir.join("scores.tsv"), dir.join("lookup.tsv"));
    let text = read_file(&scores)?;
    let (stamp, rows) = read_scores(&text).map_err(|why| format!("{}: {why}", scores.display()))?;
    if let Some(row) = rows.iter().find(|row| row.split != split) {
        return Err(format!(
            "{}: {} and {} is not a pair of the split",
            scores.display(),
            row.a,
            row.b
        ));
    }
    let (_, lines) = read_lookups(&read_file(&lookups)?)
        .map_err(|why| format!("{}: {why}", lookups.display()))?;
    Ok((stamp, text, rows, lines))
}

const NOT_SCORED: Tables = Tables {
    rows: &[],
    lookups: &[],
};

/// `bars.json`'s text, from the bars the dev scores and the owner's dev
/// verdicts derive, refused while the next dev round would put any pair to
/// the owner: an answer after the freeze changes the dev verdicts the bars
/// digest, so the held-out run refuses them for good, and one never given
/// leaves a bar standing on a pair the owner might relabel.
pub(super) fn freeze(ev: &Path, m: &Manifest, verdicts: &str) -> Result<String, String> {
    let (_, text, rows, _) = tables(ev, Split::Dev)?;
    let frozen = derive(m, &text, verdicts)?;
    let waiting = to_judge(m, &rows, &frozen, &read_verdicts(verdicts)?)?;
    if !waiting.is_empty() {
        let pairs: Vec<String> = (waiting.iter())
            .map(|p| format!("{} and {}", p.a, p.b))
            .collect();
        return Err(format!(
            "the next dev round puts {} pairs to the owner, so no bar is frozen yet: {}",
            pairs.len(),
            pairs.join("; ")
        ));
    }
    Ok(frozen.text())
}

/// `dev/report.txt`, from the dev tables and the bars the dev scores and
/// the owner's dev verdicts derive.
pub(super) fn dev_report(
    ev: &Path,
    m: &Manifest,
    verdicts: &str,
    stamped: &str,
) -> Result<String, String> {
    let (scored, text, rows, lookups) = tables(ev, Split::Dev)?;
    let frozen = derive(m, &text, verdicts)?;
    let head = format!("{stamped}\nscored by: {scored}");
    let dev = Tables {
        rows: &rows,
        lookups: &lookups,
    };
    let report = report_text(
        &head,
        m,
        dev,
        NOT_SCORED,
        &frozen,
        &read_verdicts(verdicts)?,
    )?;
    put(&ev.join("dev/report.txt"), &report);
    Ok(report)
}

/// The held-out run, each step finished before the next begins. The
/// preflight and the dev tables come before the log is opened, as opening it
/// replaces an earlier run's, and before a held-out page is read, as the
/// split is scored once. The report is written twice: `report-first.txt`
/// keeps what the rules said before the owner ruled on any held-out pair.
pub(super) fn held_out(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    c: &Checkout,
    stamped: &str,
) -> Result<String, String> {
    let (frozen, lines) = preflight(library, ev, m, c)?;
    let verdicts = read_verdicts(c.verdicts)?;
    let (dev_scored, _, dev_rows, dev_lookups) = tables(ev, Split::Dev)?;
    let mut log = Log::create(&ev.join("logs/chapter-held-out.log"), stamped);
    for line in &lines {
        log.line(line);
    }
    let reported = score(library, ev, m, Split::HeldOut, &mut log).and_then(|(rows, lookups)| {
        put(
            &ev.join("held-out/scores.tsv"),
            &scores_text(stamped, &rows),
        );
        let head = format!("{stamped}\nscored by: {dev_scored}, and this run");
        let dev = Tables {
            rows: &dev_rows,
            lookups: &dev_lookups,
        };
        let held_out = Tables {
            rows: &rows,
            lookups: &lookups,
        };
        report_text(&head, m, dev, held_out, &frozen, &verdicts)
    });
    match reported {
        Ok(report) => {
            put(&ev.join("held-out/report-first.txt"), &report);
            put(&ev.join("held-out/report.txt"), &report);
            for line in report.lines().filter(|l| l.starts_with("verdict: ")) {
                log.line(line);
            }
            Ok(report)
        }
        Err(why) => {
            log.line(&format!("the run stopped: {why}"));
            Err(why)
        }
    }
}

/// Whether `file` is missing.
fn missing(file: &Path) -> Result<bool, String> {
    match std::fs::symlink_metadata(file) {
        Ok(_) => Ok(false),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(true),
        Err(e) => Err(format!("{}: {e}", file.display())),
    }
}

/// Judges the saved tables again under the owner's verdicts and rewrites
/// `report.txt`. `report-first.txt` is written too where it is missing
/// and no held-out verdict exists: the held-out run writes it only once its
/// report is made, so a report that failed after the scores were written
/// leaves none, and before any held-out verdict this report is the one it
/// would have kept.
pub(super) fn rejudge(
    ev: &Path,
    m: &Manifest,
    c: &Checkout,
    stamped: &str,
) -> Result<String, String> {
    let (frozen, _) = frozen_bars(ev, m, c)?;
    let (dev_scored, _, dev_rows, dev_lookups) = tables(ev, Split::Dev)?;
    let (held_out_scored, _, rows, lookups) = tables(ev, Split::HeldOut)?;
    let head = format!("{stamped}\nscored by: {dev_scored}, and {held_out_scored}");
    let dev = Tables {
        rows: &dev_rows,
        lookups: &dev_lookups,
    };
    let held_out = Tables {
        rows: &rows,
        lookups: &lookups,
    };
    let verdicts = read_verdicts(c.verdicts)?;
    let report = report_text(&head, m, dev, held_out, &frozen, &verdicts)?;
    let first = ev.join("held-out/report-first.txt");
    if missing(&first)? && no_held_out_verdict(m, &verdicts).is_ok() {
        put(&first, &report);
    }
    put(&ev.join("held-out/report.txt"), &report);
    Ok(report)
}

/// A pair as the owner is shown it, each A page beside the B page the
/// alignment paired it with, from the prints of the cache the run filled. A
/// dev sheet refuses a held-out member, as printing one before the freeze
/// would read its pages.
fn shown(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    rows: &[PairRow],
    split: Split,
    pair: SheetPair,
) -> Result<Shown, String> {
    let named = |r: &&PairRow| (r.a == pair.a && r.b == pair.b) || (r.a == pair.b && r.b == pair.a);
    let row = (rows.iter().find(named))
        .ok_or_else(|| format!("{} and {}: no row of the split", pair.a, pair.b))?;
    let print = |path: &str| {
        let x = (m.members.iter().find(|x| x.path == path))
            .ok_or_else(|| format!("{path}: not a member of the chapters test"))?;
        if split == Split::Dev && x.split == Split::HeldOut {
            return Err(format!("{path}: a held-out member on a dev sheet"));
        }
        print_member(&ev.join("fp-cache"), library, x, Variant::Today)
    };
    let (short, long) = (print(&row.a)?, print(&row.b)?);
    let (_, runs) = aligned(&short.slots, &long.slots);
    let (short_pages, long_pages) = sheet_pages(&runs, &short.table, &long.table);
    let ((a_pages, a_count), (b_pages, b_count)) = if row.a == pair.a {
        ((short_pages, short.entries), (long_pages, long.entries))
    } else {
        ((long_pages, long.entries), (short_pages, short.entries))
    };
    Ok(Shown {
        a: pair.a,
        b: pair.b,
        question: pair.question,
        label: row.label.clone(),
        why: vec![format!("C {:.6}", row.c)],
        a_pages,
        b_pages,
        a_count,
        b_count,
    })
}

/// The round a list is for: the newest `to-judge-N.json`'s own N while it
/// lists the same pairs, as nothing was answered since, else one past it.
fn round_for(dir: &Path, pairs: &[Shown]) -> Result<u32, String> {
    let mut newest: Option<u32> = None;
    match std::fs::read_dir(dir) {
        Ok(entries) => {
            for entry in entries {
                let name = entry
                    .map_err(|e| format!("{}: {e}", dir.display()))?
                    .file_name();
                let n = (name.to_string_lossy().strip_prefix("to-judge-"))
                    .and_then(|rest| rest.strip_suffix(".json"))
                    .and_then(|n| n.parse::<u32>().ok());
                newest = newest.max(n);
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(format!("{}: {e}", dir.display())),
    }
    let Some(n) = newest else {
        return Ok(1);
    };
    let file = dir.join(format!("to-judge-{n}.json"));
    let listed: ToJudge =
        serde_json::from_str(&read_file(&file)?).map_err(|e| format!("{}: {e}", file.display()))?;
    let names = |list: &[Shown]| -> Vec<(String, String)> {
        list.iter().map(|p| (p.a.clone(), p.b.clone())).collect()
    };
    Ok(if names(&listed.pairs) == names(pairs) {
        n
    } else {
        n + 1
    })
}

/// The next round for the owner from `split`'s tables under `frozen`:
/// `<ev>/<split>/to-judge-N.json` and the sheet beside it, whose path is
/// returned, or `None` when no pair awaits the owner.
fn sheets(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    split: Split,
    frozen: &Frozen,
    verdicts: &[Adjudication],
    stamped: &str,
) -> Result<Option<PathBuf>, String> {
    let (_, _, rows, _) = tables(ev, split)?;
    let asked = to_judge(m, &rows, frozen, verdicts)?;
    if asked.is_empty() {
        return Ok(None);
    }
    let pairs = (asked.into_iter())
        .map(|pair| shown(library, ev, m, &rows, split, pair))
        .collect::<Result<Vec<Shown>, String>>()?;
    let dir = ev.join(split_name(split));
    let round = round_for(&dir, &pairs)?;
    let sheet: Vec<SheetPair> = (pairs.iter())
        .map(|p| SheetPair {
            a: p.a.clone(),
            b: p.b.clone(),
            question: p.question,
            a_pages: p.a_pages.clone(),
            b_pages: p.b_pages.clone(),
            a_count: p.a_count,
            b_count: p.b_count,
        })
        .collect();
    let listed = ToJudge {
        stamp: stamped.to_owned(),
        round,
        cap: ROUND,
        pairs,
    };
    let json = serde_json::to_string_pretty(&listed).expect("a round serialises") + "\n";
    put(&dir.join(format!("to-judge-{round}.json")), &json);
    let out = dir.join(format!("to-judge-{round}.html"));
    pairing_sheet(library, &out, &sheet)?;
    Ok(Some(out))
}

/// A dev round, against the bars as the dev scores and verdicts stand.
pub(super) fn dev_sheets(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    verdicts: &str,
    stamped: &str,
) -> Result<Option<PathBuf>, String> {
    let scores = read_file(&ev.join("dev/scores.tsv"))?;
    let (frozen, _) = standing(m, &scores, verdicts)?;
    let verdicts = read_verdicts(verdicts)?;
    sheets(library, ev, m, Split::Dev, &frozen, &verdicts, stamped)
}

/// A held-out round, against the frozen bars.
pub(super) fn held_out_sheets(
    library: &Path,
    ev: &Path,
    m: &Manifest,
    c: &Checkout,
    stamped: &str,
) -> Result<Option<PathBuf>, String> {
    let (frozen, _) = frozen_bars(ev, m, c)?;
    let verdicts = read_verdicts(c.verdicts)?;
    sheets(library, ev, m, Split::HeldOut, &frozen, &verdicts, stamped)
}
