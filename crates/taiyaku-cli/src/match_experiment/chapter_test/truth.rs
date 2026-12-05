//! The volumes whose contents pages say which held-out chapters each holds,
//! and the extraction of their first pages for someone to transcribe.
//!
//! These are the only held-out pages read before the freeze, and they are
//! only written out as images: no member is fingerprinted or scored here.

use std::collections::BTreeMap;
use std::path::Path;

use super::super::sheet::{slug, truth_extract};

/// Pages extracted from each volume, enough to reach its contents page.
pub(super) const PAGES: u32 = 12;

/// The volumes whose first pages are extracted, by library path.
///
/// For each held-out series with a volume held, its volumes from the last
/// held one back to one whose range reaches the lowest whole chapter number
/// in the series' directories: every one where that number is 0 or 1, else
/// the last three to start, extended as the transcribed ranges show the
/// need. A raw volume stands in only where no English volume of its number
/// is held. Ore dake's v14 and v15, "Side Stories 1" and "2", are its
/// volumes 14 and 15.
pub(super) const SHEET_VOLUMES: &[&str] = &[
    "Volumes/Chainsaw Man/Chainsaw Man - v18 (2025).cbz",
    "Volumes/Chainsaw Man/Chainsaw Man - v19 (2025).cbz",
    "Volumes/Chainsaw Man/Chainsaw Man - v20 (2026).cbz",
    "Volumes/Dandadan/Dandadan - v01 (2022).cbz",
    "Volumes/Dandadan/Dandadan - v02 (2023).cbz",
    "Volumes/Dandadan/Dandadan - v03 (2023).cbz",
    "Volumes/Dandadan/Dandadan - v04 (2023).cbz",
    "Volumes/Dandadan/Dandadan - v05 (2023).cbz",
    "Volumes/Dandadan/Dandadan - v06 (2024).cbz",
    "Volumes/Dandadan/Dandadan - v07 (2024).cbz",
    "Volumes/Dandadan/Dandadan - v08 (2024).cbz",
    "Volumes/Dandadan/Dandadan - v09 (2024).cbz",
    "Volumes/Dandadan/Dandadan - v10 (2024).cbz",
    "Volumes/Dandadan/Dandadan - v11 (2025).cbz",
    "Volumes/Dandadan/Dandadan - v12 (2025).cbz",
    "Volumes/Dandadan/Dandadan - v13 (2025).cbz",
    "Volumes/Dandadan/Dandadan - v14 (2025).cbz",
    "Volumes/Dandadan/Dandadan - v15 (2025).cbz",
    "Volumes/Dandadan/Dandadan - v16 (2025).cbz",
    "Volumes/Dandadan/Dandadan - v17 (2026).cbz",
    "Volumes/RuriDragon/RuriDragon - v01 (2025).cbz",
    "Volumes/RuriDragon/RuriDragon - v02 (2025).cbz",
    "Volumes/RuriDragon/RuriDragon - v03 (2026).cbz",
    "Raw/RuriDragon/[眞藤雅興] ルリドラゴン 第05巻.cbz",
    "Volumes/Tongari Boushi no Atelier/Tongari Boushi no Atelier - v12 (2024).cbz",
    "Volumes/Tongari Boushi no Atelier/Tongari Boushi no Atelier - v13 (2025).cbz",
    "Volumes/Tongari Boushi no Atelier/Tongari Boushi no Atelier - v14 (2026).cbz",
    "Raw/Tongari Boushi no Atelier/Tongari Boushi no Atelier v16",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v01 (2021).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v02 (2022).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v03 (2022).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v04 (2022).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v05 (2022).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v06 (2022).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v07 (2023).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v08 (2023).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v09 (2023).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v10 (2024).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v11 (2024).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v12 (2025).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v13 (2025).cbz",
    "Volumes/Sousou no Frieren/Sousou no Frieren - v14 (2026).cbz",
    "Volumes/Spy × Family/Spy × Family - v13 (2025).cbz",
    "Volumes/Spy × Family/Spy × Family - v14 (2025).cbz",
    "Volumes/Spy × Family/Spy × Family - v15 (2025).cbz",
    "Volumes/Grand Blue Dreaming/Grand Blue Dreaming - v19 (2023).cbz",
    "Volumes/Grand Blue Dreaming/Grand Blue Dreaming - v20 (2024).cbz",
    "Volumes/Grand Blue Dreaming/Grand Blue Dreaming - v21 (2025).cbz",
    "Volumes/Maoujou de Oyasumi/Maoujou de Oyasumi - v28 (2025).cbz",
    "Volumes/Maoujou de Oyasumi/Maoujou de Oyasumi - v29 (2026).cbz",
    "Volumes/Maoujou de Oyasumi/Maoujou de Oyasumi - v30 (2026).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v01 (2021).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v02 (2021).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v03 (2021).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v04 (2022).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v05 (2022).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v06 (2023).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v07 (2023).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v08 (2024).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v09 (2024).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v10 (2024).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v11 (2025).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v12 (2025).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v13 (2025).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v14 - Side Stories 1 (2025).cbz",
    "Volumes/Ore dake Level Up na Ken/Ore dake Level Up na Ken - v15 - Side Stories 2 (2026).cbz",
];

