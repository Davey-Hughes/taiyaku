use std::path::PathBuf;

use super::shape::Shape;
use super::*;
use crate::Library;
use crate::scan::Root;

/// One rule row, with the `set_` columns filled in by the builder methods.
fn rule(ordinal: i64, kind: &str, pattern: &str, match_on: &str) -> Rule {
    Rule {
        id: ordinal,
        ordinal,
        enabled: true,
        root_id: None,
        kind: kind.parse().expect("a known rule kind"),
        pattern: pattern.to_string(),
        match_on: match_on.parse().expect("a known match_on"),
        set_edition_key: None,
        set_kind: None,
        set_language: None,
        set_series: None,
        note: None,
    }
}

impl Rule {
    #[cfg(test)]
    fn sets_edition_key(mut self, key: &str) -> Self {
        self.set_edition_key = Some(key.to_string());
        self
    }
    #[cfg(test)]
    fn sets_language(mut self, language: &str) -> Self {
        self.set_language = Some(language.to_string());
        self
    }
    #[cfg(test)]
    fn sets_series(mut self, series: &str) -> Self {
        self.set_series = Some(series.to_string());
        self
    }
}

/// An engine over rules that are all expected to compile.
fn engine_of(rules: &[Rule]) -> Engine {
    let (engine, complaints) = Engine::compile(rules);
    assert!(complaints.is_empty(), "{complaints:?}");
    engine
}

/// A root with nothing configured on it, so the rules alone decide.
fn root() -> Root {
    Root {
        id: 1,
        path: PathBuf::from("/library"),
        edition_key: None,
        default_kind: None,
        default_language: None,
        exclude_globs: None,
        scan_interval_secs: None,
        keeps_documents: false,
        libraries: vec![1],
    }
}

/// Migration 3's four seeded defaults, rule 1 as a store holds it before
/// migration 38 puts the directory rule in its place.
fn defaults() -> Vec<Rule> {
    vec![
        rule(1, "regex", "^(?<series>[^/]+)/", "path"),
        rule(2, "builtin-volume", "", "name"),
        rule(3, "builtin-chapter", "", "name"),
        rule(4, "regex", "^(?<series>.+?)[ _-]+v", "name"),
    ]
}

#[test]
fn a_later_rule_overrides_only_the_fields_it_sets() {
    // §4's headline case: "everything under this root is raw" and "except
    // these are the colour edition" are TWO rules, not four. The second sets
    // `edition_key` and says nothing about language, so the first's language
    // survives.
    let engine = engine_of(&[
        rule(1, "prefix", "", "path")
            .sets_edition_key("raw")
            .sets_language("ja"),
        rule(2, "prefix", "Full Color", "parent").sets_edition_key("colour"),
    ]);

    let plain = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(plain.edition_key.as_deref(), Some("raw"));
    assert_eq!(plain.language.as_deref(), Some("ja"));

    let colour = engine.resolve(&root(), &Shape::default(), "Full Color/Series - v01.cbz");
    assert_eq!(colour.edition_key.as_deref(), Some("colour"));
    assert_eq!(
        colour.language.as_deref(),
        Some("ja"),
        "the later rule set no language, so the earlier one still decides it"
    );
    assert_eq!(colour.provenance[&Field::EditionKey], 2);
    assert_eq!(colour.provenance[&Field::Language], 1);
}

#[test]
fn the_four_defaults_read_a_real_library_path() {
    let engine = engine_of(&defaults());
    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v01 (2019).cbz",
    );

    // Rule 1 takes the directory; rule 4 layers the filename capture over it.
    assert_eq!(resolved.series.as_deref(), Some("Go-Toubun no Hanayome"));
    assert_eq!(resolved.provenance[&Field::Series], 4);
    assert_eq!(resolved.volume, Some(1.0));
    assert_eq!(
        resolved.chapter, None,
        "no chapter marker, and `chapter_number` does not fall back"
    );
}

#[test]
fn a_chapter_file_gets_a_chapter_and_no_volume() {
    let engine = engine_of(&defaults());
    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "Kaguya-sama - Alt Translated/Kaguya-sama - c001.cbz",
    );
    assert_eq!(resolved.chapter, Some(1.0));
    assert_eq!(resolved.volume, None);
}

/// Nothing in this module resolves a Japanese path through the engine at
/// all otherwise — `巻` counts volumes, `話`/`章` count chapters, and
/// `marked_number`'s `after` check is what stops `第69巻.cbz` taking a chapter
/// number too.
#[test]
fn a_japanese_volume_gets_a_volume_and_not_also_a_chapter() {
    let engine = engine_of(&defaults());
    let resolved = engine.resolve(&root(), &Shape::default(), "ワンピース/第69巻.cbz");
    assert_eq!(resolved.volume, Some(69.0));
    assert_eq!(resolved.chapter, None, "巻 counts volumes, not chapters");
}

#[test]
fn a_pattern_that_will_not_compile_is_reported_and_disables_only_itself() {
    // A bad pattern reaches this engine from a text box in C4's editor. It
    // must not take a scan down with it.
    let (engine, complaints) = Engine::compile(&[
        rule(1, "regex", "^(?<series>[^/]+)/", "path"),
        rule(2, "regex", "(unclosed", "name"),
    ]);
    assert_eq!(complaints.len(), 1);
    assert!(complaints[0].contains("rule 2"), "{}", complaints[0]);
    let resolved = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(resolved.series.as_deref(), Some("Series"));
}

/// The test above puts the surviving rule *before* the bad pattern, which an
/// implementation that stopped compiling — or stopped resolving — at the first
/// failure would also pass. This one puts a rule *after* the bad pattern
/// instead, which is the direction that actually distinguishes "disables only
/// itself" from "disables everything from here on".
#[test]
fn a_bad_pattern_does_not_disable_the_rules_that_come_after_it() {
    let (engine, complaints) = Engine::compile(&[
        rule(1, "regex", "^(?<series>[^/]+)/", "path"),
        rule(2, "regex", "(unclosed", "name"),
        rule(3, "builtin-volume", "", "name"),
    ]);
    assert_eq!(complaints.len(), 1, "{complaints:?}");
    let resolved = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(resolved.series.as_deref(), Some("Series"));
    assert_eq!(resolved.volume, Some(1.0));
}

// --- Each test below would fail if the behaviour it names broke: `load`, root
// scoping, disabled rules, the root fallback for `kind`/`language` and the two
// `FromStr` refusals among them. ---

/// `load`'s own SQL — the query, the column order, `ORDER BY ordinal, id` —
/// over the real rows a fresh store holds (migration 3's seeds, migration 38's
/// directory rule in rule 1's place), rather than the hand-built `Vec<Rule>`
/// every test above uses. The `provenance[&Field::Series]` assertions below
/// only hold if the directory rule and rule 4 loaded, and resolving a chapter
/// path only comes back `Some` if rule 3 did — a version of this test that
/// stopped at `series`/`volume` would still pass with only the first two
/// seeded, since `chapter` being `None` there proves nothing: it is `None`
/// whether or not rule 3 exists at all.
#[test]
fn load_reads_the_seeded_defaults_from_a_real_migration() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let (engine, complaints) = Engine::load(&conn).expect("load");
    assert!(complaints.is_empty(), "{complaints:?}");
    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "Go-Toubun no Hanayome/Go-Toubun no Hanayome - v01 (2019).cbz",
    );
    assert_eq!(resolved.series.as_deref(), Some("Go-Toubun no Hanayome"));
    assert_eq!(
        resolved.provenance[&Field::Series],
        4,
        "rule 4's filename capture"
    );
    assert_eq!(resolved.volume, Some(1.0));

    let chapters = [
        "Kaguya-sama - Alt Translated/Kaguya-sama - c001.cbz",
        "Kaguya-sama - Alt Translated/Kaguya-sama - c002.cbz",
    ];
    let chapter_resolved = engine.resolve(&root(), &shape_of(&chapters), chapters[0]);
    assert_eq!(chapter_resolved.chapter, Some(1.0));
    assert_eq!(chapter_resolved.provenance[&Field::Chapter], 3);
    assert_eq!(
        (
            chapter_resolved.series.as_deref(),
            chapter_resolved.provenance[&Field::Series]
        ),
        (Some("Kaguya-sama - Alt Translated"), 5),
        "the directory rule, which migration 38 adds as rule 5"
    );
}

/// The three ways one row can fail to become a [`Rule`] at all — a pattern
/// that will not compile (caught by [`Engine::compile`]), and a `kind` or
/// `match_on` string outside the fixed vocabulary (caught by `load` itself,
/// before a `Rule` exists to hand to `compile`) — each report their own
/// complaint naming their own row, and none of them stops the one good row
/// from working.
#[test]
fn load_reports_a_bad_pattern_and_an_unrecognised_kind_or_match_on_and_skips_only_those_rows() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute("DELETE FROM rule", [])
        .expect("clear the seeded defaults");
    conn.execute(
        "INSERT INTO rule (id, ordinal, kind, pattern, match_on) VALUES
         (1, 1, 'regex', '^(?<series>[^/]+)/', 'path'),
         (2, 2, 'regex', '(unclosed', 'name'),
         (3, 3, 'bogus-kind', '', 'name'),
         (4, 4, 'regex', '^(?<series>.+)$', 'bogus-match-on')",
        [],
    )
    .expect("insert");

    let (engine, complaints) = Engine::load(&conn).expect("load");
    assert_eq!(complaints.len(), 3, "{complaints:?}");
    assert!(
        complaints.iter().any(|c| c.contains("rule 2")),
        "{complaints:?}"
    );
    assert!(
        complaints.iter().any(|c| c.contains("rule 3")),
        "{complaints:?}"
    );
    assert!(
        complaints.iter().any(|c| c.contains("rule 4")),
        "{complaints:?}"
    );

    let resolved = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(resolved.series.as_deref(), Some("Series"));
}

/// `root_id` of `None` means every root; `Some(id)` scopes a rule to one.
#[test]
fn a_rule_scoped_to_one_root_does_not_apply_to_another() {
    let mut scoped = rule(1, "prefix", "", "path");
    scoped.root_id = Some(1);
    scoped.set_series = Some("Scoped".to_string());
    let engine = engine_of(&[scoped]);

    let root_one = root();
    let mut root_two = root();
    root_two.id = 2;

    assert_eq!(
        engine
            .resolve(&root_one, &Shape::default(), "Series/Series - v01.cbz")
            .series
            .as_deref(),
        Some("Scoped")
    );
    assert_eq!(
        engine
            .resolve(&root_two, &Shape::default(), "Series/Series - v01.cbz")
            .series,
        None,
        "the rule is scoped to root 1 and this is root 2"
    );
}

/// A path with no parent component (a file directly under the root) matches
/// on the empty string rather than panicking or falling back to the whole
/// path.
#[test]
fn a_root_level_file_matches_on_an_empty_parent_name() {
    let mut catches_everything = rule(1, "prefix", "", "parent");
    catches_everything.set_series = Some("Everything".to_string());
    let mut only_inside_a_directory = rule(2, "prefix", "Series", "parent");
    only_inside_a_directory.set_series = Some("Nested".to_string());
    let engine = engine_of(&[catches_everything, only_inside_a_directory]);

    let resolved = engine.resolve(&root(), &Shape::default(), "notes.7z");
    assert_eq!(
        resolved.series.as_deref(),
        Some("Everything"),
        "an empty-pattern prefix rule still matches the empty parent name"
    );
    assert_eq!(
        resolved.provenance[&Field::Series],
        1,
        "the second rule's non-empty pattern does not match an empty parent"
    );
}

/// [`MatchOn::Parent`] is the parent directory's **own name**, not the
/// parent's full path and not the whole `rel_path` — the distinction
/// `MatchOn`'s doc comment states.
///
/// The test above cannot see it: its fixture is `notes.7z`, where the whole
/// path and the parent name are one component and the empty string
/// respectively, and an implementation that handed back `rel_path` untouched
/// passes it — the empty pattern matches everything and `"Series"` matches
/// neither. Both directions are asserted here because each catches the other
/// half: a `parent` rule must fire for a file whose parent is deeper than the
/// root, and must **not** fire for a file that merely lives somewhere under a
/// directory of that name. The second is the one with consequences — a
/// `parent`-scoped rule deciding for every file whose whole path begins with
/// the pattern is a rule silently applied to a subtree instead of a directory.
#[test]
fn a_parent_rule_matches_the_parents_own_name_and_not_the_whole_path() {
    let mut colour = rule(1, "prefix", "Full Color", "parent");
    colour.set_series = Some("Colour".to_string());
    let engine = engine_of(&[colour]);

    assert_eq!(
        engine
            .resolve(
                &root(),
                &Shape::default(),
                "Series/Full Color/Series - v01.cbz"
            )
            .series
            .as_deref(),
        Some("Colour"),
        "the parent directory is named `Full Color`, whatever sits above it"
    );
    assert_eq!(
        engine
            .resolve(
                &root(),
                &Shape::default(),
                "Full Color/Chapters/Series - v01.cbz"
            )
            .series,
        None,
        "the parent here is `Chapters`; a `parent` rule must not reach a whole subtree"
    );
}

/// A [`RuleKind::Prefix`] pattern is a **prefix**, per its own doc comment,
/// not a substring.
///
/// `a_later_rule_overrides_only_the_fields_it_sets` above is the closest thing,
/// and it cannot see this: its pattern is `"Full Color"` against a parent that
/// is exactly `"Full Color"`, where prefix and substring agree. The cost of the
/// difference is not cosmetic — a one-click "this directory is the colour
/// edition" rule whose pattern is `Color` would capture every series with
/// `Color` anywhere in its path — and it is the predicate `proposals::resolves`
/// rests on: it asks this engine what a candidate rule would decide, so the
/// predicate below is the only one there is.
#[test]
fn a_prefix_rule_matches_a_prefix_and_not_a_substring() {
    let mut mid_path = rule(1, "prefix", "Color", "path");
    mid_path.set_series = Some("Should never appear".to_string());
    let engine = engine_of(&[mid_path]);

    assert_eq!(
        engine
            .resolve(&root(), &Shape::default(), "Full Color/Series - v01.cbz")
            .series,
        None,
        "`Color` appears mid-path; a prefix rule must not match there"
    );
    assert_eq!(
        engine
            .resolve(&root(), &Shape::default(), "Color Edition/Series - v01.cbz")
            .series
            .as_deref(),
        Some("Should never appear"),
        "and the same rule does match where the path really does start with it"
    );
}

/// [`Engine::compile`]'s own doc promises `ordinal` order **regardless of
/// what order a caller hands rules in**.
///
/// Both halves of its `(ordinal, id)` key matter for the same reason: layering
/// is what makes "everything under this root is raw" and
/// "except these are colour" two rules rather than four, and layering in the
/// wrong order is an exception that stops overriding the general case.
#[test]
fn compile_sorts_by_ordinal_regardless_of_the_order_it_is_handed() {
    let mut second = rule(1, "prefix", "", "path");
    second.ordinal = 2;
    second.set_series = Some("Second".to_string());
    let mut first = rule(2, "prefix", "", "path");
    first.ordinal = 1;
    first.set_series = Some("First".to_string());

    // Handed in reverse ordinal order, which is what `compile` being `pub`
    // makes possible and what its doc says it copes with.
    let engine = engine_of(&[second, first]);
    let resolved = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(
        resolved.series.as_deref(),
        Some("Second"),
        "ordinal 2 applies after ordinal 1 and therefore decides"
    );
    assert_eq!(resolved.provenance[&Field::Series], 1);
}

/// The `id` half of `compile`'s `(ordinal, id)` key, which the sort above
/// cannot see: `sort_by_key` is stable, so with `ordinal` alone two rules
/// sharing an ordinal keep whatever order the caller handed them in —
/// unspecified, and liable to flip a library's structure with no input
/// change.
#[test]
fn two_rules_sharing_an_ordinal_break_the_tie_on_id() {
    let mut higher_id = rule(2, "prefix", "", "path");
    higher_id.ordinal = 1;
    higher_id.set_series = Some("Higher id".to_string());
    let mut lower_id = rule(1, "prefix", "", "path");
    lower_id.ordinal = 1;
    lower_id.set_series = Some("Lower id".to_string());

    let engine = engine_of(&[higher_id, lower_id]);
    let resolved = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(
        resolved.series.as_deref(),
        Some("Higher id"),
        "the tie breaks on id, so rule 2 applies last and decides"
    );
    assert_eq!(resolved.provenance[&Field::Series], 2);
}

