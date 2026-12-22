//! The held-out material, by name: each archive's series, kind and number as
//! its name gives them, and the pairs each line judges it on. A truth no name
//! gives waits until the contents pages give it. Only the one held-out run
//! reads pages, after checking the freeze and reserving the evidence.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt::Write as _;
use std::fs::{self, File};
use std::io::{self, Write as _};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};

use rayon::prelude::*;
use serde::{Deserialize, Serialize};

use super::super::chapter_test::name::{Marked, chapter_at, volume_at};
use super::super::held_out::{frozen_file, one_commit, provenance_of};
use super::super::lookup::print_path;
use super::super::manifest::{Adjudication, stem, without_parens};
use super::super::rule::MIN_CHAPTER_SLOTS;
use super::super::volume_test::bar::sha256_hex;
use super::super::volume_test::run::{
    GitFacts, all_committed, cache_is_unused, no_code_since_the_freeze,
};
use super::Variant;
use super::freeze::{FrozenPrint, Prediction};
use super::lines::{Line, family};
use super::rescore::{put, score_pair};

// The series keys. `members.json` and the name digest hold them, so they stay
// as they are whatever the staged directories are called.
pub(super) const JUJUTSU_KAISEN: &str = "jujutsu-kaisen";
pub(super) const JUJUTSU_KAISEN_0: &str = "jujutsu-kaisen-0";
pub(super) const AKANE_BANASHI: &str = "akane-banashi";
pub(super) const KIMETSU_NO_YAIBA: &str = "kimetsu-no-yaiba";
pub(super) const KIMETSU_GAKUEN: &str = "kimetsu-gakuen";
pub(super) const GOBLIN_SLAYER: &str = "goblin-slayer";
pub(super) const YEAR_ONE: &str = "goblin-slayer-year-one";
pub(super) const GAIDEN_2: &str = "goblin-slayer-gaiden-2";
/// Square Enix's drawing of the Kusuriya story.
pub(super) const KUSURIYA: &str = "kusuriya-square-enix";
/// Shogakukan's drawing of the same story: its English chapters and its
/// originals, the `nazotokitecho`.
pub(super) const MAOMAOS_NOTES: &str = "maomaos-notes";
pub(super) const ZELDA: &str = "zelda";
pub(super) const ZELDA_LEGENDARY: &str = "zelda-legendary";
pub(super) const INITIAL_D: &str = "initial-d";
pub(super) const INITIAL_D_OMNIBUS: &str = "initial-d-omnibus";
const DAI_DARK: &str = "dai-dark";
const DOROHEDORO: &str = "dorohedoro";

/// Every series key. A member under any other is refused: a misspelt key
/// would drop its series' partner pairs without a word.
const SERIES: &[&str] = &[
    JUJUTSU_KAISEN,
    JUJUTSU_KAISEN_0,
    AKANE_BANASHI,
    KIMETSU_NO_YAIBA,
    KIMETSU_GAKUEN,
    GOBLIN_SLAYER,
    YEAR_ONE,
    GAIDEN_2,
    KUSURIYA,
    MAOMAOS_NOTES,
    ZELDA,
    ZELDA_LEGENDARY,
    INITIAL_D,
    INITIAL_D_OMNIBUS,
    DAI_DARK,
    DOROHEDORO,
];

/// Two series whose material is wrong against each other's, read both ways:
/// a chapter of one against a volume of the other, two chapters of one
/// number, and an English volume of one against one of the other.
pub(super) const PARTNERS: &[(&str, &str)] = &[
    (JUJUTSU_KAISEN_0, JUJUTSU_KAISEN),
    (YEAR_ONE, GOBLIN_SLAYER),
    (GAIDEN_2, GOBLIN_SLAYER),
    (GAIDEN_2, YEAR_ONE),
    (KIMETSU_GAKUEN, KIMETSU_NO_YAIBA),
    (MAOMAOS_NOTES, KUSURIYA),
];

/// A series whose one English volume stands as the other's volume 0 on the
/// volume line: the originals number Jujutsu Kaisen 0 as Jujutsu Kaisen's v00.
const VOLUME_ZERO: &[(&str, &str)] = &[(JUJUTSU_KAISEN_0, JUJUTSU_KAISEN)];

/// Originals of the first series, drawn by another artist from the story the
/// second's English volumes tell. The volume of their number tells the same
/// part of the story in other drawings, so it and its neighbours are the
/// hardest wrong pairs those originals have.
const ADAPTATIONS: &[(&str, &str)] = &[(MAOMAOS_NOTES, KUSURIYA)];

/// An omnibus series and the series whose singles it collects.
const OMNIBUSES: &[(&str, &str)] = &[(ZELDA_LEGENDARY, ZELDA), (INITIAL_D_OMNIBUS, INITIAL_D)];

/// What an archive of the new material is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub(super) enum NewKind {
    /// An English volume.
    Volume,
    /// A Japanese volume.
    Raw,
    /// A chapter, or a part of one.
    Chapter,
    /// An English volume that collects several singles.
    Omnibus,
}

/// One archive of the new material. The fields before `in_volume` come from
/// its name and the name digest holds them; the four after are its truth,
/// which may be filled after the freeze without moving the digest.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct NewMember {
    pub path: String,
    pub series: String,
    pub kind: NewKind,
    /// As named: `"00"`, `"054"`, `"1"`.
    pub number: Option<String>,
    /// Which part this is of a chapter cut into parts.
    pub part: Option<u32>,
    pub family: String,
    pub ltr: bool,
    /// An omnibus's singles, by path, from the titles in the names.
    pub holds: Vec<String>,
    /// The English volume, by path, that holds this chapter.
    pub in_volume: Option<String>,
    /// A chapter newer than any volume of its series.
    pub after_volumes: bool,
    /// Where the truth came from, such as `"name"`.
    pub truth: Option<String>,
    /// An omnibus's singles, by path, from its contents pages.
    pub holds_truth: Option<Vec<String>>,
}

/// A staged directory and what its archives are.
pub(super) struct DirRow {
    pub dir: &'static str,
    pub series: &'static str,
    pub kind: NewKind,
    pub ltr: bool,
}

