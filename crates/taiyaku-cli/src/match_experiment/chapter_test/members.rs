//! Which members the chapters test holds: the first measurement's manga, O340's volumes, and
//! the chapter and volume folders the design adds, each folder's members
//! drafted from names alone.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::path::Path;

use super::super::manifest::{
    ARCHIVES, DirRow, Kind, Manifest, Member, RENUMBERED, Split, Transcription, apply_truth,
    draft_member, volume_like,
};
use super::super::volume_test::members::{committed as o340_members, to_manifest};
use super::name::{chapter_text, read_name};
use super::truth::{Ruling, Wins};

/// No measurement has scored a chapter of these series, so every member of
/// them is held out, their volumes included.
pub(super) const HELD_OUT: [&str; 11] = [
    "chainsaw-man",
    "dandadan",
    "ruridragon",
    "tongari",
    "frieren",
    "spy-x-family",
    "grand-blue",
    "maoujou",
    "ore-dake",
    "kobayashi-iruru",
    "kaguya-kataritai",
];

const CH: Option<Kind> = Some(Kind::Chapter);
const VOL: Option<Kind> = Some(Kind::Volume);

const fn row(
    dir: &'static str,
    series: &'static str,
    franchise: &'static str,
    edition: &'static str,
    kind: Option<Kind>,
    split: Split,
) -> DirRow {
    DirRow {
        dir,
        series,
        franchise,
        edition,
        kind,
        ltr: false,
        split,
    }
}

const fn held(
    dir: &'static str,
    series: &'static str,
    franchise: &'static str,
    edition: &'static str,
    kind: Option<Kind>,
) -> DirRow {
    row(dir, series, franchise, edition, kind, Split::HeldOut)
}

/// The directories the design adds, named exactly as on disk: Ore dake's
/// chapter folder has two spaces before its dash. Every member under
/// `Tachidesk/` takes the one edition `en-web` whatever its source, as the
/// design's §2 suggests.
pub(super) const ROWS: [DirRow; 21] = [
    held(
        "Chapters/Grand Blue Dreaming",
        "grand-blue",
        "grand-blue",
        "en-ch",
        CH,
    ),
    held(
        "Chapters/Kaguya-sama wo Kataritai - Fan Translated",
        "kaguya-kataritai",
        "kaguya",
        "en-fan-ch",
        CH,
    ),
    held(
        "Chapters/Maoujou de Oyasumi - Fan Translated",
        "maoujou",
        "maoujou",
        "en-fan-ch",
        CH,
    ),
    held(
        "Chapters/Ore dake Level Up na Ken  - Fan Translated",
        "ore-dake",
        "ore-dake",
        "en-fan-ch",
        CH,
    ),
    held(
        "Chapters/Sousou no Frieren",
        "frieren",
        "frieren",
        "en-ch",
        CH,
    ),
    held(
        "Chapters/Sousou no Frieren - Fan Translated",
        "frieren",
        "frieren",
        "en-fan-ch",
        CH,
    ),
    held(
        "Chapters/Spy × Family",
        "spy-x-family",
        "spy-x-family",
        "en-ch",
        CH,
    ),
    held(
        "Chapters/Tongari Boushi no Atelier",
        "tongari",
        "tongari",
        "en-ch",
        CH,
    ),
    held(
        "Tachidesk/mangas/Comix (EN)/RuriDragon",
        "ruridragon",
        "ruridragon",
        "en-web",
        CH,
    ),
    held(
        "Tachidesk/mangas/Comix (EN)/Witch Hat Atelier",
        "tongari",
        "tongari",
        "en-web",
        CH,
    ),
    held(
        "Tachidesk/mangas/MangaDex (EN)/Kobayashi-san Chi no Maid Dragon - Iruru wa Koi toka Wakarimasen!",
        "kobayashi-iruru",
        "kobayashi",
        "en-web",
        CH,
    ),
    // Dev: the first measurement scored this series' fan chapters as dev and
    // set its chapter-in-volume bar from a Kobayashi pair.
    row(
        "Tachidesk/mangas/MangaDex (EN)/Miss Kobayashi's Dragon Maid",
        "kobayashi",
        "kobayashi",
        "en-web",
        CH,
        Split::Dev,
    ),
    held(
        "Tachidesk/mangas/Mangakakalot (EN)/Chainsaw Man",
        "chainsaw-man",
        "chainsaw-man",
        "en-web",
        CH,
    ),
    held(
        "Tachidesk/mangas/Mangakakalot (EN)/Dandadan",
        "dandadan",
        "dandadan",
        "en-web",
        CH,
    ),
    held(
        "Tachidesk/mangas/Mangakakalot (EN)/Sousou No Frieren",
        "frieren",
        "frieren",
        "en-web",
        CH,
    ),
    held(
        "Tachidesk/mangas/Mangakakalot (EN)/Spy X Family",
        "spy-x-family",
        "spy-x-family",
        "en-web",
        CH,
    ),
    held("Volumes/Sousou no Frieren", "frieren", "frieren", "en", VOL),
    held(
        "Volumes/Spy × Family",
        "spy-x-family",
        "spy-x-family",
        "en",
        VOL,
    ),
    held(
        "Volumes/Grand Blue Dreaming",
        "grand-blue",
        "grand-blue",
        "en",
        VOL,
    ),
    held(
        "Volumes/Maoujou de Oyasumi",
        "maoujou",
        "maoujou",
        "en",
        VOL,
    ),
    held(
        "Volumes/Ore dake Level Up na Ken",
        "ore-dake",
        "ore-dake",
        "en",
        VOL,
    ),
];