/// `load`'s `ORDER BY ordinal, id`, which is **not** what puts the engine in
/// order — [`Engine::compile`] re-sorts. With `compile`'s own sort pinned
/// above, the query's one observable effect is the order rows are read in, and
/// complaints are what shows it: `load` pushes one per row it cannot turn into
/// a [`Rule`], as it meets them.
///
/// Both bad rows are bad *kinds* rather than bad patterns on purpose — a
/// pattern complaint comes from `compile`, after every row has been read, and
/// would be ordered by `compile`'s sort rather than by this query.
#[test]
fn load_reads_rows_in_ordinal_order_and_complains_in_that_order() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute("DELETE FROM rule", [])
        .expect("clear the seeded defaults");
    conn.execute(
        "INSERT INTO rule (id, ordinal, kind, pattern, match_on) VALUES
         (1, 1, 'regex', '^(?<series>[^/]+)/', 'path'),
         (2, 2, 'bogus-kind', '', 'name'),
         (3, 3, 'another-bogus-kind', '', 'name')",
        [],
    )
    .expect("insert");

    let (_, complaints) = Engine::load(&conn).expect("load");
    assert_eq!(complaints.len(), 2, "{complaints:?}");
    assert!(complaints[0].starts_with("rule 2:"), "{complaints:?}");
    assert!(complaints[1].starts_with("rule 3:"), "{complaints:?}");
}

/// A disabled rule never matches — but [`Engine::compile`] still attempts
/// its pattern, so a bad one is still named in the complaints rather than
/// going quiet the moment someone unchecks it in the editor.
#[test]
fn a_disabled_rule_never_matches_but_a_bad_pattern_in_it_is_still_reported() {
    let mut off = rule(1, "prefix", "", "path");
    off.enabled = false;
    off.set_series = Some("Should never appear".to_string());
    let engine = engine_of(&[off]);
    assert_eq!(
        engine
            .resolve(&root(), &Shape::default(), "Series/Series - v01.cbz")
            .series,
        None
    );

    let mut off_and_broken = rule(1, "regex", "(unclosed", "path");
    off_and_broken.enabled = false;
    let (_, complaints) = Engine::compile(&[off_and_broken]);
    assert_eq!(complaints.len(), 1, "{complaints:?}");
}

/// Fields no rule decides fall back to the root's own `edition_key`,
/// `default_kind` and `default_language` columns, recorded as the sentinel
/// rule id `0` — distinguishable from `series`, which has no root column to
/// fall back to and so is left with no provenance entry at all.
#[test]
fn fields_no_rule_decides_fall_back_to_the_roots_own_defaults() {
    let mut generous_root = root();
    generous_root.edition_key = Some("official".to_string());
    generous_root.default_kind = Some("manga".to_string());
    generous_root.default_language = Some("ja".to_string());

    let engine = engine_of(&[]);
    let resolved = engine.resolve(&generous_root, &Shape::default(), "Series/Series - v01.cbz");

    assert_eq!(resolved.edition_key.as_deref(), Some("official"));
    assert_eq!(resolved.kind.as_deref(), Some("manga"));
    assert_eq!(resolved.language.as_deref(), Some("ja"));
    assert_eq!(resolved.provenance[&Field::EditionKey], 0);
    assert_eq!(resolved.provenance[&Field::Kind], 0);
    assert_eq!(resolved.provenance[&Field::Language], 0);
    assert_eq!(
        resolved.series, None,
        "no rule set it and the root has no series default column to fall back to"
    );
    assert!(!resolved.provenance.contains_key(&Field::Series));
}

/// The other half of the fallback: it applies to fields **no rule decided**,
/// and must leave the ones a rule did decide alone.
///
/// This pins the `is_none()` guard on each of the fallback's three arms. A
/// root's own `edition_key` overwriting the one a rule explicitly chose would
/// be two editions of one work silently merged into one, which is the outcome
/// `apply_set_columns` exists to make possible in the first place. All three
/// arms are covered here, because they are three copies of one shape and a test
/// for one of them proves nothing about the other two.
#[test]
fn a_roots_default_does_not_overwrite_a_field_a_rule_decided() {
    let mut generous_root = root();
    generous_root.edition_key = Some("official".to_string());
    generous_root.default_kind = Some("manga".to_string());
    generous_root.default_language = Some("ja".to_string());

    let mut decides_everything = rule(1, "prefix", "", "path");
    decides_everything.set_edition_key = Some("colour".to_string());
    decides_everything.set_kind = Some("artbook".to_string());
    decides_everything.set_language = Some("en".to_string());

    let engine = engine_of(&[decides_everything]);
    let resolved = engine.resolve(&generous_root, &Shape::default(), "Series/Series - v01.cbz");

    assert_eq!(resolved.edition_key.as_deref(), Some("colour"));
    assert_eq!(resolved.kind.as_deref(), Some("artbook"));
    assert_eq!(resolved.language.as_deref(), Some("en"));
    assert_eq!(
        resolved.provenance[&Field::EditionKey],
        1,
        "the rule decided it, so the rule is what provenance names — not the root's sentinel 0"
    );
    assert_eq!(resolved.provenance[&Field::Kind], 1);
    assert_eq!(resolved.provenance[&Field::Language], 1);
}

/// A `BuiltinVolume` row carrying a stray `set_series` (nothing stops one: the
/// schema has no `CHECK` on that column, and `import_json` does not reject one
/// either) is not reported as able to decide `Field::Series`, a field
/// [`Engine::resolve`] can never actually set for that kind.
/// `fields_settable_by` gates its four `set_*` checks on
/// [`kind_applies_set_columns`], the identical predicate `resolve` gates its
/// own `apply_set_columns` call on, so the two cannot drift apart.
#[test]
fn fields_settable_by_ignores_a_stray_set_column_a_builtin_rules_kind_can_never_apply() {
    let mut stray_volume_rule = rule(1, "builtin-volume", "", "name");
    stray_volume_rule.set_series = Some("stray".to_string());

    let fields = fields_settable_by(&stray_volume_rule);

    assert_eq!(
        fields,
        std::collections::BTreeSet::from([Field::Volume]),
        "a BuiltinVolume rule can only ever decide Volume — its stray set_series column must \
         not be reported as settable, or `preview::rows_for`'s near-miss check would demand \
         Series be undecided or root-decided before calling a genuine Volume miss a near-miss \
         at all: {fields:?}"
    );

    // The other builtin kind, held to the same.
    let mut stray_chapter_rule = rule(1, "builtin-chapter", "", "name");
    stray_chapter_rule.set_kind = Some("stray".to_string());

    let fields = fields_settable_by(&stray_chapter_rule);

    assert_eq!(
        fields,
        std::collections::BTreeSet::from([Field::Chapter]),
        "a BuiltinChapter rule can only ever decide Chapter — its stray set_kind column must \
         not be reported as settable: {fields:?}"
    );
}

/// The layout's rule decides a series and a language and no other field, a
/// stray `set_*` column included; its chapter mark is no field.
#[test]
fn fields_settable_by_names_the_layouts_series_and_language() {
    let mut layout = rule(5, "builtin-titletree", "", "path");
    layout.set_edition_key = Some("stray".to_owned());

    assert_eq!(
        fields_settable_by(&layout),
        std::collections::BTreeSet::from([Field::Series, Field::Language])
    );
}

/// The rule for issues gives a book its issue, and takes a volume, a chapter
/// and a series off it.
#[test]
fn fields_settable_by_names_what_the_rule_for_issues_clears() {
    assert_eq!(
        fields_settable_by(&rule(5, "builtin-issue", "", "name")),
        std::collections::BTreeSet::from([
            Field::Series,
            Field::Volume,
            Field::Chapter,
            Field::Issue
        ])
    );
}

/// A `regex` rule's `edition` and `title` captures, and the rule that a
/// capture which will not parse as a number sets nothing rather than
/// erroring.
#[test]
fn a_regex_rule_sets_edition_and_title_captures_and_ignores_a_capture_that_will_not_parse() {
    let engine = engine_of(&[rule(
        1,
        "regex",
        r"^(?<edition>[a-z]+)-(?<title>[^-]+)-(?<volume>[a-z]+)\.cbz$",
        "path",
    )]);
    let resolved = engine.resolve(&root(), &Shape::default(), "raw-My Great Title-abc.cbz");
    assert_eq!(resolved.edition_key.as_deref(), Some("raw"));
    assert_eq!(resolved.title.as_deref(), Some("My Great Title"));
    assert_eq!(resolved.provenance[&Field::EditionKey], 1);
    assert_eq!(resolved.provenance[&Field::Title], 1);
    assert_eq!(
        resolved.volume, None,
        "the volume capture matched `abc`, which does not parse as a number"
    );
    assert!(!resolved.provenance.contains_key(&Field::Volume));
}

/// **`fields_settable_by`'s own `RuleKind::Regex` arm names each of the five
/// recognised captures by hand — `apply_captures`'s own five, one call to
/// `resolved.set`/`set_number` apiece.** The test just above drives
/// `edition`/`title` only, and only through `Engine::resolve`, which runs
/// `apply_captures` directly and never touches this function at all — the two
/// are independent implementations of the same five names, one dynamic and one
/// static, and this test compares them.
#[test]
fn fields_settable_by_names_every_capture_a_regex_rule_recognises() {
    let names_every_field = rule(
        1,
        "regex",
        r"(?<series>a)(?<edition>b)(?<title>c)(?<volume>d)(?<chapter>e)",
        "name",
    );

    let fields = fields_settable_by(&names_every_field);

    assert_eq!(
        fields,
        std::collections::BTreeSet::from([
            Field::Series,
            Field::EditionKey,
            Field::Title,
            Field::Volume,
            Field::Chapter,
        ]),
        "a regex rule naming all five recognised captures must report all five as settable: \
         {fields:?}"
    );
}

#[test]
fn rule_kind_and_match_on_refuse_a_string_outside_their_fixed_vocabulary() {
    assert!("bogus".parse::<RuleKind>().is_err());
    assert!("nowhere".parse::<MatchOn>().is_err());
}

/// The seven kinds and the value the `rule.kind` column holds for each.
const KINDS: [(RuleKind, &str); 7] = [
    (RuleKind::Prefix, "prefix"),
    (RuleKind::Regex, "regex"),
    (RuleKind::BuiltinVolume, "builtin-volume"),
    (RuleKind::BuiltinChapter, "builtin-chapter"),
    (RuleKind::BuiltinSeries, "builtin-series"),
    (RuleKind::BuiltinTitletree, "builtin-titletree"),
    (RuleKind::BuiltinIssue, "builtin-issue"),
];

/// [`replace_all`] writes a kind's `Display` to the column [`read`] parses it
/// from, so each of the seven must come back as itself.
#[test]
fn every_rule_kind_reads_back_from_the_string_it_writes() {
    assert_eq!(RuleKind::ALL, KINDS.map(|(kind, _)| kind));
    for (kind, column) in KINDS {
        assert_eq!(kind.to_string(), column);
        assert_eq!(column.parse::<RuleKind>(), Ok(kind), "{column}");
    }
}

/// A numeric capture that will not parse sets nothing rather than erroring —
/// pinned above. String captures need the same guard against a different
/// failure: `(?<series>x*)` matches successfully and captures the empty
/// string whenever the pattern matches at all, and letting that set
/// `series = Some("")` would erase an earlier rule's real,
/// directory-derived name rather than leaving it alone.
#[test]
fn an_empty_string_capture_does_not_overwrite_an_earlier_rules_value() {
    let mut names_the_series = rule(1, "prefix", "", "path");
    names_the_series.set_series = Some("Real Series".to_string());
    let matches_but_captures_nothing = rule(2, "regex", r"^(?<series>x*)Series", "name");

    let engine = engine_of(&[names_the_series, matches_but_captures_nothing]);
    let resolved = engine.resolve(&root(), &Shape::default(), "Series/Series - v01.cbz");
    assert_eq!(resolved.series.as_deref(), Some("Real Series"));
    assert_eq!(
        resolved.provenance[&Field::Series],
        1,
        "rule 2 matched but its capture was empty, so it never took over provenance"
    );
}

// -- export_json / import_json ----------------------------------------------

/// §4: "Rules export and import as JSON, so a layout scheme can be shared or
/// moved between hosts." Two independently-migrated libraries seed the same
/// defaults with different row ids — SQLite hands out ids in insertion
/// order regardless, but nothing here should rely on that — so this is the
/// property that actually matters: importing one library's export into
/// another and exporting *that* produces the identical document, `id` and
/// all, because `id` is not part of it.
#[test]
fn rules_export_and_import_round_trip() {
    let first = Library::open_in_memory().expect("open");
    let json = export_json(&first.conn()).expect("export");

    let second = Library::open_in_memory().expect("open");
    import_json(&second.conn(), &json).expect("import");

    assert_eq!(export_json(&second.conn()).expect("export"), json);
}

/// A fresh library's export is exactly the six seeded defaults, the
/// directory rule in seeded rule 1's place and the rule for issues last —
/// pinned so the round trip above is proven against real content and not
/// against two empty tables agreeing with nothing.
#[test]
fn a_fresh_librarys_export_names_the_six_seeded_defaults() {
    let library = Library::open_in_memory().expect("open");
    let json = export_json(&library.conn()).expect("export");
    for pattern in [
        r#""kind": "builtin-series""#,
        r#""kind": "builtin-volume""#,
        r#""kind": "builtin-chapter""#,
        r#""pattern": "^(?<series>.+?)[ _-]+v""#,
        r#""kind": "builtin-titletree""#,
        r#""kind": "builtin-issue""#,
    ] {
        assert!(json.contains(pattern), "{pattern} missing from {json}");
    }
    assert!(
        !json.contains("\"id\""),
        "the row id is this database's own and must not appear: {json}"
    );
}

/// [`export_json`]'s own `ORDER BY rule.ordinal, rule.id`, which the round
/// trip above cannot see: it compares one export against another, so a
/// reversal is symmetric and both sides agree on it. The consequence of
/// missing it is not cosmetic — an exported layout scheme reimports with its
/// layering inverted, so every exception a person wrote stops overriding the
/// general rule it was written against.
///
/// Parsed rather than pattern-matched on the text, so this pins the order of
/// the *rules* rather than the order of some substring that happens to
/// appear in them.
#[test]
fn an_export_is_ordered_by_ordinal_so_a_reimport_layers_the_same_way() {
    let library = Library::open_in_memory().expect("open");
    let json = export_json(&library.conn()).expect("export");
    let exported: Vec<RuleJson> = serde_json::from_str(&json).expect("the export parses back");

    let ordinals: Vec<i64> = exported.iter().map(|rule| rule.ordinal).collect();
    assert_eq!(
        ordinals,
        vec![1, 2, 3, 4, 5, 6],
        "the six seeded defaults, ascending — a descending export reimports inverted"
    );
}

/// **Replaces the rule set rather than appending to it.** An import that
/// doubled the seeded defaults would layer each one over itself, which
/// is harmless today and is exactly the kind of thing that stops being
/// harmless once someone edits a default — see this function's own doc
/// comment.
#[test]
fn importing_the_same_json_twice_does_not_double_the_rule_set() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let json = export_json(&conn).expect("export");
    let before: i64 = conn
        .query_row("SELECT count(*) FROM rule", [], |r| r.get(0))
        .expect("count");

    import_json(&conn, &json).expect("first import");
    import_json(&conn, &json).expect("second import");

    let after: i64 = conn
        .query_row("SELECT count(*) FROM rule", [], |r| r.get(0))
        .expect("count");
    assert_eq!(
        before, after,
        "importing the same rule set twice must replace, not append"
    );
}

/// A document that does not even parse must not touch what is already
/// there — the "atomic, and in that order" half of `import_json`'s own doc
/// comment: `json` is parsed before `rule` is ever cleared.
#[test]
fn a_malformed_import_leaves_the_existing_rule_set_untouched() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before: i64 = conn
        .query_row("SELECT count(*) FROM rule", [], |r| r.get(0))
        .expect("count");

    let err = import_json(&conn, "not json").unwrap_err();
    assert!(err.contains("parsing"), "{err}");

    let after: i64 = conn
        .query_row("SELECT count(*) FROM rule", [], |r| r.get(0))
        .expect("count");
    assert_eq!(
        before, after,
        "a document that does not parse must leave the existing rules alone"
    );
}

/// **The hazard `#[serde(deny_unknown_fields)]` on `RuleJson` exists to
/// close.** A document carrying `"root_id"`, a field `RuleJson` does not have,
/// must be refused rather than imported with its rule unscoped: a rule scoped
/// to one root would otherwise come back scoped to every root.
#[test]
fn importing_a_stale_document_with_root_id_refuses_rather_than_widening_scope() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before = export_json(&conn).expect("export");

    let json = r#"[
        {"ordinal": 1, "enabled": true, "root_id": 3, "kind": "prefix",
         "pattern": "", "match_on": "path", "set_edition_key": null,
         "set_kind": null, "set_language": null,
         "set_series": "Scoped Series", "note": null}
    ]"#;

    let err = import_json(&conn, json).unwrap_err();
    assert!(err.contains("parsing"), "{err}");

    assert_eq!(
        export_json(&conn).expect("export"),
        before,
        "a stale root_id document must not touch the existing rule set at all"
    );
}

