use super::*;

/// The rules of `css`, however much they come to.
fn rules(css: &str) -> Rules {
    Rules::of(css.to_owned(), usize::MAX).expect("fits")
}

/// The styles of `sheets`, each laid over those before it.
fn styles(sheets: &[&str]) -> Styles {
    Styles::new(sheets.iter().map(|css| {
        let mut sheet = Sheet::default();
        sheet.lay(&rules(css));
        Rc::new(sheet)
    }))
}

fn italic(css: &str, tag: &str, classes: &str) -> Option<bool> {
    styles(&[css]).of(tag, classes, None).italic
}

fn bold(css: &str, tag: &str, classes: &str) -> Option<bool> {
    styles(&[css]).of(tag, classes, None).bold
}

#[test]
fn a_class_sets_italic() {
    assert_eq!(
        italic(".it { font-style: italic }", "span", "x it"),
        Some(true)
    );
}

#[test]
fn a_tag_and_class_rule_applies_to_that_tag_only() {
    let css = "span.b { font-weight: 700 }";
    assert_eq!(bold(css, "span", "b"), Some(true));
    assert_eq!(bold(css, "p", "b"), None);
}

#[test]
fn weights_from_600_up_are_bold_and_lighter_ones_are_not() {
    for (value, expected) in [
        ("bolder", true),
        ("bold", true),
        ("600", true),
        ("400", false),
        ("normal", false),
        ("500", false),
    ] {
        let css = format!(".w {{ font-weight: {value} }}");
        assert_eq!(bold(&css, "span", "w"), Some(expected), "{value}");
    }
}

#[test]
fn normal_style_is_a_false_not_nothing() {
    assert_eq!(
        italic(".n { font-style: normal }", "span", "n"),
        Some(false)
    );
}

#[test]
fn selectors_it_cannot_place_are_ignored() {
    for css in [
        "p .it { font-style: italic }",
        "[class=it] { font-style: italic }",
        ".it:first-child { font-style: italic }",
        ".a.b { font-style: italic }",
        "p > .it { font-style: italic }",
    ] {
        assert_eq!(
            styles(&[css]).of("span", "it a b", None),
            Style::default(),
            "{css}"
        );
    }
}

#[test]
fn a_selector_list_applies_to_each_of_its_selectors() {
    let css = ".a, p .z, .b { font-style: italic }";
    assert_eq!(italic(css, "span", "a"), Some(true));
    assert_eq!(italic(css, "span", "b"), Some(true));
    assert_eq!(italic(css, "span", "z"), None);
}

#[test]
fn comments_important_and_case_are_handled() {
    let css = "/* x */ .it { /* y */ FONT-STYLE: ITALIC !important }";
    assert_eq!(italic(css, "span", "it"), Some(true));
}

#[test]
fn media_blocks_are_ignored_and_the_rules_after_them_still_read() {
    let css =
        "@media print { .it { font-style: italic } } @import url(x.css); .b { font-weight: bold }";
    assert_eq!(italic(css, "span", "it"), None);
    assert_eq!(bold(css, "span", "b"), Some(true));
}

#[test]
fn a_property_takes_its_own_words_only() {
    let css =
        ".a { font-style: bold; font-weight: italic } .a { font-weight: oblique; font-style: 700 }";
    assert_eq!(styles(&[css]).of("p", "a", None), Style::default());
}

#[test]
fn a_later_declaration_wins() {
    let css = ".it { font-style: italic } .it { font-style: normal }";
    assert_eq!(italic(css, "span", "it"), Some(false));
}

#[test]
fn among_matching_classes_the_later_rule_wins_not_the_later_class() {
    let css = ".a { font-style: italic } .b { font-style: normal }";
    assert_eq!(italic(css, "span", "b a"), Some(false));
    assert_eq!(italic(css, "span", "a b"), Some(false));
}

#[test]
fn source_order_holds_across_sheets_laid_or_read_after_one_another() {
    let (first, second) = (".a { font-style: italic }", ".b { font-style: normal }");
    let mut one = Sheet::default();
    one.lay(&rules(first));
    one.lay(&rules(second));
    for styles in [styles(&[first, second]), Styles::new([Rc::new(one)])] {
        assert_eq!(styles.of("span", "b a", None).italic, Some(false));
        assert_eq!(styles.of("span", "a", None).italic, Some(true));
    }
}

/// Each property goes to the last rule that sets it, whatever a later rule for
/// the other says, and a rule that names the tag wins in an earlier sheet too.
#[test]
fn each_property_is_won_on_its_own() {
    let css = ".a { font-style: italic; font-weight: bold } .b { font-weight: normal }";
    let style = styles(&[css]).of("span", "b a", None);
    assert_eq!((style.italic, style.bold), (Some(true), Some(false)));
    let styles = styles(&["span.a { font-style: italic }", ".a { font-style: normal }"]);
    assert_eq!(styles.of("SPAN", "a", None).italic, Some(true));
    assert_eq!(styles.of("p", "a", None).italic, Some(false));
}

