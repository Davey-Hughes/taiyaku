use super::*;
use Certainty::{BesideACertainOne, BesideItsWords, Certain};

/// `name` read as a `.cbz`, or `None` for no issue.
fn read(name: &str) -> Option<IssueName> {
    read_issue_name(&format!("{name}.cbz"))
}

/// Holds `name` to one whole reading.
#[track_caller]
fn assert_reads(
    name: &str,
    title: &str,
    number: &str,
    subtitle: Option<&str>,
    certainty: Certainty,
    run: bool,
) {
    let issue = read(name).unwrap_or_else(|| panic!("{name} is no issue"));
    let expected = (title, number, subtitle, certainty, run);
    let got = (
        issue.title.as_str(),
        issue.number.as_str(),
        issue.subtitle.as_deref(),
        issue.certainty,
        issue.run,
    );
    assert_eq!(got, expected, "{name}");
}

#[track_caller]
fn assert_no_issue(names: &[&str]) {
    for name in names {
        assert_eq!(read(name), None, "{name}");
    }
}

#[test]
fn certain_numbers() {
    for (name, title, number, subtitle) in [
        ("Mickey Mouse #034", "Mickey Mouse", "34", None),
        ("Deadpool #7", "Deadpool", "7", None),
        (
            "Origin 06 (of 06) - Dust To Dust",
            "Origin",
            "6",
            Some("Dust To Dust"),
        ),
        ("Origin 6 (of 6)", "Origin", "6", None),
        (
            "Sentinel of Liberty 2 of 12",
            "Sentinel of Liberty",
            "2",
            None,
        ),
        (
            "Sentinel of Liberty 02 of 12",
            "Sentinel of Liberty",
            "2",
            None,
        ),
        (
            "The Storms - [1 of 3] - Burn Victims",
            "The Storms",
            "1",
            Some("Burn Victims"),
        ),
        ("2000 AD 0934", "2000 AD", "934", None),
        ("Batgirl 05", "Batgirl", "5", None),
        ("Uncanny X-Men 346", "Uncanny X-Men", "346", None),
        ("Harley_Quinn_012", "Harley Quinn", "12", None),
        (
            "Harley_Quinn_-_Rebirth__012_-_Die_Laughing",
            "Harley Quinn - Rebirth",
            "12",
            Some("Die Laughing"),
        ),
        ("Batman-012", "Batman", "12", None),
    ] {
        assert_reads(name, title, number, subtitle, Certain, false);
    }
}

/// A date, a comic extension inside the name and a bare year after a certain
/// number say nothing of the issue.
#[test]
fn what_is_set_aside() {
    assert_reads(
        "Aquaman V4 001.cbr (1991)",
        "Aquaman",
        "1",
        None,
        Certain,
        true,
    );
    assert_reads(
        "Ghost Rider 016 2006",
        "Ghost Rider",
        "16",
        None,
        Certain,
        false,
    );
    assert_reads(
        "Ghost Rider 016 2006 - Fear",
        "Ghost Rider",
        "16",
        Some("Fear"),
        Certain,
        false,
    );
    assert_reads(
        "Azrael 024 1996-10-00 (print)",
        "Azrael",
        "24",
        None,
        Certain,
        false,
    );
    assert_reads("Azrael 1996-10 024", "Azrael", "24", None, Certain, false);
    assert_reads(
        "(2003) Batman [x] (a (b) c) 236",
        "Batman",
        "236",
        None,
        Certain,
        false,
    );
    // A year after a doubtful number leaves the name no number to read.
    assert_no_issue(&["Ghost Rider 16 2006"]);
}

#[test]
fn doubtful_numbers() {
    for (name, title, number) in [
        ("Wolverine Origins 41", "Wolverine Origins", "41"),
        ("Detective Comics 1032", "Detective Comics", "1032"),
        ("Superman 1000000", "Superman", "1000000"),
        ("Catch 22", "Catch", "22"),
        ("Batman 0", "Batman", "0"),
        ("Batman 41 - (1971)", "Batman", "41"),
    ] {
        assert_reads(name, title, number, None, BesideACertainOne, false);
    }
}

