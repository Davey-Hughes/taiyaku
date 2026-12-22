use std::path::{Path, PathBuf};
use std::process::Command;

use rusqlite::Connection;
use taiyaku_core::PageHash;
use taiyaku_library::Library;
use taiyaku_library::pack_cut::{Cut, Whole};
use taiyaku_library::test_support::{link, plant_root};
use taiyaku_read::test_support::TempDir;
use taiyaku_serve::fingerprint::{PagePrint, VERSION, encode};

use super::super::super::volume_test::bar::sha256_hex;
use super::super::super::volume_test::run::{GitFacts, git_facts};
use super::super::tests::{cut_at, hashes, truth};
use super::super::{
    HELD_OUT_DIR, Predicted, RAW_DIR, Truth, committed, committed_manifest, dev_truth,
    held_out_packs,
};
use super::{
    Checkout, DIGESTS, HeldPack, HeldPrediction, PREDICTION, PREDICTION_FILE, REPORT, SEAMS,
    STRETCHES, TOLERANCE, judge, read_prediction, run, say, unfit, unwritten,
};

/// What a run leaves in its directory: the reservation, the results, and
/// their digests.
const OUTPUTS: [&str; 5] = ["run.txt", STRETCHES, SEAMS, REPORT, DIGESTS];

/// The directory the fixture store's roots sit in, which need not exist.
const LIBRARY: &str = "/srv/library";
/// The fixture's packs, under the held-out directory: the first is cut, the
/// second stays whole, since the store's volume 4 is not the one it holds.
const CUT_PACK: &str = "Fixture v01-02";
const WHOLE_PACK: &str = "Fixture v03-04";
const VOLUME_FOUR: &str = "Volumes/Fixture v4.cbz";
const CODE: &str = "crates/taiyaku-serve/src/lib.rs";

fn held_path(pack: &str) -> String {
    format!("{RAW_DIR}/{HELD_OUT_DIR}/{pack}")
}

/// A pack of `parts` (volume, pages) at `path`, named for the first part's
/// volume to the last's, predicted `outcome`: `cut` is into its parts.
fn held_pack(path: &str, parts: &[(f64, u32)], outcome: &str) -> HeldPack {
    let truth = Truth {
        path: path.to_owned(),
        range: (parts[0].0, parts[parts.len() - 1].0),
        ..truth(parts)
    };
    let pieces = (truth.parts.iter().zip(parts))
        .filter(|_| outcome == "cut")
        .map(|(part, &(volume, _))| (volume, part.first, part.first + part.pages - 1))
        .collect();
    HeldPack {
        predicted: Predicted {
            path: path.to_owned(),
            outcome: outcome.to_owned(),
            why: "a fixture".to_owned(),
            pieces,
        },
        truth,
    }
}

fn prediction(tolerance: u32, packs: Vec<HeldPack>) -> HeldPrediction {
    HeldPrediction {
        tolerance,
        criterion: "every piece right, and one pack cut".to_owned(),
        exposed: Vec::new(),
        packs,
    }
}

/// A checkout whose one commit of the prediction follows its code, and a
/// store holding the two packs it predicts.
struct Fixture {
    dir: TempDir,
    packs: Vec<String>,
}

impl Fixture {
    fn new() -> Self {
        let fixture = Self {
            dir: TempDir::new("pack-held-out"),
            packs: vec![held_path(CUT_PACK), held_path(WHOLE_PACK)],
        };
        fixture.git(&["init", "-q", "-b", "main"]);
        fixture.write(CODE, "the finder");
        fixture.write("docs/notes.md", "notes");
        fixture.commit("the code");
        let packs = vec![
            held_pack(&fixture.packs[0], &[(1.0, 22), (2.0, 20)], "cut"),
            held_pack(&fixture.packs[1], &[(3.0, 20), (4.0, 20)], "whole"),
        ];
        fixture.predict(&prediction(TOLERANCE, packs));
        fixture.commit("the prediction");
        fixture.plant_store();
        fixture
    }

    fn repo(&self) -> PathBuf {
        self.dir.path().join("repo")
    }

    fn store(&self) -> PathBuf {
        self.dir.path().join("library.db")
    }

    fn out(&self) -> PathBuf {
        self.dir.path().join("evidence/held-out")
    }

