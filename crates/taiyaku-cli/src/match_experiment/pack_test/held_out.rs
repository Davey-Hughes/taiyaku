//! The one held-out run of the seam finder (spec, "Checks that prove it", 4):
//! [`find`] over each held-out pack, judged against the prediction committed
//! before it.
//!
//! The run is made once and the code it runs is frozen with the prediction, so
//! whatever could stop it or leave its result in doubt is refused first. A
//! refusal comes before [`reserve`] writes `run.txt` and before a pack is
//! looked up, and may be put right; what fails after that has spent the run.
//! The store's prints are decoded before it, which tells nothing of the result.
//! Every refusal names a pack by its place in the prediction alone.

use std::collections::{BTreeSet, HashMap};
use std::fmt::Write as _;
use std::io::ErrorKind;
use std::path::Path;

use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use taiyaku_library::matches::participants;
use taiyaku_library::pack_cut::Cut;
use taiyaku_serve::fingerprint::VERSION;
use taiyaku_serve::pack_match::Listing;

use super::super::held_out::{frozen_file, one_commit, provenance_of};
use super::super::print_test::held_out::reserve;
use super::super::volume_test::bar::sha256_hex;
use super::super::volume_test::run::{
    GitFacts, all_committed, git_facts, no_code_since_the_freeze,
};
use super::super::{git, put, stamp};
use super::{
    Predicted, SEAM_COLUMNS, STRETCH_COLUMNS, Span, Truth, Verdict, committed, committed_manifest,
    find, held_out_packs, listing, open_store, outcome_of, paths_by_digest, right_pieces,
    span_cell, span_cells, store_and_evidence, store_paths, stretch_rows, unopened, unprinted,
};

mod tests;

const PREDICTION: &str = "held_out_prediction.json";
/// [`PREDICTION`] from this package's directory, where git is asked.
const PREDICTION_FILE: &str = "src/match_experiment/pack_test/held_out_prediction.json";

/// T, in pages: the widest a piece of the dev run opens from its part's first
/// page (`docs/notes.md`, "Content matching pack cuts, part A: the seam
/// finder", its part "The tolerance").
const TOLERANCE: u32 = 3;

const STRETCHES: &str = "stretches.tsv";
const SEAMS: &str = "seams.tsv";
const REPORT: &str = "report.txt";
const DIGESTS: &str = "results.sha256";

/// One held-out pack: its truth, from the directory listing alone, and its
/// predicted cut.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct HeldPack {
    truth: Truth,
    predicted: Predicted,
}

/// The committed prediction.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct HeldPrediction {
    /// How many pages a piece may open from its part's first.
    tolerance: u32,
    /// The pass criterion [`judge`] applies, in words.
    criterion: String,
    /// The files that already held these packs' figures when it was written.
    exposed: Vec<String>,
    packs: Vec<HeldPack>,
}

/// The prediction as the checkout holds it, what git says of it, and the
/// packs it must predict.
struct Checkout<'a> {
    prediction: &'a str,
    facts: &'a GitFacts,
    packs: &'a [String],
}

impl Checkout<'_> {
    /// The prediction and the lines naming the commit that froze it.
    ///
    /// # Errors
    ///
    /// If the prediction is not the text of exactly one commit, code was
    /// committed after it, the tree holds an uncommitted change, or it does
    /// not read ([`read_prediction`]).
    fn checked(&self) -> Result<(HeldPrediction, String), String> {
        let facts = self.facts;
        let frozen_in = one_commit(PREDICTION, facts.touching.as_deref())?;
        frozen_file(PREDICTION, self.prediction, facts.committed.as_deref())?;
        no_code_since_the_freeze(facts.later.as_deref(), &[])?;
        all_committed(facts.status.as_deref())?;
        let prediction = read_prediction(self.prediction, self.packs)?;
        let provenance = format!(
            "{frozen_in}\n{}\n{PREDICTION}: sha256 {}",
            provenance_of(PREDICTION, facts.commit.as_deref()),
            sha256_hex(self.prediction)
        );
        Ok((prediction, provenance))
    }
}

