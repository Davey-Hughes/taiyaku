//! What this site shares with the taiyaku app beside it in the repository: its colours, fonts,
//! wordmark and icon, and the licences it lists. The image is built from `site/` alone, so
//! `assets/` holds a copy of what the server needs; the tests hold the rest to the app's files.

use std::{collections::BTreeMap, env, fmt::Write, fs, path::Path};
use taiyaku_site::page::render_licence;

const TOKENS: &str = "../web/src/styles/tokens.css";
const SHELL: &str = "../web/src/styles/shell.css";
const LICENCE_PAGE: &str = "../web/src/Licence.tsx";
const LICENCE_NAMES: &str = "../web/src/spdx.ts";
const ICON: &str = "../web/public/favicon.svg";

const WORKS: &str = include_str!("../assets/app-licences.txt");
const SITE: &str = include_str!("../assets/site.css");

/// The app's rules for the wordmark, which it draws at this size in its sidebar.
const APP_WORDMARK: [&str; 5] = [
    ".wordmark",
    ".wordmark .seal",
    ".sidebar-column > .wordmark-home",
    ".sidebar-column > .wordmark-home .seal",
    ".sidebar-column > .wordmark-home .wordmark-name",
];

type Declarations = BTreeMap<String, String>;

fn read(path: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(path);
    fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

/// The blocks of a style sheet, in order: what stands before each brace, and what is inside.
fn blocks(css: &str) -> Vec<(String, String)> {
    let mut plain = String::new();
    let mut rest = css;
    while let Some((before, after)) = rest.split_once("/*") {
        plain.push_str(before);
        rest = after.split_once("*/").expect("a closed comment").1;
    }
    plain.push_str(rest);

    let mut blocks = Vec::new();
    let mut rest = plain.as_str();
    while let Some(open) = rest.find('{') {
        let mut depth = 0;
        let close = rest
            .char_indices()
            .find_map(|(at, c)| {
                match c {
                    '{' => depth += 1,
                    '}' => depth -= 1,
                    _ => {}
                }
                (c == '}' && depth == 0).then_some(at)
            })
            .expect("a closed rule");
        // An `@import` before the first rule ends in a semicolon.
        let start = rest[..open].rsplit(';').next().unwrap_or_default();
        blocks.push((one_line(start), rest[open + 1..close].to_owned()));
        rest = &rest[close + 1..];
    }
    blocks
}

fn declarations(body: &str) -> Declarations {
    body.split(';')
        .filter_map(|line| line.split_once(':'))
        .map(|(name, value)| (one_line(name), one_line(value)))
        .collect()
}

/// The rules of a style sheet outside its at-rules, in order.
fn rules(css: &str) -> Vec<(String, Declarations)> {
    blocks(css)
        .into_iter()
        .filter(|(selector, _)| !selector.starts_with('@'))
        .map(|(selector, body)| (selector, declarations(&body)))
        .collect()
}

/// Every rule of a style sheet, with those inside `@media` and `@supports`.
fn all_rules(css: &str) -> Vec<(String, Declarations)> {
    blocks(css)
        .into_iter()
        .flat_map(|(selector, body)| {
            if selector.starts_with("@media") || selector.starts_with("@supports") {
                all_rules(&body)
            } else {
                vec![(selector, declarations(&body))]
            }
        })
        .collect()
}

fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The first rule for a selector.
fn rule(css: &str, selector: &str) -> Declarations {
    rules(css)
        .into_iter()
        .find_map(|(name, declarations)| (name == selector).then_some(declarations))
        .unwrap_or_else(|| panic!("no rule for {selector}"))
}

/// The light half of the app's `light-dark()` pairs: this site has no dark theme.
fn light(value: &str) -> &str {
    value
        .strip_prefix("light-dark(")
        .and_then(|pair| pair.split(',').next())
        .unwrap_or(value)
}

#[test]
fn the_colours_and_fonts_are_the_apps() {
    let app = rule(&read(TOKENS), ":root");
    let site = rule(SITE, ":root");
    assert_eq!(site["color-scheme"], "light");
    for (name, value) in &site {
        // The page's own margin; the app has none like it.
        if name == "color-scheme" || name == "--margin" {
            continue;
        }
        let theirs = app
            .get(name)
            .unwrap_or_else(|| panic!("the app has no {name}"));
        // The app's face for a few spacing marks, which this site never sets.
        let theirs = light(theirs).replace("\"taiyaku marks\", ", "");
        assert_eq!(*value, theirs, "{name}");
    }
}

/// The words a property that takes a colour may have beside variables and lengths. The
/// last two are the system's own colours, for `forced-colors`.
const PLAIN: [&str; 8] = [
    "none",
    "solid",
    "collapse",
    "inherit",
    "underline",
    "transparent",
    "Highlight",
    "HighlightText",
];

/// A colour written into a rule would be one that nothing holds to the app's.
#[test]
fn every_colour_is_a_variable() {
    let rules = all_rules(SITE);
    let (first, others) = rules
        .iter()
        .filter(|(selector, _)| selector != "@font-face")
        .collect::<Vec<_>>()
        .split_first()
        .map(|(first, others)| (*first, others.to_vec()))
        .expect("rules");
    assert_eq!(first.0, ":root");
    for (selector, declarations) in others {
        for (name, value) in declarations {
            let line = format!("{selector} {{ {name}: {value} }}");
            if name.starts_with("--") {
                // Lengths, which the layouts change. A colour is set once, at the top.
                assert!(["--margin", "--picture"].contains(&name.as_str()), "{line}");
            }
            let takes_a_colour = ["color", "background", "border", "outline", "shadow"]
                .iter()
                .chain(&["decoration", "fill", "stroke", "image", "emphasis", "rule"])
                .any(|part| name.contains(part))
                && !["color-scheme", "forced-color-adjust"].contains(&name.as_str());
            if !takes_a_colour {
                continue;
            }
            for word in value.split(' ') {
                let variable = word.starts_with("var(--") && word.ends_with(')');
                let length = word.starts_with(|c: char| c.is_ascii_digit());
                assert!(variable || length || PLAIN.contains(&word), "{line}");
            }
        }
    }
}

#[test]
fn the_wordmark_is_the_apps() {
    let tokens = rule(&read(TOKENS), ":root");
    let shell = read(SHELL);
    let merged = |selectors: &[&str]| {
        let mut all = Declarations::new();
        for selector in selectors {
            all.extend(rule(&shell, selector));
        }
        all
    };
    let [mark, seal, home, home_seal, home_name] = APP_WORDMARK;
    for (selector, theirs) in [
        (".wordmark", merged(&[mark, home])),
        (".stamp", merged(&[seal, home_seal])),
        (".wordmark-name", merged(&[home_name])),
    ] {
        let ours = rule(SITE, selector);
        // A second rule for it, in any layout, could change what the first one sets.
        let count = all_rules(SITE)
            .iter()
            .filter(|(name, _)| {
                name.split([',', ' ', '>', '+', '~', ':'])
                    .any(|part| part == selector)
            })
            .count();
        assert_eq!(count, 1, "rules for {selector}");
        for (name, value) in theirs {
            // Where the wordmark sits in the app's sidebar, and that it is a link there.
            if ["align-self", "margin", "color", "text-decoration"].contains(&name.as_str())
                && selector == ".wordmark"
            {
                continue;
            }
            assert_eq!(ours.get(&name), Some(&value), "{selector} {name}");
            for variable in value.split("var(").skip(1) {
                let variable = variable.split(')').next().expect("a name");
                assert!(tokens.contains_key(variable), "the app has no {variable}");
            }
        }
    }
}

#[test]
fn the_licence_page_lists_the_apps_works() {
    let page = render_licence();
    let mut works = WORKS.lines().map(|line| {
        line.split_once(" | ")
            .unwrap_or_else(|| panic!("no licence on {line:?}"))
    });
    let (name, licence) = works.next().expect("the app itself");
    assert_eq!(name, "taiyaku");
    assert!(page.contains(licence), "{licence}");
    // The site says it is under the app's licence.
    assert_eq!(env!("CARGO_PKG_LICENSE"), licence);

    let mut rows = 0;
    for (name, licence) in works {
        let row = format!("<tr><td>{name}</td><td>{licence}</td></tr>");
        assert!(page.contains(&row), "{row}");
        rows += 1;
    }
    assert!(rows > 0);
    assert_eq!(page.matches("<tr><td>").count(), rows);
}

/// The works on the app's licence page, from the list in its source.
fn works_of_the_app() -> String {
    let page = read(LICENCE_PAGE);
    let names = read(LICENCE_NAMES);
    let constants: BTreeMap<&str, &str> = page
        .lines()
        .chain(names.lines())
        .filter_map(|line| line.trim_start_matches("export ").strip_prefix("const "))
        .filter_map(|line| line.split_once(" = '"))
        .map(|(name, value)| (name, value.trim_end_matches('\'')))
        .collect();
    let (_, list) = page.split_once("const WORKS").expect("the list of works");
    let (list, _) = list.split_once("\n]").expect("the end of the list");
    let mut works = String::new();
    let mut name = None;
    for line in list.lines().map(|line| line.trim().trim_end_matches(',')) {
        if let Some(value) = line.strip_prefix("name: '") {
            name = Some(value.trim_end_matches('\''));
        } else if let Some(value) = line.strip_prefix("licence: ") {
            // The list's type has a line that starts alike, before any work.
            let Some(name) = name.take() else { continue };
            let licence = constants
                .get(value)
                .unwrap_or_else(|| panic!("no value for {value}"));
            writeln!(works, "{name} | {licence}").expect("a string takes text");
        }
    }
    works
}

#[test]
fn the_copies_are_the_apps() {
    let update = env::var_os("UPDATE").is_some();
    for (copy, now) in [
        ("assets/app-licences.txt", works_of_the_app()),
        ("assets/favicon.svg", read(ICON)),
    ] {
        if update {
            fs::write(Path::new(env!("CARGO_MANIFEST_DIR")).join(copy), now)
                .expect("the copy is written");
            continue;
        }
        assert!(
            read(copy) == now,
            "the app has changed and {copy} has not. Run: UPDATE=1 cargo test --test app"
        );
    }
}