/// An edited rule set actually takes effect: importing a single narrow
/// `prefix` rule replaces the seeded defaults with just that one, and the
/// engine `Engine::load` builds from it resolves accordingly — the point of
/// export/import existing at all, proven end to end rather than only at the
/// JSON layer.
#[test]
fn an_imported_rule_set_is_what_engine_load_builds_from() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let json = r#"[
        {"ordinal": 1, "enabled": true, "root_path": null, "kind": "prefix",
         "pattern": "", "match_on": "path", "set_edition_key": null,
         "set_kind": null, "set_language": null,
         "set_series": "Everything Is One Series", "note": null}
    ]"#;

    import_json(&conn, json).expect("import");

    let (engine, complaints) = Engine::load(&conn).expect("load");
    assert!(complaints.is_empty(), "{complaints:?}");
    let resolved = engine.resolve(&root(), &Shape::default(), "Anything/At/All.cbz");
    assert_eq!(
        resolved.series.as_deref(),
        Some("Everything Is One Series"),
        "the imported rule, not the defaults it replaced, must be what resolves"
    );
}

/// A rule scoped to a root round-trips onto **whichever local row currently
/// holds that path**, never a bare `root_id` carried across from wherever it
/// was exported — see `RuleJson`'s own doc comment. A fresh `Library::open_in_memory`
/// has no rows in `root` at all, so this adds one with a real, canonicalisable
/// path — `add_root` requires one to exist — the same way a real caller would.
#[test]
fn a_root_scoped_rule_resolves_onto_the_local_root_at_the_same_path() {
    let dir = crate::tests::tempdir("rules-root-scoped");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let added = crate::scan::add_root(&conn, dir.path()).expect("adds a root");

    let json = format!(
        r#"[
            {{"ordinal": 1, "enabled": true, "root_path": {:?}, "kind": "prefix",
              "pattern": "", "match_on": "path", "set_edition_key": null,
              "set_kind": null, "set_language": null,
              "set_series": "Scoped Series", "note": null}}
        ]"#,
        added.path.display()
    );

    import_json(&conn, &json).expect("import");

    let stored_root_id: Option<i64> = conn
        .query_row("SELECT root_id FROM rule", [], |r| r.get(0))
        .expect("reads the written rule");
    assert_eq!(
        stored_root_id,
        Some(added.id),
        "the path resolved to this library's own root id, not a number carried across"
    );

    // And the export of that row names the path again, not the id — the
    // whole point of the round trip.
    let exported = export_json(&conn).expect("export");
    assert!(
        exported.contains(&added.path.display().to_string()),
        "{exported}"
    );
    assert!(
        !exported.contains("root_id"),
        "the field is root_path, never root_id: {exported}"
    );
}

/// The refusal half: a rule scoped to a root this library does not have must
/// not silently widen to every root, and must not hand a person SQLite's own
/// foreign-key error either. `import_json`'s own "atomic, and in that order"
/// doc comment is what this pins — the existing rule set survives untouched.
#[test]
fn importing_a_rule_scoped_to_an_unknown_root_refuses_and_leaves_the_rule_set_untouched() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before = export_json(&conn).expect("export");

    let json = r#"[
        {"ordinal": 1, "enabled": true, "root_path": "/nowhere/this/library/has",
         "kind": "prefix", "pattern": "", "match_on": "path",
         "set_edition_key": null, "set_kind": null, "set_language": null,
         "set_series": "Scoped Series", "note": null}
    ]"#;

    let err = import_json(&conn, json).unwrap_err();
    assert!(err.contains("/nowhere/this/library/has"), "{err}");
    assert!(err.contains("ordinal 1"), "{err}");

    assert_eq!(
        export_json(&conn).expect("export"),
        before,
        "a rule naming an unknown root must not touch the existing rule set at all"
    );
}

/// A rules file from another build may hold a kind this one does not read, and
/// the refusal is all its owner has to correct it by: the rule, the kind it
/// holds and every kind it could hold instead.
#[test]
fn importing_a_rule_of_an_unknown_kind_lists_every_kind_and_leaves_the_rule_set_untouched() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before = export_json(&conn).expect("export");

    let json = r#"[
        {"ordinal": 7, "enabled": true, "root_path": null, "kind": "bogus-kind",
         "pattern": "", "match_on": "path", "set_edition_key": null,
         "set_kind": null, "set_language": null,
         "set_series": null, "note": null}
    ]"#;

    let err = import_json(&conn, json).unwrap_err();
    let kinds = KINDS.map(|(_, column)| column).join(", ");
    assert_eq!(
        err,
        format!("rule at ordinal 7: unknown rule kind \"bogus-kind\": this build reads {kinds}")
    );

    assert_eq!(
        export_json(&conn).expect("export"),
        before,
        "a rule of an unknown kind must not touch the existing rule set at all"
    );
}

/// `replace_all`'s own doc claims atomicity: its delete, updates and
/// inserts are atomic, and roll back together with an outer transaction
/// where one is open.
///
/// **`root_id: Some(9999)` is the failure.** No such root exists, and every
/// connection this crate hands out enforces foreign keys
/// (`crate::tests::every_connection_enforces_foreign_keys`), so the `INSERT`
/// for that one new rule refuses. Where it sits in the proposed list does not
/// matter: `replace_all`'s three-pass structure runs every `DELETE`, then every
/// `UPDATE`, then every `INSERT`, so the one insert this test makes always runs
/// last regardless of list position — placing it "in the middle" was only ever
/// a fact about the `Vec`, never about execution order.
///
/// **The list also genuinely drops the last seeded rule**, not only adds the
/// bad one — a proposed list that only *adds* a rule never issues a real
/// `DELETE` at all, so every write it makes is either a harmless same-value
/// `UPDATE` or the one `INSERT` that fails, and there is nothing for a broken
/// rollback to leave half-applied. Dropping a rule for real gives the
/// `DELETE` something to do — without the atomic scope, that `DELETE` and
/// every `UPDATE`, both of which run ahead of the `INSERT` pass, would
/// already have landed by the time the bad `INSERT` fails, leaving `rule`
/// short one seeded row and without the new one either — neither the old
/// set nor the new one.
///
/// The bare-connection case: nothing else is open, so `replace_all`'s own
/// `Nested` scope takes the real-transaction branch.
#[test]
fn replace_all_leaves_the_rule_set_untouched_when_an_insert_mid_list_is_refused() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let original = read(&conn).expect("reading the seeded rules").0;
    assert!(
        original.len() >= 2,
        "the seeded defaults, so there is a real middle to insert into"
    );

    // Drops the last seeded rule for real, and adds a doomed new one in the
    // middle of what remains — see the doc comment above for why both
    // matter to what this test actually proves.
    let mut proposed = original[..original.len() - 1].to_vec();
    proposed.insert(
        proposed.len() / 2,
        Rule {
            id: 0,
            root_id: Some(9999),
            ..rule(50, "prefix", "", "path")
        },
    );

    let err = replace_all(&conn, &proposed).expect_err("root 9999 does not exist");
    assert!(err.contains("FOREIGN KEY"), "{err}");

    assert_eq!(
        read(&conn).expect("reading after the refusal").0,
        original,
        "a refused write partway through the list must leave `rule` byte-identical to what it \
         held before — not the seeded rows minus the one this call meant to drop, and not a \
         half-applied mix of the kept rows and the new one that landed before the bad one"
    );
}

/// The other branch of the same property: called with an outer transaction
/// already open — exactly how [`crate::preview::preview`] calls it, nested
/// inside its own rollback — `replace_all`'s scope takes the `SAVEPOINT` arm
/// instead, and a mid-list refusal there must roll back no further than this
/// call's own writes, leaving both the outer transaction usable and the rule
/// set as this call found it.
///
/// Drops the last seeded rule for real, same as the bare-connection test
/// above and for the same reason: with nothing genuinely deleted, every
/// write this call makes ahead of the bad `INSERT` is a same-value `UPDATE`,
/// which leaves nothing for a broken `SAVEPOINT` rollback to prove itself
/// against.
#[test]
fn replace_all_leaves_the_rule_set_untouched_when_an_insert_mid_list_is_refused_inside_a_transaction()
 {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let original = read(&conn).expect("reading the seeded rules").0;

    let mut proposed = original[..original.len() - 1].to_vec();
    proposed.insert(
        proposed.len() / 2,
        Rule {
            id: 0,
            root_id: Some(9999),
            ..rule(50, "prefix", "", "path")
        },
    );

    let outer = conn.unchecked_transaction().expect(
        "opening an outer transaction, so replace_all's own scope takes the SAVEPOINT \
                 branch rather than the real-transaction one",
    );
    let err = replace_all(&outer, &proposed).expect_err("root 9999 does not exist");
    assert!(err.contains("FOREIGN KEY"), "{err}");
    outer
        .query_row("SELECT 1", [], |r| r.get::<_, i64>(0))
        .expect("the outer transaction must still be open and usable after the nested refusal");
    outer
        .commit()
        .expect("committing the outer transaction, which held no write of its own");

    assert_eq!(
        read(&conn).expect("reading after the refusal").0,
        original,
        "a refused write partway through the list must leave `rule` byte-identical to what it \
         held before, even nested inside a transaction that itself went on to commit"
    );
}

/// **A kept row's own `UPDATE` actually has to run.** Every other test
/// that checks a kept rule's columns after a replace proposes that rule back
/// *unchanged* — `replace_all_preserves_the_ids_it_is_given_and_mints_only_for_the_rest`
/// included, just below — so `kept[&5] == &first` there is satisfied whether
/// or not the `UPDATE … WHERE id = ?12` loop runs at all: the row already
/// held those values before this call, and a no-op `UPDATE` on a row already
/// holding the proposed values is indistinguishable from a skipped one. This
/// proposes a *changed* field for a kept row and reads it back, which the no-op
/// case cannot satisfy by accident.
#[test]
fn replace_all_writes_a_kept_rules_changed_field_not_only_its_unchanged_id() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let seeded = read(&conn).expect("reading the seeded rules").0;

    let mut changed = seeded.clone();
    changed[0].pattern = "changed-by-this-test".to_string();

    replace_all(&conn, &changed).expect("replace_all over a list with one changed field");

    let after = read(&conn).expect("reading after the replace").0;
    let kept = after
        .iter()
        .find(|r| r.id == seeded[0].id)
        .expect("the kept row still exists under its own id");
    assert_eq!(
        kept.pattern, "changed-by-this-test",
        "a kept row's own UPDATE must actually run — the row continuing to exist under the same \
         id is not proof its columns were rewritten: {kept:?}"
    );
}

/// The id contract over a real save, not a hand-built `States` map: a real id
/// is kept, `0` is minted a fresh one, and a rule dropped from the list loses
/// its row. A new rule sits between two kept ones, the seeded first and rule 4
/// (the interleaving [`replace_all`]'s doc argues about), so minting by list
/// position rather than by `id == 0` fails, as it would not with every new rule
/// at the end. Dropping seeded rule `2` pins gone, not merely un-kept. Keeping
/// the last seeded rule holds the highest id, so the minted id is one no row
/// had and writing it under a dropped row's id fails.
#[test]
fn replace_all_preserves_the_ids_it_is_given_and_mints_only_for_the_rest() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let seeded = read(&conn).expect("reading the seeded rules").0;
    assert_eq!(
        seeded.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![5, 2, 3, 4, 6, 7],
        "the six seeded defaults, by id — the fixture this test's own reasoning depends on"
    );

    let first = seeded[0].clone();
    let rule_4 = seeded[3].clone();
    let new_rule = Rule {
        id: 0,
        ..rule(50, "prefix", "brand-new", "path")
    };
    let proposed = vec![first.clone(), new_rule, rule_4.clone(), seeded[5].clone()];

    replace_all(&conn, &proposed).expect("replace_all over a valid list");

    let after = read(&conn).expect("reading after the replace").0;
    assert_eq!(
        after.iter().map(|r| r.id).collect::<Vec<_>>(),
        vec![5, 4, 7, 8],
        "rules 5, 4 and 7 must keep exactly the ids they came in with, the new rule must be \
         minted the next id after the highest one this call was told to keep, and rule 2, \
         dropped from the list entirely, must be gone rather than merely unmatched"
    );

    let kept: std::collections::BTreeMap<i64, &Rule> = after.iter().map(|r| (r.id, r)).collect();
    assert_eq!(
        kept[&5], &first,
        "rule 5's own columns must be exactly what was proposed for it, not merely its id"
    );
    assert_eq!(
        kept[&4], &rule_4,
        "rule 4's own columns must be exactly what was proposed for it, not merely its id"
    );
    assert_eq!(
        kept[&7], &seeded[5],
        "rule 7's own columns must be exactly what was proposed for it, not merely its id"
    );
    assert_eq!(
        kept[&8].pattern, "brand-new",
        "the minted rule must hold the new rule's own content"
    );
}

/// A kept row's identity is not just its final id matching — it must never
/// have been deleted at all, or `ON DELETE SET NULL` already fired and
/// re-inserting under the same id cannot undo it. Exercised through
/// `proposal.created_rule_id` directly, one level below
/// `preview::tests::a_preview_of_the_librarys_own_unchanged_rules_reports_no_reopens`,
/// which pins the same property through [`crate::preview::preview`]'s own
/// `Impact` instead.
#[test]
fn replace_all_over_an_unchanged_rule_never_nulls_a_proposals_created_rule_id() {
    use crate::scan;

    let dir = crate::tests::tempdir("replace-all-keeps-created-rule-id");
    scan::tests::write_archive(
        &dir.path()
            .join("Go-Toubun no Hanayome")
            .join("Go-Toubun no Hanayome - v01.cbz"),
        3,
    );
    scan::tests::write_archive(
        &dir.path()
            .join("Go-Toubun no Hanayome - Full Color Edition")
            .join("Go-Toubun no Hanayome - Full Color Edition - v01.cbz"),
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adding the root");
    scan::scan_root(&conn, &root).expect("scanning the root");
    crate::derive::derive(&conn).expect("the first derive, which raises the edition-of proposal");
    let proposal = crate::proposals::open(&conn, 0.0)
        .expect("reading open proposals")
        .into_iter()
        .find(|p| p.kind == "edition-of")
        .expect("the fixture's two titles raise exactly one edition-of proposal");
    crate::proposals::accept(&conn, proposal.id).expect("accepting the proposal");

    let created_rule_id: Option<i64> = conn
        .query_row(
            "SELECT created_rule_id FROM proposal WHERE id = ?1",
            [proposal.id],
            |r| r.get(0),
        )
        .expect("reading the proposal's created_rule_id");
    assert!(
        created_rule_id.is_some(),
        "accept must have recorded the rule it wrote"
    );

    // Exactly what a save through C4's editor sends when nobody touched
    // anything: the library's own current rule list, read back and handed
    // straight to `replace_all`.
    let current = read(&conn).expect("reading the current rules").0;
    replace_all(&conn, &current).expect("replace_all over an unchanged list");

    let created_rule_id_after: Option<i64> = conn
        .query_row(
            "SELECT created_rule_id FROM proposal WHERE id = ?1",
            [proposal.id],
            |r| r.get(0),
        )
        .expect("reading created_rule_id after the no-op replace");
    assert_eq!(
        created_rule_id_after, created_rule_id,
        "replacing the rule set with the exact list already in the database must not clear the \
         accepted proposal's created_rule_id — its rule's row must never have been deleted at \
         all"
    );
    assert_eq!(
        crate::proposals::states(&conn).expect("reading proposal states")[&proposal.id],
        "accepted",
        "and the proposal itself must still read accepted, not reopened"
    );
}

/// `import_json` replaces the whole rule set through `replace_all`'s own
/// `DELETE FROM rule`, which orphans `created_rule_id` (`ON DELETE SET NULL`)
/// on any proposal an accepted, now-dropped rule had answered. Importing a
/// document that predates an accept must reopen that proposal rather than leave
/// it reading `accepted` with a `created_rule_id` of `NULL`, and must report
/// the ids it reopened.
#[test]
fn importing_a_rule_set_that_drops_an_accepted_rule_reopens_its_proposal() {
    use crate::scan;

    let dir = crate::tests::tempdir("import-json-reopens-orphaned-accept");
    scan::tests::write_archive(
        &dir.path()
            .join("Go-Toubun no Hanayome")
            .join("Go-Toubun no Hanayome - v01.cbz"),
        3,
    );
    scan::tests::write_archive(
        &dir.path()
            .join("Go-Toubun no Hanayome - Full Color Edition")
            .join("Go-Toubun no Hanayome - Full Color Edition - v01.cbz"),
        3,
    );
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let root = scan::add_root(&conn, dir.path()).expect("adding the root");
    scan::scan_root(&conn, &root).expect("scanning the root");
    crate::derive::derive(&conn).expect("the first derive, which raises the edition-of proposal");

    // The rule set exactly as it stood before the accept below — the
    // document `import_json` will be handed to reproduce "importing this
    // now drops the rule the accept minted."
    let pre_accept_json = export_json(&conn).expect("exporting the pre-accept rule set");

    let proposal = crate::proposals::open(&conn, 0.0)
        .expect("reading open proposals")
        .into_iter()
        .find(|p| p.kind == "edition-of")
        .expect("the fixture's two titles raise exactly one edition-of proposal");
    crate::proposals::accept(&conn, proposal.id).expect("accepting the proposal");
    assert_eq!(
        crate::proposals::states(&conn).expect("reading proposal states")[&proposal.id],
        "accepted",
        "the accept itself must have landed, or this test proves nothing"
    );

    let reopened = import_json(&conn, &pre_accept_json).expect("importing the pre-accept rule set");

    assert_eq!(
        reopened,
        vec![proposal.id],
        "import_json must report the exact proposal its own import just reopened"
    );
    assert_eq!(
        crate::proposals::states(&conn).expect("reading proposal states")[&proposal.id],
        "open",
        "the proposal must read open again, not stranded as accepted with nothing deciding it"
    );
    let created_rule_id: Option<i64> = conn
        .query_row(
            "SELECT created_rule_id FROM proposal WHERE id = ?1",
            [proposal.id],
            |r| r.get(0),
        )
        .expect("reading the proposal's created_rule_id");
    assert_eq!(
        created_rule_id, None,
        "the rule the accept minted is genuinely gone — reimporting an older document must not \
         resurrect it under the old id"
    );
}

/// A nonzero id naming no row this table currently holds must be refused — a
/// caller bug, per this function's own doc comment, not a legitimate
/// "adopt this identity" request: left alone, the `UPDATE ... WHERE id = 77`
/// this function issues for it would match no row, its rows-affected count
/// silently discarded, and the caller's rule would be dropped on the floor
/// rather than refused. C4's save path handing back an id from a stale editor
/// is exactly what it exists to catch.
#[test]
fn replace_all_refuses_a_nonzero_id_that_names_no_existing_row() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let original = read(&conn).expect("reading the seeded rules").0;

    let mut proposed = original.clone();
    proposed.push(Rule {
        id: 77,
        ..rule(50, "prefix", "", "path")
    });

    let err = replace_all(&conn, &proposed).expect_err("id 77 names no existing rule");
    assert!(err.contains('7'), "{err}");
    assert!(err.contains("no such rule exists to keep"), "{err}");

    assert_eq!(
        read(&conn).expect("reading after the refusal").0,
        original,
        "a refused replace must leave `rule` exactly as it found it — not silently applying \
         every rule that was fine and dropping only the one naming an unknown id"
    );
}