/// Every staged directory, by name. Every one holds Japanese comics, read
/// right to left. Jujutsu Kaisen 0's one English volume has a directory of
/// its own: a row keys a whole directory, and the NAS keeps that volume among
/// Jujutsu Kaisen's.
pub(super) const ROWS: &[DirRow] = &[
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Akane Banashi",
        AKANE_BANASHI,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Demon Slayer_ Kimetsu no Yaiba",
        KIMETSU_NO_YAIBA,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Goblin Slayer",
        GOBLIN_SLAYER,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Goblin Slayer_ Side Story Year One",
        YEAR_ONE,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Jujutsu Kaisen",
        JUJUTSU_KAISEN,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Kimetsu no Yaiba",
        KIMETSU_NO_YAIBA,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Cirvox (Understory) (ALL)/Kusuriya no Hitorigoto",
        KUSURIYA,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/MarshFen (EN)/Jujutsu Kaisen 0",
        JUJUTSU_KAISEN_0,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/MarshFen (EN)/The Apothecary Diaries_ Maomao's Notes from the Inner Palace",
        MAOMAOS_NOTES,
        NewKind::Chapter,
    ),
    // MivzoGrak is the current endpoint of the Mossyharbour extension.
    rtl(
        "Chapters/Titletree/mangas/Mossyharbour (EN)/Dai Dark",
        DAI_DARK,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/Mossyharbour (EN)/Dorohedoro",
        DOROHEDORO,
        NewKind::Chapter,
    ),
    rtl(
        "Chapters/Titletree/mangas/MapleKettle (EN)/Dai Dark",
        DAI_DARK,
        NewKind::Chapter,
    ),
    rtl("Volumes/Akane-banashi", AKANE_BANASHI, NewKind::Volume),
    rtl("Volumes/Goblin Slayer", GOBLIN_SLAYER, NewKind::Volume),
    rtl(
        "Volumes/Goblin Slayer Gaiden - Year One",
        YEAR_ONE,
        NewKind::Volume,
    ),
    rtl(
        "Volumes/Goblin Slayer Gaiden 2 - Tsubanari no Daikatana",
        GAIDEN_2,
        NewKind::Volume,
    ),
    rtl("Volumes/Inisharu Di", INITIAL_D, NewKind::Volume),
    rtl(
        "Volumes/Inisharu Di (Omnibus Edition)",
        INITIAL_D_OMNIBUS,
        NewKind::Omnibus,
    ),
    rtl("Volumes/Jujutsu Kaisen", JUJUTSU_KAISEN, NewKind::Volume),
    rtl(
        "Volumes/Jujutsu Kaisen 0",
        JUJUTSU_KAISEN_0,
        NewKind::Volume,
    ),
    rtl(
        "Volumes/Kimetsu no Yaiba",
        KIMETSU_NO_YAIBA,
        NewKind::Volume,
    ),
    rtl(
        "Volumes/Kimetsu no Yaiba - Kimetsu Gakuen!",
        KIMETSU_GAKUEN,
        NewKind::Volume,
    ),
    rtl("Volumes/Kusuriya no Hitorigoto", KUSURIYA, NewKind::Volume),
    rtl("Volumes/The Legend of Zelda", ZELDA, NewKind::Volume),
    rtl(
        "Volumes/The Legend of Zelda (Legendary Edition)",
        ZELDA_LEGENDARY,
        NewKind::Omnibus,
    ),
    rtl("Raw/Jujutsu Kaisen", JUJUTSU_KAISEN, NewKind::Raw),
    rtl("Raw/Kimetsu no Yaiba", KIMETSU_NO_YAIBA, NewKind::Raw),
    rtl("Raw/Kusuriya no Hitorigoto", KUSURIYA, NewKind::Raw),
    rtl(
        "Raw/Kusuriya no Hitorigoto - Nazotoki Techou",
        MAOMAOS_NOTES,
        NewKind::Raw,
    ),
];

const fn rtl(dir: &'static str, series: &'static str, kind: NewKind) -> DirRow {
    DirRow {
        dir,
        series,
        kind,
        ltr: false,
    }
}

/// One held-out pair on one line. `truth` is `None` while the pair waits for
/// a truth no name gives; `built_in` names why a wrong pair the spec builds
/// in is wrong.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct HeldPair {
    pub line: Line,
    pub a: String,
    pub b: String,
    pub truth: Option<bool>,
    pub kind: String,
    pub built_in: Option<&'static str>,
}

/// The chapters a volume's page names say it holds, each once, in the order
/// the entries give them: `c069 (v14) - p001.jpg` names chapter `"069"`. An
/// entry in any other form names none, so a volume named otherwise gives no
/// truth here and waits for its contents pages.
pub(super) fn chapters_in_page_names(entries: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut chapters = Vec::new();
    for entry in entries {
        let name = entry.rsplit('/').next().unwrap_or(entry);
        if let Some(chapter) = chapter_in(name)
            && seen.insert(chapter)
        {
            chapters.push(chapter.to_owned());
        }
    }
    chapters
}

/// The chapter in a page name's `c069 (v14)`: a `c` that starts the name or
/// a word, the chapter's digits (a `.` and more digits allowed), then the
/// volume's in brackets.
fn chapter_in(name: &str) -> Option<&str> {
    let digits = |text: &str| {
        text.find(|ch: char| !ch.is_ascii_digit())
            .unwrap_or(text.len())
    };
    name.match_indices('c').find_map(|(at, _)| {
        let starts_word = name[..at]
            .chars()
            .next_back()
            .is_none_or(|ch| !ch.is_alphanumeric());
        let rest = &name[at + 1..];
        let mut end = digits(rest);
        if let Some(fraction) = rest[end..].strip_prefix('.')
            && digits(fraction) > 0
        {
            end += 1 + digits(fraction);
        }
        let volume = rest[end..].strip_prefix(" (v")?;
        let volume_end = digits(volume);
        (starts_word && end > 0 && volume_end > 0 && volume[volume_end..].starts_with(')'))
            .then(|| &rest[..end])
    })
}

/// Each archive's member from its path below the library and its directory's
/// row in [`ROWS`], and each path that could not be read, with why.
pub(super) fn draft(paths: &[String]) -> (Vec<NewMember>, Vec<String>) {
    draft_from(ROWS, paths)
}

