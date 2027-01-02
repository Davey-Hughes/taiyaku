use super::*;
use taiyaku_read::test_support::{TempDir, cbz_pages, strip_fixture_cbz, strip_fixture_folder};

/// A bare flag is on when it is there and off when it is not, and that is
/// the whole of it — but it is the whole of it at every call site, so the
/// comparison being right once is the comparison being right everywhere.
#[test]
fn a_bare_flag_is_on_only_when_it_was_given() {
    let args = |all: &[&str]| all.iter().map(|s| (*s).to_string()).collect::<Vec<_>>();

    assert!(flag_present(&args(&["a.cbz", "--stats"]), "--stats"));
    assert!(!flag_present(&args(&["a.cbz", "--stats"]), "--ltr"));
    assert!(!flag_present(&args(&["a.cbz"]), "--stats"));
    assert!(!flag_present(&[], "--stats"));
    assert!(
        !flag_present(&args(&["--stats-please"]), "--stats"),
        "a longer flag that starts the same is a different flag"
    );
}

/// Right to left unless asked otherwise. Everything the corpus holds reads
/// that way, so the flag is the exception and the default is not a guess.
#[test]
fn the_reading_direction_is_right_to_left_unless_the_flag_says_otherwise() {
    let args = |all: &[&str]| all.iter().map(|s| (*s).to_string()).collect::<Vec<_>>();

    assert_eq!(
        reading_direction(&args(&["a.cbz", "b.cbz"])),
        Direction::RightToLeft
    );
    assert_eq!(
        reading_direction(&args(&["a.cbz", "--ltr", "b.cbz"])),
        Direction::LeftToRight
    );
    assert_eq!(reading_direction(&[]), Direction::RightToLeft);
}

/// Both directions of every distinct pair, and no self-pairs.
///
/// A star is directional: `i -> j` composes `i -> hub` with `hub -> j`,
/// and `j -> i` uses the other two legs, so they are different
/// measurements. The count is also what the header prints as the price of
/// all-pairs, so it has to be the count of what the table actually holds.
#[test]
fn the_star_measures_both_directions_of_every_pair_and_no_self_pair() {
    assert_eq!(
        ordered_pairs(3),
        vec![(0, 1), (0, 2), (1, 0), (1, 2), (2, 0), (2, 1)]
    );
    assert_eq!(ordered_pairs(3).len(), 3 * (3 - 1), "n(n-1), as printed");
    assert_eq!(ordered_pairs(1), vec![], "one spoke has nothing to pair");
    assert_eq!(ordered_pairs(0), vec![]);
}

fn run_between(a: (u32, u32), b: (u32, u32)) -> Run {
    Run::paired(
        taiyaku_core::PageRange::new(a.0, a.1),
        taiyaku_core::PageRange::new(b.0, b.1),
    )
}

/// The four ways a direct solve and a composed one can differ, all four in
/// one comparison so that none of them can borrow another's count.
///
/// Pages 0 and 1 pair the same way in both. Page 2 the direct solve pairs
/// and composition loses. Page 3 composition pairs and the direct solve
/// misses. Page 4 both pair, to different counterparts. So: four pages
/// paired directly, one loss, one inverse, one disagreement — four
/// different numbers, which is what stops any of them being read off
/// another.
#[test]
fn a_divergence_counts_loss_inverse_and_disagreement_apart() {
    let direct = vec![
        run_between((0, 2), (0, 2)),
        Run::gap(taiyaku_core::PageRange::new(3, 3)),
        run_between((4, 4), (4, 4)),
    ];
    let composed = vec![
        run_between((0, 1), (0, 1)),
        Run::gap(taiyaku_core::PageRange::new(2, 2)),
        run_between((3, 4), (9, 10)),
    ];

    let found = Divergence::between(&direct, &composed, 5);

    assert_eq!(
        found,
        Divergence {
            direct_paired: 4,
            loss: 1,
            inverse: 1,
            disagree: 1,
        }
    );

    // Totals across the star are the four sums, each on its own.
    assert_eq!(
        found.plus(Divergence {
            direct_paired: 10,
            loss: 2,
            inverse: 3,
            disagree: 4,
        }),
        Divergence {
            direct_paired: 14,
            loss: 3,
            inverse: 4,
            disagree: 5,
        }
    );
    assert_eq!(found.plus(Divergence::default()), found);
}

/// The verdict column is where composition and `trust`'s worse-leg rule
/// are put side by side, and the disagreement is the measurement the
/// command exists to take — so agreement prints one word and disagreement
/// prints both, in that order.
#[test]
fn the_verdict_column_names_both_rules_only_when_they_disagree() {
    let report = |composed, worse_leg| PairReport {
        pages: 200,
        divergence: Divergence::default(),
        composed,
        worse_leg,
    };

    let agreed = report(Verdict::Sound, Verdict::Sound);
    assert!(!agreed.verdict_split());
    assert_eq!(agreed.verdict_column(), stats::verdict_word(Verdict::Sound));

    let split = report(Verdict::Sound, Verdict::Fragmented);
    assert!(split.verdict_split());
    assert_eq!(
        split.verdict_column(),
        format!(
            "{} != {}",
            stats::verdict_word(Verdict::Sound),
            stats::verdict_word(Verdict::Fragmented)
        ),
        "composed first, worse leg second"
    );
}

/// A composed route is judged by its weaker leg and a stored one answers
/// for itself, and asking the wrong one of the two is silent in both
/// directions: `quality_of` on a composed pair finds no edge and says the
/// document does not say, about a pairing the document says plenty about.
///
/// `en-alt` and `en-mono` are the two spokes of this fixture's star, so
/// nothing joins them directly and the difference between the two rules is
/// the difference between an answer and no answer at all.
#[test]
fn a_composed_route_is_judged_by_its_weaker_leg_and_a_stored_one_by_itself() {
    let doc = three_editions_one_hand_corrected();

    let composed = route_verdict(&doc, &Via::Hub("raw".into()), "en-alt", "en-mono");
    assert_eq!(
        composed,
        doc.trust("en-alt", "en-mono"),
        "a composed pair is only as good as its worse leg"
    );
    assert!(
        composed.is_some(),
        "the fixture must actually compose, or nothing above can fail"
    );
    assert_eq!(
        doc.quality_of("en-alt", "en-mono"),
        None,
        "and asking for a stored edge between two spokes finds none, \
             which is what makes the arm above load-bearing"
    );

    let stored = route_verdict(&doc, &Via::Direct, "raw", "en-alt");
    assert_eq!(
        stored,
        doc.quality_of("raw", "en-alt").map(|q| q.verdict),
        "a stored edge answers for itself"
    );
    assert!(stored.is_some(), "and this fixture stores one");
    assert_eq!(
        route_verdict(&doc, &Via::Inverted, "en-alt", "raw"),
        doc.quality_of("en-alt", "raw").map(|q| q.verdict),
        "so does the same edge read backwards"
    );
}

/// How the route was reached, which is the difference between a number a
/// solver checked and one nothing ever did.
#[test]
fn the_route_note_says_only_what_a_direct_edge_would_not() {
    assert_eq!(route_note(&Via::Direct, "raw", "fan"), "");
    assert_eq!(route_note(&Via::Identity, "raw", "fan"), "");
    assert_eq!(
        route_note(&Via::Inverted, "raw", "fan"),
        ", from the stored fan -> raw edge",
        "inverted names the edge as it is stored, not as it was asked for"
    );
    assert_eq!(
        route_note(&Via::Hub("raw".into()), "fan", "colour"),
        ", composed through raw"
    );
}

/// Both ends of a slot-indexed pairing move when it is put back onto
/// pages, and each moves by a different amount.
///
/// A slots: page 0, then page 1 as two halves, then page 2 — so slot 3 is
/// page 2. B slots: page 0 as two halves, then pages 1 and 2 — so slot 3
/// is page 2 there too, but slot 1 is page 0 rather than page 1. Mapping
/// only one end, or neither, still produces a score for every page and
/// puts it against the wrong picture.
#[test]
fn slot_scores_are_put_back_onto_the_pages_at_both_ends() {
    let a_slots = vec![
        Slot {
            page: 0,
            half: None,
        },
        Slot {
            page: 1,
            half: Some(Half::Right),
        },
        Slot {
            page: 1,
            half: Some(Half::Left),
        },
        Slot {
            page: 2,
            half: None,
        },
    ];
    let b_slots = vec![
        Slot {
            page: 0,
            half: Some(Half::Right),
        },
        Slot {
            page: 0,
            half: Some(Half::Left),
        },
        Slot {
            page: 1,
            half: None,
        },
        Slot {
            page: 2,
            half: None,
        },
    ];
    let score = |page, counterpart| taiyaku_core::PageConfidence {
        page,
        counterpart,
        similarity: 0.9,
        margin: 0.3,
    };

    let on = on_pages(
        vec![score(3, Some(1)), score(0, None), score(9, Some(0))],
        &a_slots,
        &b_slots,
    );

    assert_eq!(
        on.iter()
            .map(|s| (s.page, s.counterpart))
            .collect::<Vec<_>>(),
        vec![(2, Some(0)), (0, None)],
        "slot 3 is page 2 in A and slot 1 is page 0 in B; slot 9 is neither"
    );
    assert_eq!(on[0].margin, 0.3, "the score itself is carried through");
}

/// The count printed as "to review", which is a count of pairings rather
/// than of pages: an unpaired page had no second-best to be close to.
#[test]
fn only_a_pairing_with_a_narrow_margin_is_ambiguous() {
    let score = |counterpart, margin| taiyaku_core::PageConfidence {
        page: 0,
        counterpart,
        similarity: 0.9,
        margin,
    };

    // Two below the threshold rather than one: with a single narrow
    // pairing, "below 0.05" and "exactly 0.05" both count one thing, and
    // the test cannot tell a threshold from an equality.
    assert_eq!(
        ambiguous_pairings(&[
            score(Some(1), 0.01),
            score(Some(2), 0.02),
            score(Some(3), 0.9),
            score(None, 0.0),
            score(Some(4), AMBIGUOUS_MARGIN),
        ]),
        2,
        "two narrow pairings; a wide one, a gap and one exactly at the \
             threshold are not ambiguous"
    );
    assert_eq!(ambiguous_pairings(&[]), 0);
}

/// The counts under the alignment table. They partition the slots, so a
/// fixture holding all three kinds is the only one that can tell them
/// apart — count each kind as "everything that is not this kind" and the
/// three numbers still sum to the right total.
#[test]
fn the_pairing_tally_splits_the_slots_three_ways() {
    let kinds = [
        Pairing::Whole,
        Pairing::Half,
        Pairing::Whole,
        Pairing::Gap,
        Pairing::Whole,
    ];

    assert_eq!(tally(&kinds), (3, 1, 1));
    assert_eq!(
        tally(&kinds).0 + tally(&kinds).1 + tally(&kinds).2,
        kinds.len(),
        "every slot is counted exactly once"
    );
    assert_eq!(tally(&[]), (0, 0, 0));
}

/// A joined spread becomes two slots in reading order, and a page that is
/// not one keeps its own hash. The flags say which happened, because the
/// slot table is built from them.
#[test]
fn a_joined_spread_becomes_two_slot_hashes_in_reading_order() {
    let hash = |n: u64| taiyaku_core::PageHash([n, 0, 0, 0]);
    // Two portraits around one page twice as wide, which is what makes the
    // middle one read as a spread against the edition it sits in.
    let described = vec![
        cache::CachedPage {
            width: 100,
            height: 150,
            hash: hash(1),
            halves: None,
            entries: 1,
        },
        cache::CachedPage {
            width: 200,
            height: 150,
            hash: hash(2),
            halves: Some((hash(20), hash(21))),
            entries: 1,
        },
        cache::CachedPage {
            width: 100,
            height: 150,
            hash: hash(3),
            halves: None,
            entries: 1,
        },
    ];

    let (hashes, wide) = slot_hashes(&described, Direction::RightToLeft);
    assert_eq!(
        hashes,
        vec![hash(1), hash(21), hash(20), hash(3)],
        "manga reads the right half first"
    );
    assert_eq!(wide, vec![false, true, false]);

    let (hashes, _) = slot_hashes(&described, Direction::LeftToRight);
    assert_eq!(
        hashes,
        vec![hash(1), hash(20), hash(21), hash(3)],
        "and a western comic reads the left half first"
    );

    // A page wide enough to read as a spread but with no halves cached —
    // an entry written before halves were stored — keeps its whole hash
    // rather than contributing nothing.
    let mut without = described.clone();
    without[1].halves = None;
    let (hashes, wide) = slot_hashes(&without, Direction::RightToLeft);
    assert_eq!(hashes, vec![hash(1), hash(2), hash(3)]);
    assert_eq!(wide, vec![false, false, false]);
}

/// Spreads counted from the slot table, where each one appears twice.
#[test]
fn a_spread_is_two_slots_and_is_counted_once() {
    let whole = |page| Slot { page, half: None };
    let half = |page, side| Slot {
        page,
        half: Some(side),
    };

    assert_eq!(
        spreads_in(&[
            whole(0),
            half(1, Half::Right),
            half(1, Half::Left),
            whole(2),
            half(3, Half::Right),
            half(3, Half::Left),
        ]),
        2
    );
    assert_eq!(spreads_in(&[whole(0), whole(1)]), 0);
    assert_eq!(spreads_in(&[]), 0);
}

/// A pairing involves a spread if *either* side is a half. Which side is
/// halved depends on which way round the pair was given — originals split
/// spreads and English releases join them, and the colour editions join
/// them too — so a rule naming one side would count the same pairing
/// differently in each direction.
#[test]
fn a_pairing_involves_a_spread_whichever_side_is_the_half() {
    let whole = Slot {
        page: 4,
        half: None,
    };
    let half = Slot {
        page: 7,
        half: Some(Half::Left),
    };

    assert_eq!(pairing_of(whole, Some(whole)), Pairing::Whole);
    assert_eq!(pairing_of(half, Some(whole)), Pairing::Half);
    assert_eq!(pairing_of(whole, Some(half)), Pairing::Half);
    assert_eq!(pairing_of(half, Some(half)), Pairing::Half);
    assert_eq!(pairing_of(whole, None), Pairing::Gap);
    assert_eq!(pairing_of(half, None), Pairing::Gap);
}

/// `--write` merges, so it reads first — and a read that fails for any
/// reason other than the file not being there has to stop the write.
/// Treating every read error as "nothing to merge" would silently discard
/// a document that may hold four other editions.
#[test]
fn a_sidecar_that_cannot_be_read_stops_the_write_rather_than_being_absent() {
    let root = TempDir::new("existing-sidecar");

    assert!(
        existing_sidecar(&root.join("nothing-here.json").to_string_lossy())
            .expect("an absent file is a new document")
            .is_none()
    );

    // A directory is readable metadata and unreadable content: the error
    // is not `NotFound`, so it must be reported rather than overwritten.
    let error = existing_sidecar(&root.to_string_lossy())
        .expect_err("a path that is not a file is not an absent file");

    let _ = std::fs::remove_dir_all(&root);
    assert!(
        error.contains(&root.to_string_lossy().to_string()),
        "the refusal must name the path: {error}"
    );
}

/// The same rule for a document this build cannot fully read.
///
/// `--write` merges into whatever is already at `--out`, so a document from a
/// newer taiyaku would be parsed with every unknown field dropped, merged, and
/// written back stamped version 1 — over the reader's only copy, which is the
/// exact loss `existing_sidecar` exists to prevent for an unreadable file.
/// `Sidecar::from_json` refuses such a document for every command at once, and
/// this pins that `align --write` is one of them.
#[test]
fn a_sidecar_from_a_newer_taiyaku_stops_the_write_rather_than_being_downgraded() {
    let root = TempDir::new("existing-sidecar-newer");
    let path = root.join("taiyaku.json");
    std::fs::write(
        &path,
        format!(
            r#"{{"taiyaku": {}, "work": {{"title": "T", "reading": "rtl"}},
                "editions": {{"a": {{"label": "A", "members": [
                  {{"path": "a.cbz", "sha256": "00", "pages": 2}}]}}}},
                "hub": "a", "alignments": []}}"#,
            taiyaku_core::VERSION + 1
        ),
    )
    .unwrap();

    let error = existing_sidecar(&path.to_string_lossy())
        .expect_err("a document this build cannot read is not a document to merge into");
    let _ = std::fs::remove_dir_all(&root);
    assert!(
        error.contains(&format!("version {}", taiyaku_core::VERSION + 1)),
        "the refusal must name the version it was handed: {error}"
    );
}

/// How many members came from cache, which is the difference between a
/// cold run and a warm one and is reported to say which just happened.
///
/// Counted rather than inferred: a count that never rises reads as an
/// honest cold run every time, and the only thing wrong is that the
/// saving the cache exists for is invisible.
#[test]
fn a_warm_edition_reports_every_member_as_a_cache_hit() {
    let root = TempDir::new("cached-edition");
    // The two members hold different pages. Identical ones would share a
    // digest, and the second would be answered from the entry the first
    // just wrote — one hit on a cold run, which is correct behaviour and
    // not what this is measuring.
    let members: Vec<PathBuf> = ["c1", "c2"]
        .iter()
        .enumerate()
        .map(|(chapter, name)| {
            let dir = root.join(name);
            std::fs::create_dir_all(&dir).unwrap();
            for page in 0..2u32 {
                let chapter = u32::try_from(chapter)
                    .expect("chapter is 0 or 1, from enumerate() over the fixed 2-element array [\"c1\", \"c2\"] above");
                let seed = page * 53 + chapter * 11;
                let image = image::GrayImage::from_fn(24, 32, |x, y| {
                    image::Luma([((x * 7 + y * 31 + seed) % 200) as u8])
                });
                image.save(dir.join(format!("{page:03}.png"))).unwrap();
            }
            dir
        })
        .collect();
    let cache_root = root.join("cache");

    let cold = cached_edition(
        &cache_root,
        &members,
        Direction::RightToLeft,
        Variant::Today,
    );
    let warm = cached_edition(
        &cache_root,
        &members,
        Direction::RightToLeft,
        Variant::Today,
    );

    let _ = std::fs::remove_dir_all(&root);
    let cold = cold.expect("decodes");
    let warm = warm.expect("reads the cache");
    assert_eq!(cold.hits, 0, "nothing is cached on the first run");
    assert_eq!(warm.hits, members.len(), "both members on the second");
    assert_eq!(cold.hashes.len(), 4, "two members of two pages each");
    assert_eq!(cold.hashes, warm.hashes);
}