    fn ask(dir: &Path, args: &[&str]) -> Option<String> {
        let out = Command::new("git")
            .current_dir(dir)
            .env_remove("GIT_DIR")
            .env_remove("GIT_WORK_TREE")
            .env_remove("GIT_INDEX_FILE")
            .args(["-c", "user.name=fixture"])
            .args(["-c", "user.email=fixture@example.org"])
            .args(["-c", "commit.gpgsign=false"])
            .args(["-c", "core.hooksPath=/dev/null"])
            .args(args)
            .output()
            .expect("git runs");
        (out.status.success()).then(|| String::from_utf8_lossy(&out.stdout).into_owned())
    }

    fn git(&self, args: &[&str]) {
        let repo = self.repo();
        std::fs::create_dir_all(&repo).expect("the repository's directory");
        assert!(Self::ask(&repo, args).is_some(), "git {args:?}");
    }

    fn write(&self, path: &str, text: &str) {
        let file = self.repo().join(path);
        std::fs::create_dir_all(file.parent().expect("a directory")).expect("the directory");
        std::fs::write(file, text).expect("the file");
    }

    fn commit(&self, message: &str) {
        self.git(&["add", "-A"]);
        self.git(&["commit", "-q", "-m", message]);
    }

    fn predict(&self, prediction: &HeldPrediction) {
        let json = serde_json::to_string_pretty(prediction).expect("a prediction serialises");
        self.write(&format!("crates/taiyaku-cli/{PREDICTION_FILE}"), &json);
    }

    /// Volumes 1 to 4 alone, and the packs: two pages of its own, volume 1
    /// and volume 2; volume 3 and pages the store's volume 4 does not hold.
    fn plant_store(&self) {
        let library = Library::open(&self.store()).expect("a store");
        let conn = library.conn();
        let filed = plant_root(&conn, 1, &format!("{LIBRARY}/{RAW_DIR}"));
        plant_root(&conn, 2, &format!("{LIBRARY}/Volumes"));
        link(&conn, filed, 2);
        let volume = |seed: u64| hashes(seed, 20);
        for (number, seed) in [(1.0, 1), (2.0, 2), (3.0, 3), (4.0, 50)] {
            let path = format!("Volumes/Fixture v{number}.cbz");
            plant(&conn, 2, &path, (number, None), &volume(seed));
        }
        let cut = [hashes(9, 2), volume(1), volume(2)].concat();
        let whole = [volume(3), volume(4)].concat();
        plant(&conn, 1, &self.packs[0], (1.0, Some(2.0)), &cut);
        plant(&conn, 1, &self.packs[1], (3.0, Some(4.0)), &whole);
    }

    /// Runs `sql` on the store, `?1` being the second pack's path there.
    fn change_store(&self, sql: &str) {
        self.change_file(&self.packs[1], sql);
    }

    /// Runs `sql` on the store, `?1` being there the path of `file`.
    fn change_file(&self, file: &str, sql: &str) {
        let conn = Connection::open(self.store()).expect("the store");
        let changed = conn
            .execute(sql, [format!("{LIBRARY}/{file}")])
            .unwrap_or_else(|e| panic!("{sql}: {e}"));
        assert!(changed > 0, "{sql} changes nothing");
    }

    fn facts(&self) -> GitFacts {
        let package = self.repo().join("crates/taiyaku-cli");
        git_facts(|args| Self::ask(&package, args), PREDICTION_FILE)
    }

    fn run(&self) -> Result<(bool, String), String> {
        self.run_telling(|_| {})
    }

    fn run_telling(&self, tell: impl FnOnce(&str)) -> Result<(bool, String), String> {
        let file = self.repo().join("crates/taiyaku-cli").join(PREDICTION_FILE);
        let checkout = Checkout {
            prediction: &std::fs::read_to_string(file).expect("the prediction"),
            facts: &self.facts(),
            packs: &self.packs,
        };
        run(
            &checkout,
            &self.store(),
            &self.out(),
            "# fixture stamp",
            tell,
        )
    }

    /// The run's refusal, which says `says`, names no pack, and comes before
    /// anything is written.
    fn refused(&self, says: &str) {
        let why = self.run().expect_err(says);
        assert!(why.contains(says), "{says:?}: {why}");
        assert!(!self.out().exists(), "{says:?}: the run was reserved");
        assert_names_no_pack(&why);
    }
}