/// What follows a dash may as well be the title's, so a doubtful number before
/// one is the name's last choice.
#[test]
fn a_subtitle_after_a_doubtful_number() {
    for (name, title, number, subtitle) in [
        (
            "Blueberry 10 - Fort Navajo",
            "Blueberry",
            "10",
            "Fort Navajo",
        ),
        ("Superman v2 19 - The Fall", "Superman", "19", "The Fall"),
        ("Catch 22 - A Novel", "Catch", "22", "A Novel"),
        ("Foo 3 - Bar 12 - Baz", "Foo", "3", "Bar 12 - Baz"),
    ] {
        let run = name.contains("v2");
        assert_reads(name, title, number, Some(subtitle), BesideACertainOne, run);
    }
    for (name, title, number, certainty) in [
        ("District 10 - Foo 012", "District 10 - Foo", "12", Certain),
        (
            "District 10 - Foo 12",
            "District 10 - Foo",
            "12",
            BesideACertainOne,
        ),
        // A dash inside a word parts no subtitle.
        ("Marvel 2-in-One 012", "Marvel 2-in-One", "12", Certain),
    ] {
        assert_reads(name, title, number, None, certainty, false);
    }
    assert_no_issue(&[
        "Marvel 2-in-One",
        "Blueberry 13-14 - Chihuahua Pearl",
        "Naruto 10 - v01",
        "Naruto 10 - Uzumaki (v01)",
        "Naruto 10 - Episode 3",
        "Blueberry 10 1972 - Fort Navajo",
        "Bloom County 1984 - Collected",
    ]);
}

#[test]
fn a_runs_number_is_no_part_of_the_title() {
    for (name, title, number, certainty) in [
        (
            "X-Men Unlimited v1 032 (1993)",
            "X-Men Unlimited",
            "32",
            Certain,
        ),
        (
            "The Amazing Spider-Man - Vol. 2 - 031",
            "The Amazing Spider-Man",
            "31",
            Certain,
        ),
        ("Superman Volume 2 019", "Superman", "19", Certain),
        ("Batman_Vol_1_236", "Batman", "236", Certain),
        ("Batman_Volume_2_019", "Batman", "19", Certain),
        ("Batman Vol-2 019", "Batman", "19", Certain),
        ("Batman Volume #2 019", "Batman", "19", Certain),
        ("Batman v2b 019", "Batman", "19", Certain),
        ("Batman 第2巻 019", "Batman", "19", Certain),
        // The `#` says which number is the issue's.
        ("Batman Vol. 2, #12", "Batman", "12", Certain),
        ("Batman, Vol. 2, #12", "Batman", "12", Certain),
        ("Batman v2, #12 (2011)", "Batman", "12", Certain),
        (
            "The Amazing Spider-Man Vol. 2, #031",
            "The Amazing Spider-Man",
            "31",
            Certain,
        ),
        ("Batman Vol. #2, #12", "Batman", "12", Certain),
        ("Batman v2-#12", "Batman", "12", Certain),
        ("Batman v2 -#12", "Batman", "12", Certain),
        ("Batman v2 #-1", "Batman", "-1", Certain),
        ("Batman 2巻 019", "Batman", "19", Certain),
        ("Superman v2 19", "Superman", "19", BesideACertainOne),
    ] {
        assert_reads(name, title, number, None, certainty, true);
    }
    // The V ends a word, and marks nothing.
    assert_reads("Rev2 019", "Rev2", "19", None, Certain, false);
}

#[test]
fn words_between() {
    assert_reads(
        "Aquaman v6 - Sword of Atlantis 040",
        "Aquaman v6 - Sword of Atlantis",
        "40",
        None,
        BesideItsWords,
        false,
    );
    // The words settle a certain number only.
    assert_no_issue(&["Aquaman v6 - Sword of Atlantis 40"]);
    for (name, title, number, certainty) in [
        (
            "Fantastic Four v3 Annual 12",
            "Fantastic Four Annual",
            "12",
            BesideACertainOne,
        ),
        (
            "Fantastic Four v3 Special 01",
            "Fantastic Four Special",
            "1",
            Certain,
        ),
        (
            "Fantastic Four v1 - Giant-Size 02",
            "Fantastic Four Giant-Size",
            "2",
            Certain,
        ),
        ("Batman, Vol. 2 Annual #1", "Batman Annual", "1", Certain),
        ("Batman Vol. 2, Annual #1", "Batman Annual", "1", Certain),
        ("Batman v2. Annual #1", "Batman Annual", "1", Certain),
        ("Batman v2: Special #1", "Batman Special", "1", Certain),
        (
            "Batman v2, - Giant-Size #1",
            "Batman Giant-Size",
            "1",
            Certain,
        ),
        // Nothing but its `vN` says which annual it is.
        ("v3 Annual 01", "v3 Annual", "1", Certain),
    ] {
        assert_reads(name, title, number, None, certainty, false);
    }
}