/// The summary under a report: a line per run, then the figures.
///
/// Both are returned rather than printed because they go to different
/// streams and a survey script reads one without the other — and because
/// neither the paired total nor the runs-per-hundred rate is checkable at
/// all while they only ever reach a terminal.
#[test]
fn a_report_summary_counts_paired_pages_and_the_run_rate() {
    let runs = vec![
        run_between((0, 9), (0, 9)),
        Run::gap(taiyaku_core::PageRange::new(10, 14)),
        run_between((15, 19), (10, 14)),
    ];

    let (table, figures) = report_summary(&runs, 20);

    assert_eq!(table.lines().count(), 3, "one line per run, gaps included");
    assert!(
        table.contains("offset +0") && table.contains("offset -5"),
        "each paired run reports the offset it sits at: {table}"
    );
    assert!(table.contains("gap"), "and a gap says so: {table}");
    assert!(
        figures.starts_with("3 runs | 15/20 pages paired (75.0%) | 15.0 runs per 100 pages"),
        "three runs over twenty pages, fifteen of them paired: {figures}"
    );

    // A hundred pages makes the rate and the run count different numbers,
    // so neither can stand in for the other.
    let (_, figures) = report_summary(&runs, 100);
    assert!(
        figures.contains("3.0 runs per 100 pages"),
        "the rate is per hundred pages, not per alignment: {figures}"
    );

    let (table, figures) = report_summary(&[], 0);
    assert_eq!(table, "", "no runs, no table");
    assert!(
        figures.starts_with("0 runs | 0/0 pages paired (0.0%)"),
        "an empty alignment divides by the floor rather than by zero: {figures}"
    );
}

/// A shell glob is not in reading order, and a sidecar that recorded it
/// verbatim while the solver worked in natural order would have a member list
/// that disagrees with the page sequence its own runs addressed. A reader
/// that concatenates `members` to rebuild the sequence would show the wrong
/// page for every lookup.
///
/// `*.cbz` yields `c10.5, c10, c1, c2, …` where reading order is
/// `c1, c2, … c10, c10.5`. Ordering here rather than in each consumer is what
/// makes them agree — `slug` and `label` name an edition after its first
/// member, and would otherwise name it after the glob's first.
#[test]
fn both_editions_come_back_in_natural_order() {
    let args: Vec<String> = [
        "v02",
        "v01",
        "--",
        "c10.5.cbz",
        "c10.cbz",
        "c1.cbz",
        "c2.cbz",
    ]
    .iter()
    .map(ToString::to_string)
    .collect();

    let (a, b) = split_editions(&args).unwrap();

    assert_eq!(a, ["v01", "v02"].map(PathBuf::from));
    assert_eq!(
        b,
        ["c1.cbz", "c2.cbz", "c10.cbz", "c10.5.cbz"].map(PathBuf::from)
    );
}

/// `docs/sidecar.md` says a member's `path` is relative to the sidecar, and
/// `LocalLibrary` resolves it that way. A path recorded as typed on the
/// command line is relative to the working directory instead — so a sidecar
/// written from one directory and stored in another would name members that
/// were not there, and every page would 404.
#[test]
fn a_member_path_is_recorded_relative_to_the_sidecar() {
    let root = TempDir::new("relative");
    let library = root.join("library");
    let beside = root.join("sidecars");
    std::fs::create_dir_all(&library).unwrap();
    std::fs::create_dir_all(&beside).unwrap();
    let member = library.join("v01.cbz");
    std::fs::write(&member, b"placeholder").unwrap();

    let recorded = relative_to(&member, &beside).unwrap();

    let resolved = beside.join(&recorded);
    let ok = resolved.canonicalize().ok() == member.canonicalize().ok();
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(recorded, PathBuf::from("../library/v01.cbz"));
    assert!(ok, "{} should resolve to the member", recorded.display());
}

/// The sibling case above is not the common one. The normal layout is a
/// sidecar sitting beside or inside the corpus it describes — `taiyaku.json`
/// at the root, members underneath it — which the sibling test does not
/// exercise at all. A regression that broke only this case would pass the
/// existing suite.
#[test]
fn a_member_inside_the_base_directory_is_recorded_relative_to_it() {
    let root = TempDir::new("relative-nested");
    let raw_mono = root.join("raw-mono");
    std::fs::create_dir_all(&raw_mono).unwrap();
    let member = raw_mono.join("v01.cbz");
    std::fs::write(&member, b"placeholder").unwrap();
    // Sidecar at <root>/taiyaku.json, so its directory is <root> itself.
    let beside = root.to_path_buf();

    let recorded = relative_to(&member, &beside).unwrap();

    let resolved = beside.join(&recorded);
    let ok = resolved.canonicalize().ok() == member.canonicalize().ok();
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(recorded, PathBuf::from("raw-mono/v01.cbz"));
    assert!(ok, "{} should resolve to the member", recorded.display());
}

/// A `let-else` pattern's bindings are not in scope inside its `else`
/// block, so `let (Ok(target), Ok(base)) = (...) else { return
/// target... }` would return the *parameter*, not a canonicalised path. In
/// this call chain that parameter is exactly the working-directory-relative
/// path this function exists to stop writing into the sidecar — the
/// fallback would reintroduce the bug it exists to prevent.
///
/// Constructed with a base that cannot be resolved (a sidecar directory that
/// does not exist) and a relative target, the shape a caller's argument
/// actually has: the result must be an absolute path, not `target` unchanged.
///
/// Pinned against `current_dir().join(target)` rather than only asserting
/// `is_absolute()`: the weaker assertion passes for any absolute path at
/// all, including one built from `base`, so it would not have noticed the
/// two being swapped. What has to hold is that the recorded path still
/// names the *member*.
#[test]
fn relative_to_returns_an_absolute_path_when_the_base_cannot_be_resolved() {
    let target = Path::new("relative/thing.cbz");
    let scratch = TempDir::new("relative-missing-base");
    let missing_base = scratch.join("missing");

    let recorded = relative_to(target, &missing_base).unwrap();

    assert!(
        recorded.is_absolute(),
        "expected an absolute path when the base cannot be resolved, got {}",
        recorded.display()
    );
    assert_eq!(
        recorded,
        std::env::current_dir().unwrap().join(target),
        "must be the member made absolute, not the base and not the raw argument"
    );
    assert!(
        recorded.ends_with("relative/thing.cbz"),
        "must still name the member: {}",
        recorded.display()
    );
}

/// `Path::new("taiyaku.json").parent()` returns `Some("")`, not `None`,
/// for a bare filename — the guard at the `--write` call site exists
/// because computing member paths against an empty base would be
/// silently wrong.
#[test]
fn sidecar_dir_falls_back_to_the_current_directory_for_a_bare_filename() {
    assert_eq!(sidecar_dir(Path::new("taiyaku.json")), Path::new("."));
}

#[test]
fn sidecar_dir_is_the_parent_of_a_pathed_filename() {
    assert_eq!(sidecar_dir(Path::new("out/taiyaku.json")), Path::new("out"));
}

/// A star with a hand-corrected run in it: what `align --write` rewrites
/// wholesale in order to add or replace one spoke.
fn three_editions_one_hand_corrected() -> Sidecar {
    let text = r#"{
          "taiyaku": 1,
          "work": { "title": "Reversed Order Co.", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "raw",
              "members": [{ "path": "r.cbz", "sha256": "r0", "pages": 8 }],
              "spreads": []
            },
            "en-alt": {
              "label": "en-alt",
              "members": [{ "path": "f.cbz", "sha256": "f0", "pages": 8 }],
              "spreads": []
            },
            "en-mono": {
              "label": "en-mono",
              "members": [{ "path": "m.cbz", "sha256": "m0", "pages": 8 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": [
            { "from": "raw", "to": "en-alt", "by": "solver",
              "runs": [{"a":"0-3","b":"0-3"},{"a":"4-7","b":"4-7","by":"hand"}] },
            { "from": "raw", "to": "en-mono", "by": "solver",
              "runs": [{"a":"0-7","b":"0-7"}] }
          ]
        }"#;
    Sidecar::from_json(text).expect("fixture parses")
}

/// O26: `align --write` must not be able to leave a short sidecar behind.
///
/// `atomic.rs` owns the property for everything that writes beside a
/// sidecar: the destination is *replaced* by a rename, never opened for
/// truncation. A crash cannot be staged in a test, so this pins the
/// mechanism that rules it out — the same shape
/// `credits::tests::writing_a_credits_list_replaces_the_sidecar_rather_than_truncating_it`
/// sets for the command next door.
///
/// Observed by **inode identity** rather than by taking write permission
/// off the existing file. `atomic.rs`'s own test records why: on a
/// filesystem that ignores the read-only bit, or under root, the
/// permission-denied write that approach distinguishes "replaced" from
/// "truncated" by simply succeeds, and the skip line it prints is captured
/// by libtest — a green that measured nothing. A rename gives the path a
/// different inode; an in-place write keeps the same one, whoever is
/// running and whatever the filesystem enforces.
///
/// The fixture is a **three-edition star carrying a hand correction**,
/// because that is what is actually at stake here and it is more than
/// `credits` risks: `align --write` rewrites the whole document to add or
/// replace *one* spoke, so a half-written file takes the other editions,
/// the edges joining them, and every run a reader corrected through the
/// reading UI with it.
#[test]
fn writing_an_alignment_replaces_the_sidecar_rather_than_truncating_it() {
    let dir = TempDir::new("align-write");
    let path = dir.join("taiyaku.json");
    let out = path.to_str().expect("utf-8 temp path").to_string();

    let doc = three_editions_one_hand_corrected();
    std::fs::write(&path, doc.to_json()).expect("the fixture is written");

    #[cfg(unix)]
    let before = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(&path).expect("stat").ino()
    };

    let wrote = write_sidecar(&out, &doc);

    let read_back = std::fs::read_to_string(&path).expect("the destination is readable");

    #[cfg(unix)]
    let after = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(&path).expect("stat").ino()
    };

    // Nothing may be left lying beside the sidecar. A failed write and a
    // failed rename each clean up after themselves rather than leaving one
    // file per attempt in the reader's own library directory.
    let strays: Vec<String> = std::fs::read_dir(&dir)
        .expect("the temp dir is readable")
        .filter_map(Result::ok)
        .map(|entry| entry.file_name().to_string_lossy().to_string())
        .filter(|name| name.contains(".tmp"))
        .collect();

    let _ = std::fs::remove_dir_all(&dir);

    wrote.expect("the write succeeds");
    #[cfg(unix)]
    assert_ne!(
        before, after,
        "a rename replaces the destination with a different inode; an \
             in-place truncating write would have kept the same one"
    );
    assert!(strays.is_empty(), "temp files left behind: {strays:?}");

    // Whole, not half: everything the write never touched came through.
    let written = Sidecar::from_json(&read_back).expect("the destination holds a whole document");
    assert_eq!(
        written.editions.len(),
        3,
        "every edition must survive the rewrite"
    );
    assert_eq!(
        written.alignments.len(),
        2,
        "every edge must survive the rewrite"
    );
    assert!(
        written
            .alignments
            .iter()
            .flat_map(|edge| &edge.runs)
            .any(|run| run.by == Some(Source::Hand)),
        "the hand-corrected run must survive the rewrite"
    );
}

/// An edition key reaches two URLs —
/// `/api/works/{work}/{edition}/pages/{n}` and the OPDS stream route —
/// verbatim. Were a caller's string handed to `slug` unexamined,
/// `taiyaku align --name-a "raw color"` would write a key containing a
/// space, breaking both `href`s it went into. Pinned to the exact wording:
/// the key, the offending character, its position, and a suggestion.
#[test]
fn validate_key_names_the_character_position_and_a_suggestion() {
    let err = validate_key("raw color").unwrap_err();
    assert_eq!(
        err,
        "edition key `raw color` is not URL-safe (space at position 3); try `raw-color`"
    );
}

/// A `/` is worse than a space: it inserts a path segment the registered
/// route cannot parse back at all, rather than merely mangling one.
#[test]
fn validate_key_names_a_non_space_offender_in_backticks() {
    let err = validate_key("raw/mono").unwrap_err();
    assert_eq!(
        err,
        "edition key `raw/mono` is not URL-safe (`/` at position 3); try `raw-mono`"
    );
}

/// The alphabet the auto-derived slug already produces — ASCII
/// alphanumerics and `-` — has to be accepted, or a caller cannot ever
/// pass `--name-a`/`--name-b` at all.
#[test]
fn validate_key_accepts_ascii_alphanumerics_and_hyphens() {
    assert!(validate_key("raw-mono-2").is_ok());
}

/// The one bad key the character scan cannot see, because it scans no
/// characters and so finds nothing to object to. An empty key is not a
/// usable path segment, which is the property this whole function is
/// about, so it has to be refused by its own branch rather than falling
/// through the loop as safe.
#[test]
fn validate_key_refuses_an_empty_key() {
    let err = validate_key("").unwrap_err();
    assert!(
        err.contains("empty"),
        "must say what is wrong with it: {err}"
    );
    assert!(
        !err.contains("position"),
        "there is no offending position to name: {err}"
    );
}

/// The end-to-end path: `align` itself refuses the bad key, and does so
/// before either edition is read — these member paths do not exist on
/// disk, and a version of this check that ran after fingerprinting would
/// fail on a file-not-found instead of ever reaching the validation.
#[test]
fn align_refuses_a_name_a_key_that_is_not_url_safe_before_touching_any_archive() {
    let args: Vec<String> = [
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--name-a",
        "raw color",
    ]
    .iter()
    .map(ToString::to_string)
    .collect();

    let err = align(&args).unwrap_err();

    assert_eq!(
        err,
        "edition key `raw color` is not URL-safe (space at position 3); try `raw-color`"
    );
}

/// The same check on the other flag, so a bad `--name-b` cannot slip
/// through because only `--name-a` was checked.
#[test]
fn align_refuses_a_name_b_key_that_is_not_url_safe_before_touching_any_archive() {
    let args: Vec<String> = [
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--name-b",
        "en/alt",
    ]
    .iter()
    .map(ToString::to_string)
    .collect();

    let err = align(&args).unwrap_err();

    assert_eq!(
        err,
        "edition key `en/alt` is not URL-safe (`/` at position 2); try `en-alt`"
    );
}

fn argv(args: &[&str]) -> Vec<String> {
    args.iter().map(ToString::to_string).collect()
}

/// Splitting joined spreads is what the corpus README says to do
/// "essentially always", so it is the default. The observable consequence at
/// this level: `--write` alone does not trip O19's refusal, because the run
/// it names detects spreads.
#[test]
fn writing_a_sidecar_no_longer_needs_a_flag_to_enable_it() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--write",
        "taiyaku.json",
    ]);

    let err = align(&args).unwrap_err();

    assert!(
        !err.contains("needs"),
        "should have got past argument handling, but refused: {err}"
    );
}

/// O19's rule keys off the flag that asks for the page-level path. The reason
/// is that this path cannot describe an edition's spreads, so it cannot write
/// a sidecar.
#[test]
fn align_refuses_write_with_no_split_spreads() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--no-split-spreads",
        "--write",
        "taiyaku.json",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--write cannot be used with --no-split-spreads: a sidecar records \
             which pages are joined spreads, and that path does not detect them"
    );
}

/// The retired flag explains itself rather than being accepted as a no-op
/// or reported as a typo. Accepting it would break the rule of O19 and O20 —
/// a flag that cannot change what a run does is refused — and
/// `reject_unknown_flags` alone would call it a misspelling.
#[test]
fn the_retired_split_spreads_flag_says_what_replaced_it() {
    let args = argv(&["a.cbz", "--", "b.cbz", "--split-spreads"]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--split-spreads is retired: splitting joined spreads is now what \
             align does by default, so the flag had nothing left to turn on; \
             pass --no-split-spreads for the page-level diagnostic"
    );
}

/// O20's rule for the page-level path, as it applies to `--ltr`.
#[test]
fn align_refuses_ltr_with_no_split_spreads() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--no-split-spreads",
        "--ltr",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--ltr cannot be used with --no-split-spreads: that path pairs pages \
             rather than slots, and a page pairing has no direction to read"
    );
}

/// The plain diagnostic is reachable, and takes `--stats`.
#[test]
fn the_page_level_diagnostic_is_still_reachable() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--no-split-spreads",
        "--stats",
    ]);

    let err = align(&args).unwrap_err();

    assert!(
        !err.contains("cannot be used") && !err.contains("no flag"),
        "the diagnostic path was refused: {err}"
    );
}

/// O21. O15, O19 and O20 all key off a flag's *name*, so none of them can
/// see a name that was typed wrong — and a misspelling reproduces exactly
/// the failure O19 exists to stop: `--writ` is not `--write`, so the run
/// reports a plausible alignment and writes nothing, at exit 0.
#[test]
fn a_misspelled_flag_is_refused_rather_than_ignored() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--writ",
        "taiyaku.json",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "align has no flag `--writ`; its flags are --cache, --direct, --ltr, \
             --name-a, --name-b, --no-split-spreads, --stats, --title, --write"
    );
}

/// The near-miss that motivates naming the alphabet in the message: this
/// one differs from a real flag by a single character and produces a
/// plausible-looking answer rather than an obvious failure.
#[test]
fn a_flag_missing_one_letter_is_refused() {
    let args = argv(&["a.cbz", "--", "b.cbz", "--split-spread"]);

    assert!(
        align(&args)
            .unwrap_err()
            .starts_with("align has no flag `--split-spread`;"),
        "expected an unknown-flag refusal naming the typo"
    );
}

/// Each command validates against its own set rather than a global one,
/// so a flag that is real elsewhere is still refused here.
#[test]
fn a_flag_belonging_to_another_command_is_refused() {
    let args = argv(&["some-root", "--split-spreads"]);

    assert_eq!(
        inventory::command(&args).unwrap_err(),
        "inventory has no flag `--split-spreads`; its flags are --min-pages, --pattern"
    );
}