/// [`draft`] over `rows`. A path no row places, a name with no archive
/// suffix, a raw or whole chapter whose name gives no number, and an extra
/// are no members: each would bring a pair no rule judges, or refuse the
/// whole set.
pub(super) fn draft_from(rows: &[DirRow], paths: &[String]) -> (Vec<NewMember>, Vec<String>) {
    let (mut members, mut unread) = (Vec::new(), Vec::new());
    for path in paths {
        let dir = path.rsplit_once('/').map_or("", |(dir, _)| dir);
        let drafted = (rows.iter().find(|row| row.dir == dir))
            .ok_or("no row names its directory")
            .and_then(|row| drafted(path, row));
        match drafted {
            Ok(m) => members.push(m),
            Err(why) => unread.push(format!("{path}: {why}")),
        }
    }
    hold_by_titles(&mut members, &mut unread);
    (members, unread)
}

/// One archive's member from its name and its directory's row. A volume or
/// an omnibus may name no number, as Jujutsu Kaisen 0's one volume does; a
/// rule that needs one refuses it in [`held_pairs`].
fn drafted(path: &str, row: &DirRow) -> Result<NewMember, &'static str> {
    let name = path.rsplit('/').next().unwrap_or(path);
    if stem(name).len() == name.len() {
        return Err("not an archive");
    }
    let text = without_parens(stem(name));
    let family = family(path);
    let volume = || match first_marked(&text, volume_at) {
        Some((_, Marked::One(number, ..))) => Some(number.to_owned()),
        _ => None,
    };
    let (number, part) = match row.kind {
        NewKind::Volume | NewKind::Omnibus => (volume(), None),
        NewKind::Raw => (Some(volume().ok_or("no volume number")?), None),
        NewKind::Chapter => {
            let number = match first_marked(&text, chapter_at) {
                Some((_, Marked::One(number, false, _))) => number,
                // An extra may be printed in any volume or none, and is no
                // copy of the chapter whose number it shares.
                Some((_, Marked::One(_, true, _))) => {
                    return Err("an extra, which its number does not place");
                }
                _ => return Err("no chapter number"),
            };
            match number.split_once('.') {
                // Mossyharbour numbers each part of a chapter it cut with a
                // fraction; elsewhere a fraction is the chapter's own number.
                Some((whole, part)) if family == "mossyharbour" => {
                    let part = part.parse().map_err(|_| "no part number")?;
                    (Some(whole.to_owned()), Some(part))
                }
                _ => (Some(number.to_owned()), None),
            }
        }
    };
    Ok(NewMember {
        path: path.to_owned(),
        series: row.series.to_owned(),
        kind: row.kind,
        number,
        part,
        family: family.to_owned(),
        ltr: row.ltr,
        holds: Vec::new(),
        in_volume: None,
        after_volumes: false,
        truth: None,
        holds_truth: None,
    })
}

/// The first marker `at` reads in `text`, as the chapter test's reader
/// reads it, and where the marker starts.
fn first_marked(
    text: &str,
    at: fn(&[u8], usize) -> Option<Marked<'_>>,
) -> Option<(usize, Marked<'_>)> {
    let b = text.as_bytes();
    (0..b.len()).find_map(|i| at(b, i).map(|marked| (i, marked)))
}

/// Each omnibus's singles, those whose [`title`] its name holds. A series
/// none of whose singles names a title gives its omnibuses none, so they wait
/// for their contents pages. One that titles only some gives none either,
/// since a single the titles miss would be judged a wrong pair though inside;
/// each untitled single is named, as is each omnibus no title finds and each
/// single no omnibus holds, and each stays a member.
fn hold_by_titles(members: &mut [NewMember], unread: &mut Vec<String>) {
    for &(collects, singles) in OMNIBUSES {
        let titled: Vec<(String, Vec<String>)> = (of_kind(members, NewKind::Volume))
            .filter(|m| m.series == singles)
            .map(|m| (m.path.clone(), title(&m.path)))
            .collect();
        let untitled: Vec<&String> = (titled.iter())
            .filter(|(_, title)| title.is_empty())
            .map(|(path, _)| path)
            .collect();
        if untitled.len() == titled.len() {
            continue;
        }
        if !untitled.is_empty() {
            let why =
                format!("names no title, so no omnibus of {collects} holds a single by title");
            unread.extend(untitled.iter().map(|path| format!("{path}: {why}")));
            continue;
        }
        let mut held = HashSet::new();
        for omnibus in
            (members.iter_mut()).filter(|m| m.kind == NewKind::Omnibus && m.series == collects)
        {
            let name = omnibus.path.rsplit('/').next().unwrap_or(&omnibus.path);
            let words = words(&without_parens(stem(name)));
            omnibus.holds = (titled.iter())
                .filter(|(_, title)| words.windows(title.len()).any(|w| w == title.as_slice()))
                .map(|(path, _)| path.clone())
                .collect();
            if omnibus.holds.is_empty() {
                unread.push(format!("{}: names no single's title", omnibus.path));
            }
            held.extend(omnibus.holds.iter().cloned());
        }
        for (path, _) in titled.iter().filter(|(path, _)| !held.contains(path)) {
            unread.push(format!("{path}: no omnibus of {collects} names its title"));
        }
    }
}

/// A single's title: its name's words after its directory's and its volume
/// marker, less a closing `Part N`, since an omnibus names a game once for
/// all its parts. `The Legend of Zelda v01 - Ocarina of Time Part 1` in
/// `The Legend of Zelda` is `ocarina of time`.
fn title(path: &str) -> Vec<String> {
    let (dir, name) = path.rsplit_once('/').unwrap_or(("", path));
    let mut text = without_parens(stem(name));
    let marker = match first_marked(&text, volume_at) {
        Some((start, Marked::One(_, _, end))) => Some(start..end),
        _ => None,
    };
    if let Some(marker) = marker {
        text.replace_range(marker, " ");
    }
    let series = words(&without_parens(dir.rsplit('/').next().unwrap_or(dir)));
    let mut title = words(&text);
    if title.starts_with(&series) {
        title.drain(..series.len());
    }
    let closing_part = matches!(&title[..], [.., part, n]
        if matches!(part.as_str(), "part" | "pt") && n.bytes().all(|b| b.is_ascii_digit()));
    if closing_part {
        title.truncate(title.len() - 2);
    }
    title
}

