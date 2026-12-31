use std::collections::HashMap;

use super::*;
use crate::Library;

/// `rel_path`'s place, read from its last component as a scan reads one.
fn place(rel_path: &str) -> Place {
    let name = rel_path.rsplit('/').next().unwrap_or(rel_path);
    place_of(name, None)
}

/// `rel_paths` in entry order.
fn sorted<'a>(rel_paths: &[&'a str]) -> Vec<&'a str> {
    let mut sorted = rel_paths.to_vec();
    sorted.sort_by(|a, b| place_order(&place(a), a, &place(b), b));
    sorted
}

fn title(rel_paths: &[&str]) -> String {
    entry_title(&rel_paths.iter().map(|p| place(p)).collect::<Vec<_>>())
}

#[test]
fn a_name_gives_its_place() {
    assert_eq!(
        place("c100.5"),
        Place::Numbered {
            number: 100.5,
            extra: true
        }
    );
    assert_eq!(
        place("c065_extra"),
        Place::Numbered {
            number: 65.0,
            extra: true
        }
    );
    assert_eq!(
        place("S - c182-228.cbz"),
        Place::Range {
            first: 182.0,
            last: 228.0
        }
    );
    assert_eq!(
        place("C9_Ch. 12.cbz"),
        Place::Numbered {
            number: 12.0,
            extra: false
        }
    );
    assert_eq!(place("(1v0k) f.cbz"), Place::Numberless);
}

/// A declared number is how a misread name is fixed.
#[test]
fn a_declared_number_wins_over_the_name() {
    assert_eq!(
        place_of("c012.cbz", Some(13.0)),
        Place::Numbered {
            number: 13.0,
            extra: false
        }
    );
    assert_eq!(
        place_of("c012.cbz", Some(12.5)),
        Place::Numbered {
            number: 12.5,
            extra: true
        }
    );
}

/// A series title with a chapter phrase of its own (O836).
const NGNL: &str = "No Game No Life Chapter 2 - Eastern Union Arc";

/// The chapter phrase in the series title is no place of this file; a name
/// not beginning with the series reads whole, and a declared number still wins.
#[test]
fn a_place_is_read_after_the_series_title_its_name_begins_with() {
    let name = &format!("{NGNL} - c005.cbz");
    let fifth = Place::Numbered {
        number: 5.0,
        extra: false,
    };
    assert_eq!(place_in(name, Some(NGNL), None), fifth);
    assert_eq!(place_in(name, Some(&NGNL.to_lowercase()), None), fifth);
    assert_eq!(
        place_in(name, Some("Eastern Union Arc"), None),
        Place::Numbered {
            number: 2.0,
            extra: false
        }
    );
    assert_eq!(
        place_in(name, None, None),
        Place::Numbered {
            number: 2.0,
            extra: false
        }
    );
    assert_eq!(
        place_in(name, Some(NGNL), Some(7.0)),
        Place::Numbered {
            number: 7.0,
            extra: false
        }
    );
}

/// By path alone these sort `c181, c182-228, c182, c182_extra, c183`, so
/// only the places give the order asserted.
#[test]
fn a_range_sits_at_its_first_number_and_is_never_that_chapter() {
    assert_eq!(
        sorted(&[
            "S - c183.cbz",
            "S - c182-228.cbz",
            "S - c182_extra.cbz",
            "S - c182.cbz",
            "S - c181.cbz",
        ]),
        [
            "S - c181.cbz",
            "S - c182.cbz",
            "S - c182_extra.cbz",
            "S - c182-228.cbz",
            "S - c183.cbz",
        ]
    );
    assert_eq!(number(&place("S - c182-228.cbz")), None);
    assert_eq!(number(&place("S - c182.cbz")), Some(182.0));
}