/// O22, O20's rule in the command O20 did not touch. In `verify`,
/// `cached_edition` is reached only from the `--sidecar` arm — without one
/// `verify` solves the pair directly and the cache is never consulted.
#[test]
fn verify_refuses_a_cache_it_would_never_read() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--cache",
        "somewhere",
    ]);

    assert_eq!(
        verify(&args).unwrap_err(),
        "--cache needs --sidecar: without one verify solves the pair \
             directly and reads nothing through the cache"
    );
}

/// The same arm carries `direction`, so `--ltr` is dead in `verify` for
/// the same reason it is dead on `align`'s plain path — and with a sidecar
/// it is the document's own reading order that indexes the runs anyway.
#[test]
fn verify_refuses_ltr_without_a_sidecar_to_apply_it_to() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--ltr",
    ]);

    assert_eq!(
        verify(&args).unwrap_err(),
        "--ltr needs --sidecar: without one verify pairs pages rather than \
             slots, and a page pairing has no direction to read"
    );
}

/// The over-refusal guard: with a sidecar named, both get past argument
/// handling and fail on the archives instead.
#[test]
fn verify_allows_cache_and_ltr_when_a_sidecar_is_named() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--sidecar",
        "taiyaku.json",
        "--cache",
        "somewhere",
        "--ltr",
    ]);

    let err = verify(&args).unwrap_err();

    assert!(
        !err.contains("needs"),
        "should have got past argument handling, but refused: {err}"
    );
}

/// Two commands take no flags at all, where "its flags are " would trail
/// off into nothing.
#[test]
fn a_command_with_no_flags_says_so_rather_than_listing_an_empty_set() {
    let args = argv(&["taiyaku.json", "raw", "en", "--stats"]);

    assert_eq!(
        lookup(&args).unwrap_err(),
        "lookup takes no flags, and `--stats` was given as one"
    );
}

/// `--` is the edition separator, not a flag, and must survive a scan that
/// refuses everything beginning with `--`.
#[test]
fn the_edition_separator_is_not_treated_as_an_unknown_flag() {
    let args = argv(&["does-not-exist-a.cbz", "--", "does-not-exist-b.cbz"]);

    let err = align(&args).unwrap_err();

    assert!(
        !err.contains("no flag"),
        "the separator was refused as a flag: {err}"
    );
}

/// A flag typed on the a-side lands in the member list, and would be reported
/// as a file that does not exist — which names the wrong problem entirely.
#[test]
fn a_flag_before_the_separator_says_so_rather_than_reporting_a_missing_file() {
    let args = argv(&["a.cbz", "--stats", "--", "b.cbz"]);

    assert_eq!(
        align(&args).unwrap_err(),
        "`--stats` is a flag, but it is before the `--` that separates the \
             two editions, so it was read as a member; flags go after both"
    );
}

/// The flag was not typed, so there is nothing to complain about and the
/// caller's default stands. This is the path every `unwrap_or` below
/// depends on, and the one a refusal must not break.
#[test]
fn an_absent_flag_is_absent_rather_than_an_error() {
    let args = argv(&["a.cbz", "--", "b.cbz"]);

    assert_eq!(option_value(&args, "--write", "a path"), Ok(None));
}

#[test]
fn a_flag_with_a_value_still_returns_it() {
    let args = argv(&["a.cbz", "--", "b.cbz", "--write", "taiyaku.json"]);

    assert_eq!(
        option_value(&args, "--write", "a path"),
        Ok(Some("taiyaku.json"))
    );
}

/// The first of O15's two silences: a flag last on the line has nothing
/// after it, and `args.get(at + 1)` answering `None` is indistinguishable
/// from the flag never being typed.
#[test]
fn a_flag_with_nothing_after_it_is_refused_rather_than_read_as_absent() {
    let args = argv(&["a.cbz", "--", "b.cbz", "--write"]);

    assert_eq!(
        option_value(&args, "--write", "a path"),
        Err("--write needs a path, and nothing followed it".to_string())
    );
}

/// The second: the argument after the flag would be taken verbatim however it
/// reads, so `align a -- b --write --ltr` would write the sidecar to a file
/// named `--ltr` — and apply the direction anyway, since `--ltr` is matched
/// separately, so nothing would report a problem.
#[test]
fn a_flag_followed_by_another_flag_is_refused_rather_than_taking_it_as_the_value() {
    let args = argv(&["a.cbz", "--", "b.cbz", "--write", "--ltr"]);

    assert_eq!(
        option_value(&args, "--write", "a path"),
        Err("--write needs a path, and `--ltr` is another flag".to_string())
    );
}

/// The refusal is worth nothing if it arrives after fingerprinting, which
/// is the argument the `--name-a` check above already makes — these member
/// paths do not exist, so a version of this that resolved options late
/// would fail on a file-not-found instead.
#[test]
fn align_refuses_a_valueless_write_before_touching_any_archive() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--write",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--write needs a path, and nothing followed it"
    );
}

/// O20, the four flags that describe a sidecar. Dead on *both* paths when
/// nothing is written, not merely on the page-level one — the default
/// path without `--write` skips the block that reads them just as
/// `--no-split-spreads` does.
#[test]
fn align_refuses_a_title_when_no_sidecar_is_written() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--title",
        "Some Work",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--title needs --write: it describes a sidecar, and this run writes none"
    );
}

/// The same rule reached through a flag that carries no value, so the
/// check cannot be spelled "a resolved option was Some".
#[test]
fn align_refuses_direct_when_no_sidecar_is_written() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--direct",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--direct needs --write: it describes a sidecar, and this run writes none"
    );
}

/// O20's other half: two flags that are live on the default path and inert
/// on the page-level one. `--cache` writes the fingerprint cache there and
/// nothing at all here — the directory is never created.
#[test]
fn align_refuses_a_cache_the_page_level_path_would_never_write() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--no-split-spreads",
        "--cache",
        "somewhere",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--cache cannot be used with --no-split-spreads: that path \
             fingerprints directly and reads nothing through the cache"
    );
}

/// The guard against over-refusing: with a sidecar actually being written,
/// every one of these gets past argument handling and fails on the
/// archives instead.
#[test]
fn align_allows_the_sidecar_flags_when_one_is_written() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--write",
        "taiyaku.json",
        "--title",
        "Some Work",
        "--name-a",
        "raw",
        "--ltr",
        "--cache",
        "somewhere",
    ]);

    let err = align(&args).unwrap_err();

    assert!(
        !err.contains("needs"),
        "should have got past argument handling, but refused: {err}"
    );
}

/// `validate_key` does not catch this one and cannot: `-` is in its safe
/// alphabet, so `--name-b` is a well-formed edition key. Without a check
/// for it, `align … --name-a --name-b` would write an edition keyed
/// `--name-b` into the sidecar, where it becomes a path segment in two URLs.
#[test]
fn align_refuses_a_name_a_that_swallowed_the_next_flag() {
    let args = argv(&[
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--name-a",
        "--name-b",
    ]);

    assert_eq!(
        align(&args).unwrap_err(),
        "--name-a needs an edition key, and `--name-b` is another flag"
    );
}

// -- slug, label, url_safe_suggestion: pure formatting, no archives needed --

/// A caller-given name is trusted verbatim; the auto-derivation below is
/// never consulted.
#[test]
fn slug_returns_the_given_name_unchanged() {
    assert_eq!(slug(&[], Some("raw-mono")), "raw-mono");
}

/// The common case: a stem with spaces becomes hyphens, lowercased.
#[test]
fn slug_derives_from_the_first_members_stem() {
    let members = [PathBuf::from("Raw Volume 01.cbz"), PathBuf::from("z.cbz")];
    assert_eq!(slug(&members, None), "raw-volume-01");
}

/// The fallback this function shares with `url_safe_suggestion`: a stem
/// that is nothing but unsafe characters trims to empty, and an empty slug
/// is not a usable edition key.
#[test]
fn slug_falls_back_to_edition_when_the_stem_has_no_safe_characters() {
    assert_eq!(slug(&[], None), "edition");
    assert_eq!(slug(&[PathBuf::from("!!!.cbz")], None), "edition");
}

/// `validate_key`'s suggestion goes through this same fallback when the
/// key survives on nothing: every character is unsafe, so the slug it
/// proposes must still be a usable key rather than an empty string.
#[test]
fn validate_key_suggests_edition_when_nothing_survives_the_slug() {
    let err = validate_key("!!!").unwrap_err();
    assert_eq!(
        err,
        "edition key `!!!` is not URL-safe (`!` at position 0); try `edition`"
    );
}

#[test]
fn label_of_no_members_is_empty() {
    assert_eq!(label(&[]), "");
}

#[test]
fn label_of_one_member_is_its_file_name() {
    assert_eq!(label(&[PathBuf::from("a.cbz")]), "a.cbz");
}

#[test]
fn label_of_several_members_counts_the_rest() {
    let members = [
        PathBuf::from("a.cbz"),
        PathBuf::from("b.cbz"),
        PathBuf::from("c.cbz"),
    ];
    assert_eq!(label(&members), "a.cbz + 2 more");
}

/// `split_editions`' other refusal: the `--` was found, but one side of it
/// is empty. A member list with nothing in it cannot be aligned against
/// anything.
#[test]
fn split_editions_refuses_an_empty_side() {
    let err = split_editions(&argv(&["--", "b.cbz"])).unwrap_err();
    assert_eq!(err, "both sides need at least one member");
}

// -- run(): the dispatcher itself, not just the commands it calls --
//
// Every test above drives a command function directly, which never
// exercises `run`'s own `match` — the line that turns `"align"` into a
// call to `align` could be deleted, or point at the wrong function
// entirely, and nothing above would notice. These call `run` and lean on
// each command's own distinctive refusal to prove which function actually
// ran, the same way `a_flag_belonging_to_another_command_is_refused`
// proves `reject_unknown_flags` is not shared.

#[test]
fn run_dispatches_to_align() {
    let args = argv(&["align", "a.cbz", "--", "b.cbz", "--split-spreads"]);
    assert_eq!(
        run(&args).unwrap_err(),
        "--split-spreads is retired: splitting joined spreads is now what \
             align does by default, so the flag had nothing left to turn on; \
             pass --no-split-spreads for the page-level diagnostic"
    );
}

#[test]
fn run_dispatches_to_verify() {
    let args = argv(&[
        "verify",
        "does-not-exist-a.cbz",
        "--",
        "does-not-exist-b.cbz",
        "--cache",
        "somewhere",
    ]);
    assert_eq!(
        run(&args).unwrap_err(),
        "--cache needs --sidecar: without one verify solves the pair \
             directly and reads nothing through the cache"
    );
}

#[test]
fn run_dispatches_to_topology() {
    assert_eq!(
        run(&argv(&["topology"])).unwrap_err(),
        "needs a hub and at least two spokes, separated by `--`"
    );
}

#[test]
fn run_dispatches_to_lookup() {
    assert_eq!(
        run(&argv(&["lookup"])).unwrap_err(),
        "usage: taiyaku lookup <taiyaku.json> <from> <to> <page>..."
    );
}

/// **Dispatch only, and it must never reach a real library or a real bind.**
///
/// `serve` with no paths is an invocation rather than a mistake (spec C1
/// §5.3) — it serves everything the library holds, and an empty library is
/// not refused (see `serve_works`'s own doc comment: the browse UI's
/// `EmptyState.tsx` is what tells a person what to do about that). That
/// makes a bare `run(&["serve"])` resolve `--db` from `XDG_DATA_HOME`/`HOME`,
/// open the operator's actual database, migrate it, and then bind a port and
/// never return. No empty-library refusal stops short of the bind, so
/// dispatching a bare `serve` here would hang the suite.
///
/// `--addr` is not the fast failure it looks like: `option_value` only
/// extracts its string, and nothing parses it into a `SocketAddr` until
/// `taiyaku_serve::serve`'s own `TcpListener::bind`, which is deep inside the
/// `tokio` runtime this function builds — reaching it needs a real `--db`, a
/// real (if empty) library open, and the whole of `serve`'s pre-bind startup
/// sequence first, all to prove what a much earlier failure already proves.
///
/// `--trusted-proxy` is that earlier failure. `serve_auth` parses every
/// `--trusted-proxy` value into a `Cidr` by pure string parsing (no I/O, no
/// environment lookup — see `auth::Cidr::from_str`), and it runs before
/// `serve_works` is ever called, so a malformed value is refused before `--db`
/// is even resolved, let alone a library opened or a socket touched.
/// `serve_auth`'s own tests (`a_malformed_trusted_proxy_is_refused_by_name`)
/// already pin `"not-a-range"`'s exact wording; this only needs enough of it
/// to know dispatch reached `serve` rather than matching some other refusal.
#[test]
fn run_dispatches_to_serve() {
    let err = run(&argv(&["serve", "--trusted-proxy", "not-a-range"])).unwrap_err();
    assert!(err.contains("--trusted-proxy"), "{err}");
    assert!(err.contains("not-a-range"), "{err}");
}

#[test]
fn run_dispatches_to_duplicates() {
    assert_eq!(
        run(&argv(&["duplicates"])).unwrap_err(),
        "needs at least two copies, separated by `--`; one copy is not a duplicate set"
    );
}

#[test]
fn run_dispatches_to_inventory() {
    assert_eq!(
        run(&argv(&["inventory"])).unwrap_err(),
        "needs a directory to walk"
    );
}

#[test]
fn run_dispatches_to_credits() {
    let err = run(&argv(&["credits"])).unwrap_err();
    assert!(err.starts_with("taiyaku credits <member>..."), "{err}");
}

#[test]
fn run_dispatches_to_regions() {
    let err = run(&argv(&["regions"])).unwrap_err();
    assert!(err.starts_with("taiyaku regions <member>..."), "{err}");
}

#[test]
fn run_refuses_an_unknown_command() {
    assert_eq!(
        run(&argv(&["frobnicate"])).unwrap_err(),
        "unknown command `frobnicate`"
    );
}

/// No command at all prints usage rather than refusing — the one arm none
/// of the dispatch tests above reach, since every one of them names a
/// command.
#[test]
fn run_with_no_command_prints_usage_and_succeeds() {
    assert_eq!(run(&[]), Ok(()));
}

// -- lookup(): resolved entirely from a sidecar, so no archive is needed --

/// Write a sidecar fixture into `dir` and return its path,
/// as a `String` since every command here takes paths as `&str`.
fn write_fixture(dir: &Path, doc: &Sidecar) -> String {
    let path = dir.join("taiyaku.json");
    std::fs::write(&path, doc.to_json()).expect("fixture written");
    path.to_str().expect("utf-8 temp path").to_string()
}

/// A star built to walk `lookup` through every `Via` it can report, and
/// both ways `route` comes back `None`: `broken` names an edge that is
/// there but cannot be read (a run pointing at a slot `broken` does not
/// have), and `island` is an edition with no edge to anything at all.
fn lookup_fixture() -> Sidecar {
    let text = r#"{
          "taiyaku": 1,
          "work": { "title": "Lookup Fixture", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "raw",
              "members": [{ "path": "r.cbz", "sha256": "r0", "pages": 8 }],
              "spreads": []
            },
            "en-alt": {
              "label": "en-alt",
              "members": [{ "path": "f.cbz", "sha256": "f0", "pages": 8 }],
              "spreads": []
            },
            "en-mono": {
              "label": "en-mono",
              "members": [{ "path": "m.cbz", "sha256": "m0", "pages": 8 }],
              "spreads": []
            },
            "broken": {
              "label": "broken",
              "members": [{ "path": "k.cbz", "sha256": "k0", "pages": 3 }],
              "spreads": []
            },
            "island": {
              "label": "island",
              "members": [{ "path": "i.cbz", "sha256": "i0", "pages": 3 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": [
            { "from": "raw", "to": "en-alt", "by": "solver",
              "runs": [{"a":"0-7","b":"0-7"}] },
            { "from": "raw", "to": "en-mono", "by": "solver",
              "runs": [{"a":"0-7","b":"0-7"}] },
            { "from": "raw", "to": "broken", "by": "solver",
              "runs": [{"a":"0-7","b":"0-99"}] }
          ]
        }"#;
    Sidecar::from_json(text).expect("fixture parses")
}

/// Pinned against `route` directly, not just `lookup`'s `Result`:
/// `lookup` reports `Ok(())` whether it found a direct edge, an inverted
/// one, a hub composition, or nothing at all, so the `Result` alone
/// cannot tell this apart from any of those.
#[test]
fn lookup_reports_a_direct_edge() {
    let doc = lookup_fixture();
    let route = taiyaku_core::route(&doc, "raw", "en-alt").expect("a direct edge is stored");
    assert_eq!(route.via, Via::Direct);
    assert_eq!(
        route.resolve(0),
        Some(Slot {
            page: 0,
            half: None
        })
    );
    assert_eq!(
        route.resolve(7),
        Some(Slot {
            page: 7,
            half: None
        })
    );

    let fixture_dir = TempDir::new("lookup-direct");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "raw", "en-alt", "0", "7"])), Ok(()));
}

/// The reverse of a stored edge, walked without a second edge ever being
/// written: `sidecar.md` stores N-1 edges and reads the (N-1)th one both
/// ways. Pinned against `route` so a `Via::Direct` masquerading as the
/// reverse — or a resolve that silently fell through to the hub — would
/// fail here rather than only showing up as a printed line nothing reads.
#[test]
fn lookup_reports_an_inverted_edge() {
    let doc = lookup_fixture();
    let route =
        taiyaku_core::route(&doc, "en-alt", "raw").expect("the raw -> en-alt edge reverses");
    assert_eq!(route.via, Via::Inverted);
    assert_eq!(
        route.resolve(0),
        Some(Slot {
            page: 0,
            half: None
        })
    );

    let fixture_dir = TempDir::new("lookup-inverted");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "en-alt", "raw", "0"])), Ok(()));
}

