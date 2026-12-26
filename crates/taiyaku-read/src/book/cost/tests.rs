use super::*;

/// What `text` costs, and how many names it declares namespaces under.
fn cost(text: &str) -> Result<(Cost, usize), String> {
    let mut count = Count::new(text);
    let cost = count.cost(text, 0)?;
    Ok((cost, count.namespaces.len()))
}

/// The bytes the entities of `<!DOCTYPE d [{declared}]><d>{content}</d>` add to
/// it: those of what each reference expands to, and one for each entity the
/// parser looks through to find it. Its values in the DOCTYPE are counted as
/// content where they hold references.
fn added(declared: &str, content: &str) -> u64 {
    let text = format!("<!DOCTYPE d [{declared}]><d>{content}</d>");
    let (cost, _) = cost(&text).expect("counts");
    // So that a fixture the parser would refuse is not counted for nothing.
    let options = roxmltree::ParsingOptions {
        allow_dtd: true,
        ..roxmltree::ParsingOptions::default()
    };
    roxmltree::Document::parse_with_options(&text, options).expect("parses");
    cost.bytes - text.len() as u64
}

#[test]
fn a_reference_costs_what_it_expands_to_and_the_looking_for_it() {
    assert_eq!(added(r#"<!ENTITY e "12345">"#, "&e;&e; &e;"), 3 * (5 + 1));
    let in_attribute = added("<!ENTITY e '12345'>", r#"<i t="&e;&e;"/>"#);
    assert_eq!(in_attribute, 2 * (5 + 1) + 1, "and one for the attribute");
    assert_eq!(added("<!ENTITY\n e\t'12345' >", "&e;"), 5 + 1);
    assert_eq!(
        added(r#"<!ENTITY % e "12345">"#, "&e;"),
        5 + 1,
        "a parameter's"
    );
    assert_eq!(added(r#"<!ENTITY e "12345">"#, "&amp;&#38;&lt;"), 0);
    assert_eq!(added(r#"<!ENTITY e SYSTEM "12345">"#, "e;"), 0);
    // A name of sixteen bytes or more takes more to compare.
    let long = "e".repeat(40);
    let declared = format!(r#"<!ENTITY {long} "">"#);
    assert_eq!(added(&declared, &format!("&{long};")), 1 + 2);
    // One entity in another: the inner twice in the outer's value, which
    // stands in the DOCTYPE once and is referred to once.
    let nested = r#"<!ENTITY a "123"><!ENTITY b "&a;&a;">"#;
    let inner = 3 + 2;
    assert_eq!(added(nested, "&b;"), 2 * inner + (6 + 2 * inner + 2));
}

/// Whatever the parser takes for a declaration or a name is taken for one
/// here: a declaration after a comment that opens one of its own, the first of
/// two under one name, and a name holding a character Unicode calls a space.
#[test]
fn no_way_of_writing_an_entity_hides_what_it_costs() {
    let commented = r#"<!-- <!ENTITY x " --><!ENTITY e "12345">"#;
    assert_eq!(added(commented, "&e;"), 5 + 2);
    let twice = r#"<!ENTITY e "12345"><!ENTITY e "1">"#;
    assert_eq!(added(twice, "&e;"), 5 + 2);
    let first = r#"<!-- <!ENTITY e "1"> --><!ENTITY e "12345">"#;
    assert_eq!(added(first, "&e;"), 5 + 2);
    for name in ["\u{1680}e", "e\u{1680}", "e\u{1680}e", "é.-:1"] {
        let declared = format!(r#"<!ENTITY {name} "12345">"#);
        assert_eq!(added(&declared, &format!("&{name};")), 5 + 1, "{name:?}");
    }
}

/// Ten references inside one another are the parser's own bound, and a chain
/// one longer is not read, whichever end it is declared from. An entity that
/// refers to itself is refused before anything is expanded, and at once,
/// though each here refers twice to the other.
#[test]
fn entities_nested_past_the_parsers_bound_are_refused() {
    let chain = |length: usize, inner_first: bool| {
        let mut entities = vec![r#"<!ENTITY e1 "x">"#.to_owned()];
        entities.extend((2..=length).map(|n| format!(r#"<!ENTITY e{n} "&e{};">"#, n - 1)));
        if !inner_first {
            entities.reverse();
        }
        format!("<!DOCTYPE d [{}]><d>&e{length};</d>", entities.concat())
    };
    for inner_first in [true, false] {
        let read = |length| {
            crate::book::parse_xml(&chain(length, inner_first)).map(|doc| doc.descendants().count())
        };
        assert_eq!(read(MAX_ENTITY_DEPTH), Ok(3), "the root, `d` and its text");
        assert!(read(MAX_ENTITY_DEPTH + 1).is_err());
    }
    let deep = Err::<u64, _>("its entities refer to one another more than 10 deep".to_owned());
    assert_eq!(of(&chain(100, false)), deep);
    let itself = r#"<!DOCTYPE d [<!ENTITY a "&b;&b;"><!ENTITY b "&a;&a;">]><d>&a;</d>"#;
    assert_eq!(of(itself), deep);
}

#[test]
fn attributes_and_references_are_counted_together_to_their_limit() {
    let (counted, names) = cost(
        r#"<d a="1" b = '2' xmlns="u" xmlns:x="v"><x:e x:a='a="b>' xmlns:x="w"/>a = b, a="b</d>"#,
    )
    .expect("counts");
    // Neither the `a="` in an attribute's value nor that in the text is one.
    assert_eq!(counted.parts, 6);
    assert_eq!(counted.declarations, 3);
    assert_eq!(counted.prefixed, 1, "`x:a`, the first of its tag");
    assert_eq!(counted.tags, 3);
    assert_eq!(names, 2, "`xmlns` and `xmlns:x`");
    // A quote left open in a comment hides no attribute after it.
    let (counted, _) = cost(r#"<!-- <d a="1 --><d a="1" b="2"/>"#).expect("counts");
    assert_eq!(counted.parts, 1 + 2);

    let most = usize::try_from(MAX_NODES).expect("fits");
    let past = Err(format!(
        "more than {MAX_NODES} attributes and references to entities"
    ));
    let attributes = |count: usize| format!("<d>{}</d>", r#"<e a=""/>"#.repeat(count));
    assert!(of(&attributes(most)).is_ok());
    assert_eq!(of(&attributes(most + 1)), past);
    // An empty entity costs a reference and no text.
    let references = |count: usize| {
        let references = "x&e;".repeat(count);
        format!(r#"<!DOCTYPE d [<!ENTITY e "">]><d>{references}</d>"#)
    };
    assert!(of(&references(most)).is_ok());
    assert_eq!(of(&references(most + 1)), past);
}

/// The parser finds a name by going through a list, so what that takes grows
/// as the square of a document's: one element's attributes, each looked for
/// among those before it, by the address its prefix stands for; the entities
/// declared, gone through at each reference; and the namespaces in force, at
/// each tag and again for each of them where an element declares one.
#[test]
fn names_looked_for_in_long_lists_are_counted_to_the_limit() {
    let numbered =
        |count: usize, one: &dyn Fn(usize) -> String| -> String { (0..count).map(one).collect() };
    let attributes = |count| format!("<d{}/>", numbered(count, &|n| format!(r#" a{n}="""#)));
    let long_names = |count| {
        let long = "a".repeat(160);
        format!("<d{}/>", numbered(count, &|n| format!(r#" {long}{n}="""#)))
    };
    let addresses = |count| {
        let attributes = numbered(count, &|n| format!(r#" x:a{n}="""#));
        format!(r#"<d xmlns:x="{}"{attributes}/>"#, "u".repeat(1600))
    };
    // The address by an entity, which the attribute holds four bytes of.
    let expanded = |count| {
        let attributes = numbered(count, &|n| format!(r#" x:a{n}="""#));
        format!(
            r#"<!DOCTYPE d [<!ENTITY u "{}">]><d xmlns:x="&u;"{attributes}/>"#,
            "u".repeat(1600)
        )
    };
    let entities = |count| {
        let declared = numbered(count, &|n| format!(r#"<!ENTITY e{n} "">"#));
        format!("<!DOCTYPE d [{declared}]><d>{}</d>", "&e0;".repeat(count))
    };
    let namespaces = |count| {
        let declared = numbered(100, &|n| format!(r#" xmlns:n{n}="u""#));
        format!("<d{declared}>{}</d>", r#"<e xmlns:n0="v"/>"#.repeat(count))
    };
    let in_force = |count| {
        let declared = numbered(100, &|n| format!(r#" xmlns:n{n}="u""#));
        format!("<d{declared}>{}</d>", "<n9:e/>".repeat(count))
    };
    let past = Err(format!(
        "more than {MAX_TEXT_BYTES} bytes to parse, its entities expanded and its names looked for"
    ));
    type Case<'a> = (&'a str, &'a dyn Fn(usize) -> String, usize);
    let cases: [Case<'_>; 7] = [
        ("attributes", &attributes, 8_000),
        ("long names", &long_names, 2_300),
        ("addresses", &addresses, 780),
        ("expanded addresses", &expanded, 780),
        ("entities", &entities, 5_600),
        ("namespaces", &namespaces, 3_000),
        ("namespaces in force", &in_force, 290_000),
    ];
    for (what, document, most) in cases {
        assert!(of(&document(most)).is_ok(), "{what}");
        assert_eq!(of(&document(most + most / 4)), past, "{what}");
        // So that a fixture the parser would refuse is not counted for nothing.
        crate::book::parse_xml(&document(100)).expect(what);
    }
}

#[test]
fn text_is_counted_to_the_limit_whatever_it_holds() {
    let most = usize::try_from(MAX_TEXT_BYTES).expect("fits");
    let declared = r#"<!DOCTYPE d [<!ENTITY e "12345">]><d>"#;
    let text = |more: usize| {
        // The entity's five bytes, and one for finding it.
        let padding = " ".repeat(most - declared.len() - "&e;</d>".len() - 6 + more);
        format!("{declared}{padding}&e;</d>")
    };
    assert_eq!(of(&text(0)), Ok(MAX_TEXT_BYTES));
    assert!(of(&text(1)).is_err());
}