/// Two rules sharing one nonzero id must be refused atomically, not resolved by
/// silent last-write-wins — exactly the outcome this function's own doc comment
/// says it refuses.
#[test]
fn replace_all_refuses_two_rules_sharing_one_nonzero_id() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let original = read(&conn).expect("reading the seeded rules").0;
    let first = original[0].clone();
    assert_eq!(
        first.id, 5,
        "the fixture this test's own reasoning depends on"
    );

    let mut proposed = original.clone();
    proposed.push(Rule {
        pattern: "second-copy".to_string(),
        ..first.clone()
    });

    let err = replace_all(&conn, &proposed).expect_err("rule 5 is named twice");
    assert!(err.contains('5'), "{err}");
    assert!(err.contains("named more than once"), "{err}");

    assert_eq!(
        read(&conn).expect("reading after the refusal").0,
        original,
        "a refused replace must leave `rule` exactly as it found it — rule 5's pattern must not \
         have become \"second-copy\", the silent last-write-wins this guard exists to prevent"
    );
}

// --- `create`, `update`, `delete`: single-row CRUD ---

/// A rule with every column that can hold a non-default value set to one —
/// `root_id`, `set_kind` and `set_language` included.
///
/// `library_with_two_competing_rules`'s pair leaves `root_id`, `set_kind` and
/// `set_language` all `None` — so a version of `update` whose guard on any of
/// those three is unconditional (always writing
/// `patch.<field>.unwrap_or(None)` whether `patch` named it or not) writes
/// `None` over `None`, indistinguishable from correct. A fixture rule has to
/// hold a real value on each of them before a test can tell "left alone" from
/// "silently rewritten" apart.
fn fully_specified_rule(conn: &Connection) -> Rule {
    let dir = crate::tests::tempdir("rules-fully-specified");
    let root = crate::scan::add_root(conn, dir.path()).expect("adding a root for root_id");
    let id = create(
        conn,
        &NewRule {
            ordinal: Some(10),
            enabled: true,
            root_id: Some(root.id),
            kind: RuleKind::Regex,
            pattern: "^(?<series>.+)/".to_string(),
            match_on: MatchOn::Path,
            set_edition_key: Some("raw".to_string()),
            set_kind: Some("manga".to_string()),
            set_language: Some("ja".to_string()),
            set_series: Some("Series".to_string()),
            note: Some("every column set, for the patch-leaves-it-alone tests".to_string()),
        },
    )
    .expect("creating the fully specified fixture rule");
    read(conn)
        .expect("reading the fixture rule back")
        .0
        .into_iter()
        .find(|r| r.id == id)
        .expect("the just-created rule")
}

/// [`fully_specified_rule`] gives a rule real values on `root_id`, `set_kind`
/// and `set_language`, so a patch naming a different field has something to
/// actually preserve.
///
/// Making the `root_id`, `set_kind` or `set_language` guard unconditional —
/// each on its own — must turn this test red: the field goes back to `NULL`
/// even though the patch never named it.
#[test]
fn updating_one_field_leaves_root_id_set_kind_and_set_language_alone() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before = fully_specified_rule(&conn);

    update(
        &conn,
        before.id,
        &RulePatch {
            pattern: Some("changed/".to_string()),
            ..Default::default()
        },
    )
    .unwrap();

    let after = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == before.id)
        .unwrap();
    assert_eq!(after.pattern, "changed/", "the one field the patch named");
    assert_eq!(
        after.root_id, before.root_id,
        "root_id must survive an unrelated patch"
    );
    assert_eq!(
        after.set_kind, before.set_kind,
        "set_kind must survive an unrelated patch"
    );
    assert_eq!(
        after.set_language, before.set_language,
        "set_language must survive an unrelated patch"
    );
    // The remaining columns, to the same standard.
    assert_eq!(after.kind, before.kind);
    assert_eq!(after.match_on, before.match_on);
    assert_eq!(after.note, before.note);
    assert_eq!(after.ordinal, before.ordinal);
    assert_eq!(after.set_edition_key, before.set_edition_key);
    assert_eq!(after.set_series, before.set_series);
    assert_eq!(after.enabled, before.enabled);
}

/// The `Option<Option<T>>` trap, exercised on a second nullable column.
/// `clearing_a_nullable_column_sets_it_to_null_rather_than_leaving_it_alone`,
/// below, only ever clears `set_series` — a `String` column — and a version
/// of `update` that always writes `Some(Some(_))`-shaped values reads
/// identically to a correct one on that one field alone. `root_id` is an
/// `i64` column instead, so this confirms the same `Option<Option<_>>`
/// plumbing clears a non-string nullable column too, and leaves an unrelated
/// one alone while doing it.
#[test]
fn clearing_root_id_sets_it_to_null_and_leaves_set_kind_alone() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before = fully_specified_rule(&conn);
    assert!(
        before.root_id.is_some(),
        "the fixture must give root_id a real value to clear"
    );

    update(
        &conn,
        before.id,
        &RulePatch {
            root_id: Some(None),
            ..Default::default()
        },
    )
    .unwrap();

    let after = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == before.id)
        .unwrap();
    assert_eq!(after.root_id, None);
    assert_eq!(
        after.set_kind, before.set_kind,
        "a patch clearing root_id must leave a different nullable column, set_kind, alone"
    );
}

/// C4 §1: a rule written by an accepted proposal is marked as such, and
/// deleting it reopens the proposal it came from — the other end of C3 §3's
/// `proposal.created_rule_id`. Without this the two screens each hold half of
/// a reversible action and neither can complete it.
///
/// `list`'s items are [`crate::proposals::ListedProposal`], which wraps
/// `.proposal` rather than exposing `state`/`created_rule_id` at the top
/// level, and `crate::proposals::Filter` has no `Default` impl, so the filter
/// is spelled out by hand below.
#[test]
fn deleting_a_proposal_written_rule_reopens_its_proposal() {
    let (fixture, _base_rules) = crate::tests::library_with_an_accepted_proposal();
    let conn = fixture.conn();
    let accepted = crate::proposals::list(
        &conn,
        &crate::proposals::Filter {
            state: Some("accepted".to_string()),
            kind: None,
            min_score: 0.0,
        },
    )
    .unwrap()
    .into_iter()
    .map(|listed| listed.proposal)
    .next()
    .expect("the fixture accepted one proposal");
    let rule_id = accepted.created_rule_id.expect("acceptance wrote a rule");

    let deleted = delete(&conn, rule_id).unwrap();

    assert!(deleted.existed);
    assert_eq!(deleted.reopened_proposals, vec![accepted.id]);
    let after = crate::proposals::lookup(&conn, accepted.id)
        .unwrap()
        .unwrap();
    assert_eq!(after.state, "open");
}

/// A rule nothing ever accepted has no proposal to reopen — `delete` must
/// still remove it, and must report `reopened_proposals: vec![]` rather
/// than inventing one.
#[test]
fn deleting_a_rule_no_proposal_ever_wrote_removes_it_without_reopening_anything() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let id = read(&conn).unwrap().0[0].id;

    let deleted = delete(&conn, id).unwrap();

    assert!(deleted.existed);
    assert_eq!(deleted.reopened_proposals, Vec::<i64>::new());
    assert!(
        read(&conn).unwrap().0.iter().all(|r| r.id != id),
        "the deleted rule must actually be gone"
    );
}

/// An id naming no rule at all is `existed: false`, not an error — the same
/// "report it rather than pretend" contract [`update`] makes for a patch.
#[test]
fn deleting_an_absent_rule_reports_it_rather_than_erroring() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    let deleted = delete(&conn, 9_999).unwrap();

    assert!(!deleted.existed);
    assert_eq!(deleted.reopened_proposals, Vec::<i64>::new());
}

/// `proposals::accept_with` can write one rule that answers several proposals
/// at once — a widened rule, `proposals::Resolution`'s "resolves 6 more" — and
/// `unaccept` reopens every one of them, keyed on the rule rather than on any
/// single proposal id. `delete` has to report all of them, not just the
/// lowest-numbered one: a caller told `reopened_proposals: [5]` when the rule
/// actually answered `[5, 9]` would tell a person deleting a widened rule that
/// they reopened one question when they reopened two.
#[test]
fn deleting_a_widened_rule_reports_and_reopens_every_proposal_it_answered() {
    let dir = crate::tests::tempdir("rules-widened-accept");
    crate::scan::tests::write_archive(
        &dir.path()
            .join("Go-Toubun no Hanayome")
            .join("Go-Toubun no Hanayome - v01.cbz"),
        3,
    );
    crate::scan::tests::write_archive(
        &dir.path()
            .join("Go-Toubun no Hanayome - Full Color Edition")
            .join("Go-Toubun no Hanayome - Full Color Edition - v01.cbz"),
        3,
    );
    crate::scan::tests::write_archive(
        &dir.path()
            .join("Kaguya-sama wa Kokurasetai")
            .join("Kaguya-sama wa Kokurasetai - v01.cbz"),
        3,
    );
    crate::scan::tests::write_archive(
        &dir.path()
            .join("Kaguya-sama wa Kokurasetai - Full Color Edition")
            .join("Kaguya-sama wa Kokurasetai - Full Color Edition - v01.cbz"),
        3,
    );

    let db = Library::open_in_memory().expect("open");
    let conn = db.conn();
    let root = crate::scan::add_root(&conn, dir.path()).expect("adding the root");
    crate::scan::scan_root(&conn, &root).expect("scanning the root");
    crate::derive::derive(&conn).expect("the first derive, which raises both edition-of proposals");

    let open = crate::proposals::open(&conn, 0.0)
        .expect("reading open proposals")
        .into_iter()
        .filter(|p| p.kind == "edition-of")
        .collect::<Vec<_>>();
    assert_eq!(
        open.len(),
        2,
        "the fixture's two titles each raise one edition-of proposal: {open:?}"
    );
    let first = &open[0];
    let mut rule = crate::proposals::preview(&conn, first.id).expect("preview");
    rule.kind = "regex".to_string();
    rule.pattern = "^(?<series>.+) - Full Color Edition/".to_string();
    rule.root_id = None;

    let rule_id = match crate::proposals::accept_with(&conn, first.id, &rule) {
        Ok(crate::proposals::Offer::Made(rule_id)) => rule_id,
        other => panic!("the widened accept: {other:?}"),
    };
    let accepted_ids: Vec<i64> = conn
        .prepare("SELECT id FROM proposal WHERE created_rule_id = ?1 ORDER BY id")
        .unwrap()
        .query_map([rule_id], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(
        accepted_ids.len(),
        2,
        "both edition-of proposals point at the one widened rule"
    );

    let deleted = delete(&conn, rule_id).unwrap();

    assert!(deleted.existed);
    assert_eq!(
        deleted.reopened_proposals, accepted_ids,
        "every proposal the widened rule answered, not only the first"
    );
    for id in accepted_ids {
        let after = crate::proposals::lookup(&conn, id).unwrap().unwrap();
        assert_eq!(after.state, "open", "proposal {id} must be reopened too");
    }
}

/// Reordering is a patch of `ordinal`, and it changes what derivation
/// produces — per-field layering asserted, not assumed.
#[test]
fn swapping_two_rules_ordinals_changes_the_derived_structure() {
    let fixture = crate::tests::library_with_two_competing_rules();
    let conn = fixture.conn();
    let rules = read(&conn).unwrap().0;
    let before = crate::preview::grouping(&conn).unwrap();

    update(
        &conn,
        rules[0].id,
        &RulePatch {
            ordinal: Some(rules[1].ordinal),
            ..Default::default()
        },
    )
    .unwrap();
    update(
        &conn,
        rules[1].id,
        &RulePatch {
            ordinal: Some(rules[0].ordinal),
            ..Default::default()
        },
    )
    .unwrap();
    crate::derive::derive(&conn).unwrap();

    assert_ne!(crate::preview::grouping(&conn).unwrap(), before);
}

/// A patch of one field leaves the others alone.
#[test]
fn a_patch_changes_only_the_fields_it_names() {
    let fixture = crate::tests::library_with_two_competing_rules();
    let conn = fixture.conn();
    let before = read(&conn).unwrap().0[0].clone();

    update(
        &conn,
        before.id,
        &RulePatch {
            enabled: Some(false),
            ..Default::default()
        },
    )
    .unwrap();

    let after = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == before.id)
        .unwrap();
    assert!(!after.enabled);
    assert_eq!(after.pattern, before.pattern);
    assert_eq!(after.set_series, before.set_series);
}

/// The trap `RulePatch`'s nullable columns exist to name:
/// `Some(Some(value))` sets a nullable column, leaving the patch field
/// altogether `None` leaves it alone, and `Some(None)` clears it back to
/// NULL — the only way a rule stops setting a field it used to. A test that
/// only ever patches with `Some(Some(_))` cannot tell that apart from a
/// version of `update` that writes every column regardless of what `patch`
/// actually named, since "set it" and "always rewrite it" look identical on
/// a column already holding the value being set.
#[test]
fn clearing_a_nullable_column_sets_it_to_null_rather_than_leaving_it_alone() {
    let fixture = crate::tests::library_with_two_competing_rules();
    let conn = fixture.conn();
    let rules = read(&conn).unwrap().0;
    let with_series = rules
        .iter()
        .find(|r| r.set_series.is_some())
        .expect("the fixture's first rule sets series");

    update(
        &conn,
        with_series.id,
        &RulePatch {
            set_series: Some(None),
            ..Default::default()
        },
    )
    .unwrap();

    let after = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == with_series.id)
        .unwrap();
    assert_eq!(after.set_series, None);
    assert_eq!(
        after.set_edition_key, with_series.set_edition_key,
        "a patch clearing one nullable column must leave a different nullable column, \
         set_edition_key, exactly where it found it"
    );
}