/// Neither `en-alt` nor `en-mono` has a direct edge to the other; both
/// have one to the hub, so the route composes through it. Pinned against
/// `route` so a composition that quietly failed and left the pages
/// unresolved — indistinguishable from success through `lookup`'s
/// `Result` alone — would fail here.
#[test]
fn lookup_reports_a_hub_composed_route() {
    let doc = lookup_fixture();
    let route = taiyaku_core::route(&doc, "en-alt", "en-mono").expect("both spokes reach the hub");
    assert_eq!(route.via, Via::Hub("raw".to_string()));
    assert_eq!(
        route.resolve(0),
        Some(Slot {
            page: 0,
            half: None
        })
    );

    let fixture_dir = TempDir::new("lookup-hub");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "en-alt", "en-mono", "0"])), Ok(()));
}

/// Pinned against `route` so an identity route that quietly resolved
/// nothing — or one that was reached only by a same-name coincidence
/// through the hub rather than `Via::Identity` — would fail here.
#[test]
fn lookup_reports_identity_for_the_same_edition() {
    let doc = lookup_fixture();
    let route = taiyaku_core::route(&doc, "raw", "raw").expect("an edition aligns to itself");
    assert_eq!(route.via, Via::Identity);
    assert_eq!(
        route.resolve(0),
        Some(Slot {
            page: 0,
            half: None
        })
    );

    let fixture_dir = TempDir::new("lookup-identity");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "raw", "raw", "0"])), Ok(()));
}

/// **A stored edge is the whole answer, including when it cannot be
/// read** — `route`'s own doc comment. `raw -> broken` is stored, so this
/// must not fall back to composing through the hub and must not error
/// lookup as a whole. Pinned against `route` and `runs_of` directly,
/// since `lookup`'s `Result` cannot distinguish this from a hub fallback,
/// an island with nothing stored, or a clean direct edge — all of them
/// also return `Ok(())`.
#[test]
fn lookup_reports_an_unreadable_edge_rather_than_falling_back_to_the_hub() {
    let doc = lookup_fixture();
    assert_eq!(
        taiyaku_core::route(&doc, "raw", "broken"),
        None,
        "an edge that cannot be read must not fall back to the hub"
    );
    let alignment = doc
        .alignments
        .iter()
        .find(|a| a.from == "raw" && a.to == "broken")
        .expect("the raw -> broken edge is stored");
    assert!(
        doc.runs_of(alignment).is_err(),
        "the stored edge names a page the 3-page `broken` edition does not have"
    );

    let fixture_dir = TempDir::new("lookup-broken");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "raw", "broken", "0"])), Ok(()));
}

/// `island` has no edge to anything, including the hub, so there is
/// nothing to compose through it either. The other `None` case above is
/// an edge that exists and fails to read; this is no edge existing at
/// all — pinned against `route` and the alignment list so the two
/// `None` cases cannot be silently swapped for one another.
#[test]
fn lookup_reports_that_an_unrelated_pair_has_nothing_stored() {
    let doc = lookup_fixture();
    assert_eq!(taiyaku_core::route(&doc, "raw", "island"), None);
    assert!(
        doc.alignments
            .iter()
            .all(|a| a.from != "island" && a.to != "island"),
        "island must have no stored edge to anything, unlike `broken`"
    );

    let fixture_dir = TempDir::new("lookup-island");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "raw", "island", "0"])), Ok(()));
}

#[test]
fn lookup_refuses_a_page_that_does_not_parse() {
    let fixture_dir = TempDir::new("lookup-badpage");
    let path = write_fixture(&fixture_dir, &lookup_fixture());
    let err = lookup(&argv(&[&path, "raw", "en-alt", "not-a-number"])).unwrap_err();
    assert_eq!(err, "not a page: not-a-number");
}

/// A two-slot spread, page 1 of a 3-page edition, present on both sides so
/// the whole thing is one paired run. Reading order decides which half is
/// found first by a bare page number — `RightToLeft` puts the right half
/// first, `LeftToRight` the left — so both are exercised rather than
/// whichever one the default direction happens to reach.
fn spread_lookup_fixture(reading: &str) -> Sidecar {
    let text = format!(
        r#"{{
              "taiyaku": 1,
              "work": {{ "title": "Spread Fixture", "reading": "{reading}" }},
              "editions": {{
                "raw": {{
                  "label": "raw",
                  "members": [{{ "path": "r.cbz", "sha256": "r0", "pages": 3 }}],
                  "spreads": [1]
                }},
                "en": {{
                  "label": "en",
                  "members": [{{ "path": "e.cbz", "sha256": "e0", "pages": 3 }}],
                  "spreads": [1]
                }}
              }},
              "hub": "raw",
              "alignments": [
                {{ "from": "raw", "to": "en", "by": "solver",
                  "runs": [{{"a":"0-2","b":"0-2"}}] }}
              ]
            }}"#
    );
    Sidecar::from_json(&text).expect("fixture parses")
}

/// Pinned against `route`/`resolve` directly, not just `lookup`'s
/// `Result`: a span written in page notation is easy to get subtly wrong
/// — `"0-3"` reads as "page 3", which does not exist on a 3-page edition,
/// rather than "all four slots" — and `assert_eq!(lookup(...), Ok(()))`
/// alone cannot tell that mistake apart from success, since an
/// unreadable edge still returns `Ok(())` having printed a warning
/// instead of the half.
#[test]
fn lookup_names_the_right_half_of_a_spread_in_a_right_to_left_document() {
    let doc = spread_lookup_fixture("rtl");
    let route = taiyaku_core::route(&doc, "raw", "en").expect("a direct edge is stored");
    assert_eq!(
        route.resolve(1),
        Some(Slot {
            page: 1,
            half: Some(Half::Right)
        })
    );

    let fixture_dir = TempDir::new("lookup-spread-rtl");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "raw", "en", "1"])), Ok(()));
}

#[test]
fn lookup_names_the_left_half_of_a_spread_in_a_left_to_right_document() {
    let doc = spread_lookup_fixture("ltr");
    let route = taiyaku_core::route(&doc, "raw", "en").expect("a direct edge is stored");
    assert_eq!(
        route.resolve(1),
        Some(Slot {
            page: 1,
            half: Some(Half::Left)
        })
    );

    let fixture_dir = TempDir::new("lookup-spread-ltr");
    let path = write_fixture(&fixture_dir, &doc);
    assert_eq!(lookup(&argv(&[&path, "raw", "en", "1"])), Ok(()));
}

// -- align, verify, topology: the happy paths, which need real pages --
//
// Everything above stops short of `taiyaku_read::read_edition` actually
// succeeding: every fixture is a nonexistent path, because the property
// under test is argument handling, and real archives would only slow that
// down. The full pipeline — decode, fingerprint, solve, print, and for
// `align --write`, write a sidecar back — is tested below, on a real,
// decodable `.cbz`.

/// The page-level diagnostic (`--no-split-spreads`), with `--stats` so
/// both `stats::calibration_line` and `stats::shape_line` run too, not
/// just the plain `report_summary` beneath them.
///
/// Nothing this path computes is returned, so pin against the same
/// `taiyaku_read::read_edition` + `fingerprint::fingerprint_edition` + `solve`
/// chain `align` runs on this exact fixture: `a` and `b` share a seed, so every
/// page is byte-identical to its counterpart and the correspondence is exact,
/// not approximate. A solve that lost a page, or paired pages out of order,
/// would still leave `align` returning `Ok(())`.
#[test]
fn align_runs_the_page_level_diagnostic_against_real_pages() {
    let scratch = TempDir::new("main-diag");
    let a = cbz_pages(&scratch, "main-diag-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-diag-b.cbz", 3, 1);

    let a_pages = taiyaku_read::read_edition(std::slice::from_ref(&a)).expect("a decodes");
    let b_pages = taiyaku_read::read_edition(std::slice::from_ref(&b)).expect("b decodes");
    let a_hashes = fingerprint::fingerprint_edition(&a_pages).expect("a fingerprints");
    let b_hashes = fingerprint::fingerprint_edition(&b_pages).expect("b fingerprints");
    let runs = solve(&a_hashes, &b_hashes);
    for page in 0..3u32 {
        assert_eq!(
            counterpart(&runs, page),
            Some(page),
            "page {page} is identical on both sides and should pair with itself"
        );
    }

    let args = argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--no-split-spreads",
        "--stats",
    ]);

    assert_eq!(align(&args), Ok(()));
}

/// The default, split-spreads path without `--write`: fingerprints
/// through `cached_edition`, solves, and prints the per-slot table.
/// Unequal page counts so at least one slot goes unmatched, reaching the
/// `None => gaps += 1` arm alongside the paired ones.
///
/// Everything this path computes is printed, not returned, so pin
/// against the same `cached_edition` + `solve` chain `align` runs, on a
/// cache directory of its own so this does not depend on `align`
/// having populated its cache first. `a` and `b` do not share a seed —
/// this is not a trivial identity pairing — and at these seeds two of
/// `a`'s four pages land on `b`'s two, with the other two the gaps the
/// doc comment above is about. A swapped or reordered pairing here
/// would still leave `align` returning `Ok(())`.
#[test]
fn align_runs_the_default_diagnostic_against_real_pages() {
    let scratch = TempDir::new("main-split");
    let a = cbz_pages(&scratch, "main-split-a.cbz", 4, 1);
    let b = cbz_pages(&scratch, "main-split-b.cbz", 2, 50);

    let probe_cache = scratch.join("cache-expected");
    let a_print = cached_edition(
        &probe_cache,
        std::slice::from_ref(&a),
        Direction::LeftToRight,
        Variant::Today,
    )
    .expect("a fingerprints");
    let b_print = cached_edition(
        &probe_cache,
        std::slice::from_ref(&b),
        Direction::LeftToRight,
        Variant::Today,
    )
    .expect("b fingerprints");
    let runs = solve(&a_print.hashes, &b_print.hashes);
    assert_eq!(
        counterpart(&runs, 0),
        None,
        "page 0 of a has no counterpart in the 2-page b"
    );
    assert_eq!(counterpart(&runs, 1), Some(0));
    assert_eq!(counterpart(&runs, 2), Some(1));
    assert_eq!(
        counterpart(&runs, 3),
        None,
        "page 3 of a has no counterpart in the 2-page b"
    );

    let cache = scratch.join("cache");
    let args = argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
        "--stats",
        "--ltr",
    ]);

    assert_eq!(align(&args), Ok(()));
}

/// `--write` with no existing file at `out`: the `None` arm of the
/// existing/absent match, building a fresh two-edition `Sidecar` from
/// scratch. Asserted against the file `align` actually wrote, not just
/// the `Result` — `write_sidecar`'s own tests already cover truncation
/// safety, so what is worth pinning here is that `align` handed it the
/// document `docs/sidecar.md` describes: both editions, one alignment,
/// the title and hub this run asked for.
///
/// `b` shares `a`'s seed rather than using one of its own, so every page
/// matches its counterpart exactly: a real solve with no signal to speak
/// of would leave `solver: None` and every run's `margin: None`, which is
/// correct but exercises neither. A clean match is what makes calibration
/// worth accepting and every run fully paired, reaching both.
#[test]
fn align_write_creates_a_new_sidecar_from_real_pages() {
    let scratch = TempDir::new("main-write");
    let a = cbz_pages(&scratch, "main-write-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-write-b.cbz", 3, 1);
    let cache = scratch.join("cache");
    let out_dir = scratch.join("out");
    std::fs::create_dir_all(&out_dir).expect("temp dir");
    let out = out_dir.join("taiyaku.json");
    let args = argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
        "--write",
        out.to_str().unwrap(),
        "--title",
        "Test Work",
        "--name-a",
        "raw",
        "--name-b",
        "en",
    ]);

    assert_eq!(align(&args), Ok(()));

    let text = std::fs::read_to_string(&out).expect("sidecar written");
    let doc = Sidecar::from_json(&text).expect("written sidecar parses");
    assert_eq!(doc.work.title, "Test Work");
    assert_eq!(doc.hub, "raw");
    assert_eq!(doc.editions.len(), 2);
    assert!(doc.editions.contains_key("raw"));
    assert!(doc.editions.contains_key("en"));
    assert_eq!(doc.alignments.len(), 1);
    let alignment = &doc.alignments[0];
    assert_eq!(alignment.from, "raw");
    assert_eq!(alignment.to, "en");
    assert_eq!(
        alignment.runs.len(),
        1,
        "one clean run over identical pages"
    );
    assert!(
        alignment.runs[0].b.is_some(),
        "the run is paired, not a gap"
    );
    assert!(
        alignment.runs[0].margin.is_some(),
        "a paired run's weakest margin is recorded"
    );
    assert!(
        alignment.solver.is_some(),
        "a real match calibrates as accepted"
    );
}

/// Merging a second and then a third spoke into the document the test
/// above could have written, covering what a fresh write cannot: the
/// `Some(existing)` arm end to end, `--name-a` both given and derived
/// from the document's own hub, and both `Merged::Added` (`fr` is new)
/// and `Merged::Replaced` (`en` already exists) — `merge_spoke`'s own
/// tests cover the rule; what is worth pinning here is that `align`
/// reaches it with the right arguments in both shapes.
#[test]
fn align_write_merges_further_spokes_into_an_existing_sidecar() {
    let scratch = TempDir::new("main-merge");
    let a = cbz_pages(&scratch, "main-merge-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-merge-b.cbz", 3, 60);
    let c = cbz_pages(&scratch, "main-merge-c.cbz", 3, 90);
    let cache = scratch.join("cache");
    let out_dir = scratch.join("out");
    std::fs::create_dir_all(&out_dir).expect("temp dir");
    let out = out_dir.join("taiyaku.json");

    // First write: establishes the document, hub `raw`.
    assert_eq!(
        align(&argv(&[
            a.to_str().unwrap(),
            "--",
            b.to_str().unwrap(),
            "--cache",
            cache.to_str().unwrap(),
            "--write",
            out.to_str().unwrap(),
            "--name-a",
            "raw",
            "--name-b",
            "en",
        ])),
        Ok(())
    );

    // Second write: no --name-a, so it is read off the document's own
    // hub. `fr` does not exist yet, so this is `Merged::Added`.
    assert_eq!(
        align(&argv(&[
            a.to_str().unwrap(),
            "--",
            c.to_str().unwrap(),
            "--cache",
            cache.to_str().unwrap(),
            "--write",
            out.to_str().unwrap(),
            "--name-b",
            "fr",
        ])),
        Ok(())
    );

    // Third write: --name-a given explicitly and it agrees with the hub,
    // re-merging `en`, which already exists — `Merged::Replaced`.
    assert_eq!(
        align(&argv(&[
            a.to_str().unwrap(),
            "--",
            b.to_str().unwrap(),
            "--cache",
            cache.to_str().unwrap(),
            "--write",
            out.to_str().unwrap(),
            "--name-a",
            "raw",
            "--name-b",
            "en",
        ])),
        Ok(())
    );

    let text = std::fs::read_to_string(&out).expect("sidecar written");
    let doc = Sidecar::from_json(&text).expect("written sidecar parses");
    assert_eq!(doc.editions.len(), 3, "raw, en and fr all present");
    assert!(doc.editions.contains_key("fr"));
    assert_eq!(doc.alignments.len(), 2, "raw->en replaced, not duplicated");
}

/// `--direct` on a merge has no hub to fall back on, so it requires
/// `--name-a` — the one arm of that `match` the tests above never reach,
/// since both give an existing document but never `--direct` without a
/// name.
#[test]
fn align_write_refuses_direct_without_name_a_on_a_merge() {
    let scratch = TempDir::new("main-direct");
    let a = cbz_pages(&scratch, "main-direct-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-direct-b.cbz", 3, 60);
    let cache = scratch.join("cache");
    let out_dir = scratch.join("out");
    std::fs::create_dir_all(&out_dir).expect("temp dir");
    let out = out_dir.join("taiyaku.json");
    assert_eq!(
        align(&argv(&[
            a.to_str().unwrap(),
            "--",
            b.to_str().unwrap(),
            "--cache",
            cache.to_str().unwrap(),
            "--write",
            out.to_str().unwrap(),
            "--name-a",
            "raw",
            "--name-b",
            "en",
        ])),
        Ok(())
    );

    let err = align(&argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
        "--write",
        out.to_str().unwrap(),
        "--direct",
        "--name-b",
        "fr",
    ]))
    .unwrap_err();
    assert_eq!(
        err,
        "--direct needs --name-a to say which edition the edge starts from"
    );
}

#[test]
fn align_write_refuses_both_editions_named_the_same() {
    let scratch = TempDir::new("main-clash");
    let a = cbz_pages(&scratch, "main-clash-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-clash-b.cbz", 3, 60);
    let out = scratch.join("clash.json");

    let err = align(&argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--write",
        out.to_str().unwrap(),
        "--name-a",
        "same",
        "--name-b",
        "same",
    ]))
    .unwrap_err();

    assert_eq!(
        err,
        "both editions would be named `same`; pass --name-a and --name-b"
    );
}

/// A merge cannot silently rename the work it is joining — `--title` on
/// an existing document is only honoured when it agrees.
#[test]
fn align_write_refuses_to_rename_a_work_on_a_merge() {
    let scratch = TempDir::new("main-retitle");
    let a = cbz_pages(&scratch, "main-retitle-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-retitle-b.cbz", 3, 60);
    let out_dir = scratch.join("out");
    std::fs::create_dir_all(&out_dir).expect("temp dir");
    let out = out_dir.join("taiyaku.json");
    assert_eq!(
        align(&argv(&[
            a.to_str().unwrap(),
            "--",
            b.to_str().unwrap(),
            "--write",
            out.to_str().unwrap(),
            "--title",
            "Original Title",
            "--name-a",
            "raw",
            "--name-b",
            "en",
        ])),
        Ok(())
    );

    let err = align(&argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--write",
        out.to_str().unwrap(),
        "--title",
        "Different Title",
        "--name-b",
        "en",
    ]))
    .unwrap_err();

    assert_eq!(
        err,
        format!(
            "{} is the sidecar for `Original Title`; --title cannot rename a work on a merge",
            out.to_str().unwrap()
        )
    );
}