/// `text`'s words, in lower case.
fn words(text: &str) -> Vec<String> {
    (text.split(|c: char| !c.is_alphanumeric()))
        .filter(|word| !word.is_empty())
        .map(str::to_lowercase)
        .collect()
}

/// Each chapter's English volume from the volumes' page names, `names`
/// listing a volume's by its path: `in_volume` and truth `"name"` where one
/// volume of the chapter's series names its number. A chapter two volumes
/// name, or whose truth says otherwise, keeps what it has and is named in
/// what comes back, so the order the volumes are read in settles nothing.
pub(super) fn truth_by_names(
    members: &mut [NewMember],
    mut names: impl FnMut(&str) -> Result<Vec<String>, String>,
) -> Result<Vec<String>, String> {
    let mut carried: BTreeMap<(String, String), BTreeSet<String>> = BTreeMap::new();
    for volume in of_kind(members, NewKind::Volume) {
        for chapter in chapters_in_page_names(&names(&volume.path)?) {
            if let Some(key) = number_key(&chapter) {
                let volumes = carried.entry((volume.series.clone(), key)).or_default();
                volumes.insert(volume.path.clone());
            }
        }
    }
    let mut refused = Vec::new();
    for chapter in (members.iter_mut()).filter(|m| m.kind == NewKind::Chapter) {
        let Some(key) = chapter.number.as_deref().and_then(number_key) else {
            continue;
        };
        let Some(volumes) = carried.get(&(chapter.series.clone(), key)) else {
            continue;
        };
        let Some(volume) = volumes.first().filter(|_| volumes.len() == 1) else {
            let both = volumes
                .iter()
                .map(String::as_str)
                .collect::<Vec<_>>()
                .join(" and ");
            refused.push(format!("{}: in the page names of {both}", chapter.path));
            continue;
        };
        if chapter.truth.is_none() && !chapter.after_volumes {
            chapter.in_volume = Some(volume.clone());
            chapter.truth = Some("name".to_owned());
        } else if chapter.after_volumes || chapter.in_volume.as_ref() != Some(volume) {
            refused.push(format!(
                "{}: in the page names of {volume}, which its truth does not name",
                chapter.path
            ));
        }
    }
    Ok(refused)
}

/// Every pair the held-out run judges, by line, from the members' names and
/// what truth they carry. Refused: a member under no series key, a path
/// listed twice, a number a rule needs and cannot read, and a truth that
/// names a member it cannot hold, since each would bring a wrong truth or
/// drop pairs without a word.
pub(super) fn held_pairs(members: &[NewMember]) -> Result<Vec<HeldPair>, String> {
    let mut at = HashMap::new();
    for m in members {
        if !SERIES.contains(&m.series.as_str()) {
            return Err(format!("{}: {:?} is not a series key", m.path, m.series));
        }
        if at.insert(m.path.as_str(), m).is_some() {
            return Err(format!("{}: listed twice", m.path));
        }
    }
    let mut pairs = volume_pairs(members)?;
    pairs.extend(chapter_in_volume_pairs(members, &at)?);
    pairs.extend(copy_pairs(members)?);
    pairs.extend(pack_pairs(members, &at)?);
    Ok(pairs)
}

fn of_kind(members: &[NewMember], kind: NewKind) -> impl Iterator<Item = &NewMember> {
    members.iter().filter(move |m| m.kind == kind)
}

fn partners(one: &str, other: &str) -> bool {
    (PARTNERS.iter()).any(|&pair| pair == (one, other) || pair == (other, one))
}

fn held(
    line: Line,
    a: &NewMember,
    b: &NewMember,
    truth: Option<bool>,
    kind: &str,
    built_in: Option<&'static str>,
) -> HeldPair {
    HeldPair {
        line,
        a: a.path.clone(),
        b: b.path.clone(),
        truth,
        kind: kind.to_owned(),
        built_in,
    }
}

fn volume_number(m: &NewMember) -> Result<u32, String> {
    let number = (m.number.as_deref()).ok_or_else(|| format!("{}: no volume number", m.path))?;
    (number.parse()).map_err(|_| format!("{}: {number:?} is not a volume number", m.path))
}

/// The English volumes a raw of `series` is held to, each with the number it
/// stands as.
fn english_numbers<'a>(
    members: &'a [NewMember],
    series: &str,
) -> Result<Vec<(&'a NewMember, u32)>, String> {
    let mut english = Vec::new();
    for volume in of_kind(members, NewKind::Volume).filter(|v| v.series == series) {
        english.push((volume, volume_number(volume)?));
    }
    for &(zero, _) in VOLUME_ZERO.iter().filter(|&&(_, of)| of == series) {
        let volumes: Vec<&NewMember> = (of_kind(members, NewKind::Volume))
            .filter(|v| v.series == zero)
            .collect();
        match volumes[..] {
            [] => {}
            [one] => english.push((one, 0)),
            _ => {
                return Err(format!(
                    "{zero}: more than one English volume to stand as volume 0"
                ));
            }
        }
    }
    Ok(english)
}

/// Each raw against the English volume of its number and its neighbours,
/// originals of another drawing against the volumes of the story they tell, and
/// the English volumes of partner series against each other.
fn volume_pairs(members: &[NewMember]) -> Result<Vec<HeldPair>, String> {
    let mut pairs = Vec::new();
    for raw in of_kind(members, NewKind::Raw) {
        let number = volume_number(raw)?;
        for (english, stands_as) in english_numbers(members, &raw.series)? {
            let judged = match stands_as.abs_diff(number) {
                0 => (Some(true), None),
                1 => (Some(false), Some("neighbour")),
                _ => continue,
            };
            pairs.push(held(
                Line::Volume,
                raw,
                english,
                judged.0,
                "raw-en",
                judged.1,
            ));
        }
        for &(_, told) in ADAPTATIONS
            .iter()
            .filter(|&&(drawn, _)| drawn == raw.series)
        {
            for english in of_kind(members, NewKind::Volume).filter(|v| v.series == told) {
                if volume_number(english)?.abs_diff(number) <= 1 {
                    let other = Some("other adaptation");
                    pairs.push(held(
                        Line::Volume,
                        raw,
                        english,
                        Some(false),
                        "raw-en",
                        other,
                    ));
                }
            }
        }
    }
    let volumes: Vec<&NewMember> = of_kind(members, NewKind::Volume).collect();
    for (k, one) in volumes.iter().enumerate() {
        for other in volumes[k + 1..]
            .iter()
            .filter(|v| partners(&one.series, &v.series))
        {
            let spin_off = Some("spin-off");
            pairs.push(held(
                Line::Volume,
                one,
                other,
                Some(false),
                "en-en",
                spin_off,
            ));
        }
    }
    Ok(pairs)
}

