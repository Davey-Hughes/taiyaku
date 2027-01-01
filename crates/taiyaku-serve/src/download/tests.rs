use super::{content_disposition, download_name, safe, volume_text};

#[test]
fn a_fraction_is_rounded_not_printed_as_a_raw_remainder() {
    assert_eq!(volume_text(1.0), "01");
    assert_eq!(volume_text(1.5), "01.5");
    assert_eq!(volume_text(2.3), "02.3");
    assert_eq!(volume_text(12.0), "12");
    assert_eq!(volume_text(105.0), "105");
    assert_eq!(volume_text(0.0), "00");
    assert_eq!(volume_text(2.25), "02.25");
}

#[test]
fn a_series_that_sanitises_away_falls_through_to_the_title() {
    assert_eq!(
        download_name(Some("..."), Some(1.0), "Real Title", "raw", "cbz"),
        "Real Title - v01 (raw).cbz"
    );
}

#[test]
fn both_series_and_title_sanitising_away_falls_back_to_a_constant() {
    assert_eq!(
        download_name(Some("..."), Some(1.0), ".", "raw", "cbz"),
        "download - v01 (raw).cbz"
    );
}

#[test]
fn no_stem_ever_starts_with_a_space_or_a_separator() {
    for (series, title) in [
        (Some("..."), "t"),
        (Some("   "), "t"),
        (None, "..."),
        (Some(""), ""),
    ] {
        let name = download_name(series, Some(1.0), title, "raw", "cbz");
        assert!(!name.starts_with([' ', '/', '\\', ':', '.']), "got {name}");
    }
}

#[test]
fn interleaved_dots_and_spaces_cannot_survive_repeated_stripping() {
    assert_eq!(safe(". .hidden"), "hidden");
    assert_eq!(safe(". . .x"), "x");
    assert_eq!(safe(" ..x"), "x");
    assert_eq!(safe(".. . x"), "x");
}

#[test]
fn a_full_name_reads_the_way_a_downloads_folder_wants() {
    assert_eq!(
        download_name(
            Some("Go-Toubun no Hanayome"),
            Some(1.0),
            "ignored",
            "raw",
            "cbz"
        ),
        "Go-Toubun no Hanayome - v01 (raw).cbz"
    );
}

#[test]
fn a_half_volume_keeps_its_fraction_and_a_big_one_its_digits() {
    assert_eq!(
        download_name(Some("S"), Some(1.5), "t", "raw", "cbz"),
        "S - v01.5 (raw).cbz"
    );
    assert_eq!(
        download_name(Some("S"), Some(12.0), "t", "raw", "cbz"),
        "S - v12 (raw).cbz"
    );
    assert_eq!(
        download_name(Some("S"), Some(105.0), "t", "raw", "cbz"),
        "S - v105 (raw).cbz"
    );
}

#[test]
fn no_series_falls_back_to_the_work_title() {
    // A hand-imported work has no series: `import` never writes `series_id`
    // and cannot, since `taiyaku.json` has no field for it.
    assert_eq!(
        download_name(None, Some(1.0), "Some Hand Import", "raw", "cbz"),
        "Some Hand Import - v01 (raw).cbz"
    );
}

#[test]
fn no_volume_drops_the_segment_rather_than_writing_v0() {
    assert_eq!(
        download_name(Some("S"), None, "t", "raw", "cbz"),
        "S (raw).cbz"
    );
}

#[test]
fn separators_and_controls_cannot_reach_the_filename() {
    // A title that arrived from a filename can hold anything a filename can.
    let name = download_name(Some("a/b\\c"), Some(1.0), "t", "d\u{7}e", "cbz");
    assert!(!name.contains('/'), "got {name}");
    assert!(!name.contains('\\'), "got {name}");
    assert!(!name.contains('\u{7}'), "got {name}");
    assert_eq!(name, "a-b-c - v01 (d-e).cbz");
}

#[test]
fn a_leading_dot_cannot_make_it_a_hidden_file() {
    assert_eq!(
        download_name(Some(".hidden"), None, "t", "raw", "cbz"),
        "hidden (raw).cbz"
    );
}

#[test]
fn the_extension_follows_the_bytes_not_the_route() {
    // A single-member edition may not be a comic archive at all:
    // `scan_entry.format` admits `pdf` and the two epub kinds. Spec §7.
    assert_eq!(
        download_name(Some("S"), Some(1.0), "t", "raw", "pdf"),
        "S - v01 (raw).pdf"
    );
}

#[test]
fn a_non_ascii_name_travels_in_both_forms() {
    let header = content_disposition("五等分の花嫁 - v01 (raw).cbz");
    // The ASCII form a client that understands only RFC 2183 will read.
    assert!(
        header.starts_with("attachment; filename=\""),
        "got {header}"
    );
    assert!(
        header.contains("filename*=UTF-8''"),
        "a client that understands RFC 6266 must get the real name: {header}"
    );
    // Percent-encoded, and the parts that are already safe left alone.
    assert!(header.contains("-%20v01%20%28raw%29.cbz"), "got {header}");
    // The quoted fallback must not contain a raw quote or backslash.
    let fallback = header
        .split_once("filename=\"")
        .and_then(|(_, rest)| rest.split_once('"'))
        .map(|(name, _)| name.to_string())
        .expect("a quoted fallback");
    assert!(!fallback.contains('"'));
    assert!(!fallback.contains('\\'));
    assert!(
        fallback.is_ascii(),
        "the fallback must be ASCII: {fallback}"
    );
}

#[test]
fn a_quote_in_a_title_cannot_break_out_of_the_header() {
    let header = content_disposition("a\"b.cbz");
    assert!(!header.contains("\"a\"b"), "got {header}");
}

#[test]
fn rounding_the_whole_value_once_keeps_a_carry_in_the_right_half() {
    // A fraction that rounds up to `1.000` carries into the whole part.
    assert_eq!(volume_text(1.0), "01");
    assert_eq!(volume_text(1.5), "01.5");
    assert_eq!(volume_text(2.3), "02.3");
    assert_eq!(volume_text(2.25), "02.25");
    assert_eq!(volume_text(12.0), "12");
    assert_eq!(volume_text(105.0), "105");
    assert_eq!(volume_text(0.0), "00");
    assert_eq!(volume_text(1.9999), "02");
    assert_eq!(volume_text(49.99999999999999), "50");
    assert_eq!(volume_text(999.9995), "1000");
    assert_eq!(volume_text(2.9995), "03");
}

#[test]
fn negative_zero_does_not_claim_a_negative_volume() {
    assert_eq!(volume_text(-0.0), "00");
}

#[test]
fn a_non_finite_volume_drops_the_segment_like_no_volume_at_all() {
    // `f64::INFINITY` can round-trip through a SQLite REAL column; whatever
    // this does, it must not print a filename that claims volume zero.
    assert_eq!(
        download_name(Some("S"), Some(f64::INFINITY), "t", "raw", "cbz"),
        download_name(Some("S"), None, "t", "raw", "cbz"),
    );
    assert_eq!(
        download_name(Some("S"), Some(f64::NEG_INFINITY), "t", "raw", "cbz"),
        download_name(Some("S"), None, "t", "raw", "cbz"),
    );
    assert_eq!(
        download_name(Some("S"), Some(f64::NAN), "t", "raw", "cbz"),
        download_name(Some("S"), None, "t", "raw", "cbz"),
    );
}

#[test]
fn a_stem_that_sanitises_to_pure_punctuation_is_not_usable() {
    // `/` sanitises to `-`, which is non-empty, but the stem must still fall
    // through to the title beside it.
    assert_eq!(
        download_name(Some("/"), Some(1.0), "Real Title", "raw", "cbz"),
        "Real Title - v01 (raw).cbz"
    );
}

#[test]
fn both_series_and_title_pure_separators_falls_back_to_the_constant() {
    assert_eq!(
        download_name(Some("---"), Some(1.0), ". - .", "raw", "cbz"),
        "download - v01 (raw).cbz"
    );
}

#[test]
fn a_stem_that_begins_with_a_dash_after_sanitising_is_stripped() {
    // Has a usable character (`R`), so it passes the alphanumeric filter —
    // but the dash is still first, and a leading `-` is read as a flag by
    // ordinary shell tools.
    assert_eq!(
        download_name(Some("- Real Title"), Some(1.0), "t", "raw", "cbz"),
        "Real Title - v01 (raw).cbz"
    );
}

#[test]
fn a_stem_that_opens_with_a_bracket_keeps_it() {
    for (series, stem) in [
        ("[Oshi no Ko]", "[Oshi no Ko]"),
        ("(C99) Title", "(C99) Title"),
        ("【推しの子】", "【推しの子】"),
        ("'Tis", "'Tis"),
        ("- [Group] Title", "[Group] Title"),
    ] {
        assert_eq!(
            download_name(Some(series), Some(1.0), "t", "raw", "cbz"),
            format!("{stem} - v01 (raw).cbz"),
        );
    }
    // The title takes the same road when there is no series.
    assert_eq!(
        download_name(None, None, "[Oshi no Ko]", "raw", "cbz"),
        "[Oshi no Ko] (raw).cbz"
    );
}

#[test]
fn a_dash_comes_off_whatever_separator_it_is_mixed_with() {
    // Each of these fails a different half of the strip: U+3000 is whitespace
    // only to `is_whitespace`, and the dot sits behind a dash, where `safe`'s
    // own leading-dot strip cannot see it.
    for (series, stem) in [
        ("-\u{3000}Title", "Title"),
        ("-.hidden", "hidden"),
        ("- . -[x]", "[x]"),
    ] {
        assert_eq!(
            download_name(Some(series), Some(1.0), "t", "raw", "cbz"),
            format!("{stem} - v01 (raw).cbz"),
        );
    }
}

#[test]
fn a_very_large_volume_does_not_collapse_to_the_same_wrong_number() {
    // `1e300` and `f64::MAX` must come out different.
    assert_ne!(volume_text(1e300), volume_text(f64::MAX));
    // Below 2^52 every f64 can still hold a fraction; at and above it every
    // representable value is already a whole number, so the exact value
    // (not a saturated one) should come through untouched.
    assert_eq!(volume_text(1e16), "10000000000000000");
    assert_eq!(
        volume_text(4_503_599_627_370_496.0), // 2^52 exactly
        "4503599627370496"
    );
}

#[test]
fn no_download_name_output_can_start_with_dash_dot_or_space() {
    let cases: &[(Option<&str>, &str)] = &[
        (Some("/"), "Real Title"),
        (Some("---"), ". - ."),
        (Some("- - -"), "t"),
        (Some(". . ."), "  --  "),
        (None, "-.- x"),
    ];
    for (series, title) in cases {
        let name = download_name(*series, Some(1.0), title, "raw", "cbz");
        assert!(
            !name.starts_with(['-', '.', ' ', '\t']),
            "got {name:?} from series {series:?} title {title:?}"
        );
    }
}

// --- The edition download: both body shapes, streamed. ---

/// Read a whole response body, however large the test made it.
async fn all_of(response: axum::http::Response<axum::body::Body>) -> Vec<u8> {
    axum::body::to_bytes(response.into_body(), 64 << 20)
        .await
        .expect("the body")
        .to_vec()
}

/// Read a response body to its end **or** to the point it errors, whichever
/// comes first — `(bytes collected, whether it ended in an error)`.
///
/// `all_of`'s `to_bytes` cannot be used for this: it aggregates through
/// `http-body-util`'s `collect`, which returns the stream's `Err` as its own
/// `Err`, so `.expect("the body")` panics on a mid-stream failure.
/// `Content-Length` is sent before the first byte (spec §5), so a producer that
/// discovers a problem after headers have gone out has only one way left to say
/// so: end the stream short with an error rather than the promised length. This
/// is that stream, drained by hand with `futures_core::Stream` — already a
/// direct dependency for `download::ChannelStream` — rather than pulling in
/// `http-body-util` or `futures-util` as new ones just to call `.collect()`.
async fn drain(response: axum::http::Response<axum::body::Body>) -> (Vec<u8>, bool) {
    use futures_core::Stream as _;
    let mut stream = std::pin::pin!(response.into_body().into_data_stream());
    let mut collected = Vec::new();
    let mut errored = false;
    loop {
        match std::future::poll_fn(|cx| stream.as_mut().poll_next(cx)).await {
            Some(Ok(bytes)) => collected.extend_from_slice(&bytes),
            Some(Err(_)) => {
                errored = true;
                break;
            }
            None => break,
        }
    }
    (collected, errored)
}

#[tokio::test]
async fn a_two_member_edition_downloads_as_one_readable_cbz() {
    let tmp = crate::test_support::Fixture::new("download-two-members");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/download").await;
    assert_eq!(response.status(), 200);

    let length: u64 = response
        .headers()
        .get(axum::http::header::CONTENT_LENGTH)
        .expect("an exact length before the first byte")
        .to_str()
        .unwrap()
        .parse()
        .unwrap();
    assert_eq!(
        response
            .headers()
            .get(axum::http::header::ACCEPT_RANGES)
            .unwrap(),
        "bytes"
    );
    assert_eq!(
        response
            .headers()
            .get(axum::http::header::CONTENT_TYPE)
            .unwrap(),
        "application/vnd.comicbook+zip"
    );

    let bytes = all_of(response).await;
    assert_eq!(bytes.len() as u64, length, "Content-Length was a lie");

    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes)).expect("parses as a zip");
    // The fixture is two members of two pages each, plus the generated
    // metadata document.
    let names: Vec<String> = (0..archive.len())
        .map(|i| archive.by_index(i).unwrap().name().unwrap().into_owned())
        .collect();
    assert_eq!(
        names,
        vec![
            "ComicInfo.xml",
            "0001.jpg",
            "0002.jpg",
            "0003.jpg",
            "0004.jpg"
        ],
        "zero-padded and sequential across the whole edition, in reading order"
    );
    // Each fixture entry's bytes are its own original name, so this asserts
    // the *order* as well as the content.
    let mut first = Vec::new();
    std::io::Read::read_to_end(&mut archive.by_name("0001.jpg").unwrap(), &mut first).unwrap();
    assert_eq!(first, b"a1.jpg");
    let mut third = Vec::new();
    std::io::Read::read_to_end(&mut archive.by_name("0003.jpg").unwrap(), &mut third).unwrap();
    assert_eq!(third, b"b1.jpg", "member two's first page is page three");
}