/// `verify` with no `--sidecar`: solves the pair directly and writes the
/// HTML report. `report::render`'s own tests cover the markup; what is
/// worth pinning at this level is that `verify` actually reaches it and
/// leaves a non-empty file at `--out`.
#[test]
fn verify_writes_a_report_for_a_direct_solve() {
    let scratch = TempDir::new("main-verify");
    let a = cbz_pages(&scratch, "main-verify-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-verify-b.cbz", 3, 60);
    let out_dir = scratch.join("out");
    std::fs::create_dir_all(&out_dir).expect("temp dir");
    let out = out_dir.join("report.html");
    let args = argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--out",
        out.to_str().unwrap(),
    ]);

    assert_eq!(verify(&args), Ok(()));

    let html = std::fs::read_to_string(&out).expect("report written");
    assert!(!html.is_empty(), "a real report was written");
}

/// `verify --sidecar`: the branch that reads runs from a file rather than
/// solving, indexes by slot rather than page, and maps slot-confidence
/// back to page numbers for the report. The sidecar's `sha256` entries
/// are the real digests of the real archives below, computed the same way
/// `verify`'s own `named` closure computes them — a placeholder digest
/// would fail `edition_of` before any of the rest of this ran.
#[test]
fn verify_reports_confidence_through_a_stored_sidecar() {
    let scratch = TempDir::new("main-verify-sc");
    let a = cbz_pages(&scratch, "main-verify-sc-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-verify-sc-b.cbz", 3, 60);
    let a_digest = taiyaku_read::member_digest(&a).expect("digest a");
    let b_digest = taiyaku_read::member_digest(&b).expect("digest b");
    let doc_text = format!(
        r#"{{
              "taiyaku": 1,
              "work": {{ "title": "Verify Fixture", "reading": "rtl" }},
              "editions": {{
                "raw": {{ "label": "raw",
                  "members": [{{ "path": "a.cbz", "sha256": "{a_digest}", "pages": 3 }}],
                  "spreads": [] }},
                "en": {{ "label": "en",
                  "members": [{{ "path": "b.cbz", "sha256": "{b_digest}", "pages": 3 }}],
                  "spreads": [] }}
              }},
              "hub": "raw",
              "alignments": [
                {{ "from": "raw", "to": "en", "by": "solver",
                  "runs": [{{"a":"0-2","b":"0-2"}}] }}
              ]
            }}"#
    );
    let dir = TempDir::new("main-verify-sidecar");
    let sidecar_path = dir.join("taiyaku.json");
    std::fs::write(&sidecar_path, &doc_text).expect("fixture written");

    let out = dir.join("report.html");
    let cache = dir.join("cache");
    let args = argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--sidecar",
        sidecar_path.to_str().unwrap(),
        "--out",
        out.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
    ]);

    assert_eq!(verify(&args), Ok(()));
    assert!(out.exists(), "report written through the sidecar path");
}

/// The strip fixture's archive aligned with `--write` against its pages as a
/// directory, an entry-for-entry partner that joins the same runs: the
/// archive, the directory, the cache and the sidecar written.
fn strip_sidecar(scratch: &Path) -> (PathBuf, PathBuf, PathBuf, PathBuf) {
    let strip = strip_fixture_cbz(scratch);
    let partner = strip_fixture_folder(scratch);
    let cache = scratch.join("cache");
    let out = scratch.join("taiyaku.json");
    let args = argv(&[
        strip.to_str().unwrap(),
        "--",
        partner.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
        "--write",
        out.to_str().unwrap(),
        "--name-a",
        "strip",
        "--name-b",
        "partner",
    ]);
    assert_eq!(align(&args), Ok(()));
    (strip, partner, cache, out)
}

/// The sidecar numbers pages by archive entry, so a page joined from a strip
/// run is named by its first entry and takes part in no run: a run naming it
/// would pair its entries one for one, and no one entry holds the other side's
/// page. The fixture's runs are entries 1-12, 19-21 and 22-23, and its spreads
/// the three pages after the first run.
#[test]
fn align_writes_an_edition_with_a_strip_run_numbered_by_entry() {
    let scratch = TempDir::new("main-strip-align");
    let (strip, _, cache, out) = strip_sidecar(&scratch);

    let print = cached_edition(
        &cache,
        std::slice::from_ref(&strip),
        Direction::RightToLeft,
        Variant::Today,
    )
    .expect("the fixture fingerprints");
    assert_eq!(print.entries, 24);
    let pages: Vec<u32> = print.table.iter().map(|slot| slot.page).collect();
    assert_eq!(
        pages,
        [0, 1, 13, 13, 14, 14, 15, 15, 16, 17, 18, 19, 22],
        "a slot names its page's first entry"
    );

    let text = std::fs::read_to_string(&out).expect("sidecar written");
    let doc = Sidecar::from_json(&text).expect("written sidecar parses");
    let edition = &doc.editions["strip"];
    assert_eq!(edition.total_pages(), 24, "a page per entry");
    assert_eq!(
        edition.spreads,
        [13, 14, 15],
        "the spreads at their entries"
    );
    let runs: Vec<(String, Option<String>)> = (doc.alignments[0].runs.iter())
        .map(|run| (run.a.to_string(), run.b.map(|b| b.to_string())))
        .collect();
    let span = |text: &str| (text.to_owned(), Some(text.to_owned()));
    assert_eq!(
        runs,
        [span("0"), span("13R-18")],
        "the runs leave out every joined page"
    );
    assert_eq!(
        doc.quality_of("strip", "partner"),
        doc.alignments[0].quality,
        "the stored figures are the document's own"
    );
    assert_eq!(
        document_slots(&print),
        edition.slots(doc.work.reading).len(),
        "the slots align's printed verdict counts are the document's"
    );
}

/// What `align` prints of the runs is what the sidecar stores, in its
/// notation, and the verdict under them is the one its quality records.
#[test]
fn align_prints_the_runs_the_sidecar_stores() {
    let scratch = TempDir::new("main-strip-detail");
    let (strip, partner, cache, out) = strip_sidecar(&scratch);
    let print = |member: &PathBuf| {
        cached_edition(
            &cache,
            std::slice::from_ref(member),
            Direction::RightToLeft,
            Variant::Today,
        )
        .expect("the fixture fingerprints")
    };
    let (a, b) = (print(&strip), print(&partner));
    let runs = entry_runs(&solve(&a.hashes, &b.hashes), &a, &b);

    let (_, notes) = alignment_detail(&a, &b, &runs);

    let text = std::fs::read_to_string(&out).expect("sidecar written");
    let doc = Sidecar::from_json(&text).expect("written sidecar parses");
    let stored = &doc.alignments[0];
    for run in &stored.runs {
        let to = run.b.map_or_else(|| "gap".to_owned(), |b| b.to_string());
        let line = format!(" {} -> {to}\n", run.a);
        assert!(notes.contains(&line), "{line:?} in {notes}");
    }
    let lines = notes.lines().filter(|line| line.contains(" -> ")).count();
    assert_eq!(lines, stored.runs.len(), "a line per stored run: {notes}");
    let verdict = stored.quality.expect("a quality recorded").verdict;
    assert!(
        notes.contains(stats::verdict_word(verdict)),
        "the stored verdict, {verdict:?}: {notes}"
    );
}

/// An edition of `pages`, each its first entry, every slot whole, its hashes
/// numbered by slot; `entries` closes the last page.
fn printed(pages: &[u32], entries: u32) -> CachedEdition {
    CachedEdition {
        hashes: (0..pages.len() as u64)
            .map(|n| taiyaku_core::PageHash([n, 0, 0, 0]))
            .collect(),
        table: (pages.iter())
            .map(|&page| Slot { page, half: None })
            .collect(),
        entries,
        hits: 0,
    }
}

/// A paired run is cut where either side's page spans several entries, and a
/// gap where its own side's does: the strip fixture's pair is symmetric, so
/// only this tells the two sides apart.
#[test]
fn a_run_is_cut_where_either_side_holds_a_joined_page() {
    let range = taiyaku_core::PageRange::new;
    let whole = printed(&[0, 1, 2, 3, 4], 5);
    let joined = printed(&[0, 1, 3, 4, 5], 6);

    assert_eq!(
        entry_runs(&[run_between((0, 4), (0, 4))], &whole, &joined),
        [run_between((0, 0), (0, 0)), run_between((2, 4), (2, 4))],
        "the b side's slot 1 is entries 1 and 2"
    );
    assert_eq!(
        entry_runs(&[run_between((0, 4), (0, 4))], &joined, &whole),
        [run_between((0, 0), (0, 0)), run_between((2, 4), (2, 4))],
        "the a side's"
    );
    assert_eq!(
        entry_runs(&[Run::gap(range(0, 4))], &joined, &whole),
        [Run::gap(range(0, 0)), Run::gap(range(2, 4))],
        "a gap on the joined side"
    );
    assert_eq!(
        entry_runs(&[Run::gap(range(0, 4))], &whole, &joined),
        [Run::gap(range(0, 4))],
        "a gap has no other side to cut"
    );
    let last = printed(&[0, 1, 2], 4);
    assert_eq!(
        entry_runs(&[run_between((0, 2), (0, 2))], &last, &whole),
        [run_between((0, 1), (0, 1))],
        "the last page runs to the edition's last entry"
    );
}

/// A spread is recorded at its entry, and a page of several entries is no
/// spread whatever its slots, as it takes part in no run.
#[test]
fn a_page_of_several_entries_is_recorded_as_no_spread() {
    let mut edition = printed(&[0, 1, 1, 2, 2, 4], 5);
    for (at, half) in [
        (1, Half::Right),
        (2, Half::Left),
        (3, Half::Right),
        (4, Half::Left),
    ] {
        edition.table[at].half = Some(half);
    }

    assert_eq!(document_spreads(&edition), [1], "page 2 is entries 2 and 3");
}

/// `verify` scores a document's slot by the edition's slot of the same entry
/// and half, an entry inside a joined page by that page, and refuses an entry
/// the archives do not hold rather than score another page.
#[test]
fn a_documents_slot_is_scored_by_the_page_holding_its_entry() {
    let mut edition = printed(&[0, 1, 1, 4], 5);
    edition.table[1].half = Some(Half::Right);
    edition.table[2].half = Some(Half::Left);
    let hash = |n: u64| taiyaku_core::PageHash([n, 0, 0, 0]);
    let slot = |page, half| Slot { page, half };

    assert_eq!(
        document_hashes(
            &[
                slot(1, Some(Half::Left)),
                slot(1, Some(Half::Right)),
                slot(3, None),
                slot(4, None),
                slot(1, None),
            ],
            &edition
        ),
        Ok(vec![hash(2), hash(1), hash(1), hash(3), hash(1)]),
        "each half by its own, entry 3 by the page joining 1-3, and a page \
         read whole by its first slot"
    );
    assert_eq!(
        document_hashes(&[slot(5, None)], &edition),
        Err("the sidecar names page 5 of an edition whose archives hold 5".to_owned())
    );
}

/// Each pairing the report draws: edition A's page, edition B's where it has
/// one, and the similarity it prints beside it.
fn report_pairings(html: &str) -> Vec<(u32, Option<u32>, Option<f32>)> {
    let number = |text: &str, after: &str| -> Option<u32> {
        let rest = &text[text.find(after)? + after.len()..];
        let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
        digits.parse().ok()
    };
    (html.split("<article class=\"pair ").skip(1))
        .map(|article| {
            let page = number(article, "id=\"p").expect("an article names its page");
            let readout = (article.split_once("<span class=\"readout\">"))
                .and_then(|(_, rest)| rest.split_once("<i>sim</i>"));
            let similarity = readout.map(|(figure, _)| {
                (figure.trim().parse())
                    .unwrap_or_else(|e| panic!("page {page}'s similarity {figure:?}: {e}"))
            });
            (page, number(article, "class=\"num b\">"), similarity)
        })
        .collect()
}

/// `verify` scores the runs a sidecar stores in the document's own slots, a
/// slot per entry, so against an entry-for-entry partner every entry has its
/// row and every pairing is the entry with itself.
#[test]
fn verify_reads_a_strip_edition_by_entry() {
    let scratch = TempDir::new("main-strip-verify");
    let (strip, partner, cache, out) = strip_sidecar(&scratch);
    let report = scratch.join("report.html");
    let args = argv(&[
        strip.to_str().unwrap(),
        "--",
        partner.to_str().unwrap(),
        "--sidecar",
        out.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
        "--out",
        report.to_str().unwrap(),
    ]);

    assert_eq!(verify(&args), Ok(()));

    let pairings = report_pairings(&std::fs::read_to_string(&report).expect("report written"));
    let rows: std::collections::BTreeSet<u32> = pairings.iter().map(|p| p.0).collect();
    assert_eq!(rows, (0..24).collect(), "a row for every entry");
    for (page, counterpart, similarity) in &pairings {
        if counterpart.is_some() {
            assert_eq!(*counterpart, Some(*page), "entry {page} pairs with itself");
            assert_eq!(*similarity, Some(1.0), "entry {page}'s similarity");
        }
    }
    let paired: std::collections::BTreeSet<u32> = (pairings.iter())
        .filter(|p| p.1.is_some())
        .map(|p| p.0)
        .collect();
    assert_eq!(
        paired,
        [0, 13, 14, 15, 16, 17, 18].into(),
        "the entries the stored runs pair"
    );
}

/// `credits` reads a member's pages by entry, as the sidecar records them, so
/// a member joining strip runs is read rather than refused, and the runs it
/// reports are at entries.
#[test]
fn credits_reads_a_member_with_a_strip_run() {
    let scratch = TempDir::new("main-strip-credits");
    let (strip, _, cache, out) = strip_sidecar(&scratch);
    let fixture = scratch.join("fixture.json");
    let args = argv(&[
        strip.to_str().unwrap(),
        "--sidecar",
        out.to_str().unwrap(),
        "--against",
        "partner",
        "--cache",
        cache.to_str().unwrap(),
        "--emit-fixture",
        fixture.to_str().unwrap(),
    ]);

    assert_eq!(credits::command(&args), Ok(()));

    let text = std::fs::read_to_string(&fixture).expect("fixture written");
    let emitted: serde_json::Value = serde_json::from_str(&text).expect("fixture parses");
    assert_eq!(emitted["pages"], 24, "{text}");
    let runs: Vec<&serde_json::Value> = (emitted["runs"].as_array().expect("runs listed").iter())
        .map(|run| &run["pages"])
        .collect();
    assert_eq!(
        runs,
        [&serde_json::json!([1, 13]), &serde_json::json!([19, 24])],
        "the joined pages' entries, unpaired"
    );
}

/// The whole star: hub-to-spoke and spoke-to-spoke, direct against
/// composed, printed and totalled. `merge_spoke`, `compose` and `verdict`
/// each have their own unit tests in `taiyaku-core`; what only exists
/// here is `topology` actually wiring them together over real pages.
///
/// `topology` only prints — nothing it computes reaches the `Result` —
/// and capturing stdout would need a dependency this crate does not
/// have, so this pins against the same `fingerprint_edition`, `solve`
/// and `compose` chain `topology` runs, on this exact fixture, instead.
/// At these seeds `spoke2 -> hub` is a real calibration refusal (a total
/// gap) while the direct `spoke2 -> spoke1` solve is a clean match — so
/// `compose(to_hub[spoke2], from_hub[spoke1])`, the composed leg
/// `topology` builds for that pair, must come back strictly weaker than
/// the direct solve it is measured against. That gap is exactly what the
/// `loss` column `topology` prints counts. A composition that silently
/// fell back to the direct answer, or a hub/spoke argument swapped in
/// `topology`'s own `solve` calls, would still return `Ok(())` and would
/// still fail this.
#[test]
fn topology_reports_the_star_against_two_spokes() {
    let scratch = TempDir::new("main-topology");
    let hub = cbz_pages(&scratch, "main-topology-hub.cbz", 3, 10);
    let spoke1 = cbz_pages(&scratch, "main-topology-s1.cbz", 3, 20);
    let spoke2 = cbz_pages(&scratch, "main-topology-s2.cbz", 3, 30);

    let hub_pages = taiyaku_read::read_edition(std::slice::from_ref(&hub)).expect("hub decodes");
    let s1_pages =
        taiyaku_read::read_edition(std::slice::from_ref(&spoke1)).expect("spoke1 decodes");
    let s2_pages =
        taiyaku_read::read_edition(std::slice::from_ref(&spoke2)).expect("spoke2 decodes");
    let hub_hashes = fingerprint::fingerprint_edition(&hub_pages).expect("hub fingerprints");
    let s1_hashes = fingerprint::fingerprint_edition(&s1_pages).expect("spoke1 fingerprints");
    let s2_hashes = fingerprint::fingerprint_edition(&s2_pages).expect("spoke2 fingerprints");

    let to_hub_2 = solve(&s2_hashes, &hub_hashes);
    let from_hub_1 = solve(&hub_hashes, &s1_hashes);
    let direct_2_1 = solve(&s2_hashes, &s1_hashes);
    let composed_2_1 = compose(&to_hub_2, &from_hub_1);

    for page in 0..3u32 {
        assert_eq!(
            counterpart(&direct_2_1, page),
            Some(page),
            "spoke2 and spoke1 solve directly as a clean, page-for-page match at these seeds"
        );
        assert_eq!(
            counterpart(&to_hub_2, page),
            None,
            "spoke2 -> hub is a calibration refusal at these seeds, not a match"
        );
        assert_eq!(
            counterpart(&composed_2_1, page),
            None,
            "composed through the hub must not recover a pairing the hub leg refused"
        );
    }

    let args = argv(&[
        hub.to_str().unwrap(),
        "--",
        spoke1.to_str().unwrap(),
        "--",
        spoke2.to_str().unwrap(),
    ]);

    assert_eq!(topology(&args), Ok(()));
}

/// The relative path is `.` exactly when `target` and `base` canonicalise
/// to the same directory — the empty-components case `PathBuf` cannot
/// represent any other way, since `PathBuf::from("")` is not a usable
/// path segment.
#[test]
fn relative_to_is_current_directory_when_target_and_base_are_the_same() {
    let dir = TempDir::new("relative-same");

    let recorded = relative_to(&dir, &dir);

    assert_eq!(recorded, Ok(PathBuf::from(".")));
}

// -- verify(): the sidecar arm's remaining branches --