#[test]
fn not_issues() {
    assert_no_issue(&[
        // A volume after the number.
        "Mob Psycho 100 - v01",
        "Mob Psycho 100 - Volume 1",
        "Mob Psycho 100 - 第1巻",
        "Mob Psycho 100 - 01巻",
        "Mob Psycho 100 - 漫画v01",
        "Mob_Psycho_100_-_Vol_01",
        "Mob_Psycho_100_-_Volume_01",
        "Mob Psycho 100 - Vol-01",
        "Mob Psycho 100 - Vols 1-3",
        "Mob Psycho 100 - Volumes 01-03",
        "Mob Psycho 100 - Volume #1",
        "Mob Psycho 100 - Tome 01",
        // The number ends a range, or starts one.
        "Chi - v01-02",
        "Uncanny X-Men 504-507",
        "Uncanny X-Men 504A-507",
        "Uncanny X-Men 504-507 Collection",
        "Batman 236 1999-2001",
        "Naruto 001 -008",
        "Naruto 001- 008",
        "Naruto 001 -#008",
        "Naruto 001 -008 Collection",
        "Naruto 001- 008 Collection",
        "Naruto 001 & 002",
        "Naruto 001, 002",
        "Naruto v01, 02",
        "Naruto v01 & 02",
        "Naruto v01 & #02",
        "Naruto 001 & #002",
        "Naruto #1, #2",
        "Naruto # 1, # 2",
        "Naruto v01 #1, #2",
        "Naruto #1-#3",
        // The only number is a year.
        "Bloom County v4 1984",
        "Fantastic Four v3 Annual 1999",
        // A chapter.
        "Foo c012",
        "Foo Chapter 012",
        "Foo Chapters 012",
        "Foo 012 - Ch. 3",
        "Foo 012 - 第3話",
        "Foo_Ch_3_-_Bar_012",
        "Mob_Psycho_100_-_Ch_01",
        "Mob Psycho 100 - Episode 01",
        // A word that numbers something else.
        "Foo Volume #012",
        "Foo v 012",
        "Foo Part 01",
        "Foo, Book 2",
        "Foo Part 01 of 03",
        "Invincible v24 - The End of All Things, Part 01",
        // A count with nothing to count.
        "Foo (of 06)",
        "Foo [of 06]",
        "Foo (1 of 3)",
        "Foo v01 (of 06)",
        // No title, no number, or a number run into the words beside it.
        "012",
        "#012",
        "- 012",
        "v1 012",
        "Batman",
        "Batman X012",
        "Iron Man 023.NOW",
        "Fantastic Four 005AU",
        "Batman 236th",
        "Batman 2 of 12th",
        "Joker 026 Aquaman",
    ]);
}

/// A volume in parentheses or brackets after the number is the file's volume,
/// as in a manga's name. Before the number it is set aside.
#[test]
fn a_volume_set_aside_after_the_number() {
    assert_no_issue(&[
        "Mob Psycho 100 (v01)",
        "Mob Psycho 100 [Vol. 1]",
        "Mob Psycho 100 (2019) (v01) (Digital)",
        "Mob Psycho 100 - Reigen (v01)",
        "Mob Psycho 100 (第1巻)",
        "Mob Psycho 100 (v01",
        "Mob Psycho 100 [ v01 ]",
        "Mob Psycho 100 (v01-03)",
        "Mob Psycho 100 (Vols 1 - 3)",
        "Mob Psycho 100 (v01-v03)",
        "Mob Psycho 100 (v01) (Print v2)",
        "Catch 22 (v01)",
    ]);
    // A bracket that holds more than the volume says nothing of the file's.
    for name in [
        "Batman 012 (Digital) (Print v2)",
        "Batman 012 (v2 Print)",
        "Batman 012 (v2 2011)",
        "Batman 012 (v2 - Print)",
        "Batman #12 (Vol. 2)",
        "Batman # 12 [v2]",
    ] {
        assert_reads(name, "Batman", "12", None, Certain, false);
    }
    assert_reads("Batman (v2) 012", "Batman", "12", None, Certain, false);
    assert_reads(
        "Batman 404 (v2) 012",
        "Batman 404",
        "12",
        None,
        Certain,
        false,
    );
    assert_reads("Batman 012 (1v0k)", "Batman", "12", None, Certain, false);
}