/// How a refusal names pack `at` of `of`.
fn place(at: usize, of: usize) -> String {
    format!("held-out pack {} of {of}", at + 1)
}

/// The whole numbers of `range`, each of which a cut needs a stretch of.
fn numbers((low, high): (f64, f64)) -> impl Iterator<Item = f64> {
    std::iter::successors(Some(low.ceil()), |number| Some(number + 1.0))
        .take_while(move |&number| number <= high)
}

/// Why `truth` cannot judge a cut, if it cannot: [`right_pieces`] would hold
/// a right piece to a part with no volume, or out of its place, and fail it.
/// A part's volume outside the range, or a number of the range with no part,
/// is a slip in a volume: a cut has a piece of each number and of no other.
/// The number is said by its place, since a range is part of a pack's name.
fn unfit(truth: &Truth) -> Option<String> {
    let (low, high) = truth.range;
    let mut next = 0;
    for (at, part) in truth.parts.iter().enumerate() {
        let why = if part.volume.is_none() {
            "has no volume"
        } else if (part.volume).is_some_and(|volume| !(low..=high).contains(&volume)) {
            "has a volume outside its range"
        } else if part.pages == 0 {
            "has no pages"
        } else if part.first != next && at == 0 {
            "does not open on page 0"
        } else if part.first != next {
            "does not open where the part before it ends"
        } else {
            next = next.saturating_add(part.pages);
            continue;
        };
        return Some(format!("part {} of its truth {why}", at + 1));
    }
    if next != truth.pages {
        return Some("its truth's parts do not end on its last page".to_owned());
    }
    let held = |number: f64| {
        (truth.parts.iter())
            .filter_map(|part| part.volume)
            .any(|volume| volume.total_cmp(&number).is_eq())
    };
    numbers(truth.range)
        .position(|number| !held(number))
        .map(|at| {
            format!(
                "its truth has no part for the number at place {} of its range",
                at + 1
            )
        })
}

/// The prediction in `text`, which must be of `packs`.
///
/// # Errors
///
/// If it does not parse, said by line and column since serde's own error
/// quotes the text; if its tolerance is not [`TOLERANCE`], since a lower one
/// would fail right pieces and a higher one pass wrong ones; if it does not
/// name each of `packs` once; or if an entry's truth and prediction name two
/// packs, its truth is [`unfit`], or its predicted pieces do not go with its
/// outcome or hold no page.
fn read_prediction(text: &str, packs: &[String]) -> Result<HeldPrediction, String> {
    let prediction: HeldPrediction = serde_json::from_str(text).map_err(|e| {
        let (line, column) = (e.line(), e.column());
        format!("{PREDICTION} does not read at line {line}, column {column}")
    })?;
    if prediction.tolerance != TOLERANCE {
        return Err(format!(
            "{PREDICTION}: its tolerance is {} pages, not the {TOLERANCE} measured on the dev packs",
            prediction.tolerance
        ));
    }
    let mut named: Vec<&str> = (prediction.packs.iter())
        .map(|pack| pack.truth.path.as_str())
        .collect();
    let mut wanted: Vec<&str> = packs.iter().map(String::as_str).collect();
    named.sort_unstable();
    wanted.sort_unstable();
    if named != wanted {
        return Err(format!(
            "{PREDICTION} does not name each held-out pack once"
        ));
    }
    for (at, HeldPack { truth, predicted }) in prediction.packs.iter().enumerate() {
        let refused = |why: &str| {
            let place = place(at, prediction.packs.len());
            Err(format!("{PREDICTION}: {place}: {why}"))
        };
        if truth.path != predicted.path {
            return refused("its truth and its prediction name two packs");
        }
        if let Some(why) = unfit(truth) {
            return refused(&why);
        }
        match (predicted.outcome.as_str(), predicted.pieces.is_empty()) {
            ("cut", false) | ("whole", true) => {}
            ("cut", true) => return refused("it is predicted cut, into no pieces"),
            ("whole", false) => return refused("it is predicted whole, with pieces"),
            _ => return refused("its outcome is neither cut nor whole"),
        }
        // The report spans each predicted piece once the run is spent.
        if (predicted.pieces.iter()).any(|&(_, first, last)| last < first) {
            return refused("a predicted piece ends before it opens");
        }
    }
    Ok(prediction)
}