#[tokio::test]
async fn a_single_member_edition_is_served_byte_for_byte() {
    let (work, fixture) = crate::test_support::work_with_real_pages();
    let on_disk = std::fs::read(fixture.path().join("a1.cbz")).unwrap();
    let state = std::sync::Arc::new(crate::ServeState {
        library: crate::test_support::library(),
        works: crate::Works::fixed(vec![work]),
        source: std::sync::Arc::new(crate::LocalLibrary),
        cache_dir: fixture.path().join("covers"),
        dictionaries: None,
        log: None,
        auth: crate::session::AuthConfig::default(),
        scans: Default::default(),
        jobs_ended: Default::default(),
        library_job: Default::default(),
        fingerprints: Default::default(),
        matches: Default::default(),
        dirs: Vec::new(),
        custom_covers_dir: None,
    });
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/w/a/download").await;
    assert_eq!(response.status(), 200);
    let bytes = all_of(response).await;

    assert_eq!(bytes, on_disk, "passthrough must not rebuild");
    // And must not acquire metadata it did not have. This assertion is what
    // stops someone "improving" passthrough into a rebuild.
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes)).unwrap();
    assert!(archive.by_name("ComicInfo.xml").is_err());
}

#[tokio::test]
async fn a_range_of_a_generated_download_is_that_slice_of_the_whole() {
    let tmp = crate::test_support::Fixture::new("download-range");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let whole = all_of(crate::test_support::get(&router, "/api/works/t/raw/download").await).await;

    use tower::ServiceExt as _;
    let response = router
        .clone()
        .oneshot(
            axum::http::Request::get("/api/works/t/raw/download")
                .header(axum::http::header::RANGE, "bytes=10-49")
                .body(axum::body::Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), 206);
    assert_eq!(
        response
            .headers()
            .get(axum::http::header::CONTENT_RANGE)
            .unwrap(),
        &format!("bytes 10-49/{}", whole.len())
    );
    let part = all_of(response).await;
    assert_eq!(
        part,
        whole[10..50],
        "the range is not that slice of the file"
    );
}

#[tokio::test]
async fn an_unsatisfiable_range_is_refused_with_the_real_length() {
    let tmp = crate::test_support::Fixture::new("download-bad-range");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    use tower::ServiceExt as _;
    let response = router
        .oneshot(
            axum::http::Request::get("/api/works/t/raw/download")
                .header(axum::http::header::RANGE, "bytes=99999999-")
                .body(axum::body::Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), 416);
    let stated = response
        .headers()
        .get(axum::http::header::CONTENT_RANGE)
        .expect("416 must say how long the thing actually is")
        .to_str()
        .unwrap()
        .to_string();
    assert!(stated.starts_with("bytes */"), "got {stated}");
}

#[tokio::test]
async fn the_filename_comes_from_the_library_rows_when_it_has_them() {
    let (router, _state, fixture) = crate::test_support::router_over_a_scanned_work_in_a_series();

    // `router_over_a_scanned_work` deliberately leaves the fixture directory
    // empty — it exists to prove a *correction* mints no file, and every
    // route that reaches it (`patch_alignments`) never opens a member. This
    // route does: `prepare` has to stat and read the archives its sidecar
    // names, so unlike every other consumer of this fixture, a download test
    // over it needs real bytes at the paths the sidecar declares.
    for (dir, names) in [("raw", ["c1.cbz", "c2.cbz"]), ("en", ["d1.cbz", "d2.cbz"])] {
        let sub = fixture.path().join(dir);
        std::fs::create_dir_all(&sub).unwrap();
        for name in names {
            let mut zip = zip::ZipWriter::new(std::fs::File::create(sub.join(name)).unwrap());
            for page in ["p1.jpg", "p2.jpg"] {
                zip.start_file(page, zip::write::SimpleFileOptions::default())
                    .unwrap();
                std::io::Write::write_all(&mut zip, page.as_bytes()).unwrap();
            }
            zip.finish().unwrap();
        }
    }

    // The fixture's slug and edition key come from the helper; find them the
    // way a client would, through the browse route.
    let listed = crate::test_support::body_string(
        crate::test_support::get(&router, "/api/library/series/1").await,
    )
    .await;
    let value: serde_json::Value = serde_json::from_str(&listed).unwrap();
    let slug = value["works"][0]["slug"].as_str().unwrap().to_string();
    let key = value["works"][0]["editions"][0]["key"]
        .as_str()
        .unwrap()
        .to_string();

    let response =
        crate::test_support::get(&router, &format!("/api/works/{slug}/{key}/download")).await;
    assert_eq!(response.status(), 200);
    let disposition = response
        .headers()
        .get(axum::http::header::CONTENT_DISPOSITION)
        .expect("a download names itself")
        .to_str()
        .unwrap()
        .to_string();
    assert!(disposition.contains("Scanned - v01"), "got {disposition}");
    assert!(disposition.contains(".cbz"), "got {disposition}");
}

#[tokio::test]
async fn an_edition_that_does_not_exist_is_a_404_before_any_bytes() {
    let tmp = crate::test_support::Fixture::new("download-no-edition");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/nonesuch/download").await;
    assert_eq!(response.status(), 404);
    // A failure a stream cannot report must happen before the stream starts —
    // spec §5.
    assert!(
        response
            .headers()
            .get(axum::http::header::CONTENT_LENGTH)
            .is_some()
    );
}

/// A withheld `can_download` refuses the download and leaves the shelf alone.
///
/// 403 rather than 404 deliberately — the caller may *see* this edition and
/// may not have a copy of it, which a 404 would misdescribe. The root grant
/// above it is the one that answers 404, because an edition outside your grant
/// does not admit it exists.
#[tokio::test]
async fn a_withheld_download_capability_refuses_with_403() {
    let tmp = crate::test_support::Fixture::new("download-withheld");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    {
        let conn = state.library.conn();
        // Demoted first — see `withhold` below for why an admin cannot have a
        // capability withheld (O86).
        conn.execute("UPDATE user SET role = 'user' WHERE id = 1", [])
            .expect("a capability is withheld from a user, never from an admin");
        conn.execute("UPDATE user SET can_download = 0", [])
            .expect("withholds the capability");
    }
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/download").await;
    assert_eq!(
        response.status(),
        403,
        "a withheld can_download must refuse, not serve"
    );
}

// --- The member download: one file, its own name, its own bytes. ---

#[tokio::test]
async fn a_member_downloads_as_the_file_on_disk() {
    let tmp = crate::test_support::Fixture::new("download-member");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let root = tmp.path();
    let second = std::fs::read(root.join("c2.cbz")).unwrap();
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    // Ordinal 1 is the second member — the document's order, counting from 0.
    let response = crate::test_support::get(&router, "/api/works/t/raw/members/1/download").await;
    assert_eq!(response.status(), 200);
    assert_eq!(
        response
            .headers()
            .get(axum::http::header::CONTENT_TYPE)
            .unwrap(),
        "application/vnd.comicbook+zip"
    );
    let disposition = response
        .headers()
        .get(axum::http::header::CONTENT_DISPOSITION)
        .unwrap()
        .to_str()
        .unwrap()
        .to_string();
    assert!(
        disposition.contains("c2.cbz"),
        "a member keeps its own name: {disposition}"
    );
    assert_eq!(all_of(response).await, second);
}

#[tokio::test]
async fn a_member_ordinal_past_the_end_is_a_404() {
    let tmp = crate::test_support::Fixture::new("download-member-past");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/members/9/download").await;
    assert_eq!(response.status(), 404);
    let body = crate::test_support::body_string(response).await;
    assert!(body.contains("2 members"), "say how many there are: {body}");
}

#[tokio::test]
async fn a_member_range_is_that_slice_of_the_file() {
    let tmp = crate::test_support::Fixture::new("download-member-range");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let root = tmp.path();
    let first = std::fs::read(root.join("c1.cbz")).unwrap();
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    use tower::ServiceExt as _;
    let response = router
        .oneshot(
            axum::http::Request::get("/api/works/t/raw/members/0/download")
                .header(axum::http::header::RANGE, "bytes=5-14")
                .body(axum::body::Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), 206);
    // The member's own length, not the two-member edition's combined length —
    // `prepare_member` stats `path` itself rather than reusing whatever
    // `prepare` computed for the whole edition.
    assert_eq!(
        response
            .headers()
            .get(axum::http::header::CONTENT_RANGE)
            .unwrap(),
        &format!("bytes 5-14/{}", first.len())
    );
    assert_eq!(all_of(response).await, first[5..15]);
}

/// A member that is a directory of loose pages, not an archive, is refused
/// with its actionable message rather than streamed as though it were a file.
///
/// `prepare_member`'s `path.is_dir()` check exists for exactly the shape
/// `taiyaku_read` supports beside a zip: an edition scanned from a directory of
/// image files rather than packed into one.
#[tokio::test]
async fn a_directory_member_is_refused_not_streamed() {
    let root = crate::test_support::Fixture::new("download-member-directory");
    std::fs::create_dir_all(root.join("pages")).unwrap();
    std::fs::write(root.join("pages").join("0001.jpg"), b"page one").unwrap();

    let json = r#"{
          "taiyaku": 1,
          "work": { "title": "T", "reading": "rtl" },
          "editions": {
            "raw": { "label": "Raw", "members": [
              { "path": "pages", "sha256": "x", "pages": 1 }
            ], "spreads": [] }
          },
          "hub": "raw",
          "alignments": []
        }"#;
    let path = root.join("taiyaku.json");
    std::fs::write(&path, json).unwrap();
    let work = crate::Work::new(
        "t".into(),
        path,
        taiyaku_core::Sidecar::from_json(json).unwrap(),
    );

    let state = std::sync::Arc::new(crate::ServeState {
        library: crate::test_support::library(),
        works: crate::Works::fixed(vec![work]),
        source: std::sync::Arc::new(crate::LocalLibrary),
        cache_dir: root.join("covers"),
        dictionaries: None,
        log: None,
        auth: crate::session::AuthConfig::default(),
        scans: Default::default(),
        jobs_ended: Default::default(),
        library_job: Default::default(),
        fingerprints: Default::default(),
        matches: Default::default(),
        dirs: Vec::new(),
        custom_covers_dir: None,
    });
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/members/0/download").await;
    assert_eq!(response.status(), 404);
    let body = crate::test_support::body_string(response).await;
    assert!(
        body.contains("is a directory of pages"),
        "must refuse with an actionable message, not stream it: {body}"
    );
}

/// [`a_withheld_download_capability_refuses_with_403`]'s edition-route proof,
/// on the member route: `download::member` calls `refuse_if_cannot_download`
/// separately from `download::edition`, and this pins that second call site.
#[tokio::test]
async fn a_withheld_download_capability_refuses_a_member_download_too() {
    let tmp = crate::test_support::Fixture::new("download-member-withheld");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    withhold(&state, "can_download");
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/members/0/download").await;
    assert_eq!(
        response.status(),
        403,
        "a withheld can_download must refuse a member download too, not serve"
    );
}

// --- `can_download` and `can_stream`, and the line between them. ---

/// Turn one capability off on the fixture account.
///
/// Driven over `test_support::state`, not `router_over_a_library`: that
/// fixture's own doc comment says its member has no bytes on disk ("nothing
/// here for a real file to buy"), which is fine for the routes it was built
/// for but means `/download` 404s before any guard runs — not the 200 the
/// second test below needs to prove `can_stream` really leaves it alone.
/// `state`'s fixture work `t`/`raw` (`test_support::work`) writes real `.cbz`
/// members to disk, which is what a passthrough download needs to succeed.
/// **The account is demoted first — O86.** `Principal::from_account` reads
/// `can_download` and `can_stream` as unconditionally true for an
/// administrator, on the same rule that drops an admin's root grant, so
/// withholding a capability from the seeded admin withholds nothing and the
/// test would pass against a guard that had been deleted.
fn withhold(state: &crate::ServeState, column: &str) {
    let conn = state.library.conn();
    conn.execute("UPDATE user SET role = 'user' WHERE id = 1", [])
        .expect("a capability is withheld from a user, never from an admin");
    conn.execute(&format!("UPDATE user SET {column} = 0"), [])
        .expect("withholds the capability");
}

#[tokio::test]
async fn without_can_download_the_download_is_403_and_the_shelf_still_works() {
    let tmp = crate::test_support::Fixture::new("download-no-can-download");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    withhold(&state, "can_download");
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    // 403, not 404: the caller may see this edition and may not have it. A 404
    // here would be a lie that also breaks the UI's ability to explain itself.
    for path in [
        "/api/works/t/raw/download",
        "/api/works/t/raw/members/0/download",
    ] {
        let response = crate::test_support::get(&router, path).await;
        assert_eq!(response.status(), 403, "{path}");
    }

    // Everything a download-only refusal must not take away.
    for path in ["/api/library/series", "/api/works/t/raw/pages/0/thumb"] {
        let response = crate::test_support::get(&router, path).await;
        assert_ne!(response.status(), 403, "{path} is how the shelf renders");
    }
}

#[tokio::test]
async fn without_can_stream_the_pages_are_403_and_the_download_still_works() {
    let tmp = crate::test_support::Fixture::new("download-no-can-stream");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    withhold(&state, "can_stream");
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    for path in ["/api/works/t/raw/pages/0", "/opds/v1.2/works/t/raw/pages/0"] {
        let response = crate::test_support::get(&router, path).await;
        assert_eq!(response.status(), 403, "{path}");
    }

    // The coherent half of the policy: take the volume away, not the shelf.
    let response = crate::test_support::get(&router, "/api/works/t/raw/pages/0/thumb").await;
    assert_ne!(
        response.status(),
        403,
        "a thumbnail is how the shelf renders"
    );
    let response = crate::test_support::get(&router, "/api/works/t/raw/download").await;
    assert_eq!(
        response.status(),
        200,
        "can_stream must not gate a download"
    );
    // Drained rather than dropped: the body streams off a detached thread
    // (`download::edition`'s `produce`), and dropping the response here would
    // race that thread against the fixture's `Drop` at the end of the test,
    // which deletes the `.cbz` files out from under it.
    all_of(response).await;
}