fn assert_names_no_pack(why: &str) {
    for named in [HELD_OUT_DIR, "Fixture", "v01-02", "v03-04", LIBRARY] {
        assert!(!why.contains(named), "it names {named:?}: {why}");
    }
}

/// A prediction of both fixture packs whose second entry `change` alters,
/// refused for `says` of that entry, by its place alone.
fn refused_entry(change: impl FnOnce(&mut HeldPack), says: &str) {
    let packs = [held_path(CUT_PACK), held_path(WHOLE_PACK)];
    let mut held: Vec<HeldPack> = (packs.iter())
        .map(|pack| held_pack(pack, &[(1.0, 20), (2.0, 30)], "cut"))
        .collect();
    let text = |held: &[HeldPack]| {
        serde_json::to_string(&prediction(TOLERANCE, held.to_vec()))
            .expect("a prediction serialises")
    };
    read_prediction(&text(&held), &packs).expect("the entries read unaltered");
    change(&mut held[1]);
    let why = read_prediction(&text(&held), &packs).expect_err(says);
    assert!(
        why.ends_with(&format!("held-out pack 2 of 2: {says}")),
        "{says:?}: {why}"
    );
    assert_names_no_pack(&why);
}

/// A file at `path` under [`LIBRARY`], alone in a work of `volumes`, the
/// first and a range's last, each of `pages` one printed page. Its digest is
/// its path there.
fn plant(
    conn: &Connection,
    root: i64,
    path: &str,
    volumes: (f64, Option<f64>),
    pages: &[PageHash],
) {
    let file = format!("{LIBRARY}/{path}");
    let count = i64::try_from(pages.len()).expect("a fixture's pages");
    let prints: Vec<Option<PagePrint>> = (pages.iter())
        .map(|&hash| {
            Some(PagePrint {
                width: 100,
                height: 150,
                hash,
                halves: None,
                entries: 1,
            })
        })
        .collect();
    let planted = || -> rusqlite::Result<()> {
        conn.execute(
            "INSERT INTO work (content_key, slug, title, reading, hub, volume, volume_end)
             VALUES (?1, ?1, ?1, 'rtl', 'en', ?2, ?3)",
            rusqlite::params![file, volumes.0, volumes.1],
        )?;
        conn.execute(
            "INSERT INTO edition (work_id, key, label) VALUES (?1, 'en', 'en')",
            [conn.last_insert_rowid()],
        )?;
        conn.execute(
            "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
             VALUES (?1, 0, ?2, ?2, ?3, ?4)",
            rusqlite::params![conn.last_insert_rowid(), file, count, root],
        )?;
        conn.execute(
            "INSERT INTO fingerprint (sha256, version, outcome, pages, prints)
             VALUES (?1, ?2, 'whole', ?3, ?4)",
            rusqlite::params![file, VERSION, count, encode(&prints)],
        )?;
        Ok(())
    };
    planted().unwrap_or_else(|e| panic!("plants {path}: {e}"));
}

#[test]
fn the_held_out_run_refuses_a_prediction_not_committed() {
    let fixture = Fixture::new();
    fixture.git(&["reset", "-q", "--soft", "HEAD~1"]);
    fixture.refused("no commit touches held_out_prediction.json");

    let edited = Fixture::new();
    edited.predict(&prediction(9, Vec::new()));
    edited.refused("held_out_prediction.json differs from the one HEAD commits");
}

#[test]
fn the_held_out_run_refuses_a_prediction_in_two_commits() {
    let fixture = Fixture::new();
    fixture.predict(&prediction(9, Vec::new()));
    fixture.commit("the prediction, moved");
    fixture.refused("2 commits touch held_out_prediction.json");
}

#[test]
fn the_held_out_run_refuses_code_changed_since_the_prediction() {
    for code in [CODE, "Cargo.toml", "Cargo.lock"] {
        let fixture = Fixture::new();
        fixture.write(code, "the finder, changed");
        fixture.commit("a fix");
        fixture.refused(&format!("commits since the freeze touch {code}"));
    }
}

#[test]
fn the_held_out_run_refuses_a_dirty_tree() {
    let edited = Fixture::new();
    edited.write("docs/notes.md", "an edit outside the code");
    edited.refused("uncommitted changes");

    let untracked = Fixture::new();
    untracked.write("docs/new.md", "a file git does not track");
    untracked.refused("uncommitted changes");
}