/// Each chapter, whole or part, against every English volume of its series
/// and of its partners'.
fn chapter_in_volume_pairs(
    members: &[NewMember],
    at: &HashMap<&str, &NewMember>,
) -> Result<Vec<HeldPair>, String> {
    let mut pairs = Vec::new();
    for chapter in of_kind(members, NewKind::Chapter) {
        if let Some(volume) = &chapter.in_volume {
            let own = |v: &&NewMember| v.kind == NewKind::Volume && v.series == chapter.series;
            if !at.get(volume.as_str()).is_some_and(own) {
                return Err(format!(
                    "{}: in {volume}, which is no English volume of its series",
                    chapter.path
                ));
            }
            if chapter.after_volumes {
                return Err(format!(
                    "{}: in {volume} and newer than any volume",
                    chapter.path
                ));
            }
        }
        let kind = format!("{} in volume", chapter.family);
        for volume in of_kind(members, NewKind::Volume) {
            let (truth, built_in) = if volume.series == chapter.series {
                if chapter.after_volumes {
                    (Some(false), Some("newer than any volume"))
                } else {
                    let holds = |path: &String| *path == volume.path;
                    (chapter.in_volume.as_ref().map(holds), None)
                }
            } else if partners(&chapter.series, &volume.series) {
                (Some(false), Some("partner"))
            } else {
                continue;
            };
            pairs.push(held(
                Line::ChapterInVolume,
                chapter,
                volume,
                truth,
                &kind,
                built_in,
            ));
        }
    }
    Ok(pairs)
}

/// A chapter number as two spellings of it share it: `"054"` and `"54"`,
/// `"10.50"` and `"10.5"`; `None` for text that is no number.
fn number_key(number: &str) -> Option<String> {
    let (whole, fraction) = number.split_once('.').unwrap_or((number, ""));
    let digits = |text: &str| text.bytes().all(|b| b.is_ascii_digit());
    if whole.is_empty() || !digits(whole) || !digits(fraction) {
        return None;
    }
    let whole = match whole.trim_start_matches('0') {
        "" => "0",
        whole => whole,
    };
    Some(match fraction.trim_end_matches('0') {
        "" => whole.to_owned(),
        fraction => format!("{whole}.{fraction}"),
    })
}

/// A member's chapter number by [`number_key`].
fn chapter_key(chapter: &NewMember) -> Result<String, String> {
    (chapter.number.as_deref())
        .and_then(number_key)
        .ok_or_else(|| format!("{}: no chapter number to read", chapter.path))
}

/// Whole chapters of one number. A part is no copy of its chapter and no
/// wrong pair either: its pages are a share of the chapter's, so neither
/// truth would be the one a copy pair means.
fn copy_pairs(members: &[NewMember]) -> Result<Vec<HeldPair>, String> {
    let whole = (of_kind(members, NewKind::Chapter).filter(|c| c.part.is_none()))
        .map(|c| Ok((c, chapter_key(c)?)))
        .collect::<Result<Vec<_>, String>>()?;
    let mut pairs = Vec::new();
    for (k, (one, number)) in whole.iter().enumerate() {
        for (other, _) in whole[k + 1..].iter().filter(|(_, n)| n == number) {
            let (truth, built_in) = if one.series == other.series {
                (true, None)
            } else if partners(&one.series, &other.series) {
                (false, Some("partner"))
            } else {
                (false, Some("same number, other series"))
            };
            let mut families = [one.family.as_str(), other.family.as_str()];
            families.sort_unstable();
            let kind = families.join("+");
            pairs.push(held(Line::Copy, one, other, Some(truth), &kind, built_in));
        }
    }
    Ok(pairs)
}

/// Each omnibus against each single of the series it collects. Its truth is
/// what it holds by the titles in the names, else by its contents pages; with
/// neither, its pairs wait. Numbering is never read: an omnibus numbers
/// itself, not the singles inside.
fn pack_pairs(
    members: &[NewMember],
    at: &HashMap<&str, &NewMember>,
) -> Result<Vec<HeldPair>, String> {
    let mut pairs = Vec::new();
    for omnibus in of_kind(members, NewKind::Omnibus) {
        let singles = (OMNIBUSES.iter())
            .find(|&&(collects, _)| collects == omnibus.series)
            .map(|&(_, singles)| singles)
            .ok_or_else(|| format!("{}: {} collects no series", omnibus.path, omnibus.series))?;
        let listed = match (&omnibus.holds[..], &omnibus.holds_truth) {
            ([], None) => None,
            ([], Some(listed)) => Some((&listed[..], "not inside")),
            (named, None) => Some((named, "other game")),
            (_, Some(_)) => {
                return Err(format!(
                    "{}: holds singles both by name and by contents",
                    omnibus.path
                ));
            }
        };
        for path in listed.map_or(&[][..], |(paths, _)| paths) {
            let single = |m: &&NewMember| m.kind == NewKind::Volume && m.series == singles;
            if !at.get(path.as_str()).is_some_and(single) {
                return Err(format!(
                    "{}: holds {path}, which is no single of {singles}",
                    omnibus.path
                ));
            }
        }
        for single in of_kind(members, NewKind::Volume).filter(|v| v.series == singles) {
            let (truth, built_in) = match listed {
                None => (None, None),
                Some((paths, wrong)) => {
                    let inside = paths.contains(&single.path);
                    (Some(inside), (!inside).then_some(wrong))
                }
            };
            pairs.push(held(Line::Pack, single, omnibus, truth, "pack", built_in));
        }
    }
    Ok(pairs)
}