/// A member that lost pages between `prepare` reading its central directory and
/// the stream reading it back — replaced by a byte-identical archive with fewer
/// pages, say — must make `generated` fail mid-stream, not finish with `Ok(())`
/// and a trailer whose central-directory offset points into the payload region
/// instead of past it.
///
/// Exercises `generated` directly rather than through the route: the plan is
/// built from a real two-page archive the way `prepare` would build it, then
/// the archive on disk is replaced with a byte-identical one-page archive
/// before the walk runs, so the second page is missing with nothing else
/// about the file lying.
#[test]
fn generated_detects_a_member_that_lost_pages_before_the_trailer() {
    let scratch = crate::test_support::Fixture::new("download-lost-page");
    let path = scratch.join("lost-page.cbz");
    {
        let mut zip = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
        for (name, bytes) in [
            ("0001.jpg", &b"page one"[..]),
            ("0002.jpg", &b"page two"[..]),
        ] {
            zip.start_file(name, zip::write::SimpleFileOptions::default())
                .unwrap();
            std::io::Write::write_all(&mut zip, bytes).unwrap();
        }
        zip.finish().unwrap();
    }
    let described = taiyaku_read::member_page_entries(&path).unwrap();
    assert_eq!(described.len(), 2, "fixture must plan two pages");

    let comic_info = b"<ComicInfo/>".to_vec();
    let mut planned = vec![crate::cbz::PlannedEntry {
        name: "ComicInfo.xml".to_string(),
        size: comic_info.len() as u64,
        crc32: crc32fast::hash(&comic_info),
    }];
    for (index, entry) in described.iter().enumerate() {
        planned.push(crate::cbz::PlannedEntry {
            name: format!("{:04}.jpg", index + 1),
            size: entry.size,
            crc32: entry.crc32,
        });
    }
    let plan = crate::cbz::Plan::of(planned);

    // Replaced with a byte-identical archive missing the second page — the
    // plan above still names both.
    {
        let mut zip = zip::ZipWriter::new(std::fs::File::create(&path).unwrap());
        zip.start_file("0001.jpg", zip::write::SimpleFileOptions::default())
            .unwrap();
        std::io::Write::write_all(&mut zip, b"page one").unwrap();
        zip.finish().unwrap();
    }

    let rt = tokio::runtime::Runtime::new().expect("a runtime");
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    let result = super::generated(
        &plan,
        &[(path.clone(), None)],
        &comic_info,
        0,
        plan.len(),
        &tx,
        rt.handle(),
    );
    drop(tx);
    let _ = std::fs::remove_file(&path);

    assert!(
        result.is_err(),
        "a member that lost pages between planning and streaming must fail \
         mid-stream, not finish Ok(()) with a trailer whose offsets lie"
    );

    let mut sent = 0u64;
    while let Ok(Ok(bytes)) = rx.try_recv() {
        sent += bytes.len() as u64;
    }
    assert!(
        sent < plan.len(),
        "must not have produced the full promised length: sent {sent}, \
         promised {}",
        plan.len()
    );
}

/// Build a `.cbz` whose central-directory declared uncompressed-size field
/// for its first entry is `declared`, a lie — patched after writing, the
/// technique `taiyaku_read::pages::tests::lying_size_cbz` uses (duplicated
/// here rather than exposed across the crate boundary: that helper is private
/// to its own test module). `member_page_entries` — what `prepare` plans a
/// download around — reads this declared field and believes it;
/// `for_each_member_page` reads the real bytes back, and fails once they run
/// past the declared field.
fn lying_size_cbz(path: &std::path::Path, entries: &[(&str, &[u8])], declared: u32) {
    {
        let mut zip = zip::ZipWriter::new(std::fs::File::create(path).unwrap());
        for (name, bytes) in entries {
            zip.start_file(*name, zip::write::SimpleFileOptions::default())
                .unwrap();
            std::io::Write::write_all(&mut zip, bytes).unwrap();
        }
        zip.finish().unwrap();
    }
    let mut raw = std::fs::read(path).unwrap();
    let central_directory = raw
        .windows(4)
        .position(|w| w == [0x50, 0x4B, 0x01, 0x02])
        .expect("a central directory file header");
    let size_field = central_directory + 24;
    raw[size_field..size_field + 4].copy_from_slice(&declared.to_le_bytes());
    std::fs::write(path, &raw).unwrap();
}

/// A two-member edition whose first member's one page declares `declared`
/// bytes, downloaded through the route: what `Content-Length` promised, the
/// body, and whether the stream ended in an error.
async fn download_lying_edition(
    root: &crate::test_support::Fixture,
    declared: u32,
) -> (u64, Vec<u8>, bool) {
    lying_size_cbz(&root.join("c1.cbz"), &[("p1.jpg", b"page one")], declared);
    // A second, honest member — so the edition has two members and takes the
    // generated path, which is the only path that ever consults the plan.
    {
        let mut zip = zip::ZipWriter::new(std::fs::File::create(root.join("c2.cbz")).unwrap());
        zip.start_file("p2.jpg", zip::write::SimpleFileOptions::default())
            .unwrap();
        std::io::Write::write_all(&mut zip, b"page two").unwrap();
        zip.finish().unwrap();
    }

    let json = r#"{
          "taiyaku": 1,
          "work": { "title": "T", "reading": "rtl" },
          "editions": {
            "raw": { "label": "Raw", "members": [
              { "path": "c1.cbz", "sha256": "x", "pages": 1 },
              { "path": "c2.cbz", "sha256": "y", "pages": 1 }
            ], "spreads": [] }
          },
          "hub": "raw",
          "alignments": []
        }"#;
    let path = root.join("taiyaku.json");
    std::fs::write(&path, json).unwrap();
    let work = crate::Work::new(
        "t".into(),
        path,
        taiyaku_core::Sidecar::from_json(json).unwrap(),
    );
    let state = std::sync::Arc::new(crate::ServeState {
        library: crate::test_support::library(),
        works: crate::Works::fixed(vec![work]),
        source: std::sync::Arc::new(crate::LocalLibrary),
        cache_dir: root.join("covers"),
        dictionaries: None,
        log: None,
        auth: crate::session::AuthConfig::default(),
        scans: Default::default(),
        jobs_ended: Default::default(),
        library_job: Default::default(),
        fingerprints: Default::default(),
        matches: Default::default(),
        dirs: Vec::new(),
        custom_covers_dir: None,
    });
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/download").await;
    assert_eq!(
        response.status(),
        200,
        "the refusal happens mid-stream, after Content-Length is already sent"
    );
    let promised: u64 = response
        .headers()
        .get(axum::http::header::CONTENT_LENGTH)
        .unwrap()
        .to_str()
        .unwrap()
        .parse()
        .unwrap();
    let (bytes, errored) = drain(response).await;
    (promised, bytes, errored)
}

/// The plan-vs-stream guard at the heart of `generated` —
/// `planned.size != entry.size || planned.crc32 != entry.crc32`. The
/// **producer** half of the asymmetry it relies on is pinned in `taiyaku-read`
/// (`for_each_member_page_reports_the_real_size_while_member_page_entries_keeps_the_declared_lie`);
/// this is the **consumer** half, proven at the route with the same
/// technique that helper uses: an archive whose central directory declares
/// one size while its real, readable bytes are a different, smaller one.
#[tokio::test]
async fn a_size_lying_archive_aborts_the_download_instead_of_streaming_a_lie() {
    let root = crate::test_support::Fixture::new("download-lying-size");
    let (promised, bytes, errored) = download_lying_edition(&root, 0x7FFF_FFF0).await;

    // Both members hold exactly one page each, so the page *count* the plan
    // named and the count the stream produced agree — the page-count guard,
    // after the page loop in `generated`, has nothing to catch here. Only the
    // size/crc32 guard this test is about can. That is also why the assertion
    // has to be `errored` alone, not merely "shorter than promised":
    // `Content-Length` is already wrong the moment the lying declared size is
    // planned around, so a body shorter than that promise is true whether or
    // not the guard runs — with the guard disabled, `generated` still finishes
    // `Ok(())`, having streamed every real page in full alongside a local
    // header that states a size those bytes do not have. `errored` is the one
    // signal that only the guard produces.
    assert!(
        errored,
        "a size-lying archive must abort the stream with an error rather \
         than silently finish; got {} of {promised} promised bytes with no \
         error",
        bytes.len()
    );
}

/// The other direction of the lie: a page holding more than its entry
/// declares has to abort the stream, not end it on a page cut to the declared
/// length, whether `for_each_member_page`'s read error or `generated`'s size
/// check is what stops it.
#[tokio::test]
async fn an_understated_size_aborts_the_download_instead_of_streaming_a_short_page() {
    let root = crate::test_support::Fixture::new("download-understated-size");
    let (promised, bytes, errored) = download_lying_edition(&root, 1).await;
    assert!(
        errored,
        "a page holding more than it declares must abort the stream with an \
         error; got {} of {promised} promised bytes with no error",
        bytes.len()
    );
}

/// Drives the route's own range walk — `generated`'s loop over `plan`,
/// `members` and `send` — through the route itself, so a bug in the walk can
/// make this fail.
///
/// This one locates every local file header in a whole download — a
/// `PK\x03\x04` search rather than a hard-coded offset list — and requests
/// small windows straddling each one.
#[tokio::test]
async fn a_route_download_matches_the_whole_at_every_local_header_boundary() {
    let tmp = crate::test_support::Fixture::new("download-boundary-walk");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let whole = all_of(crate::test_support::get(&router, "/api/works/t/raw/download").await).await;
    let total = whole.len();

    let headers_at: Vec<usize> = whole
        .windows(4)
        .enumerate()
        .filter(|(_, w)| *w == [0x50, 0x4B, 0x03, 0x04])
        .map(|(i, _)| i)
        .collect();
    assert_eq!(
        headers_at.len(),
        5,
        "ComicInfo.xml plus four pages should give five local headers; found {:?}",
        headers_at
    );

    use tower::ServiceExt as _;
    let mut wrong: Vec<(u64, u64)> = Vec::new();
    for &b in &headers_at {
        for delta in [-1i64, 0, 1, 4, 5] {
            let from = (b as i64 + delta).max(0) as u64;
            let upto = (from + 20).min(total as u64);
            if from >= upto {
                continue;
            }
            let response = router
                .clone()
                .oneshot(
                    axum::http::Request::get("/api/works/t/raw/download")
                        .header(
                            axum::http::header::RANGE,
                            format!("bytes={from}-{}", upto - 1),
                        )
                        .body(axum::body::Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            let part = all_of(response).await;
            if part.as_slice() != &whole[from as usize..upto as usize] {
                wrong.push((from, upto));
            }
        }
    }
    assert!(wrong.is_empty(), "wrong windows: {wrong:?}");
}

/// Spec §10's own prescription — "fetch an edition whole; fetch it in N
/// randomly-chosen ranges; assert the concatenation is byte-identical" —
/// driven at the route for the same reason the boundary test above is:
/// `generated`'s walk is the thing this needs to prove.
#[tokio::test]
async fn n_random_ranges_of_a_route_download_reassemble_into_the_whole() {
    let tmp = crate::test_support::Fixture::new("download-random-ranges");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let whole = all_of(crate::test_support::get(&router, "/api/works/t/raw/download").await).await;
    let total = whole.len() as u64;

    use tower::ServiceExt as _;
    let mut seed = 0x2545_F491_4F6C_DD1Du64;
    for _ in 0..24 {
        seed = seed
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        let a = seed % (total + 1);
        seed = seed
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        let b = seed % (total + 1);
        let (from, upto) = if a <= b { (a, b) } else { (b, a) };
        if from == upto {
            continue;
        }

        let response = router
            .clone()
            .oneshot(
                axum::http::Request::get("/api/works/t/raw/download")
                    .header(
                        axum::http::header::RANGE,
                        format!("bytes={from}-{}", upto - 1),
                    )
                    .body(axum::body::Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let part = all_of(response).await;
        assert_eq!(
            part,
            whole[from as usize..upto as usize],
            "range [{from}, {upto}) is not that slice of the whole download"
        );
    }
}

/// A single-member edition whose one member is a directory of loose pages
/// (`raw-mono` in the real corpus) must take the generated path, not
/// passthrough: passthrough would report a directory's block count as
/// `Content-Length` and then fail to read it as a file at all. The corpus
/// helper that exercises the passthrough path (`a_corpus_edition_of_one_file`)
/// filters on `path.is_file()` itself, so it can never reach this case.
#[tokio::test]
async fn a_single_member_directory_edition_is_generated_not_passed_through() {
    let root = crate::test_support::Fixture::new("download-single-dir-edition");
    std::fs::create_dir_all(root.join("pages")).unwrap();
    std::fs::write(root.join("pages").join("0001.jpg"), b"page one").unwrap();

    let json = r#"{
          "taiyaku": 1,
          "work": { "title": "T", "reading": "rtl" },
          "editions": {
            "raw": { "label": "Raw", "members": [
              { "path": "pages", "sha256": "x", "pages": 1 }
            ], "spreads": [] }
          },
          "hub": "raw",
          "alignments": []
        }"#;
    let path = root.join("taiyaku.json");
    std::fs::write(&path, json).unwrap();
    let work = crate::Work::new(
        "t".into(),
        path,
        taiyaku_core::Sidecar::from_json(json).unwrap(),
    );
    let state = std::sync::Arc::new(crate::ServeState {
        library: crate::test_support::library(),
        works: crate::Works::fixed(vec![work]),
        source: std::sync::Arc::new(crate::LocalLibrary),
        cache_dir: root.join("covers"),
        dictionaries: None,
        log: None,
        auth: crate::session::AuthConfig::default(),
        scans: Default::default(),
        jobs_ended: Default::default(),
        library_job: Default::default(),
        fingerprints: Default::default(),
        matches: Default::default(),
        dirs: Vec::new(),
        custom_covers_dir: None,
    });
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/download").await;
    assert_eq!(
        response.status(),
        200,
        "a single-member directory edition must still download"
    );
    let bytes = all_of(response).await;
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes)).expect(
        "must parse as a well-formed zip; the passthrough path would have \
         streamed a directory's raw bytes instead of a cbz",
    );
    assert!(
        archive.by_name("ComicInfo.xml").is_ok(),
        "only the generated path writes a metadata document; a directory \
         member must never take the passthrough path meant for one file"
    );
}

/// The `bytes=-N` suffix branch of `download::requested_range`. A zip reader
/// fetching a suffix range to locate the end-of-central-directory record is
/// exactly the client this exists for.
#[test]
fn a_suffix_range_answers_with_the_last_n_bytes() {
    let mut headers = axum::http::HeaderMap::new();
    headers.insert(
        axum::http::header::RANGE,
        "bytes=-500".parse().expect("a header value"),
    );
    assert_eq!(
        super::requested_range(&headers, 2000).unwrap(),
        (1500, 2000, true)
    );
}

// --- The validator: the tag a download carries, and `If-Range`. ---

/// `uri`, asked for with `headers`.
async fn asked(
    router: &axum::Router,
    uri: &str,
    headers: &[(axum::http::HeaderName, &str)],
) -> axum::http::Response<axum::body::Body> {
    use tower::ServiceExt as _;
    let mut request = axum::http::Request::get(uri);
    for (name, value) in headers {
        request = request.header(name, *value);
    }
    router
        .clone()
        .oneshot(request.body(axum::body::Body::empty()).unwrap())
        .await
        .unwrap()
}

/// A response's `ETag`.
fn tag_of(response: &axum::http::Response<axum::body::Body>) -> String {
    response
        .headers()
        .get(axum::http::header::ETAG)
        .expect("a download names its bytes")
        .to_str()
        .unwrap()
        .to_string()
}

/// One byte of `file` changed, somewhere past its signature.
fn flip_a_byte(file: &std::path::Path) {
    let mut bytes = std::fs::read(file).unwrap();
    let middle = bytes.len() / 2;
    bytes[middle] ^= 0xff;
    std::fs::write(file, bytes).unwrap();
}

/// The fixture's second archive again, each page other bytes of its length.
fn rewrite_its_pages(file: &std::path::Path) {
    use std::io::Write as _;
    let mut zip = zip::ZipWriter::new(std::fs::File::create(file).unwrap());
    for (entry, bytes) in [("b1.jpg", b"B1.JPG"), ("b2.jpg", b"B2.JPG")] {
        zip.start_file(entry, zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(bytes).unwrap();
    }
    zip.finish().unwrap();
}

/// A download, the file a test may replace under it, and a way to replace it
/// that keeps the download's length.
type Download = (
    axum::Router,
    &'static str,
    std::path::PathBuf,
    fn(&std::path::Path),
);

/// A generated edition and its first member under one router, and an edition
/// passed through under another: every shape a download takes.
fn each_download() -> (Vec<Download>, [crate::test_support::Fixture; 2]) {
    let tmp = crate::test_support::Fixture::new("download-validator");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let generated =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);
    let (state, fixture) = crate::test_support::state_with_real_pages();
    let passed =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);
    let downloads: Vec<Download> = vec![
        (
            generated.clone(),
            "/api/works/t/raw/download",
            tmp.path().join("c2.cbz"),
            rewrite_its_pages,
        ),
        (
            generated,
            "/api/works/t/raw/members/0/download",
            tmp.path().join("c1.cbz"),
            flip_a_byte,
        ),
        (
            passed,
            "/api/works/w/a/download",
            fixture.path().join("a1.cbz"),
            flip_a_byte,
        ),
    ];
    (downloads, [tmp, fixture])
}