#[test]
fn the_held_out_run_refuses_a_prediction_of_other_packs() {
    let fixture = Fixture::new();
    let text = |packs: Vec<HeldPack>| {
        serde_json::to_string(&prediction(TOLERANCE, packs)).expect("a prediction serialises")
    };
    let held = |pack: &str| held_pack(&held_path(pack), &[(1.0, 20), (2.0, 20)], "cut");
    let both = || vec![held(WHOLE_PACK), held(CUT_PACK)];
    read_prediction(&text(both()), &fixture.packs).expect("the packs, in any order");

    let mut other = both();
    other[0] = held("Fixture v05-06");
    let mut crossed = both();
    crossed[0].predicted.path = held_path(CUT_PACK);
    let mut neither = both();
    neither[1].predicted.outcome = "split".to_owned();
    let mut backwards = both();
    backwards[1].predicted.pieces = vec![(1.0, 0, 19), (2.0, 20, 18)];
    let twice = vec![held(CUT_PACK), held(CUT_PACK)];
    let mut thrice = both();
    thrice.push(held(CUT_PACK));
    let once = "does not name each held-out pack once";
    for (packs, says) in [
        (both()[..1].to_vec(), once),
        (twice, once),
        (thrice, once),
        (other, once),
        (
            crossed,
            "pack 1 of 2: its truth and its prediction name two packs",
        ),
        (neither, "pack 2 of 2: its outcome is neither cut nor whole"),
        (
            backwards,
            "pack 2 of 2: a predicted piece ends before it opens",
        ),
    ] {
        let why = read_prediction(&text(packs), &fixture.packs).expect_err(says);
        assert!(why.contains(says), "{says:?}: {why}");
    }

    let unnamed = Fixture {
        packs: vec![held_path(CUT_PACK), held_path("Fixture v05-06")],
        ..fixture
    };
    unnamed.refused(once);
}

#[test]
fn a_truth_with_a_part_of_no_volume_is_refused() {
    refused_entry(
        |pack| pack.truth.parts[1].volume = None,
        "part 2 of its truth has no volume",
    );
}

#[test]
fn a_truth_with_a_part_of_no_pages_is_refused() {
    refused_entry(
        |pack| {
            pack.truth.parts[0].pages = 0;
            pack.truth.parts[1].first = 0;
            pack.truth.pages = 30;
        },
        "part 1 of its truth has no pages",
    );
}

#[test]
fn a_truth_whose_parts_leave_a_gap_or_overlap_is_refused() {
    let says = "part 2 of its truth does not open where the part before it ends";
    refused_entry(
        |pack| {
            pack.truth.parts[1].first = 25;
            pack.truth.parts[1].pages = 25;
        },
        says,
    );
    refused_entry(|pack| pack.truth.parts[1].first = 15, says);
    refused_entry(
        |pack| {
            pack.truth.parts[0].first = 1;
            pack.truth.parts[0].pages = 19;
        },
        "part 1 of its truth does not open on page 0",
    );
}

#[test]
fn a_truth_whose_parts_do_not_end_with_the_pack_is_refused() {
    let says = "its truth's parts do not end on its last page";
    refused_entry(|pack| pack.truth.pages = 59, says);
    refused_entry(|pack| pack.truth.pages = 49, says);
    refused_entry(|pack| pack.truth.parts.clear(), says);
}

#[test]
fn a_truth_with_a_part_outside_the_packs_range_is_refused() {
    for (at, volume) in [(0, 0.0), (1, 3.0)] {
        refused_entry(
            |pack| pack.truth.parts[at].volume = Some(volume),
            &format!(
                "part {} of its truth has a volume outside its range",
                at + 1
            ),
        );
    }
}

/// A volume typed as its neighbour's stays inside the range, and leaves its
/// own number without a part.
#[test]
fn a_truth_with_no_part_for_a_number_of_the_range_is_refused() {
    refused_entry(
        |pack| pack.truth.parts[0].volume = Some(2.0),
        "its truth has no part for the number at place 1 of its range",
    );
    refused_entry(
        |pack| pack.truth.parts[1].volume = Some(1.0),
        "its truth has no part for the number at place 2 of its range",
    );
    refused_entry(
        |pack| {
            pack.truth.range = (6.5, 9.0);
            pack.truth.parts[0].volume = Some(7.0);
            pack.truth.parts[1].volume = Some(8.0);
        },
        "its truth has no part for the number at place 3 of its range",
    );
}

