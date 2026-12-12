use super::*;

/// Each path beside what [`chapter`] reads from it, so a failure names the
/// path it is about.
fn read_each<'a>(paths: &[&'a str]) -> Vec<(&'a str, Option<LayoutChapter<'a>>)> {
    paths.iter().map(|&path| (path, chapter(path))).collect()
}

fn in_language<'a>(title: &'a str, language: &str) -> Option<LayoutChapter<'a>> {
    Some(LayoutChapter {
        title,
        language: Some(language.to_owned()),
    })
}

fn in_no_language(title: &str) -> Option<LayoutChapter<'_>> {
    Some(LayoutChapter {
        title,
        language: None,
    })
}

/// Real names from a Tachidesk download. Dandadan's file reads no chapter
/// number and the layout still reads it; Oshi no Ko's title keeps its
/// parentheses, since only the source's are a tag.
#[test]
fn a_chapter_under_a_source_and_title_reads_its_title_and_language() {
    let ruri = "mangas/Comix (EN)/RuriDragon/MangaPlus_Chapter 10_ Put It to Use.cbz";
    let maid = "Chapters/Tachidesk/mangas/MangaDex (EN)/Miss Kobayashi's Dragon Maid/_a_nonymous_Ch.171 - Kobayashi and Exercise.cbz";
    let dandadan = "mangas/Mangakakalot (EN)/Dandadan/www.mangakakalot.gg_(1r0n).cbz";
    let oshi = "mangas/X (EN)/Oshi no Ko (Official)/c1.cbz";
    assert_eq!(
        read_each(&[ruri, maid, dandadan, oshi]),
        [
            (ruri, in_language("RuriDragon", "en")),
            (maid, in_language("Miss Kobayashi's Dragon Maid", "en")),
            (dandadan, in_language("Dandadan", "en")),
            (oshi, in_language("Oshi no Ko (Official)", "en")),
        ]
    );
}

#[test]
fn the_tag_is_the_last_parenthesised_group_and_all_names_no_language() {
    let comick = "mangas/Comick (Unoriginal) (ALL)/Jujutsu Kaisen/x.cbz";
    let lower = "mangas/Comick (Unoriginal) (all)/Jujutsu Kaisen/x.cbz";
    let brazil = "mangas/S (PT-BR)/T/x.cbz";
    let latin_america = "mangas/S (ES-419)/T/x.cbz";
    let simplified = "mangas/S (zh-Hans)/T/x.cbz";
    let longest_subtag = "mangas/S (EN-ABCDEFGH)/T/x.cbz";
    assert_eq!(
        read_each(&[
            comick,
            lower,
            brazil,
            latin_america,
            simplified,
            longest_subtag
        ]),
        [
            (comick, in_no_language("Jujutsu Kaisen")),
            (lower, in_no_language("Jujutsu Kaisen")),
            (brazil, in_language("T", "pt-br")),
            (latin_america, in_language("T", "es-419")),
            (simplified, in_language("T", "zh-hans")),
            (longest_subtag, in_language("T", "en-abcdefgh")),
        ]
    );
}

#[test]
fn a_path_not_shaped_as_the_layout_is_not_read() {
    let paths = [
        // No source between `mangas` and the title.
        "mangas/T/x.cbz",
        // A person's own tree: a genre with no tag where the source would be.
        "mangas/Shounen/One Piece/One Piece - v01.cbz",
        // A file under a source, and a title directory itself.
        "mangas/S (EN)/x.cbz",
        "mangas/S (EN)/T",
        // A page inside a chapter directory: the chapter is its directory.
        "mangas/S (EN)/T/Chapter 1/p1",
        "Mangas/S (EN)/T/x.cbz",
        "mangas/S ()/T/x.cbz",
        "mangas/S (E N)/T/x.cbz",
        // A year, (1984), and an edition, (Digital), are no tag.
        "mangas/Dragon Ball (1984)/Volumes/x.cbz",
        "mangas/X (Digital)/Volumes/x.cbz",
        // A primary subtag of one or four letters, or one with a digit.
        "mangas/S (A)/T/x.cbz",
        "mangas/S (Raws)/T/x.cbz",
        "mangas/S (2nd)/T/x.cbz",
        // A subtag of one, nine or no characters, or one holding a space.
        "mangas/S (EN-B)/T/x.cbz",
        "mangas/S (EN-ABCDEFGHI)/T/x.cbz",
        "mangas/S (EN-)/T/x.cbz",
        "mangas/S (EN-B R)/T/x.cbz",
    ];
    assert_eq!(read_each(&paths), paths.map(|path| (path, None)));
}

#[test]
fn the_thumbnails_dir_is_the_one_holding_the_first_thumbnails_name() {
    let paths = [
        "thumbnails",
        "Tachidesk/thumbnails",
        "Tachidesk/thumbnails/a/b",
        "a/thumbnails/b/thumbnails/c",
        "Tachidesk/mangas/S (EN)/T/x.cbz",
        "thumbnailsX",
    ];
    assert_eq!(
        paths.map(|path| (path, thumbnails_dir(path))),
        [
            ("thumbnails", Some("")),
            ("Tachidesk/thumbnails", Some("Tachidesk")),
            ("Tachidesk/thumbnails/a/b", Some("Tachidesk")),
            ("a/thumbnails/b/thumbnails/c", Some("a")),
            ("Tachidesk/mangas/S (EN)/T/x.cbz", None),
            ("thumbnailsX", None),
        ]
    );
}
