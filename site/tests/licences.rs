//! What the licence page says about this site, checked against the site itself.

use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    fmt::Write,
    fs,
    path::Path,
    process::Command,
};
use taiyaku_site::page::render_licence;

const LIST: &str = "assets/crates.txt";

/// The image's target, so that the list is the same wherever it is written.
const TARGET: &str = "x86_64-unknown-linux-musl";

/// Licence texts for the packages that come without one, by repository. Each is the file at
/// the root of that repository. MIT and BSD ask for the text to go wherever the code does.
const KEPT: [(&str, &str); 8] = [
    (
        "https://github.com/dropbox/rust-alloc-no-stdlib",
        "alloc-no-stdlib.txt",
    ),
    ("https://github.com/leptos-rs/leptos", "leptos.txt"),
    ("https://github.com/rustwasm/gloo", "gloo.txt"),
    ("https://github.com/rs-tml/rstml", "rstml.txt"),
    (
        "https://github.com/WorldSEnder/wasm-split-prototype",
        "wasm-split.txt",
    ),
    (
        "https://github.com/rutrum/convert-case-extras",
        "none-published.txt",
    ),
    (
        "https://github.com/whentze/drain_filter_polyfill",
        "none-published.txt",
    ),
    (
        "https://github.com/JonathanBrouwer/erased",
        "none-published.txt",
    ),
];

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default()
}

/// The packages the server is built from: everything it depends on, directly or not, less
/// what only the tests use.
fn packages() -> Vec<Value> {
    let output = Command::new(env!("CARGO"))
        .args(["metadata", "--locked", "--format-version=1"])
        .args(["--filter-platform", TARGET])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .output()
        .expect("cargo runs");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let metadata: Value = serde_json::from_slice(&output.stdout).expect("cargo's JSON");
    let nodes: BTreeMap<&str, &Value> = metadata["resolve"]["nodes"]
        .as_array()
        .expect("nodes")
        .iter()
        .map(|node| (text(&node["id"]), node))
        .collect();
    let root = text(&metadata["resolve"]["root"]);
    let mut found = BTreeSet::new();
    let mut next = vec![root];
    while let Some(id) = next.pop() {
        for dep in nodes[id]["deps"].as_array().expect("dependencies") {
            let mut kinds = dep["dep_kinds"].as_array().expect("kinds").iter();
            let built_in = kinds.any(|kind| kind["kind"] != "dev");
            let id = text(&dep["pkg"]);
            if built_in && found.insert(id) {
                next.push(id);
            }
        }
    }
    let mut packages: Vec<Value> = metadata["packages"]
        .as_array()
        .expect("packages")
        .iter()
        .filter(|package| found.contains(text(&package["id"])))
        .cloned()
        .collect();
    packages.sort_by_key(label);
    packages
}

fn label(package: &Value) -> String {
    format!("{} {}", text(&package["name"]), text(&package["version"]))
}

/// The licence files a package comes with, or the one kept here for it.
fn notices(package: &Value) -> Vec<String> {
    let manifest = Path::new(text(&package["manifest_path"]));
    let mut files: Vec<_> = fs::read_dir(manifest.parent().expect("a directory"))
        .expect("the package's files")
        .map(|entry| entry.expect("a file").path())
        .filter(|path| {
            let name = path.file_name().unwrap_or_default().to_string_lossy();
            let name = name.to_lowercase();
            path.is_file()
                && ["license", "licence", "copying", "notice", "unlicense"]
                    .iter()
                    .any(|start| name.starts_with(start))
        })
        .collect();
    files.sort();
    if files.is_empty() {
        let repository = text(&package["repository"]);
        let kept = KEPT.iter().find(|(url, _)| {
            repository
                .strip_prefix(url)
                .is_some_and(|rest| rest.is_empty() || rest.starts_with(['/', '.']))
        });
        let (_, file) = kept.unwrap_or_else(|| {
            panic!(
                "{} comes with no licence text. Take it from {repository} into licences/, \
                 and add it to KEPT",
                label(package)
            )
        });
        files.push(
            Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("licences")
                .join(file),
        );
    }
    files
        .iter()
        .map(|path| {
            let notice = fs::read_to_string(path).expect("a text file");
            let lines: Vec<&str> = notice.lines().map(str::trim_end).collect();
            lines.join("\n").trim_matches('\n').to_owned()
        })
        .collect()
}