/// The dev truths were filled in and split by the rules a held-out truth is,
/// so a check refusing one of them would refuse a good truth.
#[test]
fn every_dev_truth_is_fit_to_judge_a_cut() {
    let truths = dev_truth().packs;
    assert_eq!(truths.len(), 29);
    for truth in &truths {
        assert_eq!(unfit(truth), None, "{}", truth.path);
    }
}

#[test]
fn a_prediction_at_another_tolerance_than_the_measured_one_is_refused() {
    let pack = held_path(CUT_PACK);
    let packs = [pack.clone()];
    let held = held_pack(&pack, &[(1.0, 20), (2.0, 20)], "cut");
    for tolerance in [0, TOLERANCE - 1, TOLERANCE + 1] {
        let text = serde_json::to_string(&prediction(tolerance, vec![held.clone()]))
            .expect("a prediction serialises");
        let why = read_prediction(&text, &packs).expect_err("another tolerance");
        assert_eq!(
            why,
            format!(
                "held_out_prediction.json: its tolerance is {tolerance} pages, \
                 not the {TOLERANCE} measured on the dev packs"
            )
        );
    }
}

#[test]
fn a_pack_predicted_cut_into_no_pieces_is_refused() {
    refused_entry(
        |pack| pack.predicted.pieces.clear(),
        "it is predicted cut, into no pieces",
    );
}

#[test]
fn a_pack_predicted_whole_with_pieces_is_refused() {
    refused_entry(
        |pack| pack.predicted.outcome = "whole".to_owned(),
        "it is predicted whole, with pieces",
    );
}

/// A piece's last page is inclusive, so one page is its own first and last.
#[test]
fn a_predicted_piece_of_one_page_reads() {
    let path = held_path(CUT_PACK);
    let pack = held_pack(&path, &[(1.0, 1), (2.0, 30)], "cut");
    assert_eq!(pack.predicted.pieces[0], (1.0, 0, 0), "one page");
    let text =
        serde_json::to_string(&prediction(TOLERANCE, vec![pack])).expect("a prediction serialises");
    read_prediction(&text, &[path]).expect("a piece of one page");
}

#[test]
fn an_unreadable_prediction_is_refused_by_line_and_column_alone() {
    let pack = held_path(CUT_PACK);
    let text = format!("{{\n  \"tolerance\": \"{pack}\"\n}}");
    let why = read_prediction(&text, &[pack]).expect_err("a path for a tolerance");
    assert!(
        why.starts_with("held_out_prediction.json does not read at line 2, column "),
        "{why}"
    );
    assert_names_no_pack(&why);
}

#[test]
fn the_held_out_run_refuses_outputs_already_written() {
    let fixture = Fixture::new();
    std::fs::create_dir_all(fixture.out()).expect("the output directory");
    for name in OUTPUTS.into_iter().chain(["left.tmp"]) {
        let file = fixture.out().join(name);
        std::fs::write(&file, "an earlier run").expect("an output");
        let why = fixture.run().expect_err(name);
        assert!(why.contains(&format!("{name} exists")), "{name}: {why}");
        let left: Vec<_> = std::fs::read_dir(fixture.out())
            .expect("the output directory")
            .map(|entry| entry.expect("an entry").file_name())
            .collect();
        assert_eq!(left, [name], "nothing written beside it");
        assert_eq!(
            std::fs::read_to_string(&file).expect("the output"),
            "an earlier run"
        );
        std::fs::remove_file(file).expect("clears it");
    }
}

/// Only a directory that is not there is known to hold no earlier run.
#[test]
fn an_output_directory_that_does_not_read_is_refused() {
    let dir = TempDir::new("pack-held-out-file");
    let file = dir.path().join("held-out");
    assert_eq!(unwritten(&file), Ok(()), "not there");
    std::fs::write(&file, "a file").expect("a file in its place");
    let why = unwritten(&file).expect_err("a file does not list");
    assert!(why.contains("held-out"), "{why}");
}

#[test]
fn the_held_out_run_refuses_a_store_missing_a_held_out_pack_before_reserving() {
    let gone = Fixture::new();
    gone.change_store("DELETE FROM member WHERE path = ?1");
    gone.refused("held-out pack 2 of 2: it is not in the store");

    for unprinted in [
        "UPDATE fingerprint SET outcome = 'partial' WHERE sha256 = ?1",
        "UPDATE fingerprint SET version = version - 1 WHERE sha256 = ?1",
        "DELETE FROM fingerprint WHERE sha256 = ?1",
    ] {
        let fixture = Fixture::new();
        fixture.change_store(unprinted);
        fixture.refused("held-out pack 2 of 2: it has no whole print at version 2");
    }
}