/// Every row's members from names alone, sorted by path. It lists directories
/// and opens no archive, because no page of a held-out series may be read
/// before the freeze. A chapter's truth is left for the truth sheet: a name's
/// volume is a hint until a contents page agrees.
pub(super) fn draft(library: &Path) -> Result<Vec<Member>, String> {
    let mut members = Vec::new();
    for row in &ROWS {
        let entries =
            std::fs::read_dir(library.join(row.dir)).map_err(|e| format!("{}: {e}", row.dir))?;
        for entry in entries {
            let entry = entry.map_err(|e| format!("{}: {e}", row.dir))?;
            let os_name = entry.file_name();
            let name = (os_name.to_str())
                .ok_or_else(|| format!("{}/{}: not UTF-8", row.dir, os_name.display()))?;
            let archive = (name.rsplit_once('.'))
                .is_some_and(|(_, ext)| ARCHIVES.contains(&ext.to_ascii_lowercase().as_str()));
            if name.starts_with('.') || !(archive || entry.path().is_dir()) {
                continue;
            }
            let mut m = draft_member(&format!("{}/{name}", row.dir), row);
            if m.kind == Kind::Chapter {
                m.chapter = chapter_text(&read_name(name));
            }
            m.in_volume = None;
            m.after_volume = None;
            m.truth = None;
            members.push(m);
        }
    }
    members.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(members)
}

/// The members the design adds.
pub(super) fn committed() -> Vec<Member> {
    serde_json::from_str(include_str!("members.json")).expect("members.json parses")
}

/// Every member the test scores. The first measurement's comics are left out,
/// since an issue is no manga chapter. Each split comes from [`HELD_OUT`]
/// alone: the first measurement's held-out series are scored, so dev here, and
/// its Chainsaw Man and Dandadan volumes go to held out with their series'
/// chapters. Its adjudications stay, as they settle pairs the names cannot.
pub(in crate::match_experiment) fn manifest() -> Manifest {
    let pr1: Manifest =
        serde_json::from_str(include_str!("../manifest.json")).expect("manifest.json parses");
    let mut members: Vec<Member> = (pr1.members.into_iter())
        .filter(|m| !matches!(m.kind, Kind::Issue | Kind::Collected))
        .chain(to_manifest(&o340_members()).members)
        .chain(committed())
        .collect();
    for m in &mut members {
        m.split = if HELD_OUT.contains(&m.series.as_str()) {
            Split::HeldOut
        } else {
            Split::Dev
        };
    }
    Manifest {
        members,
        adjudications: pr1.adjudications,
    }
}

/// Where the truth puts a chapter: inside a volume, or after its series' last
/// held one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Placed {
    In(u32),
    After(u32),
}

impl fmt::Display for Placed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Placed::In(n) => write!(f, "in v{n}"),
            Placed::After(n) => write!(f, "after v{n}"),
        }
    }
}

fn placed(x: &Member) -> Option<Placed> {
    (x.in_volume.map(Placed::In)).or(x.after_volume.map(Placed::After))
}

/// The volume ranges `series` holds, its members counted as
/// `manifest::apply_truth` counts them for a series' last held volume.
fn held_ranges<'a>(ms: &'a [Member], series: &'a str) -> impl Iterator<Item = (u32, u32)> + 'a {
    (ms.iter())
        .filter(move |y| y.series == series && (volume_like(y.kind) || y.kind == Kind::Pack))
        .filter_map(|y| y.volumes)
}

