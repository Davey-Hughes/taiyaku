//! O942's measurement. `ends/freeze.json` holds the rule and the conditions
//! fixed before the held-out reading, and the digest of the list of files in it.

use std::collections::HashMap;
use std::fmt::Write as _;
use std::path::PathBuf;

use taiyaku_core::Direction;
use taiyaku_library::chapter_matches::{IN_VOLUME_BAR, Kind, MIN_SLOTS};

use crate::chapter_match::{MAX_LEFT_OUT_ENDS, MIN_PAIRED_FOR_ENDS, score_chapter};
use crate::fingerprint;
use crate::volume_match::{self, Slots};

fn unhex(text: &str) -> Vec<u8> {
    (0..text.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&text[at..at + 2], 16).expect("hex"))
        .collect()
}

/// The rule the held-out pairs were read under is the one built: its limits
/// and its bar are `freeze.json`'s.
#[test]
fn the_limits_are_the_frozen_ones() {
    let frozen: serde_json::Value =
        serde_json::from_str(include_str!("ends/freeze.json")).expect("freeze.json");
    assert_eq!(frozen["end_slots"], MAX_LEFT_OUT_ENDS);
    assert_eq!(frozen["paired"], MIN_PAIRED_FOR_ENDS);
    assert_eq!(frozen["bar"], IN_VOLUME_BAR);
}

/// Writes `figures.tsv` beside `prints.tsv` and `pairs.tsv` in
/// `TAIYAKU_ENDS_EVIDENCE`: the pair, its class, C as the server scores it,
/// the slots paired, the volume slots spanned, the chapter's slots, and its
/// unpaired slots before the first accepted run and after the last.
#[test]
fn chapter_end_figures() {
    let Ok(dir) = std::env::var("TAIYAKU_ENDS_EVIDENCE") else {
        eprintln!("TAIYAKU_ENDS_EVIDENCE unset; skipping");
        return;
    };
    let dir = PathBuf::from(dir);
    let read = |name: &str| std::fs::read_to_string(dir.join(name)).expect(name);
    let prints = read("prints.tsv");
    let slots: HashMap<&str, Slots> = prints
        .lines()
        .map(|line| {
            let cells: Vec<&str> = line.split('\t').collect();
            let pages: Vec<_> = fingerprint::decode(&unhex(cells[2]))
                .expect(cells[0])
                .into_iter()
                .map(|page| page.expect("a whole fingerprint"))
                .collect();
            let direction = if cells[1] == "1" {
                Direction::LeftToRight
            } else {
                Direction::RightToLeft
            };
            (cells[0], volume_match::slots(&pages, direction))
        })
        .collect();
    let pairs = read("pairs.tsv");
    let pairs: Vec<Vec<&str>> = pairs.lines().map(|l| l.split('\t').collect()).collect();
    let threads = 12;
    let part = pairs.len().div_ceil(threads).max(1);
    let texts: Vec<String> = std::thread::scope(|scope| {
        let running: Vec<_> = pairs
            .chunks(part)
            .map(|rows| {
                let slots = &slots;
                scope.spawn(move || {
                    let mut out = String::new();
                    for row in rows {
                        let (chapter, volume) = (&slots[row[0]], &slots[row[1]]);
                        let scored = volume_match::score((row[0], chapter), (row[1], volume));
                        if scored.swapped || scored.a_slots < MIN_SLOTS {
                            continue;
                        }
                        let got = score_chapter(&scored, Kind::Volume, &volume.hashes);
                        let (head, tail) = match (got.runs.first(), got.runs.last()) {
                            (Some(first), Some(last)) => {
                                (first.a.start, scored.a_slots - 1 - last.a.end)
                            }
                            _ => (scored.a_slots, 0),
                        };
                        writeln!(
                            out,
                            "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{head}\t{tail}\t{}",
                            row[0],
                            row[1],
                            row[2],
                            got.c,
                            got.long_paired,
                            got.span_b,
                            scored.a_slots,
                            row[4],
                        )
                        .expect("a string takes every write");
                    }
                    out
                })
            })
            .collect();
        running
            .into_iter()
            .map(|t| t.join().expect("a scorer"))
            .collect()
    });
    std::fs::write(dir.join("figures.tsv"), texts.concat()).expect("figures.tsv");
}