/// Patching a rule that does not exist is `false`, not an error and not a
/// silently created row.
#[test]
fn patching_an_absent_rule_reports_it_rather_than_creating_one() {
    let fixture = crate::tests::library_with_two_competing_rules();
    let conn = fixture.conn();
    let before = read(&conn).unwrap().0.len();

    let changed = update(
        &conn,
        9_999,
        &RulePatch {
            enabled: Some(false),
            ..Default::default()
        },
    )
    .unwrap();

    assert!(!changed);
    assert_eq!(read(&conn).unwrap().0.len(), before);
}

/// A patch naming nothing at all still has to answer whether `id` exists —
/// `update`'s own empty-`SET`-list special case, pinned directly rather than
/// left to whichever branch happens to run.
#[test]
fn an_entirely_empty_patch_reports_whether_the_row_exists_without_changing_anything() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let before = read(&conn).unwrap().0;
    let id = before[0].id;

    let changed = update(&conn, id, &RulePatch::default()).unwrap();

    assert!(changed);
    assert_eq!(read(&conn).unwrap().0, before);
}

/// `create`'s own headline decision, pinned directly: a rule with no
/// `ordinal` named appends past whatever the table already holds rather
/// than landing at the front of the layering order.
#[test]
fn creating_without_an_ordinal_appends_past_the_current_maximum() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let max_before = read(&conn)
        .unwrap()
        .0
        .iter()
        .map(|r| r.ordinal)
        .max()
        .expect("the seeded defaults give this a real maximum to be one past");

    let id = create(
        &conn,
        &NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: RuleKind::Prefix,
            pattern: "Anything/".to_string(),
            match_on: MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .unwrap();

    let created = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == id)
        .unwrap();
    assert!(
        created.ordinal > max_before,
        "a new rule with no ordinal named must sort after every rule already in the table, not \
         at ordinal 0 — got ordinal {}, max before was {max_before}",
        created.ordinal
    );
}

/// `create`'s own doc comment names the hazard: a bare `MAX(ordinal) + 1`
/// overflows the moment a rule already sits at `i64::MAX` — exactly what
/// `crate::proposals::accept_with`'s own `COALESCE(MAX(ordinal), 4) + 1` does.
/// `create` guards the identical computation with `i64::saturating_add` rather
/// than a bare `+`, so a rule already at `i64::MAX` gives the next one
/// `i64::MAX` too.
#[test]
fn creating_past_the_maximum_ordinal_saturates_rather_than_overflowing() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    create(
        &conn,
        &NewRule {
            ordinal: Some(i64::MAX),
            enabled: true,
            root_id: None,
            kind: RuleKind::Prefix,
            pattern: "Ceiling/".to_string(),
            match_on: MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .unwrap();

    let id = create(
        &conn,
        &NewRule {
            ordinal: None,
            enabled: true,
            root_id: None,
            kind: RuleKind::Prefix,
            pattern: "PastTheCeiling/".to_string(),
            match_on: MatchOn::Path,
            set_edition_key: None,
            set_kind: None,
            set_language: None,
            set_series: None,
            note: None,
        },
    )
    .unwrap();

    let created = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == id)
        .unwrap();
    assert_eq!(
        created.ordinal,
        i64::MAX,
        "one past i64::MAX saturates at i64::MAX rather than panicking or wrapping"
    );
}

/// The rest of what `create` writes, over a rule that names every field —
/// `creating_without_an_ordinal_appends_past_the_current_maximum` already
/// covers the default; this is the content round trip.
#[test]
fn created_rule_reads_back_with_the_content_it_was_given() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();

    let id = create(
        &conn,
        &NewRule {
            ordinal: Some(42),
            enabled: false,
            root_id: None,
            kind: RuleKind::Regex,
            pattern: "^(?<series>[^/]+)/".to_string(),
            match_on: MatchOn::Path,
            set_edition_key: Some("raw".to_string()),
            set_kind: None,
            set_language: None,
            set_series: None,
            note: Some("a hand-typed rule".to_string()),
        },
    )
    .unwrap();

    let created = read(&conn)
        .unwrap()
        .0
        .into_iter()
        .find(|r| r.id == id)
        .unwrap();
    assert_eq!(created.ordinal, 42);
    assert!(!created.enabled);
    assert_eq!(created.kind, RuleKind::Regex);
    assert_eq!(created.pattern, "^(?<series>[^/]+)/");
    assert_eq!(created.set_edition_key, Some("raw".to_string()));
    assert_eq!(created.note, Some("a hand-typed rule".to_string()));
}

/// O89: what "a directory qualifies the captured series" means, exactly.
///
/// The separator condition stops `One Piecey` counting as a qualified
/// `One Piece`. The letter-or-digit condition stops a trailing space counting
/// as a qualifier, as in `Hunter × Hunter (Official Colored) `.
#[test]
fn a_directory_qualifies_a_series_only_across_a_separator_and_with_something_to_say() {
    // Directories that qualify the captured series.
    assert!(qualifies("[Oshi no Ko] - Alt Translated", "[Oshi no Ko]"));
    assert!(qualifies("Death Note (Colored Cabinet)", "Death Note"));
    assert!(qualifies(
        "Yu Yu Hakusho - Colored (Colored Cabinet)",
        "Yu Yu Hakusho"
    ));

    // Every admitted separator, each as the remainder's *first* character. A
    // space before a dash or a bracket satisfies the check on its own, so
    // `"A - Q"` and `"A (Q)"` pin only the space.
    for directory in [
        "A Q", "A-Q", "A_Q", "A(Q)", "A[Q]", "A - Q", "A (Q)", "A [Q]",
    ] {
        assert!(qualifies(directory, "A"), "{directory:?} qualifies A");
    }

    // A digit is something to say. O89's spec §1.4 accepts a numbered
    // directory as a qualifier (more often a sequel or part than the same
    // series), and a range pack with it.
    assert!(qualifies("Series 1", "Series"));
    assert!(qualifies("Naruto 1-72", "Naruto"));

    // A remainder with nothing alphanumeric in it is not a qualifier.
    assert!(!qualifies(
        "Hunter × Hunter (Official Colored) ",
        "Hunter × Hunter (Official Colored)"
    ));
    assert!(!qualifies("A - ", "A"));
    assert!(!qualifies("A ()", "A"));

    // Equal strings leave no remainder at all.
    assert!(!qualifies("Vagabond", "Vagabond"));

    // A prefix running straight into a word character is a different series.
    assert!(!qualifies("One Piecey", "One Piece"));

    // Not a prefix at all: the case seeded rule 4 exists for.
    assert!(!qualifies("Downloads", "One Piece"));

    // Never in the other direction.
    assert!(!qualifies("A", "A - Q"));
}

/// O89's headline: seeded rule 1 reads the directory, seeded rule 4 — the next
/// rule to set a series — captures a shorter one from the filename, and the
/// qualifier survives.
#[test]
fn a_directory_that_qualifies_the_captured_series_keeps_its_qualifier() {
    let engine = engine_of(&defaults());

    let fan = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(fan.series.as_deref(), Some("[Oshi no Ko] - Alt Translated"));
    assert_eq!(fan.volume, Some(1.0), "the volume still comes from rule 2");

    let official = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko]/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(official.series.as_deref(), Some("[Oshi no Ko]"));

    let parenthesised = engine.resolve(
        &root(),
        &Shape::default(),
        "Death Note (Colored Cabinet)/Death Note - v01 (Colored Cabinet).cbz",
    );
    assert_eq!(
        parenthesised.series.as_deref(),
        Some("Death Note (Colored Cabinet)")
    );
}

/// The case seeded rule 4 exists for, which this must not break: a root whose
/// first directory is not a series. The test that fails if the reconciliation
/// is written too wide.
#[test]
fn a_directory_that_is_not_the_series_still_loses_to_the_filename() {
    let engine = engine_of(&defaults());

    let resolved = engine.resolve(&root(), &Shape::default(), "Downloads/One Piece - v01.cbz");
    assert_eq!(resolved.series.as_deref(), Some("One Piece"));
    assert_eq!(
        resolved.provenance[&Field::Series],
        4,
        "rule 4 still decided it"
    );
}

/// The trailing-space directory, through the engine rather than the predicate.
#[test]
fn a_trailing_space_on_a_directory_does_not_become_part_of_the_series() {
    let engine = engine_of(&defaults());

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "Hunter × Hunter (Official Colored) /Hunter × Hunter (Official Colored) - v01.cbz",
    );
    assert_eq!(
        resolved.series.as_deref(),
        Some("Hunter × Hunter (Official Colored)")
    );
}

/// A restored series is credited to the rule that read the directory.
///
/// `crate::preview` reads provenance to tell a person why a field holds what it
/// holds. Any id the reconciliation invented would either name a rule that did
/// not decide this or collide with `ROOT_FALLBACK`.
#[test]
fn a_restored_series_is_credited_to_the_rule_that_read_the_directory() {
    let engine = engine_of(&defaults());

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(
        resolved.series.as_deref(),
        Some("[Oshi no Ko] - Alt Translated")
    );
    assert_eq!(resolved.provenance[&Field::Series], 1);
}

/// Literals win: a person who writes the short name as a literal keeps it.
#[test]
fn a_literal_series_on_a_name_rule_is_never_reconciled() {
    let mut rules = defaults();
    rules.push(rule(5, "prefix", "", "name").sets_series("[Oshi no Ko]"));
    let engine = engine_of(&rules);

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(
        resolved.series.as_deref(),
        Some("[Oshi no Ko]"),
        "a literal is a decision, so the directory does not override it"
    );
    assert_eq!(resolved.provenance[&Field::Series], 5);
}

/// Captures reconcile: a user rule that *extracts* the short name from the
/// filename is treated exactly like seeded rule 4.
#[test]
fn a_captured_series_on_a_users_name_rule_is_reconciled_like_rule_four() {
    let mut rules = defaults();
    rules.push(rule(5, "regex", r"^(?<series>\[Oshi no Ko\])", "name"));
    let engine = engine_of(&rules);

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(
        resolved.series.as_deref(),
        Some("[Oshi no Ko] - Alt Translated")
    );
    assert_eq!(resolved.provenance[&Field::Series], 1);
}

/// A directory equal to the captured series changes nothing, including which
/// rule is credited.
#[test]
fn an_unqualified_directory_leaves_rule_four_credited() {
    let engine = engine_of(&defaults());

    let resolved = engine.resolve(&root(), &Shape::default(), "Vagabond/Vagabond - v03.cbz");
    assert_eq!(resolved.series.as_deref(), Some("Vagabond"));
    assert_eq!(resolved.provenance[&Field::Series], 4);
}

/// A `parent` rule reads a directory as surely as a `path` rule does. A root with
/// a grouping level above its series — `Manga/<series>/<file>` — is where one is
/// written, because a `path` capture would read `Manga`.
#[test]
fn a_series_read_by_a_parent_rule_is_restored_too() {
    let engine = engine_of(&[
        rule(1, "regex", "^(?<series>.+)$", "parent"),
        rule(2, "builtin-volume", "", "name"),
        rule(4, "regex", "^(?<series>.+?)[ _-]+v", "name"),
    ]);

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "Manga/[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(
        resolved.series.as_deref(),
        Some("[Oshi no Ko] - Alt Translated")
    );
    assert_eq!(resolved.provenance[&Field::Series], 1);
}

/// A literal `set_series` stays a literal on a rule that also captures something
/// else. Having captures at all is not the same as capturing the series, and only
/// the second makes the value an extraction that can be reconciled.
#[test]
fn a_literal_series_beside_a_capture_of_another_field_is_never_reconciled() {
    let mut rules = defaults();
    rules.push(rule(5, "regex", r"v(?<volume>\d+)", "name").sets_series("[Oshi no Ko]"));
    let engine = engine_of(&rules);

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(
        resolved.series.as_deref(),
        Some("[Oshi no Ko]"),
        "rule 5 captured a volume, not a series, so its series is a literal"
    );
    assert_eq!(resolved.provenance[&Field::Series], 5);
}

/// When two directory-reading rules set the series in turn, the *later* one is the
/// value a capture discarded, so it is the one restored and the one credited.
#[test]
fn the_last_directory_reading_rule_is_the_one_restored() {
    let engine = engine_of(&[
        rule(1, "regex", "^(?<series>[^/]+)/", "path"),
        rule(2, "prefix", "", "path").sets_series("[Oshi no Ko] - Alt TL"),
        rule(3, "builtin-volume", "", "name"),
        rule(4, "regex", "^(?<series>.+?)[ _-]+v", "name"),
    ]);

    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(resolved.series.as_deref(), Some("[Oshi no Ko] - Alt TL"));
    assert_eq!(resolved.provenance[&Field::Series], 2);
}

/// A ranged name, `v01-03`, through the built-in rule: the range's first
/// volume is the volume, and its last is `through`. Rule 4 sets only the
/// series, so it leaves the range standing.
#[test]
fn the_builtin_volume_rule_reads_a_range() {
    let engine = engine_of(&defaults());
    let resolved = engine.resolve(&root(), &Shape::default(), "Oshinoko/Oshinoko v01-03.cbz");
    assert_eq!(resolved.volume, Some(1.0));
    assert_eq!(resolved.through(), Some(3.0));
    assert_eq!(resolved.provenance[&Field::Volume], 2);
}

/// A later rule that captures a volume decides it alone: a range the
/// built-in rule read belongs to the volume that rule set.
#[test]
fn a_later_rule_setting_the_volume_clears_the_range() {
    let engine = engine_of(&[
        rule(1, "builtin-volume", "", "name"),
        rule(2, "regex", r"-(?<volume>\d+)", "name"),
    ]);
    let resolved = engine.resolve(&root(), &Shape::default(), "Oshinoko/Oshinoko v01-03.cbz");
    assert_eq!(resolved.volume, Some(3.0));
    assert_eq!(resolved.provenance[&Field::Volume], 2);
    assert_eq!(resolved.through(), None);
}

/// A later built-in rule whose volume is refused, a number too long to be
/// finite, sets no volume and so no range: the volume and the range an
/// earlier rule read stand together.
#[test]
fn a_later_refused_volume_leaves_the_earlier_range() {
    let engine = engine_of(&[
        rule(1, "builtin-volume", "", "parent"),
        rule(2, "builtin-volume", "", "name"),
    ]);
    let endless = "9".repeat(400);
    let resolved = engine.resolve(
        &root(),
        &Shape::default(),
        &format!("Oshinoko v01-03/Oshinoko v{endless}.cbz"),
    );
    assert_eq!(
        (
            resolved.volume,
            resolved.through(),
            resolved.provenance.get(&Field::Volume)
        ),
        (Some(1.0), Some(3.0), Some(&1))
    );
}

/// The directory rule in seeded rule 1's place, then seeded rules 2, 3 and 4.
fn the_directory_rule_then_defaults(match_on: &str) -> Vec<Rule> {
    let mut rules = defaults();
    rules[0] = rule(1, "builtin-series", "", match_on);
    rules
}