/// Refuses an output directory holding anything: only an earlier run writes
/// there, and its results must stand.
fn unwritten(out: &Path) -> Result<(), String> {
    let failed = |e: std::io::Error| format!("{}: {e}", out.display());
    let mut entries = match std::fs::read_dir(out) {
        Ok(entries) => entries,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(failed(e)),
    };
    match entries.next() {
        None => Ok(()),
        Some(entry) => Err(format!(
            "{} exists: the held-out run is made only once",
            entry.map_err(failed)?.path().display()
        )),
    }
}

/// Why the store has no member at `pack`: its spares are held apart from its
/// members, and one is never matched by content.
fn no_member(conn: &Connection, pack: &str) -> Result<String, String> {
    let failed = |e: rusqlite::Error| format!("listing the store's spare copies: {e}");
    let mut stmt = conn
        .prepare("SELECT path, how FROM spare")
        .map_err(failed)?;
    let spares: Vec<(String, String)> = (stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?))))
        .and_then(Iterator::collect)
        .map_err(failed)?;
    Ok(
        match spares
            .iter()
            .find(|(path, _)| Path::new(path).ends_with(pack))
        {
            Some((_, how)) => format!(
                "it is filed as a spare copy of another file (by {how}), so it takes no part"
            ),
            None => "it is not in the store".to_owned(),
        },
    )
}

/// The page count of the member holding `digest`.
fn member_pages(conn: &Connection, digest: &str) -> Result<u32, String> {
    (conn.query_row(
        "SELECT pages FROM member WHERE sha256 = ?1",
        [digest],
        |row| row.get(0),
    ))
    .map_err(|e| format!("reading a held-out pack's page count: {e}"))
}

/// Each pack's digest, once every one is found to be what [`find`] needs, a
/// member of the store with a whole print, taking part in matching by content
/// as a range; and what its truth describes, of the same pages and range.
/// Reads paths and rows, and decodes no print.
///
/// # Errors
///
/// If a pack is not, with the reason.
fn held_digests(conn: &Connection, truths: &[&Truth]) -> Result<Vec<String>, String> {
    let refused = |at: usize, why: &str| format!("{}: {why}", place(at, truths.len()));
    let members = store_paths(conn);
    let unprinted = unprinted(conn);
    let mut digests = Vec::with_capacity(truths.len());
    for (at, truth) in truths.iter().enumerate() {
        let held: BTreeSet<&str> = (members.iter())
            .filter(|(_, root, path)| root.join(path).ends_with(&truth.path))
            .map(|(digest, ..)| digest.as_str())
            .collect();
        let mut held = held.into_iter();
        let digest = match (held.next(), held.next()) {
            (Some(digest), None) => digest,
            (None, _) => return Err(refused(at, &no_member(conn, &truth.path)?)),
            (Some(_), Some(_)) => return Err(refused(at, "the store holds two files at its path")),
        };
        if unprinted.contains(digest) {
            let why = format!("it has no whole print at version {VERSION}");
            return Err(refused(at, &why));
        }
        let pages = member_pages(conn, digest)?;
        if pages != truth.pages {
            let why = format!(
                "the store counts {pages} pages in it, its truth {}",
                truth.pages
            );
            return Err(refused(at, &why));
        }
        digests.push(digest.to_owned());
    }
    let ranges: HashMap<String, (f64, Option<f64>)> = (participants(conn, VERSION)?.into_iter())
        .map(|file| (file.sha256, (file.volume, file.volume_end)))
        .collect();
    for (at, (digest, truth)) in digests.iter().zip(truths).enumerate() {
        match ranges.get(digest) {
            Some(&(first, Some(last))) if (first, last) == truth.range => {}
            Some((_, Some(_))) => {
                return Err(refused(
                    at,
                    "the store reads another range for it than its truth",
                ));
            }
            Some((_, None)) => {
                return Err(refused(
                    at,
                    "it takes part as a single volume, so the store reads no range for it",
                ));
            }
            None => {
                return Err(refused(
                    at,
                    "it takes no part in matching by content: it shares its edition with \
                     another file, its work has no volume or is a chapter's, or no library \
                     matching by content reaches it",
                ));
            }
        }
    }
    Ok(digests)
}