/// The sha256 of every member's name fields, in order. The held-out run
/// refuses members whose digest moved after the freeze, while their truth
/// may still be filled in.
pub(super) fn name_digest(members: &[NewMember]) -> String {
    let named: Vec<serde_json::Value> = (members.iter())
        .map(|m| {
            // Every field is named, so a field added later does not build until it
            // is placed in the digest or out of it.
            let NewMember {
                path,
                series,
                kind,
                number,
                part,
                family,
                ltr,
                holds,
                in_volume: _,
                after_volumes: _,
                truth: _,
                holds_truth: _,
            } = m;
            serde_json::json!({
                "path": path,
                "series": series,
                "kind": kind,
                "number": number,
                "part": part,
                "family": family,
                "ltr": ltr,
                "holds": holds,
            })
        })
        .collect();
    sha256_hex(&serde_json::Value::from(named).to_string())
}

const RUN_FILE: &str = "run.txt";
const SCORES_FILE: &str = "scores.tsv";
const SCORES_DIGEST: &str = "scores.sha256";
const REPORT: &str = "report.txt";
const FIRST_REPORT: &str = "report-first.txt";
const ALLOWED_AFTER_FREEZE: &[&str] = &[
    "crates/taiyaku-cli/src/match_experiment/print_test/members.json",
    "crates/taiyaku-cli/src/match_experiment/print_test/verdicts.json",
];

/// The working files and facts about the commits meant to hold them.
pub(super) struct Checkout<'a> {
    pub bars: &'a str,
    pub prediction: &'a str,
    pub facts: [&'a GitFacts; 2],
    pub members: &'a [NewMember],
}

struct Checked {
    frozen: FrozenPrint,
    prediction: Prediction,
    provenance: String,
}

impl Checkout<'_> {
    fn checked(&self) -> Result<Checked, String> {
        let files = [
            ("bars.json", self.bars),
            ("prediction.json", self.prediction),
        ];
        let mut hashes = Vec::new();
        let mut provenance = Vec::new();
        for ((name, text), facts) in files.into_iter().zip(self.facts) {
            frozen_file(name, text, facts.committed.as_deref())?;
            let log = facts.touching.as_deref();
            provenance.push(one_commit(name, log)?);
            hashes.push(log.and_then(|log| log.lines().map(str::trim).find(|s| !s.is_empty())));
            provenance.push(provenance_of(name, facts.commit.as_deref()));
            provenance.push(format!("{name}: sha256 {}", sha256_hex(text)));
        }
        if hashes[0] != hashes[1] {
            return Err(
                "bars.json and prediction.json must be frozen by the same commit".to_owned(),
            );
        }
        for facts in self.facts {
            no_code_since_the_freeze(facts.later.as_deref(), ALLOWED_AFTER_FREEZE)?;
            all_committed(facts.status.as_deref())?;
        }
        let frozen: FrozenPrint =
            serde_json::from_str(self.bars).map_err(|e| format!("bars.json: {e}"))?;
        let prediction: Prediction =
            serde_json::from_str(self.prediction).map_err(|e| format!("prediction.json: {e}"))?;
        if prediction.print != frozen.print {
            return Err("bars.json and prediction.json name different prints".to_owned());
        }
        for line in Line::ALL.map(Line::name) {
            if !frozen
                .lines
                .get(line)
                .is_some_and(|f| (0.0..=1.0).contains(&f.bar))
            {
                return Err(format!("bars.json: no valid bar on {line}"));
            }
            if !prediction.lines.contains_key(line) {
                return Err(format!("prediction.json: missing line {line}"));
            }
        }
        let digest = name_digest(self.members);
        if digest != frozen.members_sha256 {
            return Err(format!(
                "member names hash to {digest}, not the frozen members_sha256 {}",
                frozen.members_sha256
            ));
        }
        provenance.push(format!("print: {}", frozen.print));
        provenance.push(format!("members_sha256: {digest}"));
        for (variant, digest) in &frozen.dev_scores_sha256 {
            provenance.push(format!("dev/{variant}/scores.tsv: sha256 {digest}"));
        }
        Ok(Checked {
            frozen,
            prediction,
            provenance: provenance.join("\n"),
        })
    }

    fn prepare(&self, variant: Variant, out: &Path) -> Result<(Checked, Vec<HeldPair>), String> {
        let checked = self.checked()?;
        if checked.frozen.print != variant.name() {
            return Err(format!(
                "TAIYAKU_MATCH_PRINT={} does not match the frozen print {}",
                variant.name(),
                checked.frozen.print
            ));
        }
        let pairs = held_pairs(self.members)?;
        let waiting: Vec<_> = pairs
            .iter()
            .filter(|p| p.truth.is_none())
            .map(pair_name)
            .collect();
        if !waiting.is_empty() {
            return Err(format!("pairs waiting for truth:\n{}", waiting.join("\n")));
        }
        for name in [RUN_FILE, SCORES_FILE, SCORES_DIGEST, REPORT, FIRST_REPORT] {
            let file = out.join(name);
            match fs::symlink_metadata(&file) {
                Ok(_) => return Err(run_exists(&file)),
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                Err(e) => return Err(format!("{}: {e}", file.display())),
            }
        }
        cache_is_unused(&out.join("fp-cache"))?;
        Ok((checked, pairs))
    }
}

/// Refusals that must run before opening an archive or writing to the cache.
pub(super) fn preflight(
    bars: &GitFacts,
    prediction: &GitFacts,
    compiled: (&str, &str),
    variant: Variant,
    members: &[NewMember],
    out: &Path,
) -> Result<String, String> {
    Checkout {
        bars: compiled.0,
        prediction: compiled.1,
        facts: [bars, prediction],
        members,
    }
    .prepare(variant, out)
    .map(|(checked, _)| checked.provenance)
}

pub(super) fn waiting(members: &[NewMember]) -> Result<Vec<HeldPair>, String> {
    Ok(held_pairs(members)?
        .into_iter()
        .filter(|p| p.truth.is_none())
        .collect())
}

fn run_exists(file: &Path) -> String {
    format!(
        "{} exists: the held-out material is scored only once",
        file.display()
    )
}