/// `If-Range` is only of use with a strong tag (RFC 9110 §13.1.5), and only
/// if the same bytes are given the same one each time they are asked for.
#[tokio::test]
async fn every_download_carries_a_strong_etag_that_a_second_request_repeats() {
    let (downloads, _fixtures) = each_download();
    for (router, uri, _, _) in &downloads {
        let tag = tag_of(&asked(router, uri, &[]).await);
        assert!(
            tag.len() > 2 && tag.starts_with('"') && tag.ends_with('"'),
            "{uri}: a strong tag is a quoted string, and this is {tag}"
        );
        assert_eq!(tag_of(&asked(router, uri, &[]).await), tag, "{uri}");
        let ranged = asked(router, uri, &[(axum::http::header::RANGE, "bytes=2-5")]).await;
        assert_eq!(ranged.status(), 206, "{uri}");
        assert_eq!(tag_of(&ranged), tag, "{uri}: a part names the whole's tag");
    }
}

/// A resume that names the bytes it holds part of is sent the range it asks
/// for.
#[tokio::test]
async fn a_range_whose_if_range_names_these_bytes_is_answered_with_the_range() {
    let (downloads, _fixtures) = each_download();
    for (router, uri, _, _) in &downloads {
        let first = asked(router, uri, &[]).await;
        let tag = tag_of(&first);
        let whole = all_of(first).await;

        let response = asked(
            router,
            uri,
            &[
                (axum::http::header::RANGE, "bytes=3-9"),
                (axum::http::header::IF_RANGE, tag.as_str()),
            ],
        )
        .await;
        assert_eq!(response.status(), 206, "{uri}");
        assert_eq!(all_of(response).await, whole[3..10], "{uri}");
    }
}

/// A resume that names other bytes is sent the whole file, never a range of
/// this one to join to its part of another. A weak tag and a date name no
/// download, and an `If-Range` that fails takes the `Range` away before the
/// range is judged, so one past the end is not a 416.
#[tokio::test]
async fn a_range_whose_if_range_names_other_bytes_is_answered_with_the_whole() {
    let (downloads, _fixtures) = each_download();
    for (router, uri, _, _) in &downloads {
        let first = asked(router, uri, &[]).await;
        let tag = tag_of(&first);
        let whole = all_of(first).await;

        for (held, range) in [
            ("\"the-tag-of-other-bytes\"".to_string(), "bytes=3-9"),
            (format!("W/{tag}"), "bytes=3-9"),
            ("Sat, 29 Oct 1994 19:43:31 GMT".to_string(), "bytes=3-9"),
            ("\"the-tag-of-other-bytes\"".to_string(), "bytes=99999999-"),
        ] {
            let response = asked(
                router,
                uri,
                &[
                    (axum::http::header::RANGE, range),
                    (axum::http::header::IF_RANGE, held.as_str()),
                ],
            )
            .await;
            assert_eq!(response.status(), 200, "{uri} with If-Range: {held}");
            assert!(
                response
                    .headers()
                    .get(axum::http::header::CONTENT_RANGE)
                    .is_none(),
                "{uri} with If-Range: {held}"
            );
            assert_eq!(tag_of(&response), tag, "{uri} with If-Range: {held}");
            assert_eq!(all_of(response).await, whole, "{uri} with If-Range: {held}");
        }
    }
}

/// The splice the tag is there to stop: a file replaced by one of the same
/// length between a download's start and its resume. The tag changes, so the
/// resume that names the old one is sent the new file whole.
#[tokio::test]
async fn a_file_replaced_under_a_download_changes_its_tag_and_a_resume_starts_over() {
    let (downloads, _fixtures) = each_download();
    for (router, uri, file, replace) in &downloads {
        let first = asked(router, uri, &[]).await;
        let old_tag = tag_of(&first);
        let old = all_of(first).await;

        // A second later, whatever the filesystem's clock keeps of the time
        // between two writes.
        let modified = std::fs::metadata(file).unwrap().modified().unwrap();
        replace(file);
        std::fs::File::options()
            .write(true)
            .open(file)
            .unwrap()
            .set_modified(modified + std::time::Duration::from_secs(1))
            .unwrap();

        let resumed = asked(
            router,
            uri,
            &[
                (axum::http::header::RANGE, "bytes=3-"),
                (axum::http::header::IF_RANGE, old_tag.as_str()),
            ],
        )
        .await;
        assert_eq!(resumed.status(), 200, "{uri}");
        assert_ne!(tag_of(&resumed), old_tag, "{uri}");
        let new = all_of(resumed).await;
        assert_eq!(new.len(), old.len(), "{uri}: the replacement is as long");
        assert_ne!(new, old, "{uri}");
    }
}

/// A client that names the download it holds in `If-None-Match` is told so
/// without the bytes, whatever `Range` it sends beside it (RFC 9110 §13.2.2).
/// One that holds other bytes is sent the whole file.
#[tokio::test]
async fn a_download_a_client_already_holds_is_answered_304_without_a_body() {
    use axum::http::header;
    let (downloads, _fixtures) = each_download();
    for (router, uri, file, replace) in &downloads {
        let first = asked(router, uri, &[]).await;
        let tag = tag_of(&first);
        let freshness = first.headers()[header::CACHE_CONTROL].clone();
        let whole = all_of(first).await;

        for range in [None, Some("bytes=3-9"), Some("bytes=99999999-")] {
            let mut sent = vec![(header::IF_NONE_MATCH, tag.as_str())];
            sent.extend(range.map(|range| (header::RANGE, range)));
            let held = asked(router, uri, &sent).await;
            assert_eq!(held.status(), 304, "{uri} with {range:?}");
            assert_eq!(tag_of(&held), tag, "{uri} with {range:?}");
            assert_eq!(
                held.headers()[header::CACHE_CONTROL],
                freshness,
                "{uri} with {range:?}"
            );
            assert!(all_of(held).await.is_empty(), "{uri} with {range:?}");
        }

        let other = asked(router, uri, &[(header::IF_NONE_MATCH, "\"other\"")]).await;
        assert_eq!(other.status(), 200, "{uri}");
        assert_eq!(all_of(other).await, whole, "{uri}");

        let modified = std::fs::metadata(file).unwrap().modified().unwrap();
        replace(file);
        std::fs::File::options()
            .write(true)
            .open(file)
            .unwrap()
            .set_modified(modified + std::time::Duration::from_secs(1))
            .unwrap();
        let replaced = asked(router, uri, &[(header::IF_NONE_MATCH, tag.as_str())]).await;
        assert_eq!(replaced.status(), 200, "{uri} once its file is replaced");
        assert_ne!(all_of(replaced).await, whole, "{uri}");
    }
}

/// Every download permit, held until the returned vector drops, and the lock
/// that keeps two tests in one process, as under `cargo test`, from each taking
/// some of them and waiting for ever for the rest: the reason
/// `test_support::hold_every_permit` gives for the generation permits. Keep the
/// lock for as long as any permit is held.
async fn hold_every_permit() -> (
    tokio::sync::MutexGuard<'static, ()>,
    Vec<tokio::sync::SemaphorePermit<'static>>,
) {
    static ONE_HOLDER: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let one_holder = ONE_HOLDER.lock().await;
    let mut held = Vec::new();
    for _ in 0..super::MAX_CONCURRENT_DOWNLOADS {
        held.push(
            super::DOWNLOAD_LIMIT
                .acquire()
                .await
                .expect("DOWNLOAD_LIMIT is never closed"),
        );
    }
    (one_holder, held)
}

/// Polls `request` until it has come to the wait for a permit, however long
/// its preparation takes. The test's runtime polls it on the test's thread,
/// which is the one `WAITS` counts for.
async fn until_it_waits<F: Future>(mut request: std::pin::Pin<&mut F>) {
    let before = super::WAITS.get();
    while super::WAITS.get() == before {
        tokio::select! {
            _ = request.as_mut() => panic!("answered with every permit held"),
            () = tokio::time::sleep(std::time::Duration::from_millis(5)) => {}
        }
    }
}

/// A file replaced while its download waits for a permit, by one written into
/// it or one renamed over it, is sent whole and under its own tag. A `206`
/// under the tag asked with would have the client join the two.
#[tokio::test]
async fn a_file_replaced_while_its_download_waits_is_sent_whole_under_its_own_tag() {
    use axum::http::header;
    for in_place in [true, false] {
        let (downloads, _fixtures) = each_download();
        // The two passed through: a generated zip is held to its plan instead.
        for (router, uri, file, _) in &downloads[1..] {
            let first = asked(router, uri, &[]).await;
            let old_tag = tag_of(&first);
            let old = all_of(first).await;

            let (_one_holder, held) = hold_every_permit().await;
            let resume = [
                (header::RANGE, "bytes=3-"),
                (header::IF_RANGE, old_tag.as_str()),
            ];
            let mut waiting = std::pin::pin!(asked(router, uri, &resume));
            until_it_waits(waiting.as_mut()).await;

            // Longer than the first file, and at no offset the byte it held.
            let new: Vec<u8> = old.iter().map(|byte| !byte).chain(*b"longer").collect();
            let modified = std::fs::metadata(file).unwrap().modified().unwrap();
            let written = if in_place {
                file.clone()
            } else {
                file.with_extension("new")
            };
            std::fs::write(&written, &new).unwrap();
            std::fs::File::options()
                .write(true)
                .open(&written)
                .unwrap()
                .set_modified(modified + std::time::Duration::from_secs(1))
                .unwrap();
            if !in_place {
                std::fs::rename(&written, file).unwrap();
            }
            drop(held);

            let resumed = waiting.await;
            let what = format!("{uri}, written in place: {in_place}");
            assert_ne!(tag_of(&resumed), old_tag, "{what}");
            assert_eq!(resumed.status(), 200, "{what}");
            assert!(all_of(resumed).await == new, "{what}: the new file whole");
        }
    }
}

/// The digest is in a passed-through file's tag for a file replaced by one of
/// its length and time, which only the scan that hashed it again can tell.
#[test]
fn a_passthrough_tag_changes_with_the_digest_alone() {
    let tmp = crate::test_support::Fixture::new("download-tag-digest");
    let file = tmp.join("volume.cbz");
    std::fs::write(&file, b"bytes").unwrap();
    let meta = std::fs::metadata(&file).unwrap();
    let tag = |sha256: &str| {
        super::passthrough_tag(super::CBZ_TYPE, sha256, &meta).expect("a comic is tagged")
    };
    assert_eq!(tag("one"), tag("one"), "the same file, the same tag");
    assert_ne!(tag("one"), tag("other"));
}

/// A generated zip's tag moves with everything its bytes are made from: a
/// page's name, length and CRC-32, the metadata document, and each member's
/// digest and stamp.
#[test]
fn a_generated_tag_changes_with_each_thing_the_zip_is_made_from() {
    let tag = |name: &str, size: u64, crc32: u32, info: &[u8], sha256: &str, stamp: &[u8]| {
        let plan = crate::cbz::Plan::of(vec![
            crate::cbz::PlannedEntry {
                name: "ComicInfo.xml".to_string(),
                size: 4,
                crc32: 1,
            },
            crate::cbz::PlannedEntry {
                name: name.to_string(),
                size,
                crc32,
            },
        ]);
        super::generated_tag(&plan, info, &[(sha256, stamp.to_vec())])
    };
    let base = tag("0001.jpg", 9, 7, b"info", "digest", b"stamp");
    assert_eq!(
        base,
        tag("0001.jpg", 9, 7, b"info", "digest", b"stamp"),
        "the same zip, the same tag"
    );
    for (what, other) in [
        (
            "a page's name",
            tag("0001.png", 9, 7, b"info", "digest", b"stamp"),
        ),
        (
            "a page's length",
            tag("0001.jpg", 8, 7, b"info", "digest", b"stamp"),
        ),
        (
            "a page's CRC-32",
            tag("0001.jpg", 9, 6, b"info", "digest", b"stamp"),
        ),
        (
            "the metadata document",
            tag("0001.jpg", 9, 7, b"inf0", "digest", b"stamp"),
        ),
        (
            "a member's digest",
            tag("0001.jpg", 9, 7, b"info", "another", b"stamp"),
        ),
        (
            "a member's stamp",
            tag("0001.jpg", 9, 7, b"info", "digest", b"stamq"),
        ),
        (
            "a member that is a directory",
            tag("0001.jpg", 9, 7, b"info", "digest", b""),
        ),
    ] {
        assert_ne!(other, base, "{what}");
    }
}