/// A sidecar this specific pair is not an edition of: `--sidecar` names a
/// real document, but the members given on the command line hash to
/// nothing it defines. `named`'s closure is what catches this, and it has
/// to report which side.
#[test]
fn verify_refuses_members_that_match_no_edition_of_the_sidecar() {
    let scratch = TempDir::new("main-verify-mismatch");
    let a = cbz_pages(&scratch, "main-verify-mismatch-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-verify-mismatch-b.cbz", 3, 60);
    let unrelated = cbz_pages(&scratch, "main-verify-mismatch-x.cbz", 3, 200);
    let a_digest = taiyaku_read::member_digest(&a).expect("digest a");
    let b_digest = taiyaku_read::member_digest(&b).expect("digest b");
    let doc_text = format!(
        r#"{{
              "taiyaku": 1,
              "work": {{ "title": "Mismatch Fixture", "reading": "rtl" }},
              "editions": {{
                "raw": {{ "label": "raw",
                  "members": [{{ "path": "a.cbz", "sha256": "{a_digest}", "pages": 3 }}],
                  "spreads": [] }},
                "en": {{ "label": "en",
                  "members": [{{ "path": "b.cbz", "sha256": "{b_digest}", "pages": 3 }}],
                  "spreads": [] }}
              }},
              "hub": "raw",
              "alignments": [
                {{ "from": "raw", "to": "en", "by": "solver",
                  "runs": [{{"a":"0-2","b":"0-2"}}] }}
              ]
            }}"#
    );
    let dir = TempDir::new("main-verify-mismatch");
    let sidecar_path = dir.join("taiyaku.json");
    std::fs::write(&sidecar_path, &doc_text).expect("fixture written");

    let args = argv(&[
        unrelated.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--sidecar",
        sidecar_path.to_str().unwrap(),
    ]);

    let err = verify(&args).unwrap_err();
    assert!(
        err.contains("the a-side members are not an edition of"),
        "{err}"
    );
}

/// The same fixture read the other way round: `raw -> en` is the stored
/// edge, so asking for `en`'s members as the a-side and `raw`'s as the
/// b-side reads it inverted rather than direct — the `--ltr` on this test
/// also covers `Direction::LeftToRight`, which nothing else here reaches
/// since every other sidecar test leaves it at the default.
#[test]
fn verify_reports_confidence_through_an_inverted_edge() {
    let scratch = TempDir::new("main-verify-inv");
    let a = cbz_pages(&scratch, "main-verify-inv-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-verify-inv-b.cbz", 3, 60);
    let a_digest = taiyaku_read::member_digest(&a).expect("digest a");
    let b_digest = taiyaku_read::member_digest(&b).expect("digest b");
    let doc_text = format!(
        r#"{{
              "taiyaku": 1,
              "work": {{ "title": "Inverted Fixture", "reading": "rtl" }},
              "editions": {{
                "raw": {{ "label": "raw",
                  "members": [{{ "path": "a.cbz", "sha256": "{a_digest}", "pages": 3 }}],
                  "spreads": [] }},
                "en": {{ "label": "en",
                  "members": [{{ "path": "b.cbz", "sha256": "{b_digest}", "pages": 3 }}],
                  "spreads": [] }}
              }},
              "hub": "raw",
              "alignments": [
                {{ "from": "raw", "to": "en", "by": "solver",
                  "runs": [{{"a":"0-2","b":"0-2"}}] }}
              ]
            }}"#
    );
    let dir = TempDir::new("main-verify-inverted");
    let sidecar_path = dir.join("taiyaku.json");
    std::fs::write(&sidecar_path, &doc_text).expect("fixture written");

    let out = dir.join("report.html");
    let cache = dir.join("cache");
    // b's real members on the a-side, a's on the b-side: the reverse of
    // the stored `raw -> en` edge.
    let args = argv(&[
        b.to_str().unwrap(),
        "--",
        a.to_str().unwrap(),
        "--sidecar",
        sidecar_path.to_str().unwrap(),
        "--out",
        out.to_str().unwrap(),
        "--cache",
        cache.to_str().unwrap(),
        "--ltr",
    ]);

    assert_eq!(verify(&args), Ok(()));
    assert!(out.exists(), "report written through the inverted edge");
}

// -- serve(): argument parsing only. Actually starting the server would
// block this test forever, so every one of these stops at the first
// thing that fails before a socket is ever bound:
// `library::canonical_sidecar_path` refusing a sidecar that does not exist,
// before the library is ever opened, so a mistyped path still fails without
// touching a database.

#[test]
fn serve_refuses_an_unknown_flag() {
    let err = serve(&argv(&["--bogus"])).unwrap_err();
    assert_eq!(
        err,
        "serve has no flag `--bogus`; its flags are --addr, --allow-web-setup, --cache, \
             --cache-max, --db, --demo, --demo-privacy-url, --demo-visitors, --dictionaries, --dirs, --insecure-cookies, --log-requests, \
             --pdf-memory, --refresh-stump, \
             --secure-cookies, --stump-key, --stump-url, --trusted-proxy, --web"
    );
}

#[test]
fn serve_refuses_a_stump_url_with_no_key() {
    let err = serve(&argv(&["a.json", "--stump-url", "https://example.test"])).unwrap_err();
    assert_eq!(
        err,
        "--stump-url needs a key: --stump-key, or TAIYAKU_STUMP_KEY"
    );
}

#[test]
fn serve_refuses_a_stump_key_with_no_url() {
    let err = serve(&argv(&["a.json", "--stump-key", "secret"])).unwrap_err();
    assert_eq!(
        err,
        "a stump key was given with no --stump-url or TAIYAKU_STUMP_URL"
    );
}

/// A cap that is not a size stops `serve` with its own refusal. The sidecar
/// is there so that a `serve` which took the value went on to refuse that
/// missing file instead of opening the default library and serving.
#[test]
fn serve_refuses_a_cache_cap_that_is_not_a_size() {
    let err = serve(&argv(&["a.json", "--cache-max", "12Q"])).unwrap_err();
    assert_eq!(
        err,
        "--cache-max `12Q` is not a size: give a byte count, optionally followed by \
         K, M, G or T, or 0 for no cap"
    );
}

/// Past every argument-parsing branch — both stump flags together,
/// `--log-requests`, `--refresh-stump` — and then failing on the sidecar,
/// which does not exist, rather than ever reaching `tokio::runtime` and
/// blocking this test on a server that never stops.
#[test]
fn serve_reaches_load_works_with_every_flag_resolved() {
    let scratch = TempDir::new("serve-log");
    let log = scratch.join("requests.jsonl");
    let args = argv(&[
        "does-not-exist.json",
        "--addr",
        "127.0.0.1:0",
        "--stump-url",
        "https://example.test",
        "--stump-key",
        "secret",
        "--log-requests",
        log.to_str().unwrap(),
        "--refresh-stump",
    ]);

    let err = serve(&args).unwrap_err();
    assert!(err.contains("does-not-exist.json"), "{err}");
}

/// Neither `--stump-url` nor `--stump-key` given, and neither environment
/// variable set: the fourth arm of the `(base, key)` match, `stump`
/// staying `None` rather than being configured at all — the ordinary case
/// for a reader with no Stump instance, which every other serve test here
/// bypasses by giving both flags.
#[test]
fn serve_reaches_load_works_with_no_stump_configured() {
    let err = serve(&argv(&["does-not-exist.json"])).unwrap_err();
    assert!(err.contains("does-not-exist.json"), "{err}");
}

/// A fixture sidecar for `serve_works`'s own tests, written into `dir`. `content_key` hashes the
/// member's *declared* `sha256`, not its actual bytes, so no archive needs to
/// exist on disk.
fn serve_works_fixture(dir: &Path) -> PathBuf {
    let path = dir.join("taiyaku.json");
    std::fs::write(
        &path,
        r#"{"taiyaku":1,"work":{"title":"Serve Works Fixture","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ef56","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the fixture");
    path
}

/// `serve_works` is `serve`'s own database-and-import half, split out
/// (see its doc comment) precisely so this — and the dedup test below —
/// can drive it directly rather than through `serve` itself, which would
/// bind a port and block the test forever the moment this much succeeds.
///
/// This is also where the placeholder-path hazard's fix actually runs in
/// production: every path `serve` is handed reaches
/// `library::canonical_sidecar_path` and `library::import_canonical` through
/// here, so a `Work` this function builds carries the library's *real* slug
/// (`unique_slug`, from the title) rather than the filename-derived slug
/// `taiyaku_serve::work_id` would have given it — which is what makes
/// `taiyaku-serve::works::row_id_for_write`'s `find_row` (keyed on
/// `work.id`) hit the row this same import just wrote, on the very first
/// write a reader makes, rather than minting a second, placeholder one.
#[test]
fn serve_works_imports_the_given_path_and_the_work_carries_the_librarys_slug() {
    let fixture_dir = TempDir::new("serve-works-single");
    let path = serve_works_fixture(&fixture_dir);
    let db = fixture_dir.join("library.db");

    let (library, works) =
        serve_works(std::slice::from_ref(&path), Some(db.to_str().unwrap())).expect("builds works");
    let works = works.snapshot();

    assert_eq!(works.len(), 1, "one path, one work");
    // `slugify("Serve Works Fixture")`: lowercased, each run of other
    // characters becomes one `-`, trimmed — not `works::work_id(&path)`,
    // which would slugify the *filename* `taiyaku` instead. The two are
    // unrelated on purpose (see `library.rs`'s doc comment on the hazard);
    // this pins that `serve_works` uses the library's title-derived one.
    assert_eq!(works[0].id, "serve-works-fixture");
    assert_eq!(works[0].sidecar().editions.len(), 1);

    // And the row really is in the database this call opened, not just in
    // the in-memory `Work` — the property `taiyaku library import` and a
    // later `serve` of the same file both rely on.
    let conn = library.conn();
    let slug: String = conn
        .query_row("SELECT slug FROM work", [], |row| row.get(0))
        .expect("one work row exists");
    assert_eq!(slug, "serve-works-fixture");
}

/// The same file, named twice on one command line — a repeated argument, or two
/// spellings of one path — must not become two independent `Work`s sharing one
/// library row: `Work` is deliberately not `Clone`, precisely because two of
/// them over one document could correct it twice and see two different answers.
/// This is the branch in `serve_work` that finds `work_id` already in
/// `imported` and returns `Ok(None)`.
#[test]
fn serve_works_serves_one_work_when_the_same_path_is_given_twice() {
    let fixture_dir = TempDir::new("serve-works-repeated");
    let path = serve_works_fixture(&fixture_dir);
    let db = fixture_dir.join("library.db");

    let (_library, works) = serve_works(&[path.clone(), path.clone()], Some(db.to_str().unwrap()))
        .expect("builds works");
    let works = works.snapshot();

    assert_eq!(
        works.len(),
        1,
        "the same path twice must not mint two Works over one row"
    );
}

/// The skip above is announced, and the sentence names **both** paths. Two
/// *different* files can import to one work — that is what matching on
/// content means, and a copy of a library under a second path reaches it —
/// so "one of your arguments was dropped" without saying which leaves a
/// reader unable to tell which file the server is reading. Asserted on the
/// sentence rather than through captured stderr, the way
/// `taiyaku-serve`'s `skipping_notice` is.
#[test]
fn the_duplicate_work_notice_names_both_paths() {
    let notice = already_served_notice(
        Path::new("/corpus/copy/taiyaku.json"),
        Path::new("/corpus/original/taiyaku.json"),
    );
    assert!(
        notice.contains("/corpus/copy/taiyaku.json"),
        "the dropped path: {notice}"
    );
    assert!(
        notice.contains("/corpus/original/taiyaku.json"),
        "and the one it is already being served as: {notice}"
    );
}

/// A sidecar at `<dir>/taiyaku.json` that cannot be imported: valid JSON,
/// parses as a `Sidecar`, and names a `hub` no edition in it answers to — so
/// it fails in `identity::content_key`, the way a hand edit that renames an
/// edition and forgets the hub does. Written as a separate fixture rather
/// than by corrupting `serve_works_fixture`'s, since the point of the tests
/// below is that a bad document sits *beside* a good one.
fn unimportable_fixture(dir: &Path) -> PathBuf {
    let path = dir.join("taiyaku.json");
    std::fs::write(
        &path,
        r#"{"taiyaku":1,"work":{"title":"Unimportable","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"bad1","pages":10}]}},
             "hub":"renamed-and-not-updated","alignments":[]}"#,
    )
    .expect("writing the fixture");
    path
}

/// **One work that cannot be imported must not stop the library from serving.**
///
/// Propagating an import failure with `?` from inside `serve_works`'s loop
/// would let a single unreadable or structurally broken `taiyaku.json` abort
/// `taiyaku serve` for every other sidecar on the command line — the reader
/// would lose their whole library to one hand edit, with no way to start
/// until the file was found and fixed.
///
/// The bad path is named on stderr and skipped; every other work is served.
/// Asserted on the payload — which works came back, by id — rather than on
/// the call merely returning `Ok`.
#[test]
fn serve_works_skips_a_work_it_cannot_import_and_serves_the_rest() {
    let fixture_dir = TempDir::new("serve-works-survivor");
    let good = serve_works_fixture(&fixture_dir);
    let fixture_dir = TempDir::new("serve-works-survivor-bad");
    let bad = unimportable_fixture(&fixture_dir);
    let db = fixture_dir.join("library.db");

    let (_library, works) = serve_works(&[bad.clone(), good.clone()], Some(db.to_str().unwrap()))
        .expect("one unimportable work must not abort the start");
    let works = works.snapshot();

    let ids: Vec<&str> = works.iter().map(|w| w.id.as_str()).collect();
    assert_eq!(
        ids,
        vec!["serve-works-fixture"],
        "the good work is served and the bad one is skipped"
    );
}

/// **Two works whose sidecars share a filename are both served.**
/// `taiyaku.json` beside each work is this project's documented convention, so
/// `taiyaku_serve::work_id` — which slugifies the *filename* — gives every
/// work in a real library the same id, and `load_works` refuses the pair
/// outright rather than shadowing one. Off the database it is not a collision
/// at all: the id is `work.slug`, minted from the title by `unique_slug`, and
/// the two coexist.
///
/// The production form of `taiyaku-serve`'s
/// `a_library_serves_many_works_where_load_works_refused_two` — same claim,
/// through the paths a person actually types, and the reason
/// `works::from_library` could be deleted without the property going with it.
#[test]
fn serve_works_serves_two_sidecars_both_named_taiyaku_json() {
    let fixture_dir = TempDir::new("serve-works-shared-name-a");
    let first = serve_works_fixture(&fixture_dir);
    let second_dir = TempDir::new("serve-works-shared-name-b");
    let second = second_dir.join("taiyaku.json");
    // A different title *and* a different hub member digest: the title is what
    // `unique_slug` derives the id from, and the digest is what `content_key`
    // hashes — share the digest and the second import lands on the first
    // work's row instead of a second one.
    std::fs::write(
        &second,
        r#"{"taiyaku":1,"work":{"title":"Second Fixture","reading":"rtl"},
             "editions":{"raw":{"label":"R","members":[
               {"path":"raw/v01.cbz","sha256":"ab12","pages":10}]}},
             "hub":"raw","alignments":[]}"#,
    )
    .expect("writing the second fixture");

    let db = fixture_dir.join("library.db");

    let (_library, works) =
        serve_works(&[first.clone(), second.clone()], Some(db.to_str().unwrap()))
            .expect("two sidecars sharing a filename must both be served");
    let works = works.snapshot();

    let ids: Vec<&str> = works.iter().map(|w| w.id.as_str()).collect();
    assert_eq!(
        ids,
        vec!["serve-works-fixture", "second-fixture"],
        "both works are served, each under the library's title-derived slug \
         rather than the filename they share"
    );
    assert_eq!(
        taiyaku_serve::work_id(&first),
        taiyaku_serve::work_id(&second),
        "and the filename-derived id really would have collided, which is what \
         load_works refuses"
    );
}

/// The other end of the same branch: if *nothing* could be imported there is
/// no library to serve, so this refuses rather than binding a port and
/// serving an empty shelf. The message names how many failed, and each
/// failure has already been named on stderr.
#[test]
fn serve_works_refuses_when_no_work_could_be_imported() {
    let fixture_dir = TempDir::new("serve-works-all-bad");
    let bad = unimportable_fixture(&fixture_dir);
    let db = fixture_dir.join("library.db");

    let err = serve_works(std::slice::from_ref(&bad), Some(db.to_str().unwrap()))
        .expect_err("nothing to serve must be an error");

    assert!(
        err.contains("no work could be served"),
        "the refusal says what happened: {err}"
    );
    assert!(err.contains('1'), "and how many sidecars failed: {err}");
}

/// **C1b, end to end through the real `serve` startup path.** Adding a
/// volume to the hub edition and re-solving is the ordinary case for an
/// ongoing series, and `serve` must start over it:
/// `taiyaku_library::import::reimport`'s doc comment says why `merge_spoke`'s
/// refusal never reaches `serve` as a hard error. This drives
/// `serve_works` directly (see its own doc comment: the split exists
/// precisely so a test can reach the database-and-import half without
/// binding a port), so it is the same code path `serve` itself runs, minus
/// the `tokio::runtime` and the socket.
#[test]
fn serve_works_survives_a_hub_that_gained_a_member() {
    let dir = TempDir::new("serve-works-hub-grows");
    let path = dir.join("taiyaku.json");
    std::fs::write(
        &path,
        r#"{"taiyaku":1,"work":{"title":"Hub Grows","reading":"rtl"},
             "editions":{
               "raw":{"label":"R","members":[
                 {"path":"raw/v01.cbz","sha256":"hh1","pages":10}]},
               "en":{"label":"En","members":[
                 {"path":"en/v01.cbz","sha256":"ee1","pages":10}]}
             },
             "hub":"raw",
             "alignments":[{"from":"raw","to":"en","by":"solver",
               "runs":[{"a":"0-9","b":"0-9"}]}]}"#,
    )
    .expect("writing the fixture");
    let db = dir.join("library.db");

    let (library, works) =
        serve_works(std::slice::from_ref(&path), Some(db.to_str().unwrap())).expect("first start");
    let works = works.snapshot();
    assert_eq!(works.len(), 1);
    assert_eq!(works[0].sidecar().editions["raw"].members.len(), 1);
    // Explicitly dropped before the second `serve_works` call reopens the
    // same database file — `library/tests.rs`'s own idiom for reusing a db
    // path within one test.
    drop(library);
    drop(works);

    // The hub gains a volume and the work is re-solved — same file, same
    // path, a real content_key change underneath it.
    std::fs::write(
        &path,
        r#"{"taiyaku":1,"work":{"title":"Hub Grows","reading":"rtl"},
             "editions":{
               "raw":{"label":"R","members":[
                 {"path":"raw/v01.cbz","sha256":"hh1","pages":10},
                 {"path":"raw/v02.cbz","sha256":"hh2","pages":10}]},
               "en":{"label":"En","members":[
                 {"path":"en/v01.cbz","sha256":"ee1","pages":10}]}
             },
             "hub":"raw",
             "alignments":[{"from":"raw","to":"en","by":"solver",
               "runs":[{"a":"0-9","b":"0-9"}]}]}"#,
    )
    .expect("re-solving over the same fixture");

    let (library, works) = serve_works(std::slice::from_ref(&path), Some(db.to_str().unwrap()))
        .expect("a hub that gained a member must not fail serve's startup");
    let works = works.snapshot();
    assert_eq!(works.len(), 1, "the same work, not a second one");
    assert_eq!(
        works[0].sidecar().editions["raw"].members.len(),
        2,
        "the re-solved hub — the incoming document's, not the stale projection's — is what serve now holds"
    );

    let conn = library.conn();
    let count: i64 = conn
        .query_row("SELECT COUNT(*) FROM work", [], |row| row.get(0))
        .expect("count");
    assert_eq!(count, 1, "no second work was minted");
}