/// A refusal in preflight may be corrected. Once reserved, even a run that
/// stops before writing its scores may already have seen pages.
pub(in crate::match_experiment) fn reserve(out: &Path, header: &str) -> Result<(), String> {
    fs::create_dir_all(out).map_err(|e| format!("{}: {e}", out.display()))?;
    let file = out.join(RUN_FILE);
    let mut reservation = File::create_new(&file).map_err(|e| {
        if e.kind() == io::ErrorKind::AlreadyExists {
            run_exists(&file)
        } else {
            format!("{}: {e}", file.display())
        }
    })?;
    writeln!(reservation, "{header}").map_err(|e| format!("{}: {e}", file.display()))
}

#[derive(Debug, Clone, PartialEq)]
pub(super) struct HeldScored {
    pub pair: HeldPair,
    pub score: f64,
    pub a_slots: u32,
    pub b_slots: u32,
}

impl HeldScored {
    fn gated(&self) -> bool {
        match self.pair.line {
            // As in 5a: a is the chapter, regardless of which print is shorter.
            Line::ChapterInVolume => self.a_slots >= MIN_CHAPTER_SLOTS,
            Line::Copy => self.a_slots.min(self.b_slots) >= MIN_CHAPTER_SLOTS,
            Line::Volume | Line::Pack => true,
        }
    }

    fn wrong_at_bar(&self, bar: f64) -> bool {
        self.gated() && self.pair.truth == Some(false) && self.score >= bar
    }
}

fn pair_name(pair: &HeldPair) -> String {
    format!("{} and {}", pair.a, pair.b)
}

fn rules_on(verdict: &Adjudication, pair: &HeldPair) -> bool {
    (verdict.a == pair.a && verdict.b == pair.b) || (verdict.a == pair.b && verdict.b == pair.a)
}

fn check_verdicts(
    frozen: &FrozenPrint,
    rows: &[HeldScored],
    verdicts: &[Adjudication],
) -> Result<(), String> {
    let mut seen = BTreeSet::new();
    for v in verdicts {
        let mut pair = [&v.a, &v.b];
        pair.sort_unstable();
        if !seen.insert(pair) {
            return Err(format!("{} and {}: two verdicts on one pair", v.a, v.b));
        }
        if !rows
            .iter()
            .any(|r| rules_on(v, &r.pair) && r.wrong_at_bar(frozen.lines[r.pair.line.name()].bar))
        {
            return Err(format!(
                "{} and {}: no wrong pair judged at the bar",
                v.a, v.b
            ));
        }
    }
    Ok(())
}

pub(super) fn report_text(
    stamp: &str,
    frozen: &FrozenPrint,
    prediction: &Prediction,
    scored: &[HeldScored],
    verdicts: &[Adjudication],
) -> (String, bool) {
    let mut out = format!("{stamp}\nprint: {}\n", frozen.print);
    let mut passes = true;
    for line in Line::ALL {
        passes &= report_line(&mut out, line, frozen, prediction, scored, verdicts);
    }
    let _ = writeln!(out, "\nheld out: {}", if passes { "PASS" } else { "FAIL" });
    (out, passes)
}

fn report_line(
    out: &mut String,
    line: Line,
    frozen: &FrozenPrint,
    prediction: &Prediction,
    scored: &[HeldScored],
    verdicts: &[Adjudication],
) -> bool {
    let name = line.name();
    let bar = frozen.lines[name].bar;
    let predicted = &prediction.lines[name];
    let _ = writeln!(out, "\n{name}: bar {bar}");
    let mut shares: BTreeMap<&str, (usize, usize)> = predicted
        .shares
        .keys()
        .map(|key| (key.as_str(), (0, 0)))
        .collect();
    let mut built_in: BTreeMap<&str, Option<f64>> = predicted
        .built_in
        .iter()
        .map(|key| (key.as_str(), None))
        .collect();
    let mut wrong = 0;
    for row in scored.iter().filter(|row| row.pair.line == line) {
        let pair = &row.pair;
        if !row.gated() {
            let _ = writeln!(
                out,
                "outside slot gate: {} ({} / {} slots, score {})",
                pair_name(pair),
                row.a_slots,
                row.b_slots,
                row.score
            );
            continue;
        }
        let verdict = verdicts
            .iter()
            .find(|v| rules_on(v, pair) && row.wrong_at_bar(bar));
        let relabelled = verdict.is_some_and(|v| v.same);
        if let Some(v) = verdict {
            let outcome = if v.same {
                "relabelled"
            } else {
                "wrong confirmed"
            };
            let _ = writeln!(
                out,
                "{outcome}: {} at {} ({} {}, {})",
                pair_name(pair),
                row.score,
                v.by,
                v.date,
                v.note
            );
        }
        if pair.truth == Some(true) || relabelled {
            let (at, of) = shares.entry(&pair.kind).or_default();
            *of += 1;
            *at += usize::from(row.score >= bar);
        } else if pair.truth == Some(false) {
            if let Some(family) = pair.built_in {
                let best = built_in.entry(family).or_default();
                *best = Some(best.map_or(row.score, |score| score.max(row.score)));
            }
            if row.wrong_at_bar(bar) {
                wrong += 1;
                let _ = writeln!(out, "wrong at bar: {} at {}", pair_name(pair), row.score);
            }
        }
    }
    for (family, highest) in built_in {
        let score = highest.map_or_else(|| "none".to_owned(), |s| format!("highest {s}"));
        let _ = writeln!(out, "{family}: {score}");
    }
    for (kind, (at, of)) in shares {
        let expected = predicted.shares.get(kind).map_or_else(
            || "unpredicted".to_owned(),
            |s| format!("predicted {} of {}", s.at_bar, s.of),
        );
        let _ = writeln!(out, "{kind}: {at} of {of} ({expected})");
    }
    let passes = wrong == 0;
    let _ = writeln!(
        out,
        "{}: {wrong} wrong at bar (predicted {})",
        if passes { "PASS" } else { "FAIL" },
        predicted.wrong_at_bar
    );
    passes
}

const COLUMNS: &str = "line\ta\tb\ttruth\tkind\tbuilt_in\tscore\ta_slots\tb_slots";

fn pair_columns(p: &HeldPair) -> String {
    let truth = p
        .truth
        .map_or("waiting", |same| if same { "true" } else { "false" });
    format!(
        "{}\t{}\t{}\t{truth}\t{}\t{}\t",
        p.line.name(),
        p.a,
        p.b,
        p.kind,
        p.built_in.unwrap_or("-")
    )
}