/// O42: a download's reads of the library (the rows its name comes from, a
/// member's stored format and the metadata document) are on a connection of
/// the read pool, so preparing one neither waits behind whatever holds the
/// shared connection nor holds it. Held here for as long as `prepare` is
/// given to answer; the edition's one member is a directory, so it is planned
/// as a zip and makes all three reads.
#[tokio::test]
async fn a_download_is_prepared_while_the_shared_connection_is_held() {
    let (_router, state, _fixture) = crate::test_support::router_over_a_file_backed_library();
    let slug = state.works.snapshot()[0].id.clone();
    let mut extensions = axum::http::Extensions::new();
    extensions.insert(crate::auth::Principal {
        user_id: 1,
        role: crate::auth::Role::Admin,
        can_download: true,
        can_stream: true,
        can_stamp: false,
        access: taiyaku_library::account::Access::Every,
        visitor: false,
    });
    let view = crate::view::of_edition(&state, &extensions, &slug, "raw")
        .await
        .expect("the scanned edition");

    let prepared = {
        let preparing = std::sync::Arc::clone(&state);
        let (answer, answered) = std::sync::mpsc::channel();
        let shared = state.library.conn();
        std::thread::spawn(move || {
            let _ = answer.send(super::prepare(&preparing, &slug, &view).map(|(shape, _)| shape));
        });
        let prepared = answered.recv_timeout(std::time::Duration::from_secs(10));
        drop(shared);
        prepared
    };

    let shape = prepared
        .expect("preparing the download waited for the shared connection")
        .expect("the download is prepared");
    assert!(
        matches!(shape, super::Shape::Generated { ref comic_info, .. }
            if String::from_utf8_lossy(comic_info).contains("<ComicInfo")),
        "a zip, its metadata document read from the library's rows"
    );
}

/// Proves the route actually waits on `DOWNLOAD_LIMIT` rather than merely
/// declaring it — exhausting every permit by hand, rather than racing real
/// concurrent requests into overlapping, because "N requests happen to overlap
/// inside a window short enough to prove a bound and long enough not to flake
/// on a loaded machine" is not a knob this test wants to own.
///
/// **The hazard this trades in exchange: `DOWNLOAD_LIMIT` is a process-wide
/// `static`, and this test holds three or four of its four permits for most
/// of its own body** — one freed by `held.pop()`, the rest not dropped until
/// the end — while `a_two_member_edition_downloads_as_one_readable_cbz` and
/// the other real downloads in this file run concurrently with it under
/// `cargo test`'s default parallelism. Those tests carry no timeout of their
/// own, so this is only a serialisation point: they simply wait behind this
/// one for a permit rather than failing.
///
/// **The second request does not queue ahead of anything — there is nothing
/// for it to have queued behind by the time it exists.** `tokio::time::timeout`
/// *drops* the first request at 200 ms, which cancels its `acquire` and
/// removes it from the semaphore's wait list before it can ever be woken;
/// the second request is not even constructed until the line after
/// `held.pop()` runs. What this test actually leans on is weaker than
/// "the freed permit goes to whoever asked first": the second request's own
/// `acquire` can lose that freed permit to another download running
/// concurrently in this binary, in which case it simply keeps waiting for
/// whichever permit frees next — plausibly that same download completing and
/// releasing it back. The 5 s timeout has to be generous enough to absorb that
/// wait, not to honour a queueing guarantee; `.config/nextest.toml`'s own SLOW
/// margin suggests it is. Only a test that holds every permit takes a lock, in
/// [`hold_every_permit`]: two of those would deadlock, where a download needs
/// one permit and gives it back.
#[tokio::test]
async fn a_download_waits_for_a_permit_once_every_slot_is_held() {
    let tmp = crate::test_support::Fixture::new("download-concurrency-cap");
    let state = std::sync::Arc::new(crate::test_support::state(&tmp));
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let (_one_holder, mut held) = hold_every_permit().await;

    let blocked = tokio::time::timeout(
        std::time::Duration::from_millis(200),
        crate::test_support::get(&router, "/api/works/t/raw/download"),
    )
    .await;
    assert!(
        blocked.is_err(),
        "a download started while every DOWNLOAD_LIMIT permit was held ran \
         anyway instead of waiting for one to free"
    );

    // Freeing one of the four must be enough to let the queued request
    // through — not merely stop it from ever completing.
    held.pop();
    let response = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        crate::test_support::get(&router, "/api/works/t/raw/download"),
    )
    .await
    .expect("a download waiting on a freed permit must proceed once one is free");
    assert_eq!(response.status(), 200);

    drop(held);
}

/// `send_with_timeout` is what `IDLE_SEND_TIMEOUT` actually rests on, and this
/// is the test that has to fail against a version of it with no timeout at
/// all: a naive `handle.block_on(tx.send(item))`, with `timeout` unused,
/// blocks forever on a full channel nobody drains. Against that version this
/// test would not hang for ten minutes — `done_rx.recv_timeout` bounds the
/// *test's* wait, independent of whatever the function under test does — and
/// would fail with:
///
/// `send_with_timeout did not return within 2s of a 50ms idle timeout; a
/// version with no timeout parks on the full channel forever`
#[test]
fn a_stalled_receiver_gives_up_rather_than_parking_forever() {
    let rt = tokio::runtime::Runtime::new().expect("a runtime");
    let handle = rt.handle().clone();
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<bytes::Bytes, std::io::Error>>(1);
    // Fill the channel's one slot. `rx` is held alive to the end of the test
    // and never polled again, so nothing will ever free that slot — this is
    // the shape of a client that stopped reading, not a slow one.
    handle
        .block_on(tx.send(Ok(bytes::Bytes::new())))
        .expect("the empty channel accepts one send");

    let (done_tx, done_rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let outcome = super::send_with_timeout(
            &tx,
            Ok(bytes::Bytes::new()),
            &handle,
            std::time::Duration::from_millis(50),
        );
        let _ = done_tx.send(outcome);
    });

    // 2 s is generous next to the 50 ms timeout under test, not a
    // measurement of anything — it exists so a version with no timeout at
    // all fails this test in about two seconds instead of hanging until
    // nextest's own slow-timeout kills the binary.
    let outcome = done_rx
        .recv_timeout(std::time::Duration::from_secs(2))
        .expect(
            "send_with_timeout did not return within 2s of a 50ms idle timeout; \
         a version with no timeout parks on the full channel forever",
        );
    assert!(
        matches!(outcome, super::SendOutcome::TimedOut),
        "a send into a full channel nobody reads must give up, got {outcome:?}"
    );
    drop(rx);
}

/// The complement of the test above: a consumer that is slow but never stops
/// reading must never be cut off by the idle timeout, because the timeout is
/// idle — reset by every accepted send — not a budget on the whole transfer.
/// Reads a chunk just under the timeout, repeatedly; if the timeout were
/// measured from the start of the download instead of from the last accepted
/// send, or applied per-download rather than per-send, this would time out on
/// one of the later sends instead of completing.
#[test]
fn a_slow_but_progressing_consumer_is_not_cut_off() {
    let rt = tokio::runtime::Runtime::new().expect("a runtime");
    let handle = rt.handle().clone();
    let (tx, mut rx) = tokio::sync::mpsc::channel::<Result<bytes::Bytes, std::io::Error>>(1);
    let timeout = std::time::Duration::from_millis(150);
    const SENDS: usize = 5;

    let producer = std::thread::spawn({
        let handle = handle.clone();
        move || {
            for _ in 0..SENDS {
                match super::send_with_timeout(&tx, Ok(bytes::Bytes::new()), &handle, timeout) {
                    super::SendOutcome::Sent => {}
                    other => return other,
                }
            }
            super::SendOutcome::Sent
        }
    });

    // Well under `timeout`, so each read lands long before the send it is
    // unblocking could ever be given up on.
    let read_interval = timeout - std::time::Duration::from_millis(100);
    for _ in 0..SENDS {
        std::thread::sleep(read_interval);
        let _ = handle.block_on(async {
            rx.recv()
                .await
                .expect("the producer thread is still sending")
        });
    }

    let outcome = producer.join().expect("the producer thread must not panic");
    assert!(
        matches!(outcome, super::SendOutcome::Sent),
        "a slow but progressing consumer must not be cut off, got {outcome:?}"
    );
}

// --- What type the feed advertises is what the route sends (addendum §2.2). ---

/// [`document_work`] of the one member `member`, first written where
/// `write_it` as the start of a PDF: enough for a sniff, which is all that
/// typing it reads.
fn one_member_work(dir: &std::path::Path, member: &str, write_it: bool) -> crate::Work {
    if write_it {
        std::fs::write(dir.join(member), b"%PDF-1.4\n").unwrap();
    }
    document_work(dir, &[member])
}

/// A work, slug `t`, of one edition, `raw`, of `members` under `dir` in
/// that order, written the way `test_support::work` writes its fixture —
/// from JSON through `Sidecar::from_json`, since none of these types derives
/// `Default`.
fn document_work(dir: &std::path::Path, members: &[&str]) -> crate::Work {
    let members = members
        .iter()
        .map(|member| format!(r#"{{ "path": "{member}", "sha256": "x", "pages": 1 }}"#))
        .collect::<Vec<_>>()
        .join(", ");
    let json = format!(
        r#"{{
          "taiyaku": 1,
          "work": {{ "title": "T", "reading": "rtl" }},
          "editions": {{
            "raw": {{ "label": "Raw", "members": [ {members} ], "spreads": [] }}
          }},
          "hub": "raw",
          "alignments": []
        }}"#
    );
    let path = dir.join("taiyaku.json");
    std::fs::write(&path, &json).unwrap();
    crate::Work::new(
        "t".into(),
        path,
        taiyaku_core::Sidecar::from_json(&json).unwrap(),
    )
}

/// A generated edition is always a `STORE` zip, whatever its members are.
#[test]
fn a_multi_member_edition_advertises_the_comic_type() {
    let tmp = crate::test_support::Fixture::new("download-advertised-generated");
    let work = crate::test_support::work(&tmp);
    let sidecar = work.sidecar();
    let edition = sidecar.editions.get("raw").expect("fixture edition");
    assert_eq!(
        crate::download::advertised_type(&crate::test_support::library(), &work, edition),
        crate::download::CBZ_TYPE
    );
}

/// A single-member edition whose member is **not** a comic archive must not
/// be advertised as one — §7's own argument, applied to the feed. Serving a
/// PDF as `application/vnd.comicbook+zip` would be a lie told twice; a feed
/// that advertises the same thing tells it a third time.
#[test]
fn a_single_pdf_member_advertises_the_pdf_type() {
    let tmp = crate::test_support::Fixture::new("download-advertised-pdf");
    let work = one_member_work(&tmp, "volume.pdf", true);
    let sidecar = work.sidecar();
    let edition = sidecar.editions.get("raw").expect("fixture edition");
    assert_eq!(
        crate::download::advertised_type(&crate::test_support::library(), &work, edition),
        "application/pdf",
        "the route serves this passthrough as application/pdf, so the feed \
         must not advertise it as a comic archive"
    );
    assert_eq!(
        taiyaku_read::test_support::pdf_helpers_started(&tmp.join("volume.pdf")),
        0,
        "typing a PDF sniffs it and draws nothing"
    );
}

/// A member that is not on disk falls back rather than failing: one bad
/// edition must not turn into a 500 for a whole work's feed.
#[test]
fn a_missing_member_falls_back_to_the_comic_type() {
    let tmp = crate::test_support::Fixture::new("download-advertised-missing");
    let work = one_member_work(&tmp, "gone.pdf", false);
    let sidecar = work.sidecar();
    let edition = sidecar.editions.get("raw").expect("fixture edition");
    assert_eq!(
        crate::download::advertised_type(&crate::test_support::library(), &work, edition),
        crate::download::CBZ_TYPE
    );
}

/// Bytes that match no signature leave the name the only word on what a file
/// is, so a `.cbr` or a `.rar` of them is advertised as a RAR.
#[test]
fn a_member_whose_bytes_match_no_signature_is_typed_by_its_name() {
    for name in ["volume.cbr", "volume.rar"] {
        let tmp = crate::test_support::Fixture::new(&format!("download-advertised-{name}"));
        let work = one_member_work(&tmp, name, false);
        std::fs::write(tmp.join(name), b"no signature").unwrap();
        let sidecar = work.sidecar();
        let edition = sidecar.editions.get("raw").expect("fixture edition");
        assert_eq!(
            crate::download::advertised_type(&crate::test_support::library(), &work, edition),
            crate::download::CBR_TYPE,
            "{name}"
        );
    }
}

/// A file's own extension is kept where it names the format of its bytes, as
/// `.zip` names a zip and `.rar` a RAR, rather than replaced by the first
/// name of that format.
#[test]
fn an_extension_that_names_the_format_of_the_bytes_is_kept() {
    let tmp = crate::test_support::Fixture::new("download-own-extension");
    let zip = taiyaku_read::test_support::cbz_pages(&tmp, "Foo v01.zip", 1, 0);
    let rar = tmp.join("Foo v01.rar");
    let fixture = taiyaku_read::test_support::rar_fixtures()
        .into_iter()
        .find(|fixture| fixture.file == "rar5-compressed.rar")
        .expect("the fixture");
    std::fs::copy(&fixture.path, &rar).expect("copies the fixture");
    let library = crate::test_support::library();
    assert_eq!(
        crate::download::sent_as(&library, &zip),
        ("zip".to_string(), crate::download::CBZ_TYPE)
    );
    assert_eq!(
        crate::download::sent_as(&library, &rar),
        ("rar".to_string(), crate::download::CBR_TYPE)
    );
}

/// A member's name is sent as it is where its own extension, in any case, is
/// the one it is sent with: a `.CBZ` is not renamed `.cbz`, nor is a 7-Zip
/// archive, sent under its own extension, given a second one.
#[test]
fn a_member_named_with_the_extension_it_is_sent_with_keeps_its_name() {
    let renamed = |name: &str, extension: &str| {
        crate::download::renamed(std::path::Path::new(name), extension)
    };
    assert_eq!(renamed("Foo v01.CBZ", "cbz"), "Foo v01.CBZ");
    assert_eq!(renamed("Foo v01.7z", "7z"), "Foo v01.7z");
}

/// A member whose own extension names another format than the one it is sent
/// as, a 7-Zip or tar archive's too, takes that one's in its place rather than
/// after it: a zip named `.cb7` is sent as `.cbz`, not `.cb7.cbz`. A name
/// whose last dot starts no extension keeps it.
#[test]
fn a_member_named_as_another_format_takes_the_extension_it_is_sent_with() {
    let renamed = |name: &str, extension: &str| {
        crate::download::renamed(std::path::Path::new(name), extension)
    };
    for (name, extension, sent) in [
        ("Foo v01.cb7", "cbz", "Foo v01.cbz"),
        ("Foo v01.7z", "cbz", "Foo v01.cbz"),
        ("Foo v01.cbt", "cbr", "Foo v01.cbr"),
        ("Foo v01.TAR", "pdf", "Foo v01.pdf"),
        ("Foo v1.5", "cbz", "Foo v1.5.cbz"),
    ] {
        assert_eq!(renamed(name, extension), sent, "{name} sent as {extension}");
    }
}

// --- An edition holding a PDF beside another member (PDF spec §9, D5). ---

