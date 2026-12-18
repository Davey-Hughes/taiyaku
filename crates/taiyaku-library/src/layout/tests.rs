use super::*;

/// A file's spreads are the pages, from 0, `spread_flags` flags over its boxes
/// alone, and its direction is the one it declares. `spreads.pdf`'s seven
/// boxes are the ones its count reads (`taiyaku-read`'s
/// `a_pdf_counts_with_its_layout`); a file of nothing but doubles has no
/// portrait page to judge by, and every page of it is a spread.
#[test]
fn a_files_spreads_are_what_spread_flags_flags() {
    let single = (60000, 80000);
    let double = (120000, 80000);
    let wide = (240000, 80000);
    let of = |declares_right_to_left, page_boxes| {
        Layout::of(&taiyaku_read::MemberLayout {
            declares_right_to_left,
            page_boxes,
        })
    };
    let spreads = of(
        false,
        vec![single, single, double, single, wide, double, single],
    );
    let doubles = of(true, vec![double; 3]);

    assert_eq!(
        [&spreads, &doubles],
        [
            &Layout {
                right_to_left: false,
                spreads: vec![2, 5]
            },
            &Layout {
                right_to_left: true,
                spreads: vec![0, 1, 2]
            },
        ]
    );
    assert_eq!(
        [spreads.to_column(), doubles.to_column()],
        [
            r#"{"rtl":false,"spreads":[2,5]}"#,
            r#"{"rtl":true,"spreads":[0,1,2]}"#
        ]
    );
}

/// A page whose header did not read has no size: it is never a spread, takes no
/// part in what an ordinary page is, and leaves each flag after it on its own
/// page.
#[test]
fn a_page_with_no_size_moves_no_flag() {
    let single = Some((1810, 2560));
    let double = Some((3620, 2560));

    assert_eq!(
        [
            Layout::of_archive(&[single, None, double, single]),
            Layout::of_archive(&[None, None]),
        ],
        [
            Layout {
                right_to_left: false,
                spreads: vec![2]
            },
            Layout {
                right_to_left: false,
                spreads: Vec::new()
            },
        ]
    );
}

/// A column reads back as the layout it was written from, and text no scan
/// wrote reads as none.
#[test]
fn a_column_reads_back_as_the_layout_it_was_written_from() {
    let layout = Layout {
        right_to_left: true,
        spreads: vec![0, 3],
    };

    assert_eq!(
        [
            Layout::from_column(&layout.to_column()),
            Layout::from_column("{")
        ],
        [Some(layout), None]
    );
}

/// Review Focus 3: each member's spreads move by the pages of the members
/// before it, and a member with no layout moves the ones after it while
/// flagging none.
#[test]
fn an_editions_spreads_move_by_the_pages_of_the_members_before_each() {
    let l = Layout {
        right_to_left: false,
        spreads: vec![2, 5],
    };

    assert_eq!(
        [
            edition_spreads(&[(5, None), (7, Some(&l))]),
            edition_spreads(&[(7, Some(&l)), (5, None)]),
        ],
        [vec![7, 10], vec![2, 5]]
    );
}

/// A work reads left to right only where every member is a PDF and one of
/// them does not declare right to left, one of no layout among them; a PDF
/// beside any other file, in either order, and no member at all keep the
/// right-to-left default.
#[test]
fn a_work_reads_left_to_right_only_where_its_pdfs_alone_do_not_all_declare_right_to_left() {
    use taiyaku_core::Direction::{LeftToRight, RightToLeft};
    use taiyaku_read::Format::{Pdf, Zip};
    let rtl = Layout {
        right_to_left: true,
        spreads: Vec::new(),
    };
    let ltr = Layout {
        right_to_left: false,
        spreads: Vec::new(),
    };

    assert_eq!(
        [
            reading_of([(Pdf, Some(&rtl)), (Pdf, Some(&rtl))]),
            reading_of([(Pdf, Some(&rtl)), (Pdf, Some(&ltr))]),
            reading_of([(Pdf, Some(&rtl)), (Pdf, None)]),
            reading_of([(Pdf, Some(&ltr)), (Zip, None)]),
            reading_of([(Zip, None), (Pdf, Some(&ltr))]),
            reading_of(std::iter::empty()),
        ],
        [
            RightToLeft,
            LeftToRight,
            LeftToRight,
            RightToLeft,
            RightToLeft,
            RightToLeft
        ]
    );
}