/// A whole chapter's number. A fractional or zero chapter, an extra or a
/// range has none, as `manifest::apply_truth` places only a whole number: a
/// volume may print an extra anywhere or not at all.
fn whole_number(x: &Member) -> Option<u32> {
    (x.chapter.as_deref())
        .filter(|_| x.kind == Kind::Chapter)
        .and_then(|c| c.parse::<u32>().ok())
        .filter(|&n| n > 0)
}

/// The volume a whole chapter's name hints at.
fn whole_hint(x: &Member) -> Option<u32> {
    whole_number(x)?;
    let name = x.path.rsplit('/').next().unwrap_or(&x.path);
    read_name(name).volume_hint
}

/// A printed range: the volume, its first and last chapters, and its path.
type Range<'a> = (u32, u32, u32, &'a str);

/// Each series' printed ranges in volume order, one per volume, since copies
/// of one volume print one range (`manifest::apply_truth` refuses others).
fn printed_ranges<'a>(ms: &'a [Member], t: &'a Transcription) -> BTreeMap<&'a str, Vec<Range<'a>>> {
    let mut printed: BTreeMap<&str, Vec<Range>> = BTreeMap::new();
    for p in &t.volumes {
        let (Some(first), Some(last)) = (p.first, p.last) else {
            continue;
        };
        let volume = (ms.iter())
            .find(|x| x.path == p.path)
            .and_then(|x| Some((x.series.as_str(), x.volumes?)));
        if let Some((series, (n, _))) = volume.filter(|(_, (a, b))| a == b) {
            let ranges = printed.entry(series).or_default();
            ranges.push((n, first, last, p.path.as_str()));
        }
    }
    for ranges in printed.values_mut() {
        ranges.sort_unstable();
        ranges.dedup_by_key(|r| r.0);
    }
    printed
}

/// The first of one series' printed `ranges` that rules out `named` for
/// chapter `n`. A later volume prints later chapters, so volume V holds n
/// only where V's own range does, every earlier range ends before n and every
/// later one starts after it; and a chapter after the last held volume
/// follows every range.
fn ruled_out<'a>(ranges: &[Range<'a>], named: Placed, n: u32) -> Option<Range<'a>> {
    (ranges.iter().copied()).find(|&(w, first, last, _)| match named {
        Placed::In(v) => match w.cmp(&v) {
            Ordering::Less => n <= last,
            Ordering::Equal => !(first..=last).contains(&n),
            Ordering::Greater => n >= first,
        },
        Placed::After(_) => n <= last,
    })
}

/// Puts each whole chapter with no truth yet whose number lies between the
/// printed ranges of volumes N-1 and N+1 of its series, N not held, in
/// volume N, with truth `contents-gap:<N-1's path> to <N+1's path>`: the
/// design's chapters "in a volume not held". Where several volumes not held
/// lie between two printed ranges, which holds the chapter is unknown, so
/// nothing is set and the chapter is returned for the owner.
fn gap_truth(m: &mut Manifest, t: &Transcription) -> Vec<String> {
    let ms = &m.members;
    let printed = printed_ranges(ms, t);
    let mut set = Vec::new();
    let mut for_owner = Vec::new();
    for (i, x) in ms.iter().enumerate() {
        let (Some(n), None) = (whole_number(x), placed(x)) else {
            continue;
        };
        let Some(ranges) = printed.get(x.series.as_str()) else {
            continue;
        };
        let Some((a, b)) = (ranges.windows(2))
            .map(|w| (w[0], w[1]))
            .find(|(a, b)| a.2 < n && n < b.1)
        else {
            continue;
        };
        let between = a.0 + 1..b.0;
        let held = |v: u32| held_ranges(ms, &x.series).any(|(lo, hi)| lo <= v && v <= hi);
        if between.is_empty() || between.clone().any(held) {
            continue;
        }
        if between.len() == 1 {
            set.push((i, between.start, format!("contents-gap:{} to {}", a.3, b.3)));
        } else {
            for_owner.push(format!(
                "{}: between {} and {}, with v{}–v{} not held",
                x.path,
                a.3,
                b.3,
                between.start,
                between.end - 1
            ));
        }
    }
    for (i, n, truth) in set {
        let x = &mut m.members[i];
        (x.in_volume, x.truth) = (Some(n), Some(truth));
    }
    for_owner
}