/// Each pack's place in `listing`, once its prints are found to read and each
/// whole number of its range to have a file the lookup could offer it
/// ([`pack_leaders`]): a single volume of that number sharing a library with
/// it. Without one the pack stays whole whatever the finder does.
///
/// # Errors
///
/// If a pack or a number of its range has none, the number said by its place.
///
/// [`pack_leaders`]: taiyaku_serve::pack_match::pack_leaders
fn held_entries(
    listing: &Listing,
    digests: &[String],
    truths: &[&Truth],
) -> Result<Vec<usize>, String> {
    let refused = |at: usize, why: &str| format!("{}: {why}", place(at, truths.len()));
    (digests.iter().zip(truths).enumerate())
        .map(|(at, (digest, truth))| {
            let entry = (listing.entries.iter())
                .position(|entry| entry.key == *digest)
                .ok_or_else(|| refused(at, "its prints do not read"))?;
            let libraries = &listing.entries[entry].libraries;
            let offered = |number: f64| {
                (listing.entries.iter())
                    .filter(|file| file.volume_end.is_none())
                    .filter(|file| !file.libraries.is_disjoint(libraries))
                    .filter_map(|file| file.volume)
                    .any(|volume| volume.total_cmp(&number).is_eq())
            };
            match numbers(truth.range).position(|number| !offered(number)) {
                None => Ok(entry),
                Some(missing) => {
                    let why = format!(
                        "its libraries list no single volume for the number at place {} of its range",
                        missing + 1
                    );
                    Err(refused(at, &why))
                }
            }
        })
        .collect()
}

/// The run judged: whether it passes, and its report. It passes when every
/// piece of every pack cut is right at the prediction's tolerance and one pack
/// at least is cut. A pack kept whole, an outcome other than the predicted
/// one, or a part no piece opened on is reported and decides nothing. `cuts`
/// are the prediction's packs', in its order.
fn judge(prediction: &HeldPrediction, cuts: &[Cut]) -> (bool, String) {
    assert_eq!(prediction.packs.len(), cuts.len(), "a cut for each pack");
    let mut report = format!(
        "criterion: {}\ntolerance: {} pages\n",
        prediction.criterion, prediction.tolerance
    );
    let (mut cut_packs, mut pieces, mut wrong) = (0, 0, 0);
    for (HeldPack { truth, predicted }, cut) in prediction.packs.iter().zip(cuts) {
        let (outcome, why, spans) = outcome_of(cut);
        let _ = write!(
            report,
            "\n{}\n{outcome}, predicted {}",
            truth.path, predicted.outcome
        );
        let _ = match cut {
            Cut::Pieces(_) => writeln!(report),
            Cut::Whole(_) => writeln!(report, ": {why}"),
        };
        if !predicted.pieces.is_empty() {
            let foreseen: Vec<Span> = predicted.pieces.iter().map(Span::of_predicted).collect();
            let _ = writeln!(report, "  predicted pieces: {}", span_cells(&foreseen));
        }
        cut_packs += usize::from(!spans.is_empty());
        for (span, verdict) in (spans.iter()).zip(right_pieces(truth, cut, prediction.tolerance)) {
            let says = match verdict {
                Verdict::Right => "right".to_owned(),
                Verdict::WrongVolume => "wrong volume".to_owned(),
                Verdict::PastTolerance { by } => format!("{by} pages from its part's first"),
            };
            pieces += 1;
            wrong += usize::from(verdict != Verdict::Right);
            let _ = writeln!(report, "  {}: {says}", span_cell(span));
        }
        let missed = unopened(truth, cut, prediction.tolerance);
        if !missed.is_empty() {
            let _ = writeln!(
                report,
                "  parts no piece opened on: {}",
                span_cells(&missed)
            );
        }
    }
    let passes = cut_packs > 0 && wrong == 0;
    let _ = writeln!(
        report,
        "\n{cut_packs} of {} packs cut, {wrong} of {pieces} pieces not right\nheld out: {}",
        cuts.len(),
        if passes { "PASS" } else { "FAIL" }
    );
    (passes, report)
}