/// Row 12: the whole edition is refused before its body, the PDF named by its
/// member number (O267), and before any member is described, which for a PDF
/// would start a helper to draw every page. The OPDS acquisition route is the
/// same handler and refuses it alike, and the feed still offers the edition,
/// as a comic archive. The member route sends the PDF whole, typed as a PDF
/// (O295), and draws nothing either. A build that reads no PDF refuses it the
/// same way: a sniff tells a PDF in every build.
#[tokio::test]
async fn a_whole_edition_holding_a_pdf_beside_another_member_is_refused_before_its_body() {
    use axum::http::header;
    let tmp = crate::test_support::Fixture::new("download-pdf-beside-a-cbz");
    // `state` writes `c1.cbz`, a comic archive of two pages, beside the PDF.
    let mut state = crate::test_support::state(&tmp);
    let pdf = taiyaku_read::test_support::copy_pdf_fixture("colours.pdf", &tmp.join("v02.pdf"));
    state.works = crate::Works::fixed(vec![document_work(&tmp, &["c1.cbz", "v02.pdf"])]);
    let state = std::sync::Arc::new(state);
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    for uri in [
        "/api/works/t/raw/download",
        "/opds/v1.2/works/t/raw/download",
    ] {
        let response = crate::test_support::get(&router, uri).await;
        assert_eq!(response.status(), 404, "{uri}");
        assert_eq!(
            response.headers().get(header::CONTENT_DISPOSITION),
            None,
            "{uri}: no file is sent"
        );
        assert_eq!(
            crate::test_support::body_string(response).await,
            "member 1 of `raw` is a PDF, and a PDF is not packed into a whole \
             edition's download; download each member on its own instead",
            "{uri}"
        );
    }
    assert_eq!(
        taiyaku_read::test_support::pdf_helpers_started(&pdf),
        0,
        "refused before a page of the PDF is drawn"
    );

    let feed = crate::test_support::get(&router, "/opds/v1.2/works/t").await;
    let feed = crate::test_support::body_string(feed).await;
    assert!(
        feed.contains(&format!(
            r#"rel="http://opds-spec.org/acquisition" type="{}""#,
            crate::download::CBZ_TYPE
        )),
        "{feed}"
    );

    let response = crate::test_support::get(&router, "/api/works/t/raw/members/1/download").await;
    assert_eq!(response.status(), 200);
    let header_of = |name: header::HeaderName| {
        response
            .headers()
            .get(name)
            .map(|value| value.to_str().unwrap().to_string())
    };
    assert_eq!(
        header_of(header::CONTENT_TYPE).as_deref(),
        Some("application/pdf")
    );
    let disposition = header_of(header::CONTENT_DISPOSITION).unwrap_or_default();
    assert!(
        disposition.contains("filename=\"v02.pdf\""),
        "a member keeps its own name: {disposition}"
    );
    assert!(
        all_of(response).await == std::fs::read(&pdf).unwrap(),
        "the member is the PDF byte for byte"
    );
    assert_eq!(
        taiyaku_read::test_support::pdf_helpers_started(&pdf),
        0,
        "a member is passed through, never drawn"
    );
}

/// PDF spec §9: a one-member PDF edition is passed through whole, its bytes
/// unchanged, typed and named as a PDF (O295), before the PDF refusal and the
/// description of members a generated download starts with, which would refuse
/// it or draw its pages. Built from a document, not scanned, so a helper started
/// is this download's own. A build that reads no PDF sends it the same way.
#[tokio::test]
async fn a_one_member_pdf_edition_is_passed_through_before_any_member_is_described() {
    use axum::http::header;
    let tmp = crate::test_support::Fixture::new("download-one-member-pdf");
    let mut state = crate::test_support::state(&tmp);
    let pdf = taiyaku_read::test_support::copy_pdf_fixture("colours.pdf", &tmp.join("v01.pdf"));
    state.works = crate::Works::fixed(vec![document_work(&tmp, &["v01.pdf"])]);
    let state = std::sync::Arc::new(state);
    let router =
        crate::test_support::authenticating(crate::build_router(state.clone()), &state.library);

    let response = crate::test_support::get(&router, "/api/works/t/raw/download").await;
    assert_eq!(response.status(), 200);
    let header_of = |name: header::HeaderName| {
        response
            .headers()
            .get(name)
            .map(|value| value.to_str().unwrap().to_string())
    };
    assert_eq!(
        header_of(header::CONTENT_TYPE).as_deref(),
        Some("application/pdf")
    );
    let disposition = header_of(header::CONTENT_DISPOSITION).unwrap_or_default();
    assert!(
        disposition.contains("filename=\"T (Raw).pdf\""),
        "{disposition}"
    );
    assert!(
        all_of(response).await == std::fs::read(&pdf).unwrap(),
        "the edition is the PDF byte for byte"
    );
    assert_eq!(
        taiyaku_read::test_support::pdf_helpers_started(&pdf),
        0,
        "passed through before a page of the PDF is drawn"
    );
}

/// Spec §3.8's downloads, over
/// [`crate::test_support::router_over_an_edition_merged_from_two_libraries`].
mod narrowing {
    use crate::test_support::{self, EditionMergedFromTwoLibraries, Reader};
    use axum::http::{StatusCode, header};

    /// `raw`'s member files on disk, in order, as every account shares them;
    /// first stating the fixture's shape: part2, which Manga does not see, is
    /// not the last.
    fn raw_members(merged: &EditionMergedFromTwoLibraries) -> Vec<std::path::PathBuf> {
        let work = merged.state.find_blocking(&merged.slug).expect("the work");
        let paths: Vec<std::path::PathBuf> = work.sidecar().editions["raw"]
            .members
            .iter()
            .map(|member| std::path::PathBuf::from(&member.path))
            .collect();
        let files: Vec<&str> = paths
            .iter()
            .map(|path| path.file_name().and_then(|f| f.to_str()).expect("named"))
            .collect();
        assert_eq!(
            files,
            [
                "Foo v01 part1.cbz",
                "Foo v01 part2.cbz",
                "Foo v01 part3.cbz"
            ],
            "the fixture: raw's hidden-to-Manga member is not the last"
        );
        paths
    }

    /// Every entry of the zip `bytes`, by name in its own order.
    fn entries(bytes: &[u8]) -> Vec<(String, Vec<u8>)> {
        let mut archive =
            zip::ZipArchive::new(std::io::Cursor::new(bytes)).expect("parses as a zip");
        (0..archive.len())
            .map(|i| {
                let mut entry = archive.by_index(i).expect("an entry");
                let mut read = Vec::new();
                std::io::Read::read_to_end(&mut entry, &mut read).expect("reads the entry");
                (entry.name().expect("a name").into_owned(), read)
            })
            .collect()
    }

    async fn downloaded(
        merged: &EditionMergedFromTwoLibraries,
        reader: Reader,
        uri: &str,
    ) -> axum::http::Response<Vec<u8>> {
        let uri = format!("/api/works/{}/raw/{uri}", merged.slug);
        merged.get(reader, &uri, None).await
    }

    /// Manga's download of `raw` is a cbz of part1's and part3's pages, six
    /// in order, and no page of part2.
    #[tokio::test]
    async fn manga_alones_download_zips_part1_and_part3() {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        let members = raw_members(&merged);
        let pages: Vec<Vec<u8>> = [&members[0], &members[2]]
            .into_iter()
            .flat_map(|path| entries(&std::fs::read(path).expect("reads a member")))
            .map(|(_, bytes)| bytes)
            .collect();
        assert_eq!(pages.len(), 6, "part1's 2 pages and part3's 4");

        let sent = downloaded(&merged, Reader::MangaOnly, "download").await;
        assert_eq!(sent.status(), StatusCode::OK);
        assert_eq!(
            sent.headers()[header::CONTENT_TYPE],
            crate::download::CBZ_TYPE
        );
        let zipped = entries(sent.body());
        let names: Vec<&str> = zipped.iter().map(|(name, _)| name.as_str()).collect();
        assert_eq!(
            names,
            [
                "ComicInfo.xml",
                "0001.png",
                "0002.png",
                "0003.png",
                "0004.png",
                "0005.png",
                "0006.png"
            ]
        );
        let sent_pages: Vec<Vec<u8>> = zipped.into_iter().skip(1).map(|(_, b)| b).collect();
        assert!(sent_pages == pages, "part1's pages, then part3's, in order");
    }

    /// Kids sees one member of `raw`, so its download is that file, passed
    /// through.
    #[tokio::test]
    async fn kids_alones_download_is_part2_passed_through() {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        let members = raw_members(&merged);
        let sent = downloaded(&merged, Reader::KidsOnly, "download").await;
        assert_eq!(sent.status(), StatusCode::OK);
        assert!(
            *sent.body() == std::fs::read(&members[1]).expect("reads part2"),
            "part2 byte for byte"
        );
    }

    /// Manga's members are numbered as its document lists them: 1 is part3,
    /// and there is no 2.
    #[tokio::test]
    async fn manga_alones_member_ordinals_are_its_documents() {
        let merged = test_support::router_over_an_edition_merged_from_two_libraries();
        let members = raw_members(&merged);
        let second = downloaded(&merged, Reader::MangaOnly, "members/1/download").await;
        assert_eq!(second.status(), StatusCode::OK);
        assert!(
            *second.body() == std::fs::read(&members[2]).expect("reads part3"),
            "Manga's member 1 is part3"
        );
        let past = downloaded(&merged, Reader::MangaOnly, "members/2/download").await;
        assert_eq!(past.status(), StatusCode::NOT_FOUND);
        assert_eq!(
            String::from_utf8_lossy(past.body()),
            format!(
                "`raw` of `{}` has 2 members; there is no member 2",
                merged.slug
            )
        );
    }
}

/// O267: a download whose file cannot be read is answered by a sentence naming
/// the edition or the member, and the error, which names the server's path,
/// goes to the log alone.
mod answered_without_a_server_path {
    use axum::http::StatusCode;

    use crate::test_support::{self, Fixture};

    /// `uri`'s status and body, through a session over `state`.
    async fn answered(
        state: &std::sync::Arc<crate::ServeState>,
        uri: &str,
    ) -> (StatusCode, String) {
        let router =
            test_support::authenticating(crate::build_router(state.clone()), &state.library);
        let response = test_support::get(&router, uri).await;
        let status = response.status();
        (status, test_support::body_string(response).await)
    }

    /// One member that is not a file is not passed through, so the download
    /// is generated and describing its pages fails.
    #[tokio::test]
    async fn an_edition_whose_one_member_is_gone() {
        let (state, fixture) = test_support::state_with_real_pages();
        std::fs::remove_file(fixture.path().join("a1.cbz")).expect("removes the member");
        let (status, body) = answered(&state, "/api/works/w/a/download").await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
        assert_eq!(
            body,
            "`a` of `w` could not be read; the server's log says why"
        );
        assert!(
            !body.contains(&fixture.path().display().to_string()),
            "{body}"
        );
    }

    #[tokio::test]
    async fn an_edition_one_of_whose_two_members_is_not_an_archive() {
        let tmp = Fixture::new("download-member-not-an-archive");
        let state = std::sync::Arc::new(test_support::state(&tmp));
        std::fs::write(tmp.path().join("c2.cbz"), b"not an archive").expect("overwrites c2");
        let (status, body) = answered(&state, "/api/works/t/raw/download").await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
        assert_eq!(
            body,
            "`raw` of `t` could not be read; the server's log says why"
        );
        assert!(!body.contains(&tmp.path().display().to_string()), "{body}");
    }

    #[tokio::test]
    async fn a_member_whose_file_is_gone() {
        let tmp = Fixture::new("download-member-gone");
        let state = std::sync::Arc::new(test_support::state(&tmp));
        std::fs::remove_file(tmp.path().join("c2.cbz")).expect("removes c2");
        let (status, body) = answered(&state, "/api/works/t/raw/members/1/download").await;
        assert_eq!(status, StatusCode::NOT_FOUND, "{body}");
        assert_eq!(
            body,
            "member 1 of `raw` of `t` could not be read; the server's log says why"
        );
        assert!(!body.contains(&tmp.path().display().to_string()), "{body}");
    }
}

/// A generated download hands every page over as stored. Rewriting a lossless
/// JPEG XL page as a JPEG here would lose what the file holds, and a download
/// is for keeping the file.
#[tokio::test]
async fn a_generated_download_keeps_jpeg_xl_pages_as_stored() {
    use crate::test_support::{get, jxl_fixture, router_over_a_scanned_folder_of_jxl_pages};
    let (router, _state, fixture) = router_over_a_scanned_folder_of_jxl_pages();
    let folder = fixture.join("tree").join("Scanned").join("Scanned - v01");
    let pages: Vec<(String, Vec<u8>)> = ["000.jxl", "001.jxl"]
        .into_iter()
        .map(|name| {
            (
                name.to_string(),
                std::fs::read(folder.join(name)).expect("reads a page"),
            )
        })
        .collect();
    assert!(
        pages[0].1 == jxl_fixture("lossy.jxl") && pages[1].1 == jxl_fixture("grey.jxl"),
        "the fixture: the folder holds the lossy and the grey page"
    );

    let response = get(&router, "/api/works/scanned-v01/raw/download").await;
    assert_eq!(response.status(), 200);
    let bytes = all_of(response).await;
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes)).expect("a cbz");
    assert!(
        archive.by_name("ComicInfo.xml").is_ok(),
        "the fixture: the folder is generated into a cbz, not passed through"
    );
    let mut sent: Vec<(String, Vec<u8>)> = Vec::new();
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).expect("an entry");
        if entry.name().expect("a name").ends_with(".xml") {
            continue;
        }
        let mut read = Vec::new();
        std::io::Read::read_to_end(&mut entry, &mut read).expect("reads the entry");
        sent.push((entry.name().expect("a name").into_owned(), read));
    }
    assert_eq!(sent.len(), pages.len(), "one entry for each page");
    for ((name, bytes), (file, original)) in sent.iter().zip(&pages) {
        assert!(name.ends_with(".jxl"), "{name} for {file} keeps its type");
        assert!(bytes == original, "{name} is {file} byte for byte");
    }
}

/// What a member's format makes of a download: RAR members, scanned in a
/// build with a RAR backend, download as zip members do, and a member passed
/// through, a RAR, a PDF or a misnamed file, is typed and named by what the
/// scan sniffed it as, not by its name (plan D6), mostly over
/// [`crate::test_support::router_over_scanned_rar_archives`].
mod member_formats {
    use axum::http::{StatusCode, header};

    use crate::download::CBZ_TYPE;
    use crate::test_support::{self, Fixture, edition_holding};

    const RAR_TYPE: &str = "application/vnd.comicbook-rar";

    fn reads_rar() -> bool {
        taiyaku_read::Format::Rar.is_readable()
    }