/// Sets the volume a whole chapter's name hints at, V: `in_volume` V where V
/// is held or lies below the series' last held volume L, `after_volume` L
/// past L, and nothing where the series holds no volume. A fractional or zero
/// chapter keeps none (`whole_hint`). Where a page placed the chapter
/// elsewhere, or a printed range rules the name out (`ruled_out`), the
/// owner's ruling in `owner` decides; a disagreement with no ruling, or a
/// ruling on a chapter without one, is refused, each listed, and nothing is
/// set.
pub(super) fn name_truth(
    m: &mut Manifest,
    t: &Transcription,
    owner: &[Ruling],
) -> Result<(), String> {
    let ms = &m.members;
    let ranges = printed_ranges(ms, t);
    let mut set = Vec::new();
    let mut refused = Vec::new();
    let mut ruled = BTreeSet::new();
    for (i, x) in ms.iter().enumerate() {
        let (Some(n), Some(hint)) = (whole_number(x), whole_hint(x)) else {
            continue;
        };
        let Some(last) = held_ranges(ms, &x.series).map(|(_, last)| last).max() else {
            continue;
        };
        let named = if hint > last {
            Placed::After(last)
        } else {
            Placed::In(hint)
        };
        let against = match placed(x) {
            Some(printed) if printed == named => continue,
            Some(printed) => format!("{printed} by {}", x.truth.as_deref().unwrap_or("nothing")),
            None => {
                let series = ranges.get(x.series.as_str()).map_or(&[][..], Vec::as_slice);
                let Some((_, first, last, path)) = ruled_out(series, named, n) else {
                    set.push((i, named, "name".to_owned()));
                    continue;
                };
                format!("{path} prints {first}–{last}")
            }
        };
        match owner.iter().find(|r| r.path == x.path) {
            Some(r) => {
                ruled.insert(r.path);
                if r.wins == Wins::Name {
                    set.push((i, named, format!("name; owner {}", r.date)));
                }
            }
            None => refused.push(format!("{}: {named} by its name, {against}", x.path)),
        }
    }
    refused.extend((owner.iter()).filter(|r| !ruled.contains(r.path)).map(|r| {
        format!(
            "{}: the owner's ruling of {} settles no disagreement",
            r.path, r.date
        )
    }));
    if !refused.is_empty() {
        return Err(refused.join("\n"));
    }
    for (i, named, truth) in set {
        let x = &mut m.members[i];
        (x.in_volume, x.after_volume) = match named {
            Placed::In(n) => (Some(n), None),
            Placed::After(n) => (None, Some(n)),
        };
        x.truth = Some(truth);
    }
    Ok(())
}

/// Whether the truth puts member `i` in no volume its series holds: after
/// the last held one, in a volume not held, or in a series that holds none.
pub(super) fn in_no_held_volume(m: &Manifest, i: usize) -> bool {
    let x = &m.members[i];
    let ranges: Vec<(u32, u32)> = held_ranges(&m.members, &x.series).collect();
    x.after_volume.is_some()
        || ranges.is_empty()
        || (x.in_volume).is_some_and(|n| !ranges.iter().any(|&(a, b)| a <= n && n <= b))
}

/// `added` with their truth set over `m`, which holds them: `t`'s
/// contents pages through `manifest::apply_truth` and `gap_truth`, then
/// each name's volume through [`name_truth`] with the owner's rulings, and
/// the chapters `gap_truth` left for the owner. Every other chapter of
/// `m` is left out, as the first measurement's chapters keep the truth its
/// owner confirmed, and the added ones start with none, so a rerun over truth
/// already written sets the same again.
pub(super) fn with_truth(
    mut m: Manifest,
    added: &[Member],
    t: &Transcription,
    owner: &[Ruling],
) -> Result<(Vec<Member>, Vec<String>), String> {
    let paths: BTreeSet<&str> = added.iter().map(|x| x.path.as_str()).collect();
    m.members
        .retain(|x| x.kind != Kind::Chapter || paths.contains(x.path.as_str()));
    for x in (m.members.iter_mut()).filter(|x| paths.contains(x.path.as_str())) {
        x.in_volume = None;
        x.after_volume = None;
        x.truth = None;
    }
    apply_truth(&mut m, t, RENUMBERED)?;
    let for_owner = gap_truth(&mut m, t);
    name_truth(&mut m, t, owner)?;
    let set: BTreeMap<&str, &Member> = (m.members.iter()).map(|x| (x.path.as_str(), x)).collect();
    let added = (added.iter())
        .map(|x| {
            let y = (set.get(x.path.as_str()))
                .ok_or_else(|| format!("{}: not in the manifest", x.path))?;
            Ok(Member {
                in_volume: y.in_volume,
                after_volume: y.after_volume,
                truth: y.truth.clone(),
                ..x.clone()
            })
        })
        .collect::<Result<_, String>>()?;
    Ok((added, for_owner))
}