/// `--write` reading an existing `out` that fails for a reason other than
/// "not found" — here, `out` is itself a directory — reports that error
/// rather than reading it as an absent file and trying to create a fresh
/// document over it.
#[test]
fn align_write_reports_a_read_error_other_than_not_found() {
    let scratch = TempDir::new("main-readerr");
    let a = cbz_pages(&scratch, "main-readerr-a.cbz", 3, 1);
    let b = cbz_pages(&scratch, "main-readerr-b.cbz", 3, 60);
    let out = scratch.join("out");
    std::fs::create_dir_all(&out).expect("out exists as a directory, not a file");

    let err = align(&argv(&[
        a.to_str().unwrap(),
        "--",
        b.to_str().unwrap(),
        "--write",
        out.to_str().unwrap(),
        "--name-a",
        "raw",
        "--name-b",
        "en",
    ]))
    .unwrap_err();

    let _ = std::fs::remove_dir_all(&out);
    assert!(
        err.starts_with(&format!("{}: ", out.to_str().unwrap())),
        "{err}"
    );
}

// `main` itself is not tested here, and cannot usefully be: it calls
// `std::process::exit`, which would tear down this whole test binary
// along with every other test running in it, so calling it in-process is
// not an option. The standard escape hatch — `env!("CARGO_BIN_EXE_...")`,
// running the real compiled binary as a subprocess — does not apply
// either: that variable is set by Cargo for a package's *other* test
// targets, not for a `[[bin]]`'s own unit tests, since building this test
// binary and building the `taiyaku` binary it would need to invoke is the
// same `cargo build` step. `main` is four lines that unpack `argv`, call
// `run`, and translate `Err` into a message on stderr and exit code 1;
// every one of those four lines is exercised in `run`'s own tests above,
// and `run` is the whole of what `main` delegates to.

/// §6: **configuring any trusted proxy implies `Secure` on the session
/// cookie.** A proxy in front means TLS terminated there, and a cookie without
/// `Secure` travels in clear over any non-TLS hop behind it.
#[test]
fn a_trusted_proxy_implies_a_secure_cookie() {
    let auth = super::serve_auth(&argv(&["--trusted-proxy", "10.0.0.0/8"]), None).expect("parses");
    assert_eq!(auth.trusted_proxies.len(), 1);
    assert!(auth.secure_cookies);
    assert!(!auth.allow_web_setup);
}

/// And `--insecure-cookies` is the deliberate opt-out for a plain-HTTP
/// deployment on a private network — a separate flag rather than a silent
/// default, because the failure it prevents is invisible: the cookie simply
/// works, and is simply readable.
#[test]
fn insecure_cookies_overrides_that_implication() {
    let auth = super::serve_auth(
        &argv(&["--trusted-proxy", "10.0.0.0/8", "--insecure-cookies"]),
        None,
    )
    .expect("parses");
    assert!(!auth.secure_cookies);
    assert_eq!(auth.trusted_proxies.len(), 1);
}

/// With nothing configured nothing is trusted, and the cookie carries no
/// `Secure` — which is right for `serve` on a laptop over plain HTTP, and is
/// what makes `--trusted-proxy` the thing that changes the deployment's mind.
#[test]
fn no_flags_trusts_nobody() {
    let auth = super::serve_auth(&argv(&[]), None).expect("parses");
    assert!(auth.trusted_proxies.is_empty());
    assert!(!auth.secure_cookies);
    assert!(!auth.allow_web_setup);
}

/// `--demo` lets anybody in, so nothing but the flag itself may turn it on.
#[test]
fn only_the_demo_flag_opens_a_demo() {
    let demo = |args: &[&str]| super::serve_auth(&argv(args), None).expect("parses").demo;
    assert!(demo(&["--demo"]));
    assert!(!demo(&[]));
    assert!(!demo(&["--allow-web-setup"]));
}

/// Repeatable, because one household can sit behind two proxies and a flag that
/// silently kept only the last would be the kind of quiet wrong answer this
/// command's flag handling exists to refuse.
#[test]
fn trusted_proxy_is_repeatable() {
    let auth = super::serve_auth(
        &argv(&[
            "--trusted-proxy",
            "10.0.0.0/8",
            "--trusted-proxy",
            "192.168.1.1",
        ]),
        None,
    )
    .expect("parses");
    assert_eq!(auth.trusted_proxies.len(), 2);
}

/// A range that is not one is refused at startup, naming which — rather than
/// silently trusting nothing and leaving the rate limiter keyed on a proxy's
/// own address for the life of the deployment.
#[test]
fn a_malformed_trusted_proxy_is_refused_by_name() {
    let err = super::serve_auth(&argv(&["--trusted-proxy", "not-a-range"]), None).unwrap_err();
    assert!(err.contains("--trusted-proxy"), "{err}");
    assert!(err.contains("not-a-range"), "{err}");

    let err = super::serve_auth(&argv(&["--trusted-proxy", "10.0.0.0/33"]), None).unwrap_err();
    assert!(err.contains("33"), "{err}");

    let err = super::serve_auth(&argv(&["--trusted-proxy"]), None).unwrap_err();
    assert!(err.contains("needs a CIDR range"), "{err}");
}

/// A container's command is fixed by its image, so a deployment names its
/// proxy in `TAIYAKU_TRUSTED_PROXY`: comma- or space-separated, and implying
/// `Secure` exactly as the flag does.
#[test]
fn trusted_proxy_falls_back_to_the_environment() {
    let auth = super::serve_auth(&argv(&[]), Some("172.17.0.0/16, 198.51.100.9")).expect("parses");
    assert_eq!(auth.trusted_proxies.len(), 2);
    assert!(auth.trusted_proxies[0].contains("172.17.0.5".parse().unwrap()));
    assert!(auth.trusted_proxies[1].contains("198.51.100.9".parse().unwrap()));
    assert!(auth.secure_cookies);
}

/// Any `--trusted-proxy` on the command line replaces the environment's list
/// rather than adding to it — the precedence `--stump-url` already holds over
/// `TAIYAKU_STUMP_URL`.
#[test]
fn a_trusted_proxy_flag_replaces_the_environment() {
    let auth = super::serve_auth(
        &argv(&["--trusted-proxy", "10.0.0.1"]),
        Some("172.17.0.0/16"),
    )
    .expect("parses");
    assert_eq!(auth.trusted_proxies.len(), 1);
    assert!(auth.trusted_proxies[0].contains("10.0.0.1".parse().unwrap()));
    assert!(!auth.trusted_proxies[0].contains("172.17.0.5".parse().unwrap()));
}

/// An empty value, or one of separators alone, trusts nobody — what an Unraid
/// template's blank field hands over.
#[test]
fn an_empty_environment_value_trusts_nobody() {
    for value in ["", " , ,"] {
        let auth = super::serve_auth(&argv(&[]), Some(value)).expect("parses");
        assert!(auth.trusted_proxies.is_empty(), "{value:?}");
        assert!(!auth.secure_cookies, "{value:?}");
    }
}

/// A value that is not a range is refused at startup, naming the variable and
/// the value — the variable, because nothing on the command line was wrong.
#[test]
fn a_malformed_environment_value_is_refused_by_name() {
    let err = super::serve_auth(&argv(&[]), Some("172.17.0.0/16,nonsense")).unwrap_err();
    assert!(err.contains("TAIYAKU_TRUSTED_PROXY"), "{err}");
    assert!(err.contains("nonsense"), "{err}");
}

/// `--dirs` is repeatable, and `TAIYAKU_DIRS` is read only when no flag
/// was given. The variable is passed in rather than read here, so no test
/// sets it for the ones beside it.
#[test]
fn serve_dirs_reads_each_flag_and_the_variable_only_without_one() {
    let paths = |words: &[&str]| words.iter().map(PathBuf::from).collect::<Vec<_>>();

    assert_eq!(super::serve_dirs(&argv(&[]), None), Ok(Vec::new()));
    assert_eq!(
        super::serve_dirs(&argv(&[]), Some("/media:/mnt/user/media 1::/a,b")),
        Ok(paths(&["/media", "/mnt/user/media 1", "/a,b"])),
        "split on colons alone: a path may hold a space or a comma"
    );
    assert_eq!(
        super::serve_dirs(
            &argv(&["--dirs", "/one", "--db", "x.db", "--dirs", "/two"]),
            Some("/media")
        ),
        Ok(paths(&["/one", "/two"])),
        "a flag replaces the variable's list"
    );
    assert!(super::serve_dirs(&argv(&["--dirs"]), None).is_err());
    assert!(super::serve_dirs(&argv(&["--dirs", "--db"]), None).is_err());
    assert!(
        super::serve_dirs(&argv(&["--dirs"]), Some("/media")).is_err(),
        "a flag with no value is refused, not replaced by the variable"
    );
}

/// One entry, an empty entry between two colons, and a variable that is set
/// and empty (what an Unraid template's blank field hands over).
#[test]
fn the_dirs_variable_with_one_entry_an_empty_one_or_none() {
    let paths = |words: &[&str]| words.iter().map(PathBuf::from).collect::<Vec<_>>();

    assert_eq!(
        super::serve_dirs(&argv(&[]), Some("/media")),
        Ok(paths(&["/media"]))
    );
    assert_eq!(
        super::serve_dirs(&argv(&[]), Some("/a::/b")),
        Ok(paths(&["/a", "/b"])),
        "an empty entry is no directory, not the working directory"
    );
    for value in ["", ":", "::"] {
        assert_eq!(
            super::serve_dirs(&argv(&[]), Some(value)),
            Ok(Vec::new()),
            "{value:?}"
        );
    }
}

/// The environment `serve_options` reads, as a lookup over fixed pairs, so a
/// test names the variables it sets and the process's own are never read.
fn an_environment<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
    move |name| {
        pairs
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| (*value).to_string())
    }
}

/// What `serve` hands the server: the directories reach `ServeOptions` from the
/// variable `TAIYAKU_DIRS` by that name and no other, a flag replaces them,
/// and a relative entry is passed as written (the server makes it absolute
/// against its working directory when it reads it).
#[test]
fn serve_options_carries_the_dirs_from_the_flag_or_the_variable() {
    let paths = |words: &[&str]| words.iter().map(PathBuf::from).collect::<Vec<_>>();
    let options = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs)).expect("options")
    };

    assert_eq!(options(&[], &[]).dirs, Vec::<PathBuf>::new());
    assert_eq!(
        options(&[], &[("TAIYAKU_DIRS", "/media:/mnt/b")]).dirs,
        paths(&["/media", "/mnt/b"])
    );
    assert_eq!(
        options(&[], &[("TAIYAKU_DIR", "/x"), ("DIRS", "/y")]).dirs,
        Vec::<PathBuf>::new(),
        "no other name is read"
    );
    assert_eq!(
        options(&["--dirs", "/one"], &[("TAIYAKU_DIRS", "/media")]).dirs,
        paths(&["/one"])
    );
    assert_eq!(
        options(&["--dirs", "shelf/manga"], &[]).dirs,
        paths(&["shelf/manga"]),
        "a relative directory is passed as written"
    );
    assert_eq!(
        options(&[], &[("TAIYAKU_DIRS", "shelf:/abs")]).dirs,
        paths(&["shelf", "/abs"])
    );
    let carried = options(
        &["--addr", "0.0.0.0:9", "--trusted-proxy", "10.0.0.1"],
        &[("TAIYAKU_DIRS", "/media")],
    );
    assert_eq!(carried.addr, "0.0.0.0:9");
    assert_eq!(carried.auth.trusted_proxies.len(), 1);
}

/// A cache cap is a byte count with an optional binary unit in either case,
/// and nothing else: no space, fraction, sign or `B`, and no count whose bytes
/// overflow `u64`.
#[test]
fn cache_size_is_a_byte_count_with_an_optional_binary_unit() {
    assert_eq!(super::cache_size("0"), Some(0));
    assert_eq!(super::cache_size("512"), Some(512));
    assert_eq!(super::cache_size("1K"), Some(1024));
    assert_eq!(super::cache_size("1k"), Some(1024));
    assert_eq!(super::cache_size("3m"), Some(3_145_728));
    assert_eq!(super::cache_size("5G"), Some(5_368_709_120));
    assert_eq!(super::cache_size("2t"), Some(2_199_023_255_552));
    assert_eq!(
        super::cache_size("16777215T"),
        Some(18_446_742_974_197_923_840),
        "the largest count of T that fits"
    );
    for refused in [
        "",
        "G",
        "5GB",
        "5 G",
        "1.5G",
        "-1",
        "+1",
        "5Q",
        "16777216T",
        "18446744073709551616",
    ] {
        assert_eq!(super::cache_size(refused), None, "{refused:?}");
    }
}

/// The cap reaches `ServeOptions` from `--cache-max`, or else from
/// `TAIYAKU_CACHE_MAX`, which is not read at all beside the flag, or else is
/// 10 GiB; and 0 is passed through as no cap.
#[test]
fn serve_options_carries_the_cache_cap_from_the_flag_or_the_variable() {
    let cap = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .expect("options")
            .cache_max
    };

    assert_eq!(cap(&["--cache-max", "5G"], &[]), 5_368_709_120);
    assert_eq!(cap(&[], &[("TAIYAKU_CACHE_MAX", "3M")]), 3_145_728);
    assert_eq!(
        cap(&["--cache-max", "5G"], &[("TAIYAKU_CACHE_MAX", "3M")]),
        5_368_709_120,
        "the flag wins"
    );
    assert_eq!(
        cap(&["--cache-max", "5G"], &[("TAIYAKU_CACHE_MAX", "3Q")]),
        5_368_709_120,
        "the variable beside the flag is not read"
    );
    assert_eq!(cap(&[], &[]), 10_737_418_240, "10 GiB by default");
    assert_eq!(cap(&["--cache-max", "0"], &[]), 0);
}

/// A cap that is not a size is refused, from the flag or the variable, rather
/// than served under the default.
#[test]
fn serve_options_refuses_a_cache_cap_that_is_not_a_size() {
    let refusal = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .err()
            .unwrap_or_else(|| panic!("serve {args:?} with {pairs:?} should have refused"))
    };

    assert_eq!(
        refusal(&["--cache-max", "5GB"], &[]),
        "--cache-max `5GB` is not a size: give a byte count, optionally followed by \
         K, M, G or T, or 0 for no cap"
    );
    assert_eq!(
        refusal(&["--cache-max", "5GB"], &[("TAIYAKU_CACHE_MAX", "3M")]),
        "--cache-max `5GB` is not a size: give a byte count, optionally followed by \
         K, M, G or T, or 0 for no cap",
        "a good variable does not stand in for a bad flag"
    );
    assert_eq!(
        refusal(&[], &[("TAIYAKU_CACHE_MAX", "1.5G")]),
        "TAIYAKU_CACHE_MAX `1.5G` is not a size: give a byte count, optionally followed by \
         K, M, G or T, or 0 for no cap"
    );
    assert_eq!(
        refusal(&[], &[("TAIYAKU_CACHE_MAX", "")]),
        "TAIYAKU_CACHE_MAX `` is not a size: give a byte count, optionally followed by \
         K, M, G or T, or 0 for no cap",
        "set and empty is not unset"
    );
    assert_eq!(
        refusal(&["--cache-max"], &[]),
        "--cache-max needs a size, and nothing followed it"
    );
}

/// The cap on a demo's visitors reaches `ServeOptions` from `--demo-visitors`,
/// or else from `TAIYAKU_DEMO_VISITORS`, which is not read at all beside the
/// flag, or else is 500; and neither turns the demo on.
#[test]
fn serve_options_carries_the_visitor_cap_from_the_flag_or_the_variable() {
    let cap = |args: &[&str], pairs: &[(&str, &str)]| {
        let auth = super::serve_options(&argv(args), &an_environment(pairs))
            .expect("options")
            .auth;
        assert_eq!(auth.demo, args.contains(&"--demo"), "{args:?} {pairs:?}");
        auth.demo_visitors.0
    };
    let set = |value| [("TAIYAKU_DEMO_VISITORS", value)];

    assert_eq!(cap(&["--demo"], &[]), 500, "500 by default");
    assert_eq!(cap(&["--demo"], &set("")), 500, "set and empty is unset");
    assert_eq!(cap(&["--demo"], &set("40")), 40);
    assert_eq!(cap(&[], &set("40")), 40);
    assert_eq!(
        cap(&["--demo-visitors", "7"], &set("40")),
        7,
        "the flag wins"
    );
    assert_eq!(
        cap(&["--demo-visitors", "7"], &set("many")),
        7,
        "the variable beside the flag is not read"
    );
}