    /// The sha256 of each page of the RAR fixture `file`, in reading order.
    fn pages_of(file: &str) -> Vec<String> {
        let fixture = taiyaku_read::test_support::rar_fixtures()
            .into_iter()
            .find(|fixture| fixture.file == file)
            .unwrap_or_else(|| panic!("no RAR fixture {file}"));
        fixture.pages.into_iter().map(|(_, sha)| sha).collect()
    }

    /// `uri`'s status, `Content-Type` and `Content-Disposition`, and its body.
    async fn sent(router: &axum::Router, uri: &str) -> (StatusCode, String, String, Vec<u8>) {
        let response = test_support::get(router, uri).await;
        let header_of = |name: header::HeaderName| {
            response
                .headers()
                .get(name)
                .map(|value| value.to_str().unwrap().to_string())
                .unwrap_or_default()
        };
        let (content_type, disposition) = (
            header_of(header::CONTENT_TYPE),
            header_of(header::CONTENT_DISPOSITION),
        );
        let status = response.status();
        (
            status,
            content_type,
            disposition,
            super::all_of(response).await,
        )
    }

    /// An edition of two RAR members, a RAR4 and a RAR5, downloads as one cbz
    /// holding every page of the first and then of the second, each the bytes
    /// its manifest names, under a local header whose CRC32 those bytes meet.
    #[tokio::test]
    async fn an_edition_of_two_rar_members_downloads_as_a_cbz_of_their_pages() {
        let (router, state, _fixture) = test_support::router_over_scanned_rar_archives();
        let held = edition_holding(&state, "Parts v01 part1.cbr");
        if !reads_rar() {
            assert_eq!(
                held, None,
                "a build without a RAR backend makes no work of a RAR"
            );
            return;
        }
        let (slug, key) = held.expect("the parts are an edition");
        assert_eq!(
            edition_holding(&state, "Parts v01 part2.cbr"),
            Some((slug.clone(), key.clone())),
            "the fixture: both parts are members of one edition"
        );
        let want: Vec<String> = ["rar4.rar", "rar5-compressed.rar"]
            .into_iter()
            .flat_map(pages_of)
            .collect();

        let (status, content_type, _, bytes) =
            sent(&router, &format!("/api/works/{slug}/{key}/download")).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(content_type, CBZ_TYPE);
        let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes)).expect("a cbz");
        let mut pages = Vec::new();
        for i in 0..archive.len() {
            let mut entry = archive.by_index(i).expect("an entry");
            let name = entry.name().expect("a name").into_owned();
            if name == "ComicInfo.xml" {
                continue;
            }
            let declared = entry.crc32();
            let mut read = Vec::new();
            std::io::Read::read_to_end(&mut entry, &mut read).expect("reads the entry");
            assert_eq!(declared, crc32fast::hash(&read), "{name}'s CRC32");
            pages.push(taiyaku_read::test_support::sha256_hex(&read));
        }
        assert_eq!(pages, want, "part1's pages, then part2's");
    }

    /// The type and extension each of the edition download, the member
    /// download and the feed's acquisition link give the one member `file`,
    /// which the route sends byte for byte.
    async fn passed_through(
        router: &axum::Router,
        state: &crate::ServeState,
        fixture: &Fixture,
        file: &str,
    ) -> Vec<(&'static str, String, String)> {
        let (slug, key) =
            edition_holding(state, file).unwrap_or_else(|| panic!("{file} is no member"));
        let series = file.split(' ').next().expect("a series");
        let on_disk = std::fs::read(fixture.join("tree").join(series).join(file)).expect("reads");
        let mut typed = Vec::new();
        for (what, uri) in [
            ("edition", format!("/api/works/{slug}/{key}/download")),
            (
                "member",
                format!("/api/works/{slug}/{key}/members/0/download"),
            ),
        ] {
            let (status, content_type, disposition, body) = sent(router, &uri).await;
            assert_eq!(status, StatusCode::OK, "{uri}");
            assert!(body == on_disk, "{uri} sends {file} byte for byte");
            let named = disposition
                .split("filename=\"")
                .nth(1)
                .and_then(|rest| rest.split('"').next())
                .unwrap_or_else(|| panic!("{uri}: no filename in {disposition}"));
            let extension = named
                .rsplit_once('.')
                .map_or("", |(_, extension)| extension);
            typed.push((what, content_type, extension.to_string()));
        }
        let (status, _, _, feed) = sent(router, &format!("/opds/v1.2/works/{slug}")).await;
        assert_eq!(status, StatusCode::OK);
        let feed = String::from_utf8_lossy(&feed);
        let declared = feed
            .split("<entry>")
            .find(|entry| entry.contains(&format!(":{key}</id>")))
            .and_then(|entry| {
                entry
                    .split(r#"rel="http://opds-spec.org/acquisition" type=""#)
                    .nth(1)
            })
            .and_then(|link| link.split('"').next())
            .unwrap_or_else(|| panic!("no acquisition link of {file}'s edition: {feed}"));
        typed.push(("feed", declared.to_string(), String::new()));
        typed
    }

    /// Plan D6: a member passed through is sent with the type and extension of
    /// what the scan sniffed it as, whatever it is named: a RAR named `.cbz`
    /// as a RAR named `.cbr`, and a zip named `.cbr` as a zip named `.cbz`,
    /// by the edition download, the member download and the feed alike. A
    /// member download keeps the rest of its file's name.
    #[tokio::test]
    async fn a_passthrough_is_typed_and_named_by_its_bytes_not_its_name() {
        let (router, state, fixture) = test_support::router_over_scanned_rar_archives();
        let mut cases = vec![("Zip v01.cbr", CBZ_TYPE, "cbz")];
        if reads_rar() {
            cases.push(("Rar v01.cbz", RAR_TYPE, "cbr"));
        } else {
            let held = edition_holding(&state, "Rar v01.cbz");
            assert_eq!(
                held, None,
                "a build without a RAR backend makes no work of a RAR"
            );
        }
        for (file, content_type, extension) in cases {
            let typed = passed_through(&router, &state, &fixture, file).await;
            let want = [
                ("edition", content_type.to_string(), extension.to_string()),
                ("member", content_type.to_string(), extension.to_string()),
                ("feed", content_type.to_string(), String::new()),
            ];
            assert_eq!(typed, want, "{file}");
            let (slug, key) = edition_holding(&state, file).expect("a member");
            let uri = format!("/api/works/{slug}/{key}/members/0/download");
            let (_, _, disposition, _) = sent(&router, &uri).await;
            let stem = file.rsplit_once('.').expect("an extension").0;
            assert!(
                disposition.contains(&format!("filename=\"{stem}.{extension}\"")),
                "{uri}: {disposition}"
            );
        }
    }

    /// Plan D6: the type is the token the scan stored, so a feed opens no file a
    /// scan has sniffed. A token planted against the bytes and the name both is
    /// what every route sends.
    #[tokio::test]
    async fn a_passthrough_is_typed_by_the_token_the_scan_stored() {
        let (router, state, fixture) = test_support::router_over_scanned_rar_archives();
        let planted = state.library.conn().execute(
            "UPDATE scan_entry SET format = 'pdf' WHERE rel_path = 'Zip/Zip v01.cbr'",
            [],
        );
        assert_eq!(planted, Ok(1), "the zip's row");
        let typed = passed_through(&router, &state, &fixture, "Zip v01.cbr").await;
        let pdf = "application/pdf".to_string();
        let want = [
            ("edition", pdf.clone(), "pdf".to_string()),
            ("member", pdf.clone(), "pdf".to_string()),
            ("feed", pdf, String::new()),
        ];
        assert_eq!(typed, want);
    }

    /// A row whose size or mtime is not the file's describes other bytes than
    /// those on disk, as after a RAR is converted to a zip in place under its
    /// own name, so the bytes decide until a scan sees the file again.
    #[tokio::test]
    async fn a_passthrough_whose_row_is_not_of_its_file_is_typed_by_its_bytes() {
        for column in ["size", "mtime"] {
            let (router, state, fixture) = test_support::router_over_scanned_rar_archives();
            let planted = state.library.conn().execute(
                &format!(
                    "UPDATE scan_entry SET format = 'pdf', {column} = {column} + 1
                      WHERE rel_path = 'Zip/Zip v01.cbr'"
                ),
                [],
            );
            assert_eq!(planted, Ok(1), "the zip's row");
            let typed = passed_through(&router, &state, &fixture, "Zip v01.cbr").await;
            let want = [
                ("edition", CBZ_TYPE.to_string(), "cbz".to_string()),
                ("member", CBZ_TYPE.to_string(), "cbz".to_string()),
                ("feed", CBZ_TYPE.to_string(), String::new()),
            ];
            assert_eq!(typed, want, "the row's {column} is not the file's");
        }
    }

    /// The path of the one library directory the fixture scanned.
    fn scanned_root(state: &crate::ServeState) -> String {
        let conn = state.library.conn();
        let roots = conn.query_row("SELECT count(*) FROM root", [], |row| row.get(0));
        assert_eq!(roots, Ok(1_i64), "the fixture scans one directory");
        conn.query_row("SELECT path FROM root", [], |row| row.get(0))
            .expect("the one directory")
    }

    /// Adds a library directory at `path` whose scan saw `rel_path` under it as
    /// a PDF, last at `seen`, at the size and mtime the zip's own row holds, so
    /// that the row's directory alone tells it from a row of the zip.
    fn plant_pdf_row(state: &crate::ServeState, path: &str, rel_path: &str, seen: &str) {
        let conn = state.library.conn();
        let (size, mtime): (i64, i64) = conn
            .query_row(
                "SELECT size, mtime FROM scan_entry WHERE rel_path = 'Zip/Zip v01.cbr'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .expect("the zip's row");
        conn.execute("INSERT INTO root (path) VALUES (?1)", [path])
            .expect("adds the directory");
        let planted = conn.execute(
            "INSERT INTO scan_entry (root_id, rel_path, kind, format, size, mtime, last_seen)
             VALUES (last_insert_rowid(), ?1, 'file', 'pdf', ?2, ?3, ?4)",
            rusqlite::params![rel_path, size, mtime, seen],
        );
        assert_eq!(planted, Ok(1), "{path}: {rel_path}");
    }

    /// Plan D6: a row types only a file under its own library directory. A
    /// directory whose path is as long as the scanned one's, with a row for the
    /// same relative path seen later, is passed over.
    #[tokio::test]
    async fn a_passthrough_is_typed_by_no_row_of_another_directory() {
        let (router, state, fixture) = test_support::router_over_scanned_rar_archives();
        let root = scanned_root(&state);
        let beside = root.strip_suffix("tree").map_or_else(
            || panic!("the fixture scans `tree`: {root}"),
            |stem| format!("{stem}trex"),
        );
        plant_pdf_row(&state, &beside, "Zip/Zip v01.cbr", "9999-12-31 23:59:59");
        let typed = passed_through(&router, &state, &fixture, "Zip v01.cbr").await;
        let want = [
            ("edition", CBZ_TYPE.to_string(), "cbz".to_string()),
            ("member", CBZ_TYPE.to_string(), "cbz".to_string()),
            ("feed", CBZ_TYPE.to_string(), String::new()),
        ];
        assert_eq!(typed, want);
    }

    /// Plan D6: where nested library directories both hold the file, the row
    /// seen last types it, whichever directory it is under.
    #[tokio::test]
    async fn a_passthrough_under_nested_directories_is_typed_by_the_row_seen_last() {
        let (earlier, later) = ("1000-01-01 00:00:00", "9999-12-31 23:59:59");
        for (outer, inner, content_type, extension) in [
            (earlier, later, "application/pdf", "pdf"),
            (later, earlier, CBZ_TYPE, "cbz"),
        ] {
            let (router, state, fixture) = test_support::router_over_scanned_rar_archives();
            let seen = state.library.conn().execute(
                "UPDATE scan_entry SET last_seen = ?1 WHERE rel_path = 'Zip/Zip v01.cbr'",
                [outer],
            );
            assert_eq!(seen, Ok(1), "the zip's row");
            let root = scanned_root(&state);
            plant_pdf_row(&state, &format!("{root}/Zip"), "Zip v01.cbr", inner);
            let typed = passed_through(&router, &state, &fixture, "Zip v01.cbr").await;
            let want = [
                ("edition", content_type.to_string(), extension.to_string()),
                ("member", content_type.to_string(), extension.to_string()),
                ("feed", content_type.to_string(), String::new()),
            ];
            assert_eq!(typed, want, "the outer row seen {outer}, the inner {inner}");
        }
    }

    /// A file sent as an EPUB carries no `ETag`, whole or in part, on either
    /// route: the iOS app asks the server before it opens a cached EPUB it holds
    /// a tag for. A `Range` alone is answered as for any file, no `If-Range`
    /// matches, and an `If-None-Match` is answered whole, all of them asked here
    /// with the tag the same bytes would have as another type. The comic archive
    /// named `.epub` beside it is tagged: the type sent decides, not the name.
    #[tokio::test]
    async fn an_epub_is_sent_without_an_etag_and_matches_no_condition() {
        let fixture = Fixture::new("download-epub-untagged");
        let (state, _, _) = test_support::misnamed(&fixture);
        let router =
            test_support::authenticating(crate::build_router(state.clone()), &state.library);
        let routes = |file: &str| {
            let (slug, key) = edition_holding(&state, file).expect("a member");
            [
                format!("/api/works/{slug}/{key}/download"),
                format!("/api/works/{slug}/{key}/members/0/download"),
            ]
        };

        let path = fixture.join("tree").join("Story").join("Story v01.zip");
        let on_disk = std::fs::read(&path).expect("reads the book");
        let sha256: String = state
            .library
            .conn()
            .query_row(
                "SELECT sha256 FROM member WHERE path LIKE '%/Story v01.zip'",
                [],
                |row| row.get(0),
            )
            .expect("the book's member");
        let meta = std::fs::metadata(&path).expect("the book's metadata");
        let as_a_comic =
            crate::download::passthrough_tag(CBZ_TYPE, &sha256, &meta).expect("a comic is tagged");

        for uri in routes("Story v01.zip") {
            for (asked_with, status) in [
                (vec![], StatusCode::OK),
                (
                    vec![(header::RANGE, "bytes=3-9")],
                    StatusCode::PARTIAL_CONTENT,
                ),
                (
                    vec![
                        (header::RANGE, "bytes=3-9"),
                        (header::IF_RANGE, as_a_comic.as_str()),
                    ],
                    StatusCode::OK,
                ),
                (
                    vec![(header::IF_NONE_MATCH, as_a_comic.as_str())],
                    StatusCode::OK,
                ),
            ] {
                let response = super::asked(&router, &uri, &asked_with).await;
                let what = format!("{uri} with {asked_with:?}");
                assert_eq!(response.status(), status, "{what}");
                assert_eq!(
                    response.headers()[header::CONTENT_TYPE],
                    "application/epub+zip",
                    "{what}"
                );
                assert_eq!(response.headers().get(header::ETAG), None, "{what}");
                let body = super::all_of(response).await;
                if status == StatusCode::OK {
                    assert!(body == on_disk, "{what}: the whole file");
                } else {
                    assert_eq!(body, on_disk[3..10], "{what}");
                }
            }
        }
        for uri in routes("Comic v01.epub") {
            let _ = super::tag_of(&super::asked(&router, &uri, &[]).await);
        }
    }

    /// Every passed-through type but an EPUB is tagged on both routes, one that
    /// only its name types among them.
    #[tokio::test]
    async fn every_other_passthrough_type_is_sent_with_an_etag() {
        for (file, bytes, content_type) in [
            ("volume.cbz", &b"PK\x03\x04"[..], CBZ_TYPE),
            ("volume.cbr", b"Rar!\x1a\x07\x01\x00", RAR_TYPE),
            ("volume.pdf", b"%PDF-1.4\n", "application/pdf"),
            ("volume.bin", b"no signature", "application/octet-stream"),
        ] {
            let tmp = Fixture::new("download-types-tagged");
            std::fs::write(tmp.join(file), bytes).expect("writes the member");
            let mut state = test_support::state(&tmp);
            state.works = crate::Works::fixed(vec![super::one_member_work(&tmp, file, false)]);
            let state = std::sync::Arc::new(state);
            let router =
                test_support::authenticating(crate::build_router(state.clone()), &state.library);
            for uri in [
                "/api/works/t/raw/download",
                "/api/works/t/raw/members/0/download",
            ] {
                let response = super::asked(&router, uri, &[]).await;
                assert_eq!(response.status(), StatusCode::OK, "{file} at {uri}");
                assert_eq!(
                    response.headers()[header::CONTENT_TYPE],
                    content_type,
                    "{file} at {uri}"
                );
                let _ = super::tag_of(&response);
            }
        }
    }

    /// Plan D6: a member no scan holds, as in a work imported from its document,
    /// is sniffed. A RAR named `.cbz` is sent as a RAR named `.cbr` in any
    /// build, since passing it through reads none of it.
    #[tokio::test]
    async fn a_member_no_scan_holds_is_typed_by_a_sniff() {
        let tmp = Fixture::new("download-unscanned-rar");
        let rar = taiyaku_read::test_support::rar_fixtures()
            .into_iter()
            .find(|fixture| fixture.file == "rar5-compressed.rar")
            .expect("the fixture");
        std::fs::copy(&rar.path, tmp.join("volume.cbz")).expect("copies the fixture");
        let on_disk = std::fs::read(&rar.path).expect("reads the fixture");
        let state = std::sync::Arc::new(crate::ServeState {
            library: test_support::library(),
            works: crate::Works::fixed(vec![super::one_member_work(&tmp, "volume.cbz", false)]),
            source: std::sync::Arc::new(crate::LocalLibrary),
            cache_dir: tmp.join("covers"),
            dictionaries: None,
            log: None,
            auth: crate::session::AuthConfig::default(),
            scans: std::sync::Arc::default(),
            jobs_ended: std::sync::Arc::default(),
            library_job: std::sync::Arc::default(),
            fingerprints: std::sync::Arc::default(),
            matches: std::sync::Arc::default(),
            dirs: Vec::new(),
            custom_covers_dir: None,
        });
        let router =
            test_support::authenticating(crate::build_router(state.clone()), &state.library);

        for (uri, named) in [
            ("/api/works/t/raw/download", "T (Raw).cbr"),
            ("/api/works/t/raw/members/0/download", "volume.cbr"),
        ] {
            let (status, content_type, disposition, body) = sent(&router, uri).await;
            assert_eq!(status, StatusCode::OK, "{uri}");
            assert_eq!(content_type, RAR_TYPE, "{uri}");
            assert!(
                disposition.contains(&format!("filename=\"{named}\"")),
                "{uri}: {disposition}"
            );
            assert!(body == on_disk, "{uri} sends the file byte for byte");
        }
        let (_, _, _, feed) = sent(&router, "/opds/v1.2/works/t").await;
        let feed = String::from_utf8_lossy(&feed);
        assert!(
            feed.contains(&format!(
                r#"rel="http://opds-spec.org/acquisition" type="{RAR_TYPE}""#
            )),
            "{feed}"
        );
    }

    /// O295: a comic archive named `.epub` and a reflowable EPUB named `.zip`
    /// are each sent as what the scan read, by the edition download, the
    /// member download and the feed alike, a member under its own name with
    /// that format's extension, over [`test_support::misnamed`].
    #[tokio::test]
    async fn a_misnamed_passthrough_is_typed_and_named_by_what_the_scan_read() {
        let fixture = Fixture::new("download-misnamed");
        let (state, _, _) = test_support::misnamed(&fixture);
        let router =
            test_support::authenticating(crate::build_router(state.clone()), &state.library);
        let epub = "application/epub+zip";
        for (file, content_type, extension, named) in [
            ("Comic v01.epub", CBZ_TYPE, "cbz", "Comic v01.cbz"),
            ("Story v01.zip", epub, "epub", "Story v01.epub"),
        ] {
            let typed = passed_through(&router, &state, &fixture, file).await;
            let want = [
                ("edition", content_type.to_string(), extension.to_string()),
                ("member", content_type.to_string(), extension.to_string()),
                ("feed", content_type.to_string(), String::new()),
            ];
            assert_eq!(typed, want, "{file}");
            let (slug, key) = edition_holding(&state, file).expect("a member");
            let uri = format!("/api/works/{slug}/{key}/members/0/download");
            let (_, _, disposition, _) = sent(&router, &uri).await;
            assert!(
                disposition.contains(&format!("filename=\"{named}\"")),
                "{uri}: {disposition}"
            );
        }
    }

    /// PDF spec §9: a one-member PDF edition is passed through as its file,
    /// typed and named as a PDF (O295) by the edition download, the member
    /// download and the feed alike, and by the OPDS acquisition route, the
    /// edition download's own handler. A build that reads no PDF makes no work
    /// of one.
    #[tokio::test]
    async fn a_one_member_pdf_edition_downloads_as_its_pdf() {
        let (router, state, fixture) = test_support::router_over_a_scanned_pdf();
        let file = "Colours v01.pdf";
        let held = edition_holding(&state, file);
        if !taiyaku_read::Format::Pdf.is_readable() {
            assert_eq!(held, None, "a build that reads no PDF makes no work of one");
            return;
        }
        let (slug, key) = held.expect("the PDF is an edition");
        let pdf = "application/pdf".to_string();
        let typed = passed_through(&router, &state, &fixture, file).await;
        let want = [
            ("edition", pdf.clone(), "pdf".to_string()),
            ("member", pdf.clone(), "pdf".to_string()),
            ("feed", pdf.clone(), String::new()),
        ];
        assert_eq!(typed, want);
        let uri = format!("/opds/v1.2/works/{slug}/{key}/download");
        let (status, content_type, _, body) = sent(&router, &uri).await;
        assert_eq!((status, content_type), (StatusCode::OK, pdf), "{uri}");
        let on_disk =
            std::fs::read(fixture.join("tree").join("Colours").join(file)).expect("reads");
        assert!(body == on_disk, "{uri} sends the file byte for byte");
    }
}

/// Spec Checks 2 on the downloads, over
/// [`crate::test_support::router_over_an_edition_with_a_spare`]: each sends
/// the shown copy's file whole, and nothing of the spare.
mod spares {
    use crate::test_support::{self, EditionWithASpare};
    use axum::http::{StatusCode, header};

    /// Asserts that `uri` sends the shown copy's file byte for byte under its
    /// exact length, named without the spare.
    async fn sends_the_shown_copy(spared: &EditionWithASpare, uri: &str) {
        let sent = spared.get(uri).await;
        assert_eq!(
            sent.status(),
            StatusCode::OK,
            "{uri}: {}",
            String::from_utf8_lossy(sent.body())
        );
        let shown = std::fs::read(&spared.shown).expect("reads the shown copy");
        assert_eq!(
            sent.headers()[header::CONTENT_LENGTH].to_str().unwrap(),
            shown.len().to_string(),
            "{uri}"
        );
        assert!(*sent.body() == shown, "{uri}: the shown copy byte for byte");
        let disposition = sent.headers()[header::CONTENT_DISPOSITION]
            .to_str()
            .unwrap();
        assert!(!spared.names_the_spare(disposition), "{uri}: {disposition}");
    }

    #[tokio::test]
    async fn the_editions_download_is_the_shown_copy() {
        let spared = test_support::router_over_an_edition_with_a_spare();
        for prefix in ["/api", "/opds/v1.2"] {
            let uri = format!("{prefix}/works/{}/raw/download", spared.slug);
            sends_the_shown_copy(&spared, &uri).await;
        }
    }

    /// Member 0 is the shown copy, and there is no member 1.
    #[tokio::test]
    async fn the_editions_one_member_is_the_shown_copy() {
        let spared = test_support::router_over_an_edition_with_a_spare();
        let member =
            |ordinal: u8| format!("/api/works/{}/raw/members/{ordinal}/download", spared.slug);
        sends_the_shown_copy(&spared, &member(0)).await;
        let past = spared.get(&member(1)).await;
        assert_eq!(past.status(), StatusCode::NOT_FOUND);
        assert_eq!(
            String::from_utf8_lossy(past.body()),
            format!(
                "`raw` of `{}` has 1 members; there is no member 1",
                spared.slug
            )
        );
    }
}

/// Six pages of a book, beside a directory of six that the library directory's
/// patterns exclude and whose name sorts first. Every route that answers with
/// the book's pages answers with its own six, in their order: a page by its
/// number, the cover, a copy's page and cover, and the download (O987). The
/// excluded files are no images, so a cover drawn from one would fail.
#[tokio::test]
async fn an_excluded_directory_in_a_book_is_in_none_of_its_answers() {
    let fixture = crate::test_support::Fixture::new("excluded-in-a-book");
    let tree = fixture.path().join("lib");
    let book = tree.join("S/S - v01");
    std::fs::create_dir_all(&book).unwrap();
    let own: Vec<Vec<u8>> = (0..6)
        .map(|seed| taiyaku_read::test_support::print_page(96, 128, [6, 3, 2, 5], seed))
        .collect();
    for (page, bytes) in own.iter().enumerate() {
        std::fs::write(book.join(format!("{page:03}.png")), bytes).unwrap();
    }
    crate::test_support::write_pages(&book.join("000 extras"), 6);
    let (router, state) = crate::test_support::router_over_scanned_tree_excluding(
        &fixture,
        &tree,
        Some("000 extras/"),
    );
    let (slug, sha256): (String, String) = state
        .library
        .conn()
        .query_row(
            "SELECT w.slug, m.sha256 FROM work w JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .expect("the one work, of one member");
    let fetched = async |path: String| {
        let response = crate::test_support::get(&router, &path).await;
        let status = response.status();
        (status.as_u16(), all_of(response).await)
    };

    for (page, bytes) in own.iter().enumerate() {
        for path in [
            format!("/api/works/{slug}/raw/pages/{page}"),
            format!("/api/library/copies/{sha256}/pages/{page}"),
        ] {
            let (status, answered) = fetched(path.clone()).await;
            assert_eq!(status, 200, "{path}");
            assert!(answered == *bytes, "{path} is the book's own page");
        }
    }
    assert_eq!(
        fetched(format!("/api/works/{slug}/raw/pages/6")).await.0,
        404
    );
    // Two sizes, as both routes keep their tiles under the digest and the size,
    // and one's tile would answer for the other.
    for cover in [
        format!("/api/works/{slug}/raw/pages/0/thumb?w=320"),
        format!("/api/library/copies/{sha256}/thumb"),
    ] {
        let (status, _) = fetched(cover.clone()).await;
        assert_eq!(status, 200, "{cover} is drawn from the book's own page");
    }

    let download = format!("/api/works/{slug}/raw/download");
    let (status, archive) = fetched(download.clone()).await;
    assert_eq!(status, 200);
    let mut zip = zip::ZipArchive::new(std::io::Cursor::new(archive)).expect("a zip");
    let mut downloaded = Vec::new();
    for index in 0..zip.len() {
        let mut entry = zip.by_index(index).expect("an entry");
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut entry, &mut bytes).expect("reads it");
        let name = entry.name().expect("a name").into_owned();
        if !name.ends_with(".xml") {
            downloaded.push(bytes);
        }
    }
    assert!(downloaded == own, "the download holds the book's own pages");

    // An edited pattern is not walked by yet. The page count, the digest and
    // every page kept under it are the last scan's, so the pages must be too.
    let tagged = async || {
        let response = crate::test_support::get(&router, &download).await;
        assert_eq!(response.status(), axum::http::StatusCode::OK);
        tag_of(&response)
    };
    let scanned = tagged().await;
    state
        .library
        .conn()
        .execute("UPDATE root SET exclude_globs = NULL", [])
        .expect("drops the patterns");
    let (_, first) = fetched(format!("/api/works/{slug}/raw/pages/0")).await;
    assert!(first == own[0], "the book's own first page still");
    assert_eq!(tagged().await, scanned, "and the same file");

    // The store has the book under its new digest, and the registry still under
    // the old one. A page read by either rule would be kept under the old, so
    // the route takes up the new one first.
    let first = format!("/api/works/{slug}/raw/pages/0");
    let before = tag_of(&crate::test_support::get(&router, &first).await);
    assert!(
        before.contains(&sha256),
        "the fixture: a tag names the digest"
    );
    {
        let conn = state.library.conn();
        for root in taiyaku_library::scan::roots(&conn).expect("lists") {
            taiyaku_library::scan::scan_root(&conn, &root).expect("walks it");
        }
        taiyaku_library::derive::derive(&conn).expect("derives");
    }
    let answered = crate::test_support::get(&router, &first).await;
    assert_eq!(answered.status(), axum::http::StatusCode::OK);
    let tag = tag_of(&answered);
    assert!(!tag.contains(&sha256), "{tag} names the digest replaced");
    assert!(all_of(answered).await != own[0], "the first of the twelve");
    assert!(
        state.left_out(&book, &sha256).is_err(),
        "and nothing is read for the old digest"
    );

    // The same of a cover, which a client asks for once: the patterns are back,
    // and the registry's first page is still an excluded file, no image.
    {
        let conn = state.library.conn();
        conn.execute("UPDATE root SET exclude_globs = '000 extras/'", [])
            .expect("puts the patterns back");
        for root in taiyaku_library::scan::roots(&conn).expect("lists") {
            taiyaku_library::scan::scan_root(&conn, &root).expect("walks it");
        }
        taiyaku_library::derive::derive(&conn).expect("derives");
    }
    let cover = format!("/api/works/{slug}/raw/pages/0/thumb?w=320");
    assert_eq!(fetched(cover).await.0, 200, "the book's own cover");
}