/// A class is kept once however many rules name it, and looked up once each
/// time an element names it: a sheet of 700,000 rules for one class and an
/// element that names it 2,000 times would else take gigabytes.
#[test]
fn a_class_named_over_and_over_is_kept_once() {
    let mut sheet = Sheet::default();
    for _ in 0..3 {
        sheet.lay(&rules(
            ".a, p.a, .a, p.a { font-style: italic } .a { font-style: normal }",
        ));
    }
    assert_eq!((sheet.classes.len(), sheet.tagged.len()), (1, 1));
    let styles = Styles::new([Rc::new(sheet)]);
    assert_eq!(styles.of("p", &"a ".repeat(100), None).italic, Some(true));
    assert_eq!(styles.of("b", &"a ".repeat(100), None).italic, Some(false));
}

/// A rule that names a tag and a class holds for the two together only, among
/// others that name either.
#[test]
fn a_rule_of_a_tag_and_a_class_is_theirs_alone() {
    let css = "p.a, b.c { font-style: italic } b.a, .c { font-style: normal } i.d { color: red }";
    for (tag, class, expected) in [
        ("p", "a", Some(true)),
        ("b", "a", Some(false)),
        ("i", "a", None),
        ("p", "c", Some(false)),
        ("b", "c", Some(true)),
        ("b", "d", None),
    ] {
        assert_eq!(italic(css, tag, class), expected, "{tag}.{class}");
    }
}

#[test]
fn a_tag_rule_outranks_a_class_rule_and_the_style_attribute_both() {
    let styles = styles(&["span.it { font-style: normal } .it { font-style: italic }"]);
    assert_eq!(styles.of("span", "it", None).italic, Some(false));
    assert_eq!(
        styles.of("span", "it", Some("font-style: italic")).italic,
        Some(true)
    );
}

#[test]
fn a_style_attribute_is_read() {
    let styles = Styles::default();
    assert_eq!(
        styles
            .of("span", "", Some("font-style: italic; color: red"))
            .italic,
        Some(true)
    );
}

#[test]
fn a_later_sheet_is_laid_over_an_earlier_one() {
    let styles = styles(&[
        ".it { font-style: italic }",
        ".it { font-style: normal } .b { font-weight: bold }",
    ]);
    assert_eq!(styles.of("span", "it", None).italic, Some(false));
    assert_eq!(styles.of("span", "b", None).bold, Some(true));
}

#[test]
fn garbage_parses_to_nothing() {
    let count = |css: &str| rules(css).selectors.len();
    assert_eq!(count("}{;;: {"), 0);
    assert_eq!(count("/* unterminated"), 0);
    assert!(count(".a { font-style: italic") <= 1);
}

/// Each selector kept counts with its names, and nothing else a sheet says does:
/// not a font written into it, a rule for something else or a selector passed
/// over. One selector past the room leaves none.
#[test]
fn only_the_rules_kept_count() {
    let said = format!(
        "@font-face {{ src: url(data:font/otf;base64,{}) }} .it, p b {{ font-style: italic }}
         .other {{ color: red }} .png {{ background: url(data:image/png;base64,{}); font-weight: bold }}",
        "A".repeat(10_000),
        "B".repeat(10_000)
    );
    let kept = 2 * SELECTOR_KEPT + "itpng".len();
    assert_eq!(rules(&said).kept(), kept);
    assert!(rules(&said).names.capacity() < 100);
    assert!(Rules::of(said.clone(), kept).is_some());
    assert!(Rules::of(said, kept - 1).is_none());
    let short = ".a,".repeat(1_000) + ".a { font-style: italic }";
    assert_eq!(rules(&short).kept(), 1_001 * (SELECTOR_KEPT + 1));
}

/// A rule that names a tag takes more to lay than one of a class alone.
#[test]
fn a_tag_counts_again_when_it_is_laid() {
    let css = ".a, p.b, .c, q.d { font-style: italic }";
    let bytes = 6 * SELECTOR_KEPT + "apbcqd".len();
    assert_eq!(rules(css).bytes(), u64::try_from(bytes).expect("fits"));
}

/// Comments are taken out of the text itself, with no second one made beside it.
#[test]
fn comments_are_taken_out_where_they_stand() {
    for (css, expected) in [
        ("", ""),
        ("a/", "a/"),
        ("/* x */.i/**/t { é: ü }/*é*/", ".it { é: ü }"),
        ("a /*/ b */ c", "a  c"),
        ("//* a */*b", "/*b"),
        ("a /* b * / c", "a "),
        ("a /*", "a "),
    ] {
        let css = css.to_owned();
        let stood = css.as_ptr();
        let left = without_comments(css);
        assert_eq!((left.as_str(), left.as_ptr()), (expected, stood));
    }
}