#[test]
fn the_held_out_run_refuses_a_held_out_pack_that_takes_no_part_before_reserving() {
    let spare = Fixture::new();
    spare.change_store(
        "INSERT INTO spare (edition_id, sha256, root_id, path, pages, how, ordinal)
         SELECT (SELECT min(id) FROM edition), sha256, root_id, path, pages, 'name', 0
           FROM member WHERE path = ?1",
    );
    spare.change_store("DELETE FROM member WHERE path = ?1");
    spare.refused("held-out pack 2 of 2: it is filed as a spare copy of another file (by name)");

    for left_out in [
        "INSERT INTO member (edition_id, ordinal, path, sha256, pages, root_id)
         SELECT edition_id, 1, path || ' 2', 'd-second', pages, root_id
           FROM member WHERE path = ?1",
        "UPDATE member SET copy_chapter = 1 WHERE path = ?1",
        "UPDATE library SET match_by_content = 0 WHERE ?1 IS NOT NULL",
    ] {
        let fixture = Fixture::new();
        fixture.change_store(left_out);
        fixture.refused("it takes no part in matching by content");
    }

    let single = Fixture::new();
    single.change_store("UPDATE work SET volume_end = NULL WHERE content_key = ?1");
    single.refused("held-out pack 2 of 2: it takes part as a single volume");
}

#[test]
fn the_held_out_run_refuses_a_pack_whose_prints_do_not_read_before_reserving() {
    let fixture = Fixture::new();
    fixture.change_store("UPDATE fingerprint SET prints = x'00' WHERE sha256 = ?1");
    fixture.refused("held-out pack 2 of 2: its prints do not read");
}

/// A number of its range that no file could align with keeps a pack whole
/// whatever the finder does, and the run would be spent on it.
#[test]
fn the_held_out_run_refuses_a_pack_with_no_file_for_a_volume_before_reserving() {
    let says = "held-out pack 2 of 2: its libraries list no single volume for the number at \
                place 2 of its range";
    for left_out in [
        "DELETE FROM member WHERE path = ?1",
        "DELETE FROM fingerprint WHERE sha256 = ?1",
        "UPDATE fingerprint SET prints = x'00' WHERE sha256 = ?1",
        "UPDATE work SET volume_end = 5 WHERE content_key = ?1",
    ] {
        let fixture = Fixture::new();
        fixture.change_file(VOLUME_FOUR, left_out);
        fixture.refused(says);
    }

    let apart = Fixture::new();
    {
        let library = Library::open(&apart.store()).expect("the store");
        plant_root(&library.conn(), 3, &format!("{LIBRARY}/Apart"));
    }
    apart.change_file(VOLUME_FOUR, "UPDATE member SET root_id = 3 WHERE path = ?1");
    apart.refused(says);
}

/// The truth counts a pack's pages from the listing, so a copy that lost some
/// would be judged against pages it does not hold.
#[test]
fn the_held_out_run_refuses_a_pack_of_another_page_count_before_reserving() {
    let fixture = Fixture::new();
    fixture.change_store("UPDATE member SET pages = pages - 1 WHERE path = ?1");
    fixture.refused("held-out pack 2 of 2: the store counts 39 pages in it, its truth 40");
}

#[test]
fn the_held_out_run_refuses_a_pack_of_another_range_before_reserving() {
    for moved in [
        "UPDATE work SET volume = volume - 1 WHERE content_key = ?1",
        "UPDATE work SET volume_end = volume_end + 1 WHERE content_key = ?1",
    ] {
        let fixture = Fixture::new();
        fixture.change_store(moved);
        fixture
            .refused("held-out pack 2 of 2: the store reads another range for it than its truth");
    }
}