/// A cap that is not a whole number above 0 is refused, from the flag or the
/// variable, rather than served under the default.
#[test]
fn serve_options_refuses_a_visitor_cap_that_is_no_number_of_visitors() {
    let refusal = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .err()
            .unwrap_or_else(|| panic!("serve {args:?} with {pairs:?} should have refused"))
    };

    for value in [
        "0",
        "-5",
        "+5",
        "2.5",
        "many",
        " 5",
        "5K",
        "9223372036854775808",
    ] {
        let told = format!("`{value}` is not a number of visitors: give a whole number above 0");
        assert_eq!(
            refusal(&[], &[("TAIYAKU_DEMO_VISITORS", value)]),
            format!("TAIYAKU_DEMO_VISITORS {told}")
        );
        assert_eq!(
            refusal(
                &["--demo-visitors", value],
                &[("TAIYAKU_DEMO_VISITORS", "40")]
            ),
            format!("--demo-visitors {told}"),
            "a good variable does not stand in for a bad flag"
        );
    }
    assert_eq!(
        refusal(&["--demo-visitors"], &[]),
        "--demo-visitors needs a whole number, and nothing followed it"
    );
}

/// The privacy policy's address reaches `ServeOptions` as it was written, from
/// `--demo-privacy-url`, or else from `TAIYAKU_DEMO_PRIVACY_URL`, which is not
/// read at all beside the flag, or else there is none.
#[test]
fn serve_options_carries_the_privacy_url_from_the_flag_or_the_variable() {
    let address = |args: &[&str], pairs: &[(&str, &str)]| {
        let auth = super::serve_options(&argv(args), &an_environment(pairs))
            .expect("options")
            .auth;
        assert_eq!(auth.demo, args.contains(&"--demo"), "{args:?} {pairs:?}");
        auth.demo_privacy_url.map(|url| url.as_str().to_owned())
    };
    let set = |value| [("TAIYAKU_DEMO_PRIVACY_URL", value)];
    let some = |url: &str| Some(url.to_owned());

    assert_eq!(address(&["--demo"], &[]), None, "none by default");
    assert_eq!(
        address(&["--demo"], &set("")),
        None,
        "set and empty is unset"
    );
    for url in [
        "https://demo.example/privacy#visitors",
        "http://192.0.2.1:8080/a?b=c",
        "HTTPS://demo.example",
        "Http://demo.example",
        "https://xn--mnchen-3ya.example/datenschutz#für-gäste",
        "https://demo.example:65535/",
        "https://demo.example:/",
        "https://someone@demo.example:8443/",
        "https://[2001:db8::1]/",
        "https://[2001:db8::1]:8443/",
    ] {
        assert_eq!(address(&["--demo"], &set(url)), some(url));
        assert_eq!(
            address(&["--demo-privacy-url", url], &set("https://other.example")),
            some(url),
            "the flag wins"
        );
        assert_eq!(
            address(&["--demo-privacy-url", url], &set("privacy")),
            some(url),
            "the variable beside the flag is not read"
        );
    }
}

/// Refused from the flag or the variable alike: what a browser would run as a
/// script or look for on this server, and an address whose port or blanks leave
/// a link that opens nothing. The refusal gives the rules likeliest to be
/// broken, since an address can start with https and break another.
#[test]
fn serve_options_refuses_a_privacy_url_that_is_no_web_address() {
    let refusal = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .err()
            .unwrap_or_else(|| panic!("serve {args:?} with {pairs:?} should have refused"))
    };

    for value in [
        "privacy",
        "/privacy",
        "demo.example/privacy",
        "//demo.example/privacy",
        "https:/demo.example",
        "https://",
        "https:///privacy",
        "https://:443/privacy",
        "javascript:alert(1)",
        "javascript://demo.example/%0aalert(1)",
        "ftp://demo.example/privacy",
        "mailto:someone@demo.example",
        " https://demo.example",
        "https://demo.example/a b",
        "https://demo.example/#a b",
        "https://demo.example:99999/",
        "https://demo.example:65536",
        "https://demo.example:abc/",
        "https://demo.example:+80/",
        "https://someone@demo.example:99999/",
        "https://[2001:db8::1]:99999/",
        "https://münchen.example/",
    ] {
        let told = format!(
            "`{value}` is not a web address: give one that starts with http:// or https://, \
             has no blanks, spells its host in plain letters (`xn--` for others) and gives \
             any port as a number up to 65535"
        );
        assert_eq!(
            refusal(&[], &[("TAIYAKU_DEMO_PRIVACY_URL", value)]),
            format!("TAIYAKU_DEMO_PRIVACY_URL {told}")
        );
        assert_eq!(
            refusal(
                &["--demo-privacy-url", value],
                &[("TAIYAKU_DEMO_PRIVACY_URL", "https://demo.example")]
            ),
            format!("--demo-privacy-url {told}"),
            "a good variable does not stand in for a bad flag"
        );
    }
    assert_eq!(
        refusal(&["--demo-privacy-url"], &[]),
        "--demo-privacy-url needs a web address, and nothing followed it"
    );
}

/// The PDF budget reaches `ServeOptions` from `--pdf-memory`, or else from
/// `TAIYAKU_PDF_MEMORY`, which is not read at all beside the flag, or else is
/// 1 GiB.
#[test]
fn serve_options_carries_the_pdf_budget_from_the_flag_or_the_variable() {
    let budget = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .expect("options")
            .pdf_memory
    };

    assert_eq!(budget(&["--pdf-memory", "4G"], &[]), 4_294_967_296);
    assert_eq!(budget(&[], &[("TAIYAKU_PDF_MEMORY", "512m")]), 536_870_912);
    assert_eq!(
        budget(&["--pdf-memory", "4G"], &[("TAIYAKU_PDF_MEMORY", "512M")]),
        4_294_967_296,
        "the flag wins"
    );
    assert_eq!(
        budget(&["--pdf-memory", "4G"], &[("TAIYAKU_PDF_MEMORY", "0")]),
        4_294_967_296,
        "the variable beside the flag is not read"
    );
    assert_eq!(budget(&[], &[]), 1_073_741_824, "1 GiB by default");
    assert_eq!(budget(&[], &[]), taiyaku_read::DEFAULT_PDF_MEMORY);
}

/// A budget that is not a size, or is 0, is refused from the flag or the
/// variable, rather than read under the default.
#[test]
fn serve_options_refuses_a_pdf_budget_that_is_not_a_size_or_is_zero() {
    let refusal = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .err()
            .unwrap_or_else(|| panic!("serve {args:?} with {pairs:?} should have refused"))
    };

    assert_eq!(
        refusal(&["--pdf-memory", "4GB"], &[]),
        "--pdf-memory `4GB` is not a size: give a byte count, optionally followed by \
         K, M, G or T"
    );
    assert_eq!(
        refusal(&["--pdf-memory", "4GB"], &[("TAIYAKU_PDF_MEMORY", "4G")]),
        "--pdf-memory `4GB` is not a size: give a byte count, optionally followed by \
         K, M, G or T",
        "a good variable does not stand in for a bad flag"
    );
    assert_eq!(
        refusal(&[], &[("TAIYAKU_PDF_MEMORY", "1.5G")]),
        "TAIYAKU_PDF_MEMORY `1.5G` is not a size: give a byte count, optionally followed by \
         K, M, G or T"
    );
    assert_eq!(
        refusal(&["--pdf-memory", "0"], &[]),
        "--pdf-memory `0` is not a budget: give a size above 0"
    );
    assert_eq!(
        refusal(&[], &[("TAIYAKU_PDF_MEMORY", "0K")]),
        "TAIYAKU_PDF_MEMORY `0K` is not a budget: give a size above 0"
    );
    assert_eq!(
        refusal(&["--pdf-memory"], &[]),
        "--pdf-memory needs a size, and nothing followed it"
    );
}

/// `serve` itself takes the flag, not only `serve_options`: the flag list
/// `serve` checks first names it.
#[test]
fn serve_takes_the_pdf_budget_flag() {
    assert_eq!(
        serve(&argv(&["--pdf-memory", "0"])).unwrap_err(),
        "--pdf-memory `0` is not a budget: give a size above 0"
    );
}

/// Every command but `serve` takes the budget from the variable alone.
#[test]
fn the_pdf_budget_outside_serve_is_the_variables_or_the_default() {
    assert_eq!(
        super::pdf_memory(None, &an_environment(&[("TAIYAKU_PDF_MEMORY", "4G")])),
        Ok(4_294_967_296)
    );
    assert_eq!(
        super::pdf_memory(None, &an_environment(&[])),
        Ok(taiyaku_read::DEFAULT_PDF_MEMORY)
    );
    assert!(super::pdf_memory(None, &an_environment(&[("TAIYAKU_PDF_MEMORY", "x")])).is_err());
}

/// The dictionaries' directory reaches `ServeOptions` from `--dictionaries`, or
/// else from `TAIYAKU_DICTIONARIES`, where set and empty is none, as unset is.
#[test]
fn serve_options_carries_the_dictionaries_from_the_flag_or_the_variable() {
    let dictionaries = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .expect("options")
            .dictionaries
    };

    assert_eq!(dictionaries(&[], &[]), None);
    assert_eq!(
        dictionaries(&["--dictionaries", "/flag"], &[]),
        Some(PathBuf::from("/flag"))
    );
    assert_eq!(
        dictionaries(&[], &[("TAIYAKU_DICTIONARIES", "/variable")]),
        Some(PathBuf::from("/variable"))
    );
    assert_eq!(
        dictionaries(
            &["--dictionaries", "/flag"],
            &[("TAIYAKU_DICTIONARIES", "/variable")]
        ),
        Some(PathBuf::from("/flag")),
        "the flag wins"
    );
    assert_eq!(
        dictionaries(&[], &[("TAIYAKU_DICTIONARIES", "")]),
        None,
        "set and empty is no directory, not the working directory"
    );
}

/// The usage names the version a build was given, and the workspace's where it
/// was given none: a build argument left out can arrive as an empty string.
#[test]
fn the_version_is_the_one_given_or_the_workspaces() {
    assert_eq!(super::version(Some("1.2.3-rc1")), "1.2.3-rc1");
    assert_eq!(super::version(None), env!("CARGO_PKG_VERSION"));
    assert_eq!(super::version(Some("")), env!("CARGO_PKG_VERSION"));
}

/// `TAIYAKU_FOLDERS` has no alias, and a setting that had an effect must not
/// be dropped silently: whenever the old name holds a value, empty included,
/// `serve_options` refuses it, naming both variables. Neither a `--dirs` nor
/// the new variable beside it excuses it. That the running server refuses
/// before it listens is `serve_refuses_the_old_dirs_variable_before_it_listens`
/// in `tests/cli.rs`.
#[test]
fn serve_options_refuses_the_old_dirs_variable_naming_both() {
    let refusal = |args: &[&str], pairs: &[(&str, &str)]| {
        super::serve_options(&argv(args), &an_environment(pairs))
            .err()
            .unwrap_or_else(|| panic!("serve {args:?} with {pairs:?} should have refused"))
    };
    let renamed =
        "TAIYAKU_FOLDERS was renamed TAIYAKU_DIRS; rename it where the server is configured";

    assert_eq!(refusal(&[], &[("TAIYAKU_FOLDERS", "/media")]), renamed);
    assert_eq!(
        refusal(&[], &[("TAIYAKU_FOLDERS", "")]),
        renamed,
        "set and empty listed nothing, an effect of its own"
    );
    assert_eq!(
        refusal(&["--dirs", "/one"], &[("TAIYAKU_FOLDERS", "/media")]),
        renamed,
        "a flag does not excuse it"
    );
    assert_eq!(
        refusal(
            &[],
            &[("TAIYAKU_DIRS", "/media"), ("TAIYAKU_FOLDERS", "/media")]
        ),
        renamed,
        "nor does the new variable beside it"
    );
}

/// Each variable `serve_options` reads is read under its own name, and nothing
/// is read under another: one table over all four, each set alone.
#[test]
fn serve_options_reads_each_variable_under_its_own_name() {
    let options = |pairs: &[(&str, &str)], args: &[&str]| {
        super::serve_options(&argv(args), &an_environment(pairs))
    };

    let proxied = options(&[("TAIYAKU_TRUSTED_PROXY", "10.0.0.1")], &[]).expect("options");
    assert_eq!(proxied.auth.trusted_proxies.len(), 1);
    assert!(proxied.auth.secure_cookies);
    assert!(
        options(&[("TAIYAKU_TRUSTED_PROXIES", "10.0.0.1")], &[])
            .expect("options")
            .auth
            .trusted_proxies
            .is_empty()
    );

    let with_dirs = options(&[("TAIYAKU_DIRS", "/media")], &[]).expect("options");
    assert_eq!(with_dirs.dirs, vec![PathBuf::from("/media")]);

    let stumped = options(
        &[
            ("TAIYAKU_STUMP_URL", "https://stump.test"),
            ("TAIYAKU_STUMP_KEY", "secret"),
        ],
        &[],
    )
    .expect("options");
    assert!(stumped.stump.is_some());
    assert!(
        options(&[("TAIYAKU_STUMP_URL", "https://stump.test")], &[]).is_err(),
        "a URL alone needs a key, and the key's variable name is the one named"
    );
    assert!(
        options(&[("TAIYAKU_STUMP_KEY", "secret")], &[]).is_err(),
        "a key alone needs a URL"
    );
    assert!(
        options(
            &[
                ("TAIYAKU_STUMP_URL_X", "https://stump.test"),
                ("TAIYAKU_STUMP_KEY_X", "secret"),
            ],
            &[]
        )
        .expect("options")
        .stump
        .is_none(),
        "no other names are read"
    );
}

/// What `serve` refuses `flags` with, on a library and a port of its own.
///
/// A `serve` that did not refuse would open the library and serve until the
/// process ends, so it runs on a thread, and the answer is waited for with a
/// bound that fails with a message. That thread is left behind on the failing
/// path, and ends with the test process.
fn serve_refusal(scratch_label: &str, flags: &[&str]) -> String {
    let scratch = TempDir::new(scratch_label);
    let db = scratch.join("library.db");
    let mut words = vec!["--db", db.to_str().unwrap(), "--addr", "127.0.0.1:0"];
    words.extend_from_slice(flags);
    let args = argv(&words);
    let (sent, heard) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = sent.send(super::serve(&args));
    });
    let answer = heard
        .recv_timeout(std::time::Duration::from_secs(5))
        .unwrap_or_else(|_| {
            panic!(
                "`serve {}` should have refused, but it went on to serve",
                flags.join(" ")
            )
        });
    answer.unwrap_err()
}

/// `serve` knows the flag, and reads it before it opens a library.
#[test]
fn serve_accepts_dirs_and_refuses_one_with_no_directory() {
    let err = serve_refusal("serve-dirs-no-directory", &["--dirs"]);
    assert!(err.contains("--dirs needs a directory"), "{err}");
}

/// The old flag has no alias: it is refused as any flag `serve` does not know
/// is, before a library is opened.
#[test]
fn serve_refuses_the_old_dirs_flag_as_unknown() {
    let err = serve_refusal("serve-old-dirs-flag", &["--folders", "/x"]);
    assert!(err.starts_with("serve has no flag `--folders`;"), "{err}");
}

/// `--web` names a built app, so a directory with no `index.html` is refused
/// before anything binds — naming the directory and what to build.
#[test]
fn web_refuses_a_directory_with_no_index() {
    let scratch = TempDir::new("serve-web-empty");
    let dir = scratch.to_str().unwrap();
    let err = super::web_root(Some(dir)).unwrap_err();
    assert!(err.contains("--web"), "{err}");
    assert!(err.contains(dir), "{err}");
    assert!(err.contains("index.html"), "{err}");
}

/// A directory holding `index.html` is taken as given, and no flag serves no
/// app at all.
#[test]
fn web_accepts_a_built_app_and_is_off_by_default() {
    let scratch = TempDir::new("serve-web-built");
    std::fs::write(scratch.join("index.html"), "<!doctype html>").unwrap();
    assert_eq!(
        super::web_root(Some(scratch.to_str().unwrap())).unwrap(),
        Some(scratch.to_path_buf())
    );
    assert_eq!(super::web_root(None).unwrap(), None);
}

/// `--web` with nothing after it is refused by `option_value`'s own rule.
#[test]
fn serve_refuses_web_with_no_directory() {
    let err = serve(&argv(&["--web"])).unwrap_err();
    assert_eq!(err, "--web needs a directory, and nothing followed it");
}

/// **`Secure` must be reachable without `--trusted-proxy`**, which is the flag
/// about believing `X-Forwarded-For` rather than about TLS.
///
/// The ordinary deployment — `caddy reverse_proxy 127.0.0.1:8484` in front of a
/// loopback server — forwards no address and needs no CIDR, so without this it
/// would configure neither flag and send a thirty-day token with no `Secure`,
/// without anybody passing the documented opt-out.
#[test]
fn secure_cookies_can_be_asked_for_without_trusting_a_proxy() {
    let auth = super::serve_auth(&argv(&["--secure-cookies"]), None).expect("parses");
    assert!(auth.secure_cookies);
    assert!(
        auth.trusted_proxies.is_empty(),
        "asking for Secure must not imply trusting a forwarded address"
    );
}

/// `--insecure-cookies` overrides both ways of asking, so there is exactly
/// one way to end up without `Secure` deliberately.
#[test]
fn insecure_cookies_overrides_an_explicit_request_too() {
    let auth = super::serve_auth(&argv(&["--secure-cookies", "--insecure-cookies"]), None)
        .expect("parses");
    assert!(!auth.secure_cookies);
}

/// A sidecar named *after* a flag is refused rather than silently ignored.
///
/// `paths` is `take_while(|a| !a.starts_with("--"))`, so
/// `serve --db lib.db work/taiyaku.json` reads no paths at all — and an empty
/// list means "serve the whole library" (spec C1 §5.3), so that command line
/// would serve everything instead of the one work it named.
#[test]
fn serve_refuses_a_sidecar_that_follows_a_flag() {
    let err = serve(&argv(&["--db", "/tmp/x.db", "work/taiyaku.json"])).unwrap_err();
    assert!(err.contains("work/taiyaku.json"), "{err}");
    assert!(err.contains("before the flags"), "{err}");
}