/// A `#` doesn't make a volume's, a chapter's or a part's number an issue's.
#[test]
fn a_word_that_numbers_something_else() {
    let volumes = ["v", "Vol.", "Vols", "Volume", "Volumes", "Tome", "Tomes"];
    let chapters = ["c", "Ch.", "Chp", "Chapter", "Chapters"];
    let episodes = ["Ep.", "Eps", "Episode", "Episodes"];
    for word in volumes.iter().chain(&chapters).chain(&episodes) {
        assert_no_issue(&[
            &format!("Foo {word} 012"),
            &format!("Foo {word} #012"),
            &format!("Foo_{word}_012"),
            &format!("Foo {word}-012"),
            &format!("Foo 100 - {word} 01"),
            &format!("Foo_100_-_{word}_#01"),
        ]);
    }
    for word in ["Part", "Parts", "Pt.", "Book", "Books", "Season"] {
        assert_no_issue(&[&format!("Foo {word} 2"), &format!("Foo {word} #02")]);
        let title = format!("Foo {word}");
        assert_reads(&format!("{title} 002"), &title, "2", None, Certain, false);
    }
}

#[test]
fn only_comic_archives() {
    for ext in ["cbz", "cbr", "cb7", "cbt", "zip", "rar", "CBZ"] {
        assert!(
            read_issue_name(&format!("Batman 236.{ext}")).is_some(),
            "{ext}"
        );
    }
    for name in [
        "Batman 236.epub",
        "Batman 236.pdf",
        "Batman 236.7z",
        "Batman 236",
    ] {
        assert_eq!(read_issue_name(name), None, "{name}");
    }
}

#[test]
fn still_issues() {
    for (name, title, number, subtitle) in [
        ("Batman 236 (c2)", "Batman", "236", None),
        (
            "Harley's Little Black Book 002",
            "Harley's Little Black Book",
            "2",
            None,
        ),
        (
            "Batman 100 - 100 Ways to Die",
            "Batman",
            "100",
            Some("100 Ways to Die"),
        ),
        ("Mickey Mouse # 034", "Mickey Mouse", "34", None),
        ("Batman, 012", "Batman", "12", None),
        ("Spider-Man 2099, #12", "Spider-Man 2099", "12", None),
        ("Spider-Man 2099 #-1", "Spider-Man 2099", "-1", None),
        // The end of a word with an accent, in either spelling, marks nothing.
        ("Rêv 012", "Rêv", "12", None),
        ("Re\u{302}v 012", "Re\u{302}v", "12", None),
        ("Batman 012 - 巻頭", "Batman", "12", Some("巻頭")),
        // An episode of the title's own, before the number's words.
        (
            "Doctor Who - Episode 1 - The Dead Planet 001",
            "Doctor Who - Episode 1 - The Dead Planet",
            "1",
            None,
        ),
        // A number alone after a dash is the issue's, not a subtitle.
        ("Batman 404 - 012", "Batman 404", "12", None),
        ("District 10 - Foo 012", "District 10 - Foo", "12", None),
        // Neither a count, an extension nor a date.
        ("The Year of 012", "The Year of", "12", None),
        ("Captain.Rarity 012", "Captain.Rarity", "12", None),
        ("Agent 11999-10 012", "Agent 11999-10", "12", None),
        ("Batman 236 - (1971)", "Batman", "236", None),
        ("Batman 236 (1971", "Batman", "236", None),
        ("Astérix à 第 012 - Été", "Astérix à 第", "12", Some("Été")),
    ] {
        assert_reads(name, title, number, subtitle, Certain, false);
    }
}

#[test]
fn a_decimal_a_letter_and_a_minus_are_the_numbers() {
    for (name, title, number, certainty) in [
        ("Batman 023.1", "Batman", "23.1", Certain),
        ("Batman 23.1", "Batman", "23.1", BesideACertainOne),
        ("Batman 024A", "Batman", "24A", Certain),
        (
            "Journey Into Mystery -001",
            "Journey Into Mystery",
            "-1",
            Certain,
        ),
        ("Deadpool - -1", "Deadpool", "-1", BesideACertainOne),
        ("Deadpool #-1", "Deadpool", "-1", Certain),
        // A dash with a space after it only parts the title from the number.
        ("Deadpool - 001", "Deadpool", "1", Certain),
    ] {
        assert_reads(name, title, number, None, certainty, false);
    }
}

#[test]
fn numbers_parse() {
    for (text, number) in [
        ("236", Some("236")),
        ("007", Some("7")),
        ("000", Some("0")),
        ("0.5", Some("0.5")),
        ("-01", Some("-1")),
        ("024A", Some("24A")),
        ("", None),
        ("-", None),
        ("#1", None),
        ("1.", None),
        ("1 ", None),
        ("24AB", None),
        ("A1", None),
    ] {
        let parsed = IssueNumber::parse(text);
        assert_eq!(parsed.as_ref().map(IssueNumber::as_str), number, "{text}");
    }
}