/// One root's shape, each path a book the scan sniffed: an EPUB by its
/// extension, else a CBZ.
fn shape_of(paths: &[&'static str]) -> Shape {
    Shape::of(
        paths.iter().map(|rel_path| {
            let format = if rel_path.ends_with(".epub") {
                "epub-reflow"
            } else {
                "zip"
            };
            (*rel_path, Some(format), None)
        }),
        &[],
    )
}

/// A lone book whose name seeded rule 4's pattern reads `Ludwig` out of.
const LUDWIG: &str = "Ludwig von Mises/Human Action/Ludwig von Mises - Human Action.epub";

#[test]
fn the_directory_rule_names_a_series_directory_and_nothing_for_a_lone_book() {
    let engine = engine_of(&[rule(1, "builtin-series", "", "parent")]);
    let shape = shape_of(&[
        "Vagabond/Vagabond 01.cbz",
        "Vagabond/Vagabond 02.cbz",
        "Brandon Sanderson/Mistborn/Mistborn 1.epub",
        "Brandon Sanderson/Mistborn/Mistborn 2.epub",
        "Look Back/Look Back.cbz",
        "Top.cbz",
    ]);
    for (rel_path, series) in [
        ("Vagabond/Vagabond 01.cbz", Some("Vagabond")),
        ("Vagabond/Vagabond 02.cbz", Some("Vagabond")),
        // The directory holding the book, not the first under the root.
        (
            "Brandon Sanderson/Mistborn/Mistborn 1.epub",
            Some("Mistborn"),
        ),
        (
            "Brandon Sanderson/Mistborn/Mistborn 2.epub",
            Some("Mistborn"),
        ),
        ("Look Back/Look Back.cbz", None),
        ("Top.cbz", None),
    ] {
        let resolved = engine.resolve(&root(), &shape, rel_path);
        assert_eq!(resolved.series.as_deref(), series, "{rel_path}");
        assert_eq!(
            resolved.provenance.get(&Field::Series),
            series.map(|_| &1),
            "{rel_path}"
        );
    }
}

#[test]
fn a_later_rule_that_gives_a_series_wins_over_the_directory_rule() {
    let engine = engine_of(&[
        rule(1, "builtin-series", "", "parent"),
        rule(2, "prefix", "Vagabond/", "path").sets_series("Vagabond (VIZBIG)"),
        rule(3, "prefix", "Look Back/", "path").sets_series("Fujimoto Shorts"),
    ]);
    let shape = shape_of(&[
        "Vagabond/Vagabond - v01.cbz",
        "Vagabond/Vagabond - v02.cbz",
        "Look Back/Look Back.cbz",
    ]);
    for (rel_path, series, decided_by) in [
        ("Vagabond/Vagabond - v01.cbz", "Vagabond (VIZBIG)", 2),
        ("Look Back/Look Back.cbz", "Fujimoto Shorts", 3),
    ] {
        let resolved = engine.resolve(&root(), &shape, rel_path);
        assert_eq!(resolved.series.as_deref(), Some(series), "{rel_path}");
        assert_eq!(
            resolved.provenance[&Field::Series],
            decided_by,
            "{rel_path}"
        );
        assert!(!resolved.series_was_captured, "{rel_path}: a literal");
    }
}

/// O89 over the directory rule: seeded rule 4 captures `[Oshi no Ko]`, and the
/// directory's qualifier survives it, whatever string the rule is tested
/// against, since it reads the directory either way.
#[test]
fn a_qualifying_directory_keeps_its_qualifier_under_the_directory_rule() {
    let shape = shape_of(&[
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v02.cbz",
        "Downloads/One Piece - v01.cbz",
        "Downloads/Naruto - v01.cbz",
    ]);
    for match_on in ["parent", "path", "name"] {
        let engine = engine_of(&the_directory_rule_then_defaults(match_on));
        for (rel_path, series, decided_by) in [
            (
                "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
                "[Oshi no Ko] - Alt Translated",
                1,
            ),
            (
                "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v02.cbz",
                "[Oshi no Ko] - Alt Translated",
                1,
            ),
            ("Downloads/One Piece - v01.cbz", "One Piece", 4),
            ("Downloads/Naruto - v01.cbz", "Naruto", 4),
        ] {
            let resolved = engine.resolve(&root(), &shape, rel_path);
            assert_eq!(
                resolved.series.as_deref(),
                Some(series),
                "{match_on}: {rel_path}"
            );
            assert_eq!(
                resolved.provenance[&Field::Series],
                decided_by,
                "{match_on}: {rel_path}"
            );
        }
    }
}

#[test]
fn the_directory_rules_series_counts_as_captured() {
    let shape = shape_of(&[
        "Vagabond/Vagabond 01.cbz",
        "Vagabond/Vagabond 02.cbz",
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v02.cbz",
    ]);
    let alone = engine_of(&[rule(1, "builtin-series", "", "parent")]);
    let decided = alone.resolve(&root(), &shape, "Vagabond/Vagabond 01.cbz");
    assert_eq!(decided.provenance[&Field::Series], 1);
    assert!(decided.series_was_captured, "the directory rule decided it");

    // Restored by O89 over rule 4's capture, it is still the directory rule's.
    let layered = engine_of(&the_directory_rule_then_defaults("parent"));
    let restored = layered.resolve(
        &root(),
        &shape,
        "[Oshi no Ko] - Alt Translated/[Oshi no Ko] - v01.cbz",
    );
    assert_eq!(restored.provenance[&Field::Series], 1);
    assert!(
        restored.series_was_captured,
        "restored to the directory rule"
    );
}

#[test]
fn seeded_rule_four_gives_a_lone_book_a_series_only_with_a_volume() {
    let shape = shape_of(&[LUDWIG, "Alone - v01.cbz"]);
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));

    let ludwig = engine.resolve(&root(), &shape, LUDWIG);
    assert_eq!(
        ludwig.series, None,
        "`Ludwig` read from `Ludwig von` is no series"
    );
    assert_eq!(ludwig.provenance.get(&Field::Series), None);

    let alone = engine.resolve(&root(), &shape, "Alone - v01.cbz");
    assert_eq!(alone.series.as_deref(), Some("Alone"));
    assert_eq!(alone.volume, Some(1.0));
    assert_eq!(alone.provenance[&Field::Series], 4);

    // A user's rule before rule 4 that names the lone book's series keeps it.
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(Rule {
        ordinal: 1,
        ..rule(5, "prefix", "Ludwig von Mises/", "path").sets_series("Ludwig von Mises")
    });
    let named = engine_of(&rules).resolve(&root(), &shape, LUDWIG);
    assert_eq!(named.series.as_deref(), Some("Ludwig von Mises"));
    assert_eq!(named.provenance[&Field::Series], 5);
}

#[test]
fn an_edited_rule_four_gives_a_lone_book_its_series() {
    let shape = shape_of(&[LUDWIG]);
    let mut rules = the_directory_rule_then_defaults("parent");
    // One character of the seeded pattern changed: the rule is the user's now.
    rules[3].pattern = "^(?<series>.+?)[ _.]+v".to_string();
    let resolved = engine_of(&rules).resolve(&root(), &shape, LUDWIG);
    assert_eq!(resolved.series.as_deref(), Some("Ludwig"));
    assert_eq!(resolved.provenance[&Field::Series], 4);
}

/// One change to a rule, named.
type Edit = (&'static str, fn(&mut Rule));

/// Each column of seeded rule 4 that changes what it decides, changed alone:
/// the rule is the user's, so it gives a lone book the series it reads.
#[test]
fn rule_four_with_any_deciding_column_edited_gives_a_lone_book_its_series() {
    let shape = shape_of(&[LUDWIG]);
    let edits: [Edit; 6] = [
        ("its root", |four| four.root_id = Some(root().id)),
        ("its match_on", |four| four.match_on = MatchOn::Path),
        ("its set_edition_key", |four| {
            four.set_edition_key = Some("en".to_owned());
        }),
        ("its set_kind", |four| {
            four.set_kind = Some("official".to_owned())
        }),
        ("its set_language", |four| {
            four.set_language = Some("en".to_owned());
        }),
        ("its set_series", |four| {
            four.set_series = Some("Mises".to_owned());
        }),
    ];
    for (case, edit) in edits {
        let mut rules = the_directory_rule_then_defaults("parent");
        edit(&mut rules[3]);
        let resolved = engine_of(&rules).resolve(&root(), &shape, LUDWIG);
        assert_eq!(resolved.series.as_deref(), Some("Ludwig"), "{case}");
        assert_eq!(resolved.provenance[&Field::Series], 4, "{case}");
    }
}

/// A series title with a chapter phrase of its own (O836).
const NGNL: &str = "No Game No Life Chapter 2 - Eastern Union Arc";
/// Two volumes in [`NGNL`]'s own directory, each name beginning with it.
const NGNL_V01: &str = "No Game No Life Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - v01 (2024).cbz";
const NGNL_V02: &str = "No Game No Life Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - v02 (2024).cbz";

/// The directory rule and seeded rules 2 and 3: the directory alone gives the
/// series, with no rule 4 to read one from a name.
fn the_directory_rule_without_rule_four() -> Vec<Rule> {
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.truncate(3);
    rules
}

#[test]
fn a_chapter_phrase_in_the_directorys_series_title_is_no_chapter() {
    let engine = engine_of(&the_directory_rule_without_rule_four());
    let resolved = engine.resolve(&root(), &shape_of(&[NGNL_V01, NGNL_V02]), NGNL_V01);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.provenance[&Field::Series], 1);
    assert_eq!(resolved.volume, Some(1.0));
    assert_eq!(resolved.chapter, None);
    assert_eq!(resolved.provenance.get(&Field::Chapter), None);
}

/// Rule 4 gives the series after the chapter rule has run, so the title is
/// known only once every rule has.
#[test]
fn a_chapter_phrase_in_the_title_rule_four_reads_is_no_chapter() {
    const FLAT: &str = "No Game No Life Chapter 2 - Eastern Union Arc - v01 (2024).cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &Shape::default(), FLAT);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.provenance[&Field::Series], 4);
    assert_eq!(resolved.volume, Some(1.0));
    assert_eq!(resolved.chapter, None);
    assert_eq!(resolved.provenance.get(&Field::Chapter), None);
}