/// The whole run: every refusal, the reservation of `out`, then the finder
/// over the packs, its results written to `out` with their digests last, so a
/// directory without them holds a run that stopped. [`judge`]'s report goes to
/// `tell` before anything is written, so a write that fails does not lose it.
/// Answers [`judge`]'s.
fn run(
    checkout: &Checkout<'_>,
    store: &Path,
    out: &Path,
    stamp: &str,
    tell: impl FnOnce(&str),
) -> Result<(bool, String), String> {
    let (prediction, provenance) = checkout.checked()?;
    unwritten(out)?;
    let conn = open_store(store);
    // One read, so the packs checked are the packs listed.
    let _snapshot = taiyaku_library::one_snapshot(&conn)
        .map_err(|e| format!("starting a read of the store: {e}"))?;
    let truths: Vec<&Truth> = prediction.packs.iter().map(|pack| &pack.truth).collect();
    let digests = held_digests(&conn, &truths)?;
    let listing = listing(&conn);
    let entries = held_entries(&listing, &digests, &truths)?;
    let paths = store_paths(&conn);
    let path_of = paths_by_digest(&paths);
    let head = format!("{stamp}\n{provenance}");
    reserve(out, &head)?;

    let mut stretches = format!("{head}\n{STRETCH_COLUMNS}\n");
    let mut seams = format!("{head}\n{SEAM_COLUMNS}\n");
    let mut cuts = Vec::with_capacity(truths.len());
    for (truth, &entry) in truths.iter().zip(&entries) {
        let pack = &truth.path;
        let (found, cut) = find(&listing, entry);
        stretches.push_str(&stretch_rows(pack, &found, &path_of));
        let (outcome, why, spans) = outcome_of(&cut);
        let _ = writeln!(seams, "{pack}\t{outcome}\t{why}\t{}", span_cells(&spans));
        cuts.push(cut);
    }
    let (passes, judged) = judge(&prediction, &cuts);
    tell(&judged);
    let report = format!("{head}\n{judged}");
    let mut sums = String::new();
    for (name, text) in [(STRETCHES, &stretches), (SEAMS, &seams), (REPORT, &report)] {
        put(&out.join(name), text);
        let _ = writeln!(sums, "{}  {name}", sha256_hex(text));
    }
    put(&out.join(DIGESTS), &sums);
    Ok((passes, judged))
}

/// Writes [`judge`]'s report to `to`, stdout in the run, and lets a failure
/// go. `print!` panics on a closed stdout, and [`run`] writes its results after
/// telling the report, so the panic would spend the run and keep none of them.
fn say(mut to: impl std::io::Write, report: &str) {
    let _ = (to.write_all(report.as_bytes())).and_then(|()| to.flush());
}

/// The held-out run over `TAIYAKU_PACK_STORE`, into
/// `<EVIDENCE>/held-out/`. It is green whichever way the packs are judged:
/// the result is the report's, and only a refusal is an error.
#[test]
fn pack_held_out() {
    let Some((store, evidence)) = store_and_evidence() else {
        return;
    };
    let packs = held_out_packs(&committed_manifest());
    assert_eq!(packs.len(), 7, "the held-out packs chosen");
    let checkout = Checkout {
        prediction: &committed(PREDICTION),
        facts: &git_facts(git, PREDICTION_FILE),
        packs: &packs,
    };
    let stamp = stamp("pack_held_out");
    println!("{stamp}");
    let out = evidence.join("held-out");
    run(&checkout, &store, &out, &stamp, |report| {
        say(std::io::stdout(), report);
    })
    .unwrap_or_else(|why| panic!("{why}"));
}