#[test]
fn numbers_sort() {
    let sorted = [
        "-1", "1", "2", "23", "23.1", "23.10", "24", "24A", "24B", "100",
    ];
    let mut numbers: Vec<_> = sorted
        .iter()
        .rev()
        .filter_map(|n| IssueNumber::parse(n))
        .collect();
    numbers.sort();
    let texts: Vec<_> = numbers.iter().map(IssueNumber::as_str).collect();
    assert_eq!(texts, sorted);
}

/// Any name may be in another script, so no slice may cut a character.
#[test]
fn names_in_other_scripts() {
    for name in [
        "眞",
        "(眞)",
        "[1 眞]",
        "Foo 012 眞",
        "Foo 012 - 眞",
        "(éé)",
        "19眞",
        "2000-眞",
        ".眞",
    ] {
        let _ = read(name);
    }
    assert_reads(
        "眞・一 [特典] 012 - 終",
        "眞・一",
        "12",
        Some("終"),
        Certain,
        false,
    );
}

#[test]
fn a_run_is_read_whether_or_not_the_name_is_an_issue() {
    for (name, title, volume) in [
        ("Fantastic Four v3 Annual 1999", "Fantastic Four", "3"),
        ("Fantastic Four v03 012 (2001)", "Fantastic Four", "3"),
        ("Aquaman v6 - Sword of Atlantis 040", "Aquaman", "6"),
        (
            "The Amazing Spider-Man, Vol. 2 (c2)",
            "The Amazing Spider-Man",
            "2",
        ),
        ("v3 Annual 1999", "", "3"),
        ("Fantastic_Four_v3_Annual_1999", "Fantastic Four", "3"),
    ] {
        let run = read_run_name(&format!("{name}.cbz")).unwrap_or_else(|| panic!("{name}"));
        assert_eq!(
            (run.title.as_str(), run.volume.as_str()),
            (title, volume),
            "{name}"
        );
    }
    for (name, rest, extra) in [
        ("Fantastic Four v3 Annual 1999", "annual 1999", true),
        (
            "Fantastic Four v3 - Giant-Size 1 (1974)",
            "giant size 1",
            true,
        ),
        (
            "Fantastic Four v3 Holiday Special 2000",
            "holiday special 2000",
            true,
        ),
        ("Fantastic Four v3 Annual", "annual", true),
        (
            "Aquaman v6 - Sword of Atlantis 40",
            "sword of atlantis 40",
            true,
        ),
        ("Fantastic Four v3 12", "12", true),
        // A volume's own names.
        ("Dungeon Meshi v01 (2017) [Digital]", "", false),
        ("Dungeon Meshi v01 -", "", false),
        ("Dungeon Meshi 第01巻", "", false),
        ("Dungeon Meshi v01 2017", "2017", false),
        ("Dungeon Meshi v01 Digital 2017", "digital 2017", false),
        (
            "Berserk v01 - The Black Swordsman",
            "the black swordsman",
            false,
        ),
        ("Berserk v01 Special Edition", "special edition", false),
        ("Berserk v01 2nd Printing", "2nd printing", false),
    ] {
        let run = read_run_name(&format!("{name}.cbz")).unwrap_or_else(|| panic!("{name}"));
        assert_eq!((run.rest.as_str(), run.extra), (rest, extra), "{name}");
    }
    for name in [
        "Batman 012.cbz",
        "Batman (v2).cbz",
        "Batman v01-03.cbz",
        "Batman v01 (1 of 3).cbz",
        "Batman v01 c012.cbz",
        "Batman v01.epub",
    ] {
        assert_eq!(read_run_name(name), None, "{name}");
    }
}

#[test]
fn a_directorys_title_is_what_stands_before_its_volume() {
    for (name, title, bare) in [
        ("Daredevil v1 (1964-1998)", "Daredevil", false),
        ("Daredevil v1 (1964-1998) - Annuals", "Daredevil", false),
        ("Daredevil (1964)", "Daredevil", false),
        ("[Print] Naruto, Volume 01", "Naruto", false),
        ("Naruto 第01巻", "Naruto", false),
        ("v1", "", true),
        ("V01 (1961-1996)", "", true),
        ("v01-03", "", true),
        ("v1 - Annuals", "", false),
    ] {
        assert_eq!(directory_title(name), title, "{name}");
        assert_eq!(is_bare_volume(name), bare, "{name}");
    }
}