fn scores_text(header: &str, rows: &[HeldScored]) -> String {
    let mut text = format!("{header}\n{COLUMNS}\n");
    for r in rows {
        let _ = writeln!(
            text,
            "{}{}\t{}\t{}",
            pair_columns(&r.pair),
            r.score,
            r.a_slots,
            r.b_slots
        );
    }
    text
}

fn score_digest(scores: &str) -> String {
    format!("{}  {SCORES_FILE}\n", sha256_hex(scores))
}

/// Score every pair once under the checked print, retaining even scores that
/// the chapter slot gate excludes from judgement.
pub(super) fn measure(
    library: &Path,
    out: &Path,
    checkout: &Checkout<'_>,
    variant: Variant,
    stamp: &str,
) -> Result<(String, bool), String> {
    let (checked, pairs) = checkout.prepare(variant, out)?;
    let header = format!("{stamp}\n{}", checked.provenance);
    reserve(out, &header)?;

    let read: BTreeSet<&str> = pairs
        .iter()
        .flat_map(|p| [p.a.as_str(), p.b.as_str()])
        .collect();
    let cache = out.join("fp-cache");
    let prints: Vec<_> = checkout
        .members
        .par_iter()
        .filter(|m| read.contains(m.path.as_str()))
        .map(|m| {
            let (print, _) = print_path(&cache, library, &m.path, m.ltr, variant)?;
            if print.hits > 0 {
                return Err(format!("{}: answered from the fingerprint cache", m.path));
            }
            Ok((m.path.clone(), print))
        })
        .collect();
    let prints: HashMap<_, _> = prints.into_iter().collect::<Result<_, String>>()?;
    let rows: Vec<_> = pairs
        .into_par_iter()
        .map(|pair| {
            let (score, a_slots, b_slots) = score_pair(pair.line, &pair.a, &pair.b, &prints)?;
            Ok(HeldScored {
                pair,
                score,
                a_slots,
                b_slots,
            })
        })
        .collect::<Result<_, String>>()?;
    let scores = scores_text(&header, &rows);
    let (report, passes) = report_text(&header, &checked.frozen, &checked.prediction, &rows, &[]);
    put(&out.join(SCORES_FILE), &scores)?;
    put(&out.join(FIRST_REPORT), &report)?;
    put(&out.join(REPORT), &report)?;
    // The exact digest is the last write: a partial run cannot be rejudged.
    put(&out.join(SCORES_DIGEST), &score_digest(&scores))?;
    Ok((report, passes))
}

fn read_file(file: &Path) -> Result<String, String> {
    fs::read_to_string(file).map_err(|e| format!("{}: {e}", file.display()))
}

fn saved_row(text: &str, pair: HeldPair) -> Result<HeldScored, String> {
    let invalid = || {
        format!(
            "{SCORES_FILE}: no matching score row for {}",
            pair_name(&pair)
        )
    };
    let fields = text
        .strip_prefix(&pair_columns(&pair))
        .ok_or_else(invalid)?;
    let [score, a, b]: [&str; 3] = fields
        .split('\t')
        .collect::<Vec<_>>()
        .try_into()
        .map_err(|_| invalid())?;
    let score = score
        .parse()
        .ok()
        .filter(|score| (0.0..=1.0).contains(score))
        .ok_or_else(invalid)?;
    let (a_slots, b_slots) = (
        a.parse().map_err(|_| invalid())?,
        b.parse().map_err(|_| invalid())?,
    );
    Ok(HeldScored {
        pair,
        score,
        a_slots,
        b_slots,
    })
}

fn publish_report(out: &Path, report: &str) -> Result<(), String> {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let target = out.join(REPORT);
    // Each writer completes its own file beside the report before replacing it.
    let (partial, mut file) = loop {
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let partial = out.join(format!(".report-{}-{n}.tmp", std::process::id()));
        match File::create_new(&partial) {
            Ok(file) => break (partial, file),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(format!("{}: {e}", partial.display())),
        }
    };
    let written = file
        .write_all(report.as_bytes())
        .and_then(|()| file.sync_all());
    drop(file);
    let published = written.and_then(|()| fs::rename(&partial, &target));
    if published.is_err() {
        let _ = fs::remove_file(&partial);
    }
    published.map_err(|e| format!("{}: {e}", target.display()))
}

/// Rejudge only the finished table, against the same freeze and pair truth.
pub(super) fn rejudge(
    out: &Path,
    checkout: &Checkout<'_>,
    verdicts: &[Adjudication],
    stamp: &str,
) -> Result<(String, bool), String> {
    let checked = checkout.checked()?;
    let scores = read_file(&out.join(SCORES_FILE))?;
    if read_file(&out.join(SCORES_DIGEST))? != score_digest(&scores) {
        return Err(format!("{SCORES_FILE} does not match {SCORES_DIGEST}"));
    }
    let (scored_at, rest) = scores.split_once('\n').ok_or("scores.tsv: missing stamp")?;
    let columns = rest
        .strip_prefix(&checked.provenance)
        .and_then(|rest| rest.strip_prefix('\n'))
        .and_then(|rest| rest.strip_prefix(COLUMNS))
        .and_then(|rest| rest.strip_prefix('\n'))
        .ok_or("scores.tsv: not from this freeze or missing columns")?;
    let pairs = held_pairs(checkout.members)?;
    let lines: Vec<_> = columns.lines().collect();
    if lines.len() != pairs.len() {
        return Err(format!(
            "{SCORES_FILE}: expected {} pair rows, found {}",
            pairs.len(),
            lines.len()
        ));
    }
    let rows = lines
        .into_iter()
        .zip(pairs)
        .map(|(text, pair)| saved_row(text, pair))
        .collect::<Result<Vec<_>, _>>()?;
    check_verdicts(&checked.frozen, &rows, verdicts)?;
    let header = format!("{stamp}\nscored at: {scored_at}\n{}", checked.provenance);
    let (report, passes) = report_text(
        &header,
        &checked.frozen,
        &checked.prediction,
        &rows,
        verdicts,
    );
    publish_report(out, &report)?;
    Ok((report, passes))
}