#[test]
fn the_held_out_run_writes_its_results_once() {
    let fixture = Fixture::new();
    fixture.write("docs/notes.md", "the order of the run");
    fixture.commit("docs alone");

    // What is said first is not lost where a result cannot be written.
    let mut told = None;
    let (passes, report) = (fixture.run_telling(|report| {
        assert!(
            !fixture.out().join(STRETCHES).exists(),
            "said before a result is written"
        );
        told = Some(report.to_owned());
    }))
    .expect("the run");
    assert_eq!(told.as_ref(), Some(&report));

    let read = |name: &str| {
        std::fs::read_to_string(fixture.out().join(name)).unwrap_or_else(|e| panic!("{name}: {e}"))
    };
    let written = OUTPUTS.map(read);
    let [reserved, stretches, seams, reported, digests] = &written;
    assert!(passes, "{report}");
    assert!(reserved.starts_with("# fixture stamp\n"), "{reserved}");
    let sealed =
        std::fs::read_to_string((fixture.repo().join("crates/taiyaku-cli")).join(PREDICTION_FILE))
            .expect("the prediction");
    for says in [
        format!("{PREDICTION}: 1 commit touches it, "),
        format!("{PREDICTION}: committed "),
        format!("{PREDICTION}: sha256 {}", sha256_hex(&sealed)),
    ] {
        assert!(reserved.contains(&says), "{says}: {reserved}");
    }
    for text in [stretches, seams, reported] {
        assert!(
            text.starts_with(reserved.as_str()),
            "the run's head: {text}"
        );
    }
    let rows = |text: &str| -> Vec<Vec<String>> {
        (text[reserved.len()..].lines().skip(1))
            .map(|line| line.split('\t').map(str::to_owned).collect())
            .collect()
    };
    let (cut, whole) = (&fixture.packs[0], &fixture.packs[1]);
    assert_eq!(
        rows(seams),
        [
            [cut, "cut", "", "1:0-21 2:22-41"],
            [whole, "whole", "no stretch of 4 at the bar, best C 0", ""],
        ]
    );
    // A first look is written whatever its C, so a file voted for by chance
    // has a row at 0.
    let mut aligned = rows(stretches);
    aligned.retain(|row| row[3] != "0");
    aligned.sort();
    assert_eq!(
        aligned,
        [
            [cut, "Volumes/Fixture v1.cbz", "1", "1", "2", "21"],
            [cut, "Volumes/Fixture v2.cbz", "2", "1", "22", "41"],
            [whole, "Volumes/Fixture v3.cbz", "3", "1", "0", "19"],
        ]
    );
    assert_eq!(&reported[reserved.len()..], report);
    assert_eq!(
        digests,
        &[
            ("stretches.tsv", stretches),
            ("seams.tsv", seams),
            ("report.txt", reported)
        ]
        .map(|(name, text)| format!("{}  {name}\n", sha256_hex(text)))
        .concat()
    );

    let why = fixture.run().expect_err("a second run");
    assert!(why.contains("exists"), "{why}");
    assert_eq!(OUTPUTS.map(read), written, "the first run's results stand");
}

/// Nobody reading the report must not cost the run its results: the report is
/// told before they are written, and the run is made only once.
#[test]
fn a_closed_stdout_loses_no_result() {
    struct Closed;
    impl std::io::Write for Closed {
        fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
            Err(std::io::ErrorKind::BrokenPipe.into())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Err(std::io::ErrorKind::BrokenPipe.into())
        }
    }
    let fixture = Fixture::new();
    (fixture.run_telling(|report| say(Closed, report))).expect("the run");
    for name in OUTPUTS {
        assert!(fixture.out().join(name).exists(), "{name} is not written");
    }

    let mut open = Vec::new();
    say(&mut open, "the report\n");
    assert_eq!(open, b"the report\n", "an open stdout is told the report");
}

/// The committed prediction reads as the run reads it. A missing file fails,
/// since the recorded result is judged against it.
#[test]
fn the_held_out_prediction_names_the_seven_held_out_packs() {
    read_prediction(
        &committed(PREDICTION),
        &held_out_packs(&committed_manifest()),
    )
    .unwrap_or_else(|why| panic!("{why}"));
}

fn whole(volume: f64) -> Cut {
    Cut::Whole(Whole::NoStretch {
        volume,
        best_c: None,
    })
}

/// [`judge`] over two packs of volumes 1 and 2, 200 pages each, both
/// predicted cut, at a tolerance of three.
fn judged(cuts: &[Cut; 2]) -> (bool, String) {
    let pack = |name: &str| held_pack(name, &[(1.0, 200), (2.0, 200)], "cut");
    judge(&prediction(3, vec![pack("first"), pack("second")]), cuts)
}