/// The whole list: a heading, one line for each package, then each notice once, under the
/// packages it came with.
fn list() -> String {
    let packages = packages();
    let mut list = String::from("The Rust packages this site's server is built from\n\n");
    let mut texts: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for package in &packages {
        let label = label(package);
        let licence = text(&package["license"]);
        assert!(!licence.is_empty(), "{label} names no licence");
        let source = text(&package["repository"]);
        writeln!(list, "{label} | {licence} | {source}").expect("a string takes text");
        for notice in notices(package) {
            texts.entry(notice).or_default().push(label.clone());
        }
    }
    let mut texts: Vec<_> = texts.into_iter().collect();
    texts.sort_by(|(_, a), (_, b)| a.cmp(b));
    for (notice, packages) in texts {
        let rule = "-".repeat(72);
        write!(list, "\n{rule}\n{}\n\n{notice}\n", packages.join(", "))
            .expect("a string takes text");
    }
    list
}

#[test]
fn the_package_list_is_the_one_in_the_lock_file() {
    let list = list();
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(LIST);
    if env::var_os("UPDATE").is_some() {
        fs::write(path, list).expect("the list is written");
        return;
    }
    let kept = fs::read_to_string(path).expect("the list");
    // Not assert_eq, which would print both lists whole.
    let changed = list.lines().zip(kept.lines()).find(|(new, old)| new != old);
    assert!(
        list == kept,
        "{LIST} is out of date, first at {changed:?}. Run: UPDATE=1 cargo test --test licences"
    );

    let count = kept.lines().filter(|line| line.contains(" | ")).count();
    let page = render_licence();
    assert!(
        page.contains(&format!("{count} open-source Rust packages")),
        "the page does not say {count}: {page}"
    );
}

#[test]
fn every_package_has_a_licence_text() {
    let list = list();
    let rule = format!("\n{}\n", "-".repeat(72));
    let mut parts = list.split(&rule);
    let listed: BTreeSet<&str> = parts
        .next()
        .expect("the packages")
        .lines()
        .filter_map(|line| line.split_once(" | "))
        .map(|(label, _)| label)
        .collect();
    let mut covered = BTreeSet::new();
    for part in parts {
        let (labels, notice) = part.split_once("\n\n").expect("a licence text");
        // Some files only point to the package's others. The shortest whole licence has 664.
        if notice.len() > 600 {
            covered.extend(labels.split(", "));
        }
    }
    assert!(!listed.is_empty());
    assert_eq!(listed, covered);
}

#[test]
fn the_page_names_every_font_and_its_copyright() {
    let page = render_licence();
    let css = include_str!("../assets/site.css");
    let families: BTreeSet<&str> = css
        .split("@font-face")
        .skip(1)
        .map(|rule| {
            let (_, name) = rule.split_once("font-family: \"").expect("a family");
            name.split('"').next().expect("a name")
        })
        .collect();
    let font_licence = include_str!("../assets/OFL.txt");
    assert!(font_licence.contains("SIL Open Font License, Version 1.1"));

    let (_, fonts) = page.split_once("<dt>Fonts</dt>").expect("the fonts");
    let (fonts, _) = fonts.split_once("<dt>").expect("the part after the fonts");
    let named: Vec<&str> = fonts
        .split("<p>")
        .skip(1)
        .filter_map(|line| line.split_once(". Copyright"))
        .map(|(name, _)| name)
        .collect();
    assert_eq!(named, families.into_iter().collect::<Vec<_>>());
    for line in fonts.split("Copyright ").skip(1) {
        let holder = line.split('.').next().expect("a holder");
        let copyright = format!("Copyright {holder}");
        assert!(font_licence.contains(&copyright), "{copyright}");
    }
}

#[test]
fn the_page_and_the_artwork_notes_agree() {
    let page = render_licence();
    let notes = include_str!("../art/README.md");
    for fact in [
        "正チャンの其後",
        "page 6",
        "Shosei Oda",
        "Katsuichi Kabashima",
        "1926",
        "Oda died in 1967 and Kabashima in 1965",
        "https://dl.ndl.go.jp/info:ndljp/pid/1717943",
    ] {
        assert!(page.contains(fact), "the page lacks {fact}");
        assert!(notes.contains(fact), "art/README.md lacks {fact}");
    }
}