/// Which the owner ruled right where a chapter's name and a contents page
/// place it differently.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Wins {
    Print,
    Name,
}

/// The owner's ruling on one chapter, by library path.
#[derive(Debug, Clone, Copy)]
pub(super) struct Ruling {
    pub path: &'static str,
    pub wins: Wins,
    /// When the owner ruled, written into the truth where the name wins.
    pub date: &'static str,
}

/// The owner's rulings on the chapters whose name and contents page
/// disagree: `members::name_truth` refuses each disagreement until it has
/// one.
pub(super) const OWNER: &[Ruling] = &[];

const HEADER: &str = "slug\tpages\tpath";

/// Extracts the first `pages` pages of each of `volumes` not yet extracted
/// under `out`, as [`truth_extract`] writes them, then rewrites
/// `out/index.tsv` to name every one of `volumes` in order, under `stamp`.
/// Returns how many it extracted.
///
/// A volume is extracted when its directory is missing or the index gives
/// it no page count, so one added to the list, or one that failed, is read
/// on the next run, and the pages of one being transcribed are left alone.
pub(super) fn extract_missing(
    library: &Path,
    out: &Path,
    volumes: &[&str],
    pages: u32,
    stamp: &str,
) -> Result<usize, String> {
    let index = out.join("index.tsv");
    let before = read_or_empty(&index)?;
    let counted = rows(&before);
    let missing: Vec<&str> = (volumes.iter().copied())
        .filter(|v| !out.join(slug(v)).is_dir() || !counted.get(v).is_some_and(|&(_, n)| n))
        .collect();
    if missing.is_empty() {
        return Ok(0);
    }
    // truth_extract writes an index naming only the volumes it was given,
    // so the rows of those extracted before are put back.
    let done = truth_extract(library, out, &missing, pages);
    let rewritten = read_or_empty(&index).and_then(|after| {
        let text = merged(stamp, volumes, &counted, &rows(&after));
        std::fs::write(&index, text).map_err(|e| format!("{}: {e}", index.display()))
    });
    done.and(rewritten).map(|()| missing.len())
}

fn read_or_empty(file: &Path) -> Result<String, String> {
    match std::fs::read_to_string(file) {
        Ok(text) => Ok(text),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(format!("{}: {e}", file.display())),
    }
}

/// An index's rows by volume path: the line, and whether it gives a page
/// count rather than an error.
fn rows(index: &str) -> BTreeMap<&str, (&str, bool)> {
    (index.lines())
        .filter(|&line| line != HEADER)
        .filter_map(|line| {
            let mut cells = line.splitn(3, '\t');
            let (_, pages, path) = (cells.next()?, cells.next()?, cells.next()?);
            Some((path, (line, pages.parse::<u32>().is_ok())))
        })
        .collect()
}

/// The index naming each of `volumes` by its newest row.
fn merged(
    stamp: &str,
    volumes: &[&str],
    before: &BTreeMap<&str, (&str, bool)>,
    after: &BTreeMap<&str, (&str, bool)>,
) -> String {
    let mut text = format!("{stamp}\n{HEADER}\n");
    for v in volumes {
        if let Some(&(line, _)) = after.get(v).or_else(|| before.get(v)) {
            text.push_str(line);
            text.push('\n');
        }
    }
    text
}