/// The extra's directory sorts first by path, so only its place puts it
/// after the plain chapter.
#[test]
fn an_extra_sorts_after_the_chapter_of_its_number() {
    assert_eq!(
        sorted(&["b/S - c066.cbz", "b/S - c065.cbz", "a/S - c065_extra.cbz"]),
        ["b/S - c065.cbz", "a/S - c065_extra.cbz", "b/S - c066.cbz"]
    );
    assert_eq!(
        sorted(&["S - c101.cbz", "S - c100.5.cbz", "S - c100.cbz"]),
        ["S - c100.cbz", "S - c100.5.cbz", "S - c101.cbz"]
    );
}

/// The numberless file sorts first by path.
#[test]
fn a_numberless_chapter_sorts_after_every_numbered_one() {
    assert_eq!(
        sorted(&["S - c999.cbz", "(1v0k) f.cbz", "S - c998-1000.cbz"]),
        ["S - c998-1000.cbz", "S - c999.cbz", "(1v0k) f.cbz"]
    );
}

/// `b9` before `b10` is natural order; a plain string compare reverses it.
/// Both input orders, so a tie left unbroken cannot pass on a stable sort.
#[test]
fn one_number_is_broken_by_the_path() {
    let expected = ["b9/S - c012.cbz", "b10/S - c012.cbz"];
    assert_eq!(sorted(&["b10/S - c012.cbz", "b9/S - c012.cbz"]), expected);
    assert_eq!(sorted(&["b9/S - c012.cbz", "b10/S - c012.cbz"]), expected);
}

#[test]
fn the_title_names_the_lowest_and_highest_number_held() {
    assert_eq!(
        title(&["S - c010.cbz", "S - c182-228.cbz", "S - c003.cbz"]),
        "Chapters 3–228"
    );
    assert_eq!(title(&["S - c005.cbz"]), "Chapter 5");
    assert_eq!(title(&["(1v0k) f.cbz"]), "Chapters");
    assert_eq!(
        title(&[
            "(1v0k) f.cbz",
            "S - c010.cbz",
            "S - c003.cbz",
            "(2020) g.cbz"
        ]),
        "Chapters 3–10"
    );
    assert_eq!(
        title(&["S - c125.cbz", "S - c98.1.cbz"]),
        "Chapters 98.1–125"
    );
}

/// `filename` is the derive's own reading, and a number with no source is
/// the derive's to overwrite, as `derive::chapter_after` treats it.
#[test]
fn declared_chapters_reads_hand_and_comicinfo_numbers_only() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 's-chapters', 'S chapters', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES (70, 7, 'en', 'English');
         INSERT INTO member
           (edition_id, ordinal, path, sha256, pages, chapter_declared, chapter_source)
         VALUES (70, 0, '/srv/S/c001.cbz', 'd-hand', 20, 3.0, 'hand'),
                (70, 1, '/srv/S/c002.cbz', 'd-comicinfo', 20, 4.5, 'comicinfo'),
                (70, 2, '/srv/S/c003.cbz', 'd-filename', 20, 5.0, 'filename'),
                (70, 3, '/srv/S/c004.cbz', 'd-null', 20, 6.0, NULL);",
    )
    .expect("seeds four members, one per source");
    assert_eq!(
        declared_chapters(&conn).expect("reads the declared numbers"),
        HashMap::from([
            ("d-hand".to_string(), 3.0),
            ("d-comicinfo".to_string(), 4.5)
        ])
    );
}

/// The reader does not check a range's order, and the entry's title must hold
/// what the entry holds, so a range written high to low reads low to high.
#[test]
fn a_range_written_backwards_reads_from_its_lower_number() {
    assert_eq!(
        place("S - c228-182.cbz"),
        Place::Range {
            first: 182.0,
            last: 228.0
        }
    );
    assert_eq!(
        sorted(&["S - c183.cbz", "S - c228-182.cbz", "S - c181.cbz"]),
        ["S - c181.cbz", "S - c228-182.cbz", "S - c183.cbz"]
    );
    assert_eq!(title(&["S - c228-182.cbz"]), "Chapters 182–228");
}