#[test]
fn a_wrong_volume_fails_the_run() {
    let right = cut_at(400, &[(1.0, 0), (2.0, 200)]);
    let wrong = cut_at(400, &[(1.0, 0), (3.0, 200)]);
    let (passes, report) = judged(&[right, wrong]);
    assert!(!passes, "{report}");
    assert!(report.contains("3:200-399: wrong volume"), "{report}");
    assert!(
        report.contains("predicted pieces: 1:0-199 2:200-399\n"),
        "{report}"
    );
    assert!(
        report.ends_with("2 of 2 packs cut, 1 of 4 pieces not right\nheld out: FAIL\n"),
        "{report}"
    );
}

#[test]
fn a_seam_past_the_tolerance_fails_the_run() {
    let right = cut_at(400, &[(1.0, 0), (2.0, 203)]);
    let past = cut_at(400, &[(1.0, 0), (2.0, 204)]);
    let (passes, report) = judged(&[right.clone(), past]);
    assert!(!passes, "{report}");
    assert!(
        report.contains("2:204-399: 4 pages from its part's first"),
        "{report}"
    );
    assert!(report.ends_with("held out: FAIL\n"), "{report}");
    let (passes, report) = judged(&[right.clone(), right]);
    assert!(passes, "a seam at the tolerance is right: {report}");
}

/// Parts a piece swallowed are told of and decide nothing: a second copy of v2
/// leaves the run passing. Behind an extras part of its number it is v1's own
/// part that no piece opens on.
#[test]
fn the_report_lists_the_parts_no_piece_opened_on() {
    let pack = |parts: &[(f64, u32)]| held_pack("pack", parts, "cut");
    let copied = pack(&[(1.0, 200), (2.0, 200), (2.0, 150)]);
    let cut = cut_at(550, &[(1.0, 0), (2.0, 203)]);
    let (passes, report) = judge(&prediction(3, vec![copied]), &[cut]);
    assert!(passes, "{report}");
    assert!(
        report.contains("  parts no piece opened on: 2:400-549\n"),
        "{report}"
    );

    let extras = pack(&[(1.0, 10), (1.0, 200), (2.0, 200)]);
    let cut = cut_at(410, &[(1.0, 0), (2.0, 210)]);
    let (passes, report) = judge(&prediction(3, vec![extras]), &[cut]);
    assert!(!passes, "{report}");
    assert!(
        report.contains("  parts no piece opened on: 1:10-209\n"),
        "{report}"
    );

    let right = [(1.0, 0), (2.0, 200)];
    let (_, report) = judged(&[cut_at(400, &right), whole(1.0)]);
    assert!(!report.contains("no piece opened on"), "{report}");
}

/// A piece of another volume opens where v2's part does, and v2's part is still
/// one that none of its own pieces opened on.
#[test]
fn a_part_where_another_volumes_piece_opens_is_listed_as_not_opened_on() {
    let pack = held_pack("pack", &[(1.0, 200), (2.0, 200)], "cut");
    let cut = cut_at(400, &[(1.0, 0), (3.0, 200)]);
    let (passes, report) = judge(&prediction(3, vec![pack]), &[cut]);
    assert!(!passes, "{report}");
    assert!(report.contains("  3:200-399: wrong volume\n"), "{report}");
    assert!(
        report.contains("  parts no piece opened on: 2:200-399\n"),
        "{report}"
    );
}

#[test]
fn no_cut_at_all_fails_the_run() {
    let (passes, report) = judged(&[whole(1.0), whole(2.0)]);
    assert!(!passes, "{report}");
    assert!(report.contains("0 of 2 packs cut"), "{report}");
    assert!(report.ends_with("held out: FAIL\n"), "{report}");
}

#[test]
fn right_cuts_and_whole_packs_pass() {
    let right = cut_at(400, &[(1.0, 0), (2.0, 200)]);
    for cuts in [[right.clone(), whole(2.0)], [whole(2.0), right]] {
        let (passes, report) = judged(&cuts);
        assert!(passes, "a pack kept whole fails nothing: {report}");
        assert!(
            report.contains("whole, predicted cut: no stretch of 2 at the bar"),
            "the outcome beside the predicted one: {report}"
        );
        assert!(report.contains("cut, predicted cut\n"), "{report}");
        assert!(report.ends_with("held out: PASS\n"), "{report}");
    }
}