#[test]
fn a_chapter_after_the_series_title_is_the_chapter() {
    const C004: &str = "No Game No Life Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - c004.cbz";
    const C005: &str = "No Game No Life Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - c005.cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &shape_of(&[C004, C005]), C005);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.provenance[&Field::Series], 1);
    assert_eq!(resolved.chapter, Some(5.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
    assert_eq!(resolved.volume, None);
}

#[test]
fn a_volume_and_chapter_after_the_series_title_read_as_before() {
    const C029: &str = "Kaguya-sama wo Kataritai/Kaguya-sama wo Kataritai - v02 c029.cbz";
    const C030: &str = "Kaguya-sama wo Kataritai/Kaguya-sama wo Kataritai - v02 c030.cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &shape_of(&[C029, C030]), C029);
    assert_eq!(resolved.volume, Some(2.0));
    assert_eq!(resolved.chapter, Some(29.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
}

/// The title must begin the name: one found later in it is not skipped, though
/// it holds a chapter phrase.
#[test]
fn a_name_not_beginning_with_its_series_title_reads_as_before() {
    const V01: &str = "Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - v01 (2024).cbz";
    const V02: &str = "Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - v02 (2024).cbz";
    let engine = engine_of(&the_directory_rule_without_rule_four());
    let resolved = engine.resolve(&root(), &shape_of(&[V01, V02]), V01);
    assert_eq!(
        resolved.series.as_deref(),
        Some("Chapter 2 - Eastern Union Arc")
    );
    assert_eq!(resolved.chapter, Some(2.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
}

/// Only the built-in chapter rule is re-read: a capture is the admin's own.
#[test]
fn a_regex_chapter_capture_inside_the_title_is_kept() {
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(rule(5, "regex", r"Chapter (?<chapter>\d+)", "name"));
    let engine = engine_of(&rules);
    let resolved = engine.resolve(&root(), &shape_of(&[NGNL_V01, NGNL_V02]), NGNL_V01);
    assert_eq!(resolved.chapter, Some(2.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 5);
}

#[test]
fn the_series_title_is_matched_ignoring_case() {
    const V01: &str = "No Game No Life Chapter 2 - Eastern Union Arc/no game no life chapter 2 - eastern union arc - v01 (2024).cbz";
    const V02: &str = "No Game No Life Chapter 2 - Eastern Union Arc/no game no life chapter 2 - eastern union arc - v02 (2024).cbz";
    let engine = engine_of(&the_directory_rule_without_rule_four());
    let resolved = engine.resolve(&root(), &shape_of(&[V01, V02]), V01);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.chapter, None);
}

/// Read past the title, a marker still has to start a word of the whole name:
/// `Foo Ch.1c5` does not begin with `Foo Ch.1`, so it reads the 1 the whole
/// name reads, not the `c5` inside its word.
#[test]
fn a_marker_inside_a_word_after_the_title_stays_no_marker() {
    const C5: &str = "Foo Ch.1/Foo Ch.1c5 - Chapter 2.cbz";
    const C6: &str = "Foo Ch.1/Foo Ch.1c6 - Chapter 3.cbz";
    let engine = engine_of(&the_directory_rule_without_rule_four());
    let resolved = engine.resolve(&root(), &shape_of(&[C5, C6]), C5);
    assert_eq!(resolved.series.as_deref(), Some("Foo Ch.1"));
    assert_eq!(resolved.chapter, Some(1.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
}

/// A title is whole words: `X Chapter 25` does not begin with `X Chapter 2`.
#[test]
fn a_title_that_runs_on_into_a_longer_number_is_not_the_title() {
    const C25: &str = "X Chapter 2/X Chapter 25.cbz";
    const C26: &str = "X Chapter 2/X Chapter 26.cbz";
    let engine = engine_of(&the_directory_rule_without_rule_four());
    let resolved = engine.resolve(&root(), &shape_of(&[C25, C26]), C25);
    assert_eq!(resolved.series.as_deref(), Some("X Chapter 2"));
    assert_eq!(resolved.provenance[&Field::Series], 1);
    assert_eq!(resolved.chapter, Some(25.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
}

/// O89 restores the directory's series, which the name does not begin with;
/// the title the name was read with is rule 4's, so the check runs first.
#[test]
fn a_qualifying_directory_does_not_hide_the_title_the_name_begins_with() {
    const V01: &str = "No Game No Life Chapter 2 - Eastern Union Arc (Digital)/No Game No Life Chapter 2 - Eastern Union Arc - v01 (2024).cbz";
    const V02: &str = "No Game No Life Chapter 2 - Eastern Union Arc (Digital)/No Game No Life Chapter 2 - Eastern Union Arc - v02 (2024).cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &shape_of(&[V01, V02]), V01);
    assert_eq!(resolved.series, Some(format!("{NGNL} (Digital)")));
    assert_eq!(resolved.provenance[&Field::Series], 1);
    assert_eq!(resolved.volume, Some(1.0));
    assert_eq!(resolved.chapter, None);
}

/// Seeded rule 4 stops at the first `v` after a space, `_` or `-`, here the
/// ` vs`, so the series it captures carries the chapter; with no volume after
/// it, it is no title to skip. The sibling's capital `_Vol` gives rule 4
/// nothing.
#[test]
fn a_series_captured_from_the_name_before_a_word_starting_with_v_keeps_the_chapter() {
    const FOX: &str = "The Apothecary Diaries_ Maomao's Notes from the Inner Palace/Group A_Vol.15 Ch.61 - Fox vs Raccoon Dog_ A Game of Wits.cbz";
    const HUNT: &str = "The Apothecary Diaries_ Maomao's Notes from the Inner Palace/Group A_Vol.15 Ch.62 - The Maomao Hunt.cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &shape_of(&[FOX, HUNT]), FOX);
    assert_eq!(
        resolved.series.as_deref(),
        Some("Group A_Vol.15 Ch.61 - Fox")
    );
    assert_eq!(resolved.provenance[&Field::Series], 4);
    assert_eq!(resolved.chapter, Some(61.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
}

/// `resolve` drops rule 4's series from a lone name with no volume, so a
/// title wrongly skipped shows only through `reads_chapter`, which keeps it.
#[test]
fn a_chapter_before_a_vs_in_its_name_keeps_its_number() {
    const FLAT: &str = "Series Ch.12 - Hero vs Villain.cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &Shape::default(), FLAT);
    assert_eq!(resolved.series, None);
    assert_eq!(resolved.chapter, Some(12.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
    assert!(engine.reads_chapter(Some(root().id), FLAT));
}

/// A series a regex rule sets literally is the user's decision, not a capture,
/// so it is the title to skip with no volume after it.
#[test]
fn a_literal_series_a_regex_rule_sets_is_the_title_without_a_volume() {
    const FLAT: &str = "No Game No Life Chapter 2 - Eastern Union Arc.cbz";
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(rule(5, "regex", "^No Game", "name").sets_series(NGNL));
    let resolved = engine_of(&rules).resolve(&root(), &Shape::default(), FLAT);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.provenance[&Field::Series], 5);
    assert_eq!(resolved.chapter, None);
}

/// A title holding no chapter phrase of its own is read whole (the design's
/// Goal 3): `Foo The Last Chapter 01` keeps the 1 its title's last word marks,
/// and `Foo 第7話 - c5` the 7 whose counter falls after its title `Foo 第7`.
#[test]
fn a_title_with_no_chapter_phrase_of_its_own_reads_as_before() {
    let cases = [
        (
            "Foo The Last Chapter",
            [
                "Foo The Last Chapter/Foo The Last Chapter 01.cbz",
                "Foo The Last Chapter/Foo The Last Chapter 02.cbz",
            ],
            1.0,
        ),
        (
            "Foo 第7",
            ["Foo 第7/Foo 第7話 - c5.cbz", "Foo 第7/Foo 第7話 - c6.cbz"],
            7.0,
        ),
    ];
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    for (series, paths, chapter) in cases {
        let resolved = engine.resolve(&root(), &shape_of(&paths), paths[0]);
        assert_eq!(resolved.series.as_deref(), Some(series), "{series}");
        assert_eq!(resolved.provenance[&Field::Series], 1, "{series}");
        assert_eq!(resolved.chapter, Some(chapter), "{series}");
        assert_eq!(resolved.provenance[&Field::Chapter], 3, "{series}");
    }
}

/// A regex that captures the series from the directory reads another string
/// than the chapter rule's, so its title is skipped with no volume after it.
#[test]
fn a_series_a_regex_captures_from_the_directory_is_a_title_without_a_volume() {
    const C005: &str = "No Game No Life Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - c005.cbz";
    const C006: &str = "No Game No Life Chapter 2 - Eastern Union Arc/No Game No Life Chapter 2 - Eastern Union Arc - c006.cbz";
    let mut rules = the_directory_rule_without_rule_four();
    rules.push(rule(5, "regex", "^(?<series>.+)$", "parent"));
    let resolved = engine_of(&rules).resolve(&root(), &shape_of(&[C005, C006]), C005);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.provenance[&Field::Series], 5);
    assert_eq!(resolved.chapter, Some(5.0));
    assert_eq!(resolved.provenance[&Field::Chapter], 3);
}

/// The series each of `paths` reads under the seeded rules, in a shape built
/// from all of them.
fn seeded_series_of_each(paths: &[&'static str]) -> Vec<(&'static str, Option<String>)> {
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let shape = shape_of(paths);
    paths
        .iter()
        .map(|&rel_path| (rel_path, engine.resolve(&root(), &shape, rel_path).series))
        .collect()
}

/// Each path beside the series it should read.
fn reads(expected: &[(&'static str, &str)]) -> Vec<(&'static str, Option<String>)> {
    expected
        .iter()
        .map(|&(rel_path, series)| (rel_path, Some(series.to_owned())))
        .collect()
}

/// The last book's number is its directory's too, so O89 would put the
/// directory's name back if it saw the title before its number was dropped.
#[test]
fn a_reading_order_number_is_no_part_of_the_series() {
    const V01: &str = "Luminous Seven/13. Luminous Seven by Ivy Crane 2018–2022/01. Luminous Seven v01 - Daybreak (2019).cbz";
    const V07: &str = "Luminous Seven/13. Luminous Seven by Ivy Crane 2018–2022/11. Luminous Seven v07 - The Silent Lamps.cbz";
    const V09: &str = "Luminous Seven/13. Luminous Seven by Ivy Crane 2018–2022/13. Luminous Seven v09 - Distant Shore (2022).cbz";
    assert_eq!(
        seeded_series_of_each(&[V01, V07, V09]),
        reads(&[
            (V01, "Luminous Seven"),
            (V07, "Luminous Seven"),
            (V09, "Luminous Seven"),
        ])
    );
}

#[test]
fn each_form_of_reading_order_number_is_dropped() {
    const CABLE: &str = "Cable/01 Cable - The Last Hope v01 (2009).cbz";
    const GOLD_V01: &str = "X-Men/01.05 X-Men Gold v01 (2017).cbz";
    const GOLD_V02: &str = "X-Men/01.06 X-Men Gold v02 (2018).cbz";
    assert_eq!(
        seeded_series_of_each(&[CABLE, GOLD_V01, GOLD_V02]),
        reads(&[
            (CABLE, "Cable - The Last Hope"),
            (GOLD_V01, "X-Men Gold"),
            (GOLD_V02, "X-Men Gold"),
        ])
    );
}

/// A title repeats its number on every volume and a reading order does not.
#[test]
fn a_title_that_starts_with_a_number_keeps_it() {
    let expected = [
        ("Mixed/100 Bullets v01.cbz", "100 Bullets"),
        ("Mixed/100 Bullets v02.cbz", "100 Bullets"),
        (
            "Mixed/2.5 Dimensional Seduction v01.cbz",
            "2.5 Dimensional Seduction",
        ),
        (
            "Mixed/2.5 Dimensional Seduction v02.cbz",
            "2.5 Dimensional Seduction",
        ),
        // Alone in its directory, with no other number to order it among.
        ("Alone/100 Bullets v01.cbz", "100 Bullets"),
    ];
    assert_eq!(
        seeded_series_of_each(&expected.map(|(rel_path, _)| rel_path)),
        reads(&expected)
    );
}

/// A range is another volume than the one it starts at, as a derive files it.
#[test]
fn a_title_that_repeats_its_number_on_a_range_keeps_it() {
    let expected = [
        ("Mixed/100 Bullets v01.cbz", "100 Bullets"),
        ("Mixed/100 Bullets v01-02.cbz", "100 Bullets"),
        ("Mixed/2 Guns v01.cbz", "Guns"),
    ];
    assert_eq!(
        seeded_series_of_each(&expected.map(|(rel_path, _)| rel_path)),
        reads(&expected)
    );
}

#[test]
fn a_title_that_repeats_its_number_on_chapters_or_parts_keeps_it() {
    let expected = [
        ("Chapters/7 Seeds v01 c001.cbz", "7 Seeds"),
        ("Chapters/7 Seeds v01 c002.cbz", "7 Seeds"),
        ("Chapters/100 Bullets v01.cbz", "100 Bullets"),
        ("Chapters/100 Bullets v02.cbz", "100 Bullets"),
        ("Parts/100 Bullets v01 part 1.cbz", "100 Bullets"),
        ("Parts/100 Bullets v01 part 2.cbz", "100 Bullets"),
        ("Parts/2 Guns v01.cbz", "Guns"),
    ];
    assert_eq!(
        seeded_series_of_each(&expected.map(|(rel_path, _)| rel_path)),
        reads(&expected)
    );
}

/// Dropped, the number would leave a series called `- Foo`. A bracket opens a
/// title, so a number before one goes.
#[test]
fn a_number_before_a_dash_is_kept() {
    let expected = [
        ("Dash/01 - Foo v01.cbz", "01 - Foo"),
        ("Dash/02 - Foo v02.cbz", "02 - Foo"),
        ("Bracket/01. [Oshi no Ko] v01.cbz", "[Oshi no Ko]"),
    ];
    assert_eq!(
        seeded_series_of_each(&expected.map(|(rel_path, _)| rel_path)),
        reads(&expected)
    );
}

/// `07` is the whole series, and `300` is what would be left of `01. 300`.
#[test]
fn a_number_is_kept_where_no_letter_would_be_left() {
    let expected = [
        ("07 v01.cbz", "07"),
        ("08 v01.cbz", "08"),
        ("Miller/01. 300 v01.cbz", "01. 300"),
    ];
    assert_eq!(
        seeded_series_of_each(&expected.map(|(rel_path, _)| rel_path)),
        reads(&expected)
    );
}

#[test]
fn a_rule_four_an_admin_edited_keeps_the_number() {
    const V01: &str = "01. Fantastic Four v01.cbz";
    let mut rules = the_directory_rule_then_defaults("parent");
    rules[3].pattern = r"^(?<series>.+?)[ _-]+v\d".to_string();
    let resolved = engine_of(&rules).resolve(&root(), &shape_of(&[V01]), V01);
    assert_eq!(resolved.series.as_deref(), Some("01. Fantastic Four"));
    assert_eq!(resolved.provenance[&Field::Series], 4);
}

/// Rule 4 matches the name too, but the later rule's literal decides.
#[test]
fn a_series_a_later_rule_sets_keeps_its_number() {
    const V01: &str = "01. Cable v01.cbz";
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(rule(5, "prefix", "01. Cable", "name").sets_series("01. Cable"));
    let resolved = engine_of(&rules).resolve(&root(), &shape_of(&[V01]), V01);
    assert_eq!(resolved.series.as_deref(), Some("01. Cable"));
    assert_eq!(resolved.provenance[&Field::Series], 5);
}

/// The directory rule gives the series here, so the number that opens both the
/// directory's name and the file's is the directory's own.
#[test]
fn a_directorys_own_name_keeps_its_number() {
    let expected = [
        ("01. Cable/01. Cable Omnibus.cbz", "01. Cable"),
        ("01. Cable/02. Cable Annual.cbz", "01. Cable"),
    ];
    assert_eq!(
        seeded_series_of_each(&expected.map(|(rel_path, _)| rel_path)),
        reads(&expected)
    );
}

/// O89 compares the title with its number dropped, so a directory that
/// qualifies the title keeps its qualifier.
#[test]
fn a_directory_qualifies_a_title_read_without_its_number() {
    const V01: &str = "Death Note (Colored Cabinet)/01. Death Note v01.cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &shape_of(&[V01]), V01);
    assert_eq!(
        resolved.series.as_deref(),
        Some("Death Note (Colored Cabinet)")
    );
    assert_eq!(resolved.provenance[&Field::Series], 1);
}

/// What a file's series would be had its number been read the other way, and
/// `None` where the number is a directory's own, or another rule gives the series.
#[test]
fn a_title_has_another_spelling_where_a_reading_orders_number_makes_it() {
    let expected = [
        ("Beside/7 Seeds v01.cbz", Some("7 Seeds")),
        ("Beside/86 v01.cbz", None),
        ("Repeated/7 Seeds v01.cbz", Some("Seeds")),
        ("Repeated/7 Seeds v02.cbz", Some("Seeds")),
        ("Alone/02. Seeds v01.cbz", Some("02. Seeds")),
        ("Alone/Seeds v02.cbz", None),
        ("Dash/01 - Seeds v01.cbz", None),
        ("7 Seeds/v01.cbz", None),
        ("7 Seeds (Deluxe)/7 Seeds v01.cbz", None),
        ("08. Seeds by Two/08. Seeds v01.cbz", None),
        ("Seeds (Deluxe)/7 Seeds v01.cbz", Some("Seeds (Deluxe)")),
        ("Seeds (Second)/07 Seeds v01.cbz", Some("07 Seeds")),
        ("Ruled/9. Seeds v01.cbz", None),
    ];
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(rule(5, "prefix", "9. Seeds", "name").sets_series("9. Seeds"));
    let engine = engine_of(&rules);
    let shape = shape_of(&expected.map(|(rel_path, _)| rel_path));
    for (rel_path, other) in expected {
        let resolved = engine.resolve(&root(), &shape, rel_path);
        assert_eq!(resolved.other_spelling.as_deref(), other, "{rel_path}");
    }
}

/// The chapter is read after the title as the name writes it, number included:
/// a name does not begin with the title the number was dropped from.
#[test]
fn a_chapter_phrase_after_a_reading_order_number_is_no_chapter() {
    const FLAT: &str = "01. No Game No Life Chapter 2 - Eastern Union Arc - v01 (2024).cbz";
    let engine = engine_of(&the_directory_rule_then_defaults("parent"));
    let resolved = engine.resolve(&root(), &shape_of(&[FLAT]), FLAT);
    assert_eq!(resolved.series.as_deref(), Some(NGNL));
    assert_eq!(resolved.provenance[&Field::Series], 4);
    assert_eq!(resolved.volume, Some(1.0));
    assert_eq!(resolved.chapter, None);
}

/// A fresh store holds the directory rule in seeded rule 1's place, so no rule
/// is kept.
#[test]
fn kept_seed_rule_is_none_on_a_fresh_store() {
    let library = Library::open_in_memory().expect("open");
    assert_eq!(kept_seed_rule(&library.conn()), Ok(None));
}

/// The kept rule by its id, its place in the list, its note (else its
/// pattern) and whether it is on.
#[test]
fn kept_seed_rule_names_the_kept_rule() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    // Ordinal 3 ties with seeded rule 3, and the lower id comes first.
    conn.execute(
        "INSERT INTO rule (id, ordinal, enabled, kind, pattern, match_on, note, kept_seed)
         VALUES (1, 3, 0, 'regex', '^(?<series>[^/]+)/(?:x)?', 'path', 'my directories', 1)",
        [],
    )
    .expect("a kept rule 1");
    assert_eq!(
        kept_seed_rule(&conn),
        Ok(Some(KeptSeedRule {
            id: 1,
            position: 3,
            name: "my directories".to_owned(),
            enabled: false,
        }))
    );

    for note in ["NULL", "''"] {
        conn.execute(
            &format!("UPDATE rule SET note = {note}, enabled = 1 WHERE id = 1"),
            [],
        )
        .expect("the note gone");
        assert_eq!(
            kept_seed_rule(&conn),
            Ok(Some(KeptSeedRule {
                id: 1,
                position: 3,
                name: "^(?<series>[^/]+)/(?:x)?".to_owned(),
                enabled: true,
            })),
            "note {note}: named by its pattern"
        );
    }
}

// --- Titletree's directory layout -------------------------------------------

/// A RuriDragon chapter as Titletree names it; its name reads chapter 10.
const RURI: &str = "mangas/Cuvra (EN)/RuriDragon/Marrowell_Chapter 10_ Put It to Use.cbz";

/// A Dandadan chapter whose name reads no chapter number.
const DANDADAN: &str = "mangas/Mossyharbour (EN)/Dandadan/Mossyharbour_(1v0k).cbz";

/// A chapter of a source of several languages, tagged `ALL`.
const ALL_SOURCE: &str = "mangas/Cirvox (Understory) (ALL)/Kimetsu no Yaiba/Chapter 1.cbz";

/// The directory rule and seeded rules 2 to 4, then the layout's rule, last as
/// the seed puts it.
fn the_directory_rule_defaults_and_the_layout(match_on: &str) -> Vec<Rule> {
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(rule(5, "builtin-titletree", "", match_on));
    rules
}

#[test]
fn the_layout_names_its_title_as_a_captured_series_and_marks_a_chapter() {
    let engine = engine_of(&the_directory_rule_defaults_and_the_layout("path"));
    let shape = shape_of(&[RURI, DANDADAN]);

    let ruri = engine.resolve(&root(), &shape, RURI);
    assert_eq!(
        (ruri.series.as_deref(), ruri.provenance.get(&Field::Series)),
        (Some("RuriDragon"), Some(&5))
    );
    assert!(
        ruri.series_was_captured,
        "content may move the layout's series"
    );
    assert!(ruri.is_chapter());
    assert_eq!(
        (ruri.chapter, ruri.provenance.get(&Field::Chapter)),
        (Some(10.0), Some(&3)),
        "the number is still the chapter rule's"
    );

    let dandadan = engine.resolve(&root(), &shape, DANDADAN);
    assert!(
        dandadan.is_chapter(),
        "every file the layout reads is a chapter"
    );
    assert_eq!(dandadan.chapter, None, "its name reads no number");
}

#[test]
fn the_title_wins_over_seeded_rule_four() {
    const APOTHECARY: &str = "mangas/MarshFen (EN)/The Apothecary Diaries_ Maomao's Notes from \
                              the Inner Palace/Group A_Vol.15 Ch.61 - Fox vs Raccoon Dog_ \
                              A Game of Wits.cbz";
    let shape = shape_of(&[
        APOTHECARY,
        "mangas/MarshFen (EN)/The Apothecary Diaries_ Maomao's Notes from the Inner Palace/\
         Group A_Vol.15 Ch.62.cbz",
    ]);

    let layout = engine_of(&the_directory_rule_defaults_and_the_layout("path")).resolve(
        &root(),
        &shape,
        APOTHECARY,
    );
    assert_eq!(
        (
            layout.series.as_deref(),
            layout.provenance.get(&Field::Series)
        ),
        (
            Some("The Apothecary Diaries_ Maomao's Notes from the Inner Palace"),
            Some(&5)
        )
    );

    // Control: without the layout's rule, rule 4 reads a series from the name.
    let without =
        engine_of(&the_directory_rule_then_defaults("parent")).resolve(&root(), &shape, APOTHECARY);
    assert_eq!(
        (
            without.series.as_deref(),
            without.provenance.get(&Field::Series)
        ),
        (Some("Group A_Vol.15 Ch.61 - Fox"), Some(&4))
    );
}

#[test]
fn the_tag_gives_the_language_unless_a_rule_did_and_beats_the_root_default() {
    let shape = shape_of(&[RURI, ALL_SOURCE]);
    let layout = the_directory_rule_defaults_and_the_layout("path");
    let japanese = Root {
        default_language: Some("ja".to_owned()),
        ..root()
    };
    let language = |rules: &[Rule], root: &Root, rel_path: &str| {
        let resolved = engine_of(rules).resolve(root, &shape, rel_path);
        (
            resolved.language,
            resolved.provenance.get(&Field::Language).copied(),
        )
    };

    assert_eq!(
        language(&layout, &root(), RURI),
        (Some("en".to_owned()), Some(5)),
        "the tag"
    );
    let over_the_default = language(&layout, &japanese, RURI);
    assert_eq!(
        over_the_default,
        (Some("en".to_owned()), Some(5)),
        "the tag over the root's default"
    );
    assert!(!over_the_default.1.is_some_and(is_root_fallback));

    let all_under_japanese = language(&layout, &japanese, ALL_SOURCE);
    assert_eq!(
        all_under_japanese.0.as_deref(),
        Some("ja"),
        "ALL names none"
    );
    assert!(all_under_japanese.1.is_some_and(is_root_fallback));
    assert_eq!(
        language(&layout, &root(), ALL_SOURCE),
        (None, None),
        "ALL fills none"
    );

    // Another rule's language wins on either side of the layout's rule. Id 9
    // is no other row's, and not the root's 0.
    for (case, ordinal) in [("before the layout's rule", 0), ("after it", 6)] {
        let mut rules = layout.clone();
        rules.push(Rule {
            id: 9,
            ordinal,
            ..rule(0, "prefix", "mangas/", "path").sets_language("fr")
        });
        assert_eq!(
            language(&rules, &root(), RURI),
            (Some("fr".to_owned()), Some(9)),
            "{case}"
        );
    }
}

#[test]
fn thumbnails_beside_mangas_are_left_unread_and_nothing_else_is() {
    let engine = engine_of(&the_directory_rule_defaults_and_the_layout("path"));

    let beside = shape_of(&[RURI, "thumbnails"]);
    assert_eq!(
        engine.resolve(&root(), &beside, "thumbnails").unread_by(),
        Some(5)
    );
    assert_eq!(
        engine.resolve(&root(), &beside, RURI).unread_by(),
        None,
        "a layout chapter is read"
    );

    let alone = shape_of(&["thumbnails", "Vagabond/Vagabond 01.cbz"]);
    assert_eq!(
        engine.resolve(&root(), &alone, "thumbnails").unread_by(),
        None,
        "with no mangas beside it, a book as any other"
    );
}

#[test]
fn a_disabled_layout_rule_reads_as_without_it() {
    let mut rules = the_directory_rule_defaults_and_the_layout("path");
    rules[4].enabled = false;
    let engine = engine_of(&rules);
    // Alone, Dandadan's directory holds one unnumbered book and is no series
    // directory, so a numbered one beside it lets the directory rule name it.
    let shape = shape_of(&[
        DANDADAN,
        "mangas/Mossyharbour (EN)/Dandadan/Mossyharbour_Chapter 1.cbz",
        "thumbnails",
    ]);

    let dandadan = engine.resolve(&root(), &shape, DANDADAN);
    assert!(!dandadan.is_chapter());
    assert_eq!(
        (
            dandadan.series.as_deref(),
            dandadan.provenance.get(&Field::Series)
        ),
        (Some("Dandadan"), Some(&1))
    );
    assert_eq!(dandadan.language, None);
    assert_eq!(
        engine.resolve(&root(), &shape, "thumbnails").unread_by(),
        None
    );
}

#[test]
fn the_layout_is_read_whatever_its_match_on() {
    let shape = shape_of(&[RURI, DANDADAN, "thumbnails"]);
    let on_path = engine_of(&the_directory_rule_defaults_and_the_layout("path"));
    for match_on in ["name", "parent"] {
        let engine = engine_of(&the_directory_rule_defaults_and_the_layout(match_on));
        for rel_path in [RURI, DANDADAN, "thumbnails"] {
            assert_eq!(
                engine.resolve(&root(), &shape, rel_path),
                on_path.resolve(&root(), &shape, rel_path),
                "{match_on}: {rel_path}"
            );
        }
    }
}

/// O89 over the layout: a capture its title qualifies gives way to the title,
/// with the rule on `name`, where only its kind makes it a directory-reading
/// rule.
#[test]
fn a_later_capture_the_title_qualifies_is_restored() {
    const SPY: &str = "mangas/S (EN)/Spy X Family/Spy - c1.cbz";
    let mut rules = the_directory_rule_defaults_and_the_layout("name");
    rules.push(rule(6, "regex", "^(?<series>.+?) - c", "name"));

    let resolved = engine_of(&rules).resolve(&root(), &shape_of(&[SPY]), SPY);

    assert_eq!(
        (
            resolved.series.as_deref(),
            resolved.provenance.get(&Field::Series)
        ),
        (Some("Spy X Family"), Some(&5))
    );
    assert!(resolved.series_was_captured);
}

#[test]
fn reads_chapter_counts_a_layout_chapter() {
    let rules = the_directory_rule_defaults_and_the_layout("path");
    assert!(engine_of(&rules).reads_chapter(Some(root().id), DANDADAN));
    // Control: no rule reads a number from its name.
    assert!(!engine_of(&rules[..4]).reads_chapter(Some(root().id), DANDADAN));
}

/// O836 under the layout: its title reads a chapter of its own, so a name
/// beginning with it reads its chapter after it, and a name that is the title
/// alone reads none and stays a chapter by the layout's mark. On every
/// `match_on`: the layout's rule reads the whole path whatever it names, and
/// on `name` it names the chapter rule's string, so only the rule's kind says
/// its title is no capture from the name.
#[test]
fn a_chapter_phrase_in_the_layouts_title_is_no_chapter() {
    const C005: &str = "mangas/MarshFen (EN)/Kaguya Chapter 2/Kaguya Chapter 2 - c005.cbz";
    const TITLE_ONLY: &str = "mangas/MarshFen (EN)/Kaguya Chapter 2/Kaguya Chapter 2.cbz";
    let shape = shape_of(&[C005, TITLE_ONLY]);
    for match_on in ["path", "name", "parent"] {
        let engine = engine_of(&the_directory_rule_defaults_and_the_layout(match_on));

        let c005 = engine.resolve(&root(), &shape, C005);
        assert_eq!(
            c005.series.as_deref(),
            Some("Kaguya Chapter 2"),
            "{match_on}"
        );
        assert_eq!(c005.provenance.get(&Field::Series), Some(&5), "{match_on}");
        assert_eq!(c005.chapter, Some(5.0), "{match_on}");
        assert_eq!(c005.provenance.get(&Field::Chapter), Some(&3), "{match_on}");
        assert!(c005.is_chapter(), "{match_on}");

        let title_only = engine.resolve(&root(), &shape, TITLE_ONLY);
        assert_eq!(
            title_only.series.as_deref(),
            Some("Kaguya Chapter 2"),
            "{match_on}"
        );
        assert_eq!(
            title_only.provenance.get(&Field::Series),
            Some(&5),
            "{match_on}"
        );
        assert_eq!(title_only.chapter, None, "{match_on}");
        assert_eq!(
            title_only.provenance.get(&Field::Chapter),
            None,
            "{match_on}"
        );
        assert!(title_only.is_chapter(), "{match_on}: the layout's mark");
    }
}

// -- comic issues -----------------------------------------------------------

/// A root of comics, with a manga beside them.
const COMICS: [&str; 27] = [
    "Batman (1940)/Batman 236 (c2).cbz",
    "Batman (1940)/Batman 237.cbz",
    "Batman (1940)/Batman vs Predator 001.cbz",
    "Batman (1940)/Batman - Year One v01.cbz",
    "Batman (1940)/The Killing Joke.cbz",
    "X-Men (1993)/X-Men Unlimited v1 032.cbz",
    "X-Men (1993)/X-Men Unlimited v1 033.cbz",
    "Daredevil/Daredevil v1 (1964-1998)/Daredevil 001.cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil 001.cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil v2 Annual 1999.cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil v2 Annual 2000 (c2).cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil v05-06.cbz",
    "Daredevil/Daredevil v2 (1998-2009)/Daredevil c003.cbz",
    "Daredevil/Daredevil v2 (1998-2009)/The Movie.cbz",
    "Man-Bat (1976)/Man-Bat 001.cbz",
    "Look Back/Look Back.cbz",
    "Onslaught/01 Uncanny X-Men 346.cbz",
    "Onslaught/02 Generation X 029.cbz",
    "Onslaught/03 Epilogue.cbz",
    "Naruto/Naruto v01.cbz",
    "Naruto/Naruto v02-03.cbz",
    "Naruto/Naruto v04 c030.cbz",
    "Naruto/Naruto c031.cbz",
    "mangas/Mossyharbour (EN)/Batman/Batman 001.cbz",
    "Batman (1940)/Batman vs Superman.cbz",
    "Daredevil/One Shots/Born Again.cbz",
    "Daredevil/One Shots/Parts of a Hole.cbz",
];

/// The directory rule and seeded rules 2, 3 and 4, then the rule for issues.
fn the_defaults_and_issues() -> Vec<Rule> {
    let mut rules = the_directory_rule_then_defaults("parent");
    rules.push(rule(5, "builtin-issue", "", "name"));
    rules
}

/// What `rules` read of `path` in the root of [`COMICS`].
fn read_comic(rules: &[Rule], path: &str) -> Resolved {
    assert!(COMICS.contains(&path), "{path}");
    engine_of(rules).resolve(&root(), &shape_of(&COMICS), path)
}

fn issue_of(resolved: &Resolved) -> Option<String> {
    resolved.issue().map(ToString::to_string)
}

#[test]
fn an_issue_has_no_volume_and_its_directorys_series() {
    let last = the_defaults_and_issues();
    let mut first = last.clone();
    first[4].ordinal = 0;
    for rules in [last, first] {
        for (path, issue, series) in [
            // The `(c2)` is no chapter 2.
            (COMICS[0], Some("Batman #236"), "Batman (1940)"),
            (COMICS[5], Some("X-Men Unlimited #32"), "X-Men (1993)"),
            (COMICS[6], Some("X-Men Unlimited #33"), "X-Men (1993)"),
            (COMICS[7], Some("Daredevil #1"), "Daredevil v1 (1964-1998)"),
            (COMICS[8], Some("Daredevil #1"), "Daredevil v2 (1998-2009)"),
            // No issues, and their `v2` is the run's.
            (COMICS[9], None, "Daredevil v2 (1998-2009)"),
            (COMICS[10], None, "Daredevil v2 (1998-2009)"),
            (COMICS[13], None, "Daredevil v2 (1998-2009)"),
            // No issue is in its directory, and one is beside that.
            (COMICS[25], None, "Daredevil - One Shots"),
        ] {
            let resolved = read_comic(&rules, path);
            assert_eq!(issue_of(&resolved).as_deref(), issue, "{path}");
            assert_eq!(resolved.series.as_deref(), Some(series), "{path}");
            assert_eq!(
                (resolved.volume, resolved.through(), resolved.chapter),
                (None, None, None),
                "{path}"
            );
            let decided_by: Vec<_> = resolved.provenance.into_iter().collect();
            let mut expected = vec![(Field::Series, 1)];
            expected.extend(issue.map(|_| (Field::Issue, 5)));
            assert_eq!(decided_by, expected, "{path}");
        }
    }
}

#[test]
fn an_issues_place_is_its_directorys_reading_order() {
    let rules = the_defaults_and_issues();
    for (path, issue, place) in [
        (COMICS[16], Some("Uncanny X-Men #346"), Some(1.0)),
        (COMICS[17], Some("Generation X #29"), Some(2.0)),
        (COMICS[18], None, Some(3.0)),
        (COMICS[1], Some("Batman #237"), None),
    ] {
        let resolved = read_comic(&rules, path);
        assert_eq!(issue_of(&resolved).as_deref(), issue, "{path}");
        assert_eq!(resolved.reading_place(), place, "{path}");
    }
}

#[test]
fn rule_four_names_no_issue() {
    let resolved = read_comic(&the_defaults_and_issues(), COMICS[2]);
    assert_eq!(
        issue_of(&resolved).as_deref(),
        Some("Batman vs Predator #1")
    );
    assert_eq!(resolved.series.as_deref(), Some("Batman (1940)"));
    assert_eq!(resolved.provenance[&Field::Series], 1);

    // A name with no number is rule 4's to read, and the directory's qualifier
    // outlives it.
    let resolved = read_comic(&the_defaults_and_issues(), COMICS[24]);
    assert_eq!(resolved.series.as_deref(), Some("Batman (1940)"));

    // At a root's top no directory names one, and rule 4 doesn't either.
    let path = "Batman vs Predator 001.cbz";
    let shape = shape_of(&[path]);
    let resolved = engine_of(&the_defaults_and_issues()).resolve(&root(), &shape, path);
    assert_eq!(
        issue_of(&resolved).as_deref(),
        Some("Batman vs Predator #1")
    );
    assert_eq!(resolved.series, None);
}

#[test]
fn an_admins_volume_rule_stands() {
    for captures in ["volume", "chapter"] {
        let pattern = format!(r"^X-Men Unlimited v1 (?<{captures}>\d+)");
        let mut rules = the_directory_rule_then_defaults("parent");
        rules.push(rule(6, "regex", &pattern, "name"));
        let before = read_comic(&rules, COMICS[5]);
        assert!([before.volume, before.chapter].contains(&Some(32.0)));

        rules.push(rule(5, "builtin-issue", "", "name"));
        assert_eq!(read_comic(&rules, COMICS[5]), before, "{captures}");
    }
}

#[test]
fn an_admins_series_rule_stands_and_the_file_stays_an_issue() {
    let mut literal = rule(6, "prefix", "Daredevil/", "path");
    literal.set_series = Some("Daredevil".to_owned());
    let captured = rule(6, "regex", "^(?<series>Daredevil|Batman)", "name");
    for admins in [literal, captured] {
        let mut rules = the_defaults_and_issues();
        rules.push(admins);
        for (path, issue) in [
            (COMICS[7], Some("Daredevil #1")),
            (COMICS[8], Some("Daredevil #1")),
            (COMICS[9], None),
        ] {
            let resolved = read_comic(&rules, path);
            assert_eq!(resolved.series.as_deref(), Some("Daredevil"), "{path}");
            assert_eq!(resolved.provenance[&Field::Series], 6, "{path}");
            assert_eq!(issue_of(&resolved).as_deref(), issue, "{path}");
            assert_eq!(resolved.volume, None, "{path}");
        }
    }
    // The directory's name is the title with a qualifier.
    let mut rules = the_defaults_and_issues();
    rules.push(rule(6, "regex", "^(?<series>Batman|The)", "name"));
    let series = |path| read_comic(&rules, path).series;
    assert_eq!(series(COMICS[1]).as_deref(), Some("Batman"));
    assert_eq!(series(COMICS[4]).as_deref(), Some("The"));
}

#[test]
fn a_collected_volume_beside_issues_is_filed_as_before() {
    let before = the_directory_rule_then_defaults("parent");
    for (path, volume, through) in [
        (COMICS[3], Some(1.0), None),
        (COMICS[11], Some(5.0), Some(6.0)),
        // Nor is a chapter anything else, by its name or by Titletree's layout.
        (COMICS[12], None, None),
        (COMICS[23], None, None),
    ] {
        let mut rules = before.clone();
        rules.push(rule(6, "builtin-titletree", "", "path"));
        let expected = read_comic(&rules, path);
        assert_eq!((expected.volume, expected.through()), (volume, through));
        rules.push(rule(5, "builtin-issue", "", "name"));
        assert_eq!(read_comic(&rules, path), expected, "{path}");
    }
}

#[test]
fn a_lone_issue_is_in_its_directorys_series() {
    let resolved = read_comic(&the_defaults_and_issues(), COMICS[14]);
    assert_eq!(issue_of(&resolved).as_deref(), Some("Man-Bat #1"));
    assert_eq!(resolved.series.as_deref(), Some("Man-Bat (1976)"));
    assert_eq!(resolved.provenance[&Field::Series], 1);
}

#[test]
fn a_lone_unnumbered_book_is_in_none() {
    let resolved = read_comic(&the_defaults_and_issues(), COMICS[15]);
    assert_eq!(
        (resolved.series.as_deref(), issue_of(&resolved)),
        (None, None)
    );
}

/// Off, for another root, or not there at all: each is the same, and nothing
/// the shape knows of the issues shows.
#[test]
fn with_the_rule_off_every_name_reads_as_before() {
    let without = the_directory_rule_then_defaults("parent");
    let mut off = the_defaults_and_issues();
    off[4].enabled = false;
    let mut elsewhere = the_defaults_and_issues();
    elsewhere[4].root_id = Some(2);
    for path in COMICS {
        let before = read_comic(&without, path);
        assert_eq!(read_comic(&off, path), before, "{path}");
        assert_eq!(read_comic(&elsewhere, path), before, "{path}");
        assert_eq!((issue_of(&before), before.reading_place()), (None, None));
    }
    let man_bat = read_comic(&off, COMICS[14]);
    assert_eq!(man_bat.series, None, "a lone book's directory is no series");
    let daredevil = read_comic(&off, COMICS[7]);
    assert_eq!(daredevil.series.as_deref(), Some("Daredevil"));
}

#[test]
fn the_rule_for_issues_changes_no_manga() {
    let without = the_directory_rule_then_defaults("parent");
    let mut on = the_defaults_and_issues();
    on[4].root_id = Some(1);
    for path in &COMICS[19..23] {
        assert_eq!(read_comic(&on, path), read_comic(&without, path), "{path}");
    }
    let issue = read_comic(&on, COMICS[1]);
    assert!(issue.issue().is_some(), "control: the rule is on");
}