/// One digest can sit in two members (a copy in another work, or a store
/// from before copies), each with its own number; two derives must read one
/// of them. A hand number is a person's fix, so it wins over a `comicinfo`
/// one, and then the oldest member's. Each pair is seeded in the order a
/// plain read would get wrong.
#[test]
fn one_digest_declared_twice_takes_the_hand_number_then_the_oldest_member() {
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    conn.execute_batch(
        "INSERT INTO work (id, content_key, slug, title, reading, hub)
         VALUES (7, 'k7', 's-chapters', 'S chapters', 'rtl', 'en');
         INSERT INTO edition (id, work_id, key, label) VALUES (70, 7, 'en', 'English');
         INSERT INTO member
           (id, edition_id, ordinal, path, sha256, pages, chapter_declared, chapter_source)
         VALUES (1, 70, 0, '/srv/S/a1.cbz', 'd-a', 20, 3.0, 'hand'),
                (2, 70, 1, '/srv/S/a2.cbz', 'd-a', 20, 4.0, 'comicinfo'),
                (3, 70, 2, '/srv/S/b1.cbz', 'd-b', 20, 5.0, 'comicinfo'),
                (4, 70, 3, '/srv/S/b2.cbz', 'd-b', 20, 6.0, 'hand'),
                (5, 70, 4, '/srv/S/c1.cbz', 'd-c', 20, 8.0, 'hand'),
                (6, 70, 5, '/srv/S/c2.cbz', 'd-c', 20, 9.0, 'hand');",
    )
    .expect("seeds three digests declared twice");
    assert_eq!(
        declared_chapters(&conn).expect("reads the declared numbers"),
        HashMap::from([
            ("d-a".to_string(), 3.0),
            ("d-b".to_string(), 6.0),
            ("d-c".to_string(), 8.0)
        ])
    );
    let named = r#"["d-b", "d-c", "d-elsewhere"]"#;
    assert_eq!(
        declared_chapters_among(&conn, named).expect("reads the numbers of the files named"),
        HashMap::from([("d-b".to_string(), 6.0), ("d-c".to_string(), 8.0)])
    );
    assert_eq!(
        numbered_by_hand_among(&conn, named).expect("reads which of them a person numbered"),
        HashSet::from(["d-b".to_string(), "d-c".to_string()])
    );
}

#[test]
fn an_address_is_its_libraries_ascending_joined_by_commas() {
    assert_eq!(
        [address(&[3]), address(&[2, 10])],
        ["3".to_string(), "2,10".to_string()]
    );
}

#[test]
fn place_position_orders_plain_before_extra_before_range_at_equal_number() {
    assert_eq!(
        place_position(&Place::Numbered {
            number: 65.0,
            extra: false
        }),
        Some((65.0, 0))
    );
    assert_eq!(
        place_position(&Place::Numbered {
            number: 65.0,
            extra: true
        }),
        Some((65.0, 1))
    );
    assert_eq!(
        place_position(&Place::Range {
            first: 65.0,
            last: 70.0
        }),
        Some((65.0, 2))
    );
    assert_eq!(place_position(&Place::Numberless), None);
}

#[test]
fn between_title_formats_extras_and_ranges_and_rejects_plain_or_numberless() {
    assert_eq!(
        between_title(&Place::Numbered {
            number: 100.5,
            extra: true
        }),
        Some("Extra 100.5".into())
    );
    assert_eq!(
        between_title(&Place::Numbered {
            number: 65.0,
            extra: true
        }),
        Some("Extra 65".into())
    );
    assert_eq!(
        between_title(&Place::Range {
            first: 182.0,
            last: 228.0
        }),
        Some("Chapters 182–228".into())
    );
    assert_eq!(
        between_title(&Place::Numbered {
            number: 65.0,
            extra: false
        }),
        None
    );
    assert_eq!(between_title(&Place::Numberless), None);
}
