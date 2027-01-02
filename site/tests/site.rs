use axum::{
    body::{Body, to_bytes},
    http::{HeaderMap, HeaderValue, Request, StatusCode, header},
};
use std::collections::BTreeSet;
use taiyaku_site::server::router;
use tower::ServiceExt;

/// Every page, and an address that has none.
const PAGES: [&str; 5] = ["/", "/licence", "/privacy", "/support", "/nope"];

async fn fetch(request: Request<Body>) -> (StatusCode, HeaderMap, Vec<u8>) {
    let response = router().oneshot(request).await.expect("a response");
    let (parts, body) = response.into_parts();
    let body = to_bytes(body, usize::MAX).await.expect("a whole body");
    (parts.status, parts.headers, body.to_vec())
}

async fn get(path: &str) -> (StatusCode, HeaderMap, String) {
    let request = Request::get(path).body(Body::empty()).expect("a request");
    let (status, headers, body) = fetch(request).await;
    let body = String::from_utf8(body).expect("a text body");
    (status, headers, body)
}

async fn get_bytes(path: &str) -> (StatusCode, HeaderMap, Vec<u8>) {
    let request = Request::get(path).body(Body::empty()).expect("a request");
    fetch(request).await
}

/// The names of the assets a text refers to, each once.
fn asset_names(text: &str) -> BTreeSet<&str> {
    text.split("/assets/")
        .skip(1)
        .map(|rest| {
            rest.split(|c: char| matches!(c, '"' | '\'' | ')') || c.is_whitespace())
                .next()
                .expect("a first part")
        })
        .collect()
}

/// A style sheet without its comments, which can name a file the page never loads.
fn without_comments(css: &str) -> String {
    css.split("/*")
        .enumerate()
        .map(|(i, part)| match part.split_once("*/") {
            Some((_, rest)) if i > 0 => rest,
            _ => part,
        })
        .collect()
}

#[tokio::test]
async fn home_is_html_without_scripts() {
    let (status, headers, body) = get("/").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::CONTENT_TYPE], "text/html; charset=utf-8");
    assert!(body.starts_with("<!DOCTYPE html>"), "{body}");
    assert!(body.contains(r#"<html lang="en">"#), "{body}");
    assert!(!body.contains(".wasm"), "{body}");
}

/// The privacy policy says that the site runs none.
#[tokio::test]
async fn no_page_has_a_script() {
    for path in PAGES {
        let (_, _, body) = get(path).await;
        assert!(!body.contains("<script"), "{path}: {body}");
    }
}

/// A page whose class has no rules is drawn without its layout.
#[tokio::test]
async fn the_style_sheet_knows_each_text_page() {
    let (_, _, css) = get("/assets/site.css").await;
    for path in ["/licence", "/privacy", "/support"] {
        let (_, _, body) = get(path).await;
        let (_, class) = body.split_once("<body class=\"").expect("a class");
        let class = class.split('"').next().expect("a first part");
        assert!(css.contains(&format!(".{class} main")), "{path}: {class}");
    }
}

#[tokio::test]
async fn the_server_section_links_directly_to_the_demo_subdomain() {
    for (host, expected) in [
        ("site.example.org:4100", "https://demo.site.example.org/"),
        ("taiyaku.app", "https://demo.taiyaku.app/"),
        ("127.0.0.1:4100", "https://demo.taiyaku.app/"),
        ("[::1]:4100", "https://demo.taiyaku.app/"),
    ] {
        let request = Request::get("/")
            .header(header::HOST, host)
            .body(Body::empty())
            .expect("a request");
        let (status, _, body) = fetch(request).await;
        assert_eq!(status, StatusCode::OK);
        let page = String::from_utf8(body).expect("home page");
        let (_, section) = page.split_once("Your own server").expect("the section");
        let (section, _) = section.split_once("</dd>").expect("end of section");
        assert!(
            section.contains(&format!(r#"href="{expected}""#)),
            "{host}: {section}"
        );
        assert!(section.contains("Try the demo"), "{section}");
    }
}

#[tokio::test]
async fn the_setup_guide_and_demo_open_in_new_tabs() {
    let (_, _, page) = get("/").await;
    for label in ["Set up your server", "Try the demo"] {
        let link = page
            .split("<a ")
            .skip(1)
            .filter_map(|part| part.split_once('>'))
            .find_map(|(attrs, text)| text.starts_with(label).then_some(attrs))
            .expect("homepage link");
        assert!(link.contains(r#"target="_blank""#), "{link}");
        assert!(link.contains(r#"rel="noopener""#), "{link}");
    }
}

#[tokio::test]
async fn the_demo_is_a_subdomain_of_the_sites_own_domain() {
    for (host, demo) in [
        (Some("taiyaku.app"), Some("https://demo.taiyaku.app/")),
        (Some("taiyaku.app:4100"), Some("https://demo.taiyaku.app/")),
        (
            Some("site.example.org"),
            Some("https://demo.site.example.org/"),
        ),
        (Some("127.0.0.1:4100"), None),
        (Some("[::1]:4100"), None),
        (Some("taiyaku.app/elsewhere"), None),
        (Some("taiyaku..app"), None),
        (Some(""), None),
        (None, None),
    ] {
        let mut request = Request::get("/demo");
        if let Some(host) = host {
            request = request.header(header::HOST, host);
        }
        let request = request.body(Body::empty()).expect("a request");
        let (status, headers, _) = fetch(request).await;
        let location = headers.get(header::LOCATION);
        assert_eq!(
            location.map(HeaderValue::as_bytes),
            demo.map(str::as_bytes),
            "{host:?}"
        );
        if demo.is_some() {
            assert_eq!(status, StatusCode::TEMPORARY_REDIRECT, "{host:?}");
            assert_eq!(headers[header::CACHE_CONTROL], "no-store", "{host:?}");
        } else {
            assert_eq!(status, StatusCode::NOT_FOUND, "{host:?}");
        }
    }
}

#[tokio::test]
async fn the_page_stays_light() {
    let (_, _, page) = get("/").await;
    let (_, _, css) = get("/assets/site.css").await;
    let css_rules = without_comments(&css);
    let mut names = asset_names(&page);
    names.extend(asset_names(&css_rules));
    // Only an app that shows a shared link fetches this one, never a visitor's browser.
    assert!(names.remove("link-preview.jpg"), "{names:?}");
    for name in [
        "shochan-en.webp",
        "shochan-ja.webp",
        "shippori-700.woff2",
        "site.css",
        "zen-400.woff2",
        "zen-700.woff2",
    ] {
        assert!(names.contains(name), "{name} is not among {names:?}");
    }

    let mut total = page.len();
    for name in names {
        let (status, _, body) = get_bytes(&format!("/assets/{name}")).await;
        assert_eq!(status, StatusCode::OK, "{name}");
        total += body.len();
    }
    assert!(total < 400 * 1024, "{total} bytes");
}

/// The width and height in a JPEG's frame header.
fn jpeg_size(bytes: &[u8]) -> (u16, u16) {
    let mut at = 2;
    loop {
        assert_eq!(bytes[at], 0xff, "a marker at {at}");
        let number = |i: usize| u16::from_be_bytes([bytes[at + i], bytes[at + i + 1]]);
        if matches!(bytes[at + 1], 0xc0..=0xc2) {
            return (number(7), number(5));
        }
        at += 2 + usize::from(number(2));
    }
}

#[tokio::test]
async fn a_shared_link_has_a_preview() {
    let (_, _, page) = get("/").await;
    let (_, headers, picture) = get_bytes("/assets/link-preview.jpg").await;
    assert_eq!(headers[header::CONTENT_TYPE], "image/jpeg");
    let (width, height) = jpeg_size(&picture);
    for (property, content) in [
        ("og:url", "https://taiyaku.app/".to_owned()),
        (
            "og:title",
            "taiyaku: a server for ebooks, comics and manga".to_owned(),
        ),
        // A whole address: the apps that read it do not resolve a relative one.
        (
            "og:image",
            "https://taiyaku.app/assets/link-preview.jpg".to_owned(),
        ),
        ("og:image:width", width.to_string()),
        ("og:image:height", height.to_string()),
        (
            "og:image:alt",
            "A server for ebooks, comics and manga. A comic panel in English and Japanese."
                .to_owned(),
        ),
    ] {
        let tag = format!(r#"<meta property="{property}" content="{content}""#);
        assert!(page.contains(&tag), "{tag} is not in {page}");
    }

    // An app may open this address in place of the one that was shared.
    let (_, _, licence) = get("/licence").await;
    let own = r#"<meta property="og:url" content="https://taiyaku.app/licence""#;
    assert!(licence.contains(own), "{licence}");

    let (_, _, missing) = get("/nope").await;
    assert!(!missing.contains("og:"), "{missing}");
}

#[tokio::test]
async fn the_swap_starts_in_english() {
    let (_, _, page) = get("/").await;
    let inputs: Vec<&str> = page
        .split("<input")
        .skip(1)
        .map(|rest| rest.split('>').next().expect("a first part"))
        .filter(|input| input.contains(r#"name="edition""#))
        .collect();
    assert_eq!(inputs.len(), 3, "{inputs:?}");
    for input in &inputs {
        assert!(input.contains(r#"type="radio""#), "{input}");
        assert!(input.contains(r#"autocomplete="off""#), "{input}");
    }
    let checked: Vec<&&str> = inputs
        .iter()
        .filter(|input| input.contains(" checked"))
        .collect();
    assert_eq!(checked.len(), 1, "{inputs:?}");
    assert!(checked[0].contains(r#"id="edition-en""#), "{checked:?}");
}

#[tokio::test]
async fn the_text_sample_pairs_the_translation_with_each_original_passage() {
    let (_, _, page) = get("/").await;
    let (_, _, css) = get("/assets/site.css").await;
    assert!(page.contains(r#"id="sample-text""#));
    assert!(page.contains(r#"for="sample-text""#));
    let (_, credits) = page
        .split_once(r#"class="book-credit">"#)
        .expect("book credits");
    let (credits, _) = credits.split_once("</figcaption>").expect("end of credits");
    let (english, japanese) = credits
        .split_once(r#"<span lang="ja">"#)
        .expect("Japanese credit");
    assert!(english.contains("I Am a Cat by Natsume Soseki, 1905."));
    assert!(japanese.contains("『吾輩は猫である』夏目漱石（1905年）"));
    let pairs: Vec<_> = page.split("<blockquote>").skip(1).collect();
    assert!(pairs.len() > 1, "expected a sequence of paired passages");
    for pair in pairs {
        let (pair, _) = pair.split_once("</blockquote>").expect("end of passage");
        let (before, after) = pair.split_once(r#"</p><p lang="ja">"#).expect("original");
        let english = before
            .strip_prefix(r#"<p lang="en">"#)
            .expect("English first");
        let japanese = after.strip_suffix("</p>").expect("end of original");
        assert_ne!(english, "");
        assert_ne!(japanese, "");
        assert_eq!(pair.matches("<p ").count(), 2);
    }
    for (selector, declaration) in [
        (
            "#sample-text:not(:checked) ~ .frame .passage",
            "display: none",
        ),
        ("#sample-text:checked ~ .frame img", "visibility: hidden"),
        (
            ".swap:has(#sample-text:not(:checked)) .book-credit",
            "visibility: hidden",
        ),
        (
            ".swap:has(#sample-text:checked) .comic-credit",
            "visibility: hidden",
        ),
    ] {
        let (_, rest) = css.split_once(selector).expect(selector);
        let rule = rest.split('}').next().expect("the rest of the rule");
        assert!(rule.contains(declaration), "{selector}{rule}");
    }
}

#[tokio::test]
async fn the_excerpt_starts_on_page_one_and_each_number_selects_a_page() {
    let (_, _, html) = get("/").await;
    let (_, _, css) = get("/assets/site.css").await;
    let pages: Vec<_> = html
        .split("<input")
        .skip(1)
        .filter(|part| part.starts_with(r#" type="radio" name="page""#))
        .collect();
    assert!(pages.len() > 1, "expected page choices");
    for (index, page) in pages.iter().enumerate() {
        let n = index + 1;
        let (input, rest) = page.split_once('>').expect("end of input");
        assert!(input.contains(&format!(r#"id="p{n}""#)));
        assert!(input.contains(r#"autocomplete="off""#));
        assert_eq!(input.contains(" checked"), n == 1);
        assert!(rest.starts_with(&format!(r#"<label for="p{n}">{n}</label><div>"#)));
        assert!(rest.contains("<blockquote>"));
    }
    // Tab scrolls to the invisible input, so it must sit in the row with the page numbers.
    let (_, inputs) = css.split_once(".passage input {").expect("page inputs");
    let (position, _) = inputs.split_once('}').expect("end of rule");
    assert!(position.contains("grid-row: 2"), "{position}");
    let (_, rule) = css
        .split_once(".passage input:not(:checked) + label + div")
        .expect("hide other pages");
    assert!(
        rule.split('}')
            .next()
            .unwrap()
            .contains("visibility: hidden")
    );
}

/// The page and the style sheet have to agree on these names: if they part, both editions
/// show at once.
#[tokio::test]
async fn choosing_an_edition_hides_the_other() {
    let (_, _, page) = get("/").await;
    let (_, _, css) = get("/assets/site.css").await;
    assert!(page.contains(r#"class="frame""#), "{page}");
    for (chosen, hidden) in [("ja", "en"), ("en", "ja")] {
        assert!(
            page.contains(&format!(r#"id="edition-{chosen}""#)),
            "{page}"
        );
        let picture = format!(r#"class="picture-{hidden}" src="/assets/shochan-{hidden}.webp""#);
        assert!(page.contains(&picture), "{picture} is not in {page}");

        let selector = format!("#edition-{chosen}:checked ~ .frame .picture-{hidden}");
        let (_, rest) = css.split_once(&selector).expect(&selector);
        let rule = rest.split('}').next().expect("a first part");
        assert!(rule.contains("visibility: hidden"), "{selector}{rule}");
    }
}

#[tokio::test]
async fn choosing_an_edition_hides_only_the_other_credit() {
    let (_, _, page) = get("/").await;
    let (_, _, css) = get("/assets/site.css").await;
    let (_, swap) = page
        .split_once(r#"<figure class="swap">"#)
        .expect("the swap");
    let (swap, _) = swap.split_once("</figure>").expect("the end of the swap");
    let (choices, caption) = swap.split_once("<figcaption>").expect("the caption");
    let (caption, _) = caption
        .split_once("</figcaption>")
        .expect("the end of the caption");
    for (lang, credit) in [
        ("en", "Sho-chan by Shosei Oda"),
        ("ja", "『正チャン』作：織田小星"),
    ] {
        assert!(choices.contains(&format!(r#"id="edition-{lang}""#)));
        let credit = format!(r#"<span lang="{lang}">{credit}"#);
        assert!(caption.contains(&credit), "{credit} is not in {caption}");
    }

    let hiding_selectors = BTreeSet::from([
        r#".swap:has(#edition-ja:checked) figcaption [lang="en"]"#,
        r#".swap:has(#edition-en:checked) figcaption [lang="ja"]"#,
    ]);
    let css = without_comments(&css);
    let hiding_rule = css
        .split('}')
        .filter_map(|rule| rule.split_once('{'))
        .find_map(|(selectors, declarations)| {
            let selectors = selectors.split(',').map(str::trim).collect::<BTreeSet<_>>();
            (selectors == hiding_selectors).then_some(declarations)
        })
        .expect("the rule targeting only the other edition's credit in each language");
    assert!(
        hiding_rule
            .split(';')
            .any(|declaration| declaration.trim() == "visibility: hidden"),
        "{hiding_rule}"
    );
}

#[tokio::test]
async fn the_licence_page_answers_to_both_spellings() {
    let (status, headers, body) = get("/licence").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::CONTENT_TYPE], "text/html; charset=utf-8");
    assert!(body.contains("<h1>Licences</h1>"), "{body}");
    // The list of packages it links to has to be there.
    for name in asset_names(&body) {
        let (status, _, _) = get_bytes(&format!("/assets/{name}")).await;
        assert_eq!(status, StatusCode::OK, "{name}");
    }

    let (status, headers, _) = get("/license").await;
    assert_eq!(status, StatusCode::PERMANENT_REDIRECT);
    assert_eq!(headers[header::LOCATION], "/licence");

    let (_, _, home) = get("/").await;
    assert!(home.contains(r#"href="/licence""#), "{home}");
}

/// The iOS app has these two addresses built in.
#[tokio::test]
async fn the_apps_privacy_and_support_pages_are_here() {
    let (_, _, home) = get("/").await;
    for (path, heading) in [("/privacy", "Privacy policy"), ("/support", "Support")] {
        let (status, headers, body) = get(path).await;
        assert_eq!(status, StatusCode::OK, "{path}");
        assert_eq!(headers[header::CONTENT_TYPE], "text/html; charset=utf-8");
        assert!(body.contains(&format!("<h1>{heading}</h1>")), "{body}");
        assert!(
            body.contains(&format!("https://taiyaku.app{path}\"")),
            "{body}"
        );
        assert!(home.contains(&format!("href=\"{path}\"")), "{home}");
    }
}

/// Without `no-transform` Cloudflare adds its analytics script to every page.
#[tokio::test]
async fn pages_tell_cloudflare_to_leave_them_as_they_are() {
    for path in PAGES {
        let (_, headers, _) = get(path).await;
        assert_eq!(
            headers[header::CACHE_CONTROL],
            "no-cache, no-transform",
            "{path}"
        );
    }
}

/// The second guard, beside `no-transform`, against a script in place of the address.
#[tokio::test]
async fn the_address_to_write_to_is_kept_from_cloudflare() {
    let link = "<!--email_off--><a href=\"mailto:support@taiyaku.app\">support@taiyaku.app</a><!--/email_off-->";
    for path in ["/privacy", "/support"] {
        let (_, _, body) = get(path).await;
        assert!(body.contains(link), "{body}");
        assert_eq!(body.matches("@taiyaku.app").count(), 2, "{body}");
    }
}

/// What is said of the iOS app stays in its own part, so that another app's can differ.
#[tokio::test]
async fn the_privacy_policy_has_a_part_for_each_thing_it_covers() {
    let (_, _, body) = get("/privacy").await;
    let (before, rest) = body
        .split_once(r#"<section id="ios">"#)
        .expect("the app's part");
    let (_, after) = rest.split_once("</section>").expect("its end");
    for part in ["website", "demo"] {
        assert!(
            after.contains(&format!("<section id=\"{part}\">")),
            "{after}"
        );
    }
    for part in ["ios", "website", "demo"] {
        assert!(before.contains(&format!("href=\"#{part}\"")), "{before}");
    }
    // The description and the list of parts name the app.
    let outside = format!("{before}{after}")
        .replace("app for iOS", "")
        .replace("Taiyaku for iOS", "");
    for word in ["iOS", "the app", "The app", "Keychain", "iCloud", "camera"] {
        assert!(!outside.contains(word), "{word}: {outside}");
    }
}

/// A link to a part that is not there leaves the reader where they are and says nothing.
#[tokio::test]
async fn every_link_within_the_privacy_policy_has_its_part() {
    let (_, _, body) = get("/privacy").await;
    let parts: BTreeSet<_> = body
        .split("href=\"#")
        .skip(1)
        .filter_map(|rest| rest.split('"').next())
        .collect();
    assert!(parts.contains("demo"), "{parts:?}");
    for part in parts {
        assert!(body.contains(&format!("id=\"{part}\"")), "{part}");
    }
}

/// The policy goes live with a date in it, not with the place for one.
#[tokio::test]
async fn the_privacy_policy_has_a_date() {
    const MONTHS: &str =
        "January February March April May June July August September October November December";
    let (_, _, body) = get("/privacy").await;
    let (_, date) = body.split_once("Last updated: ").expect("the line");
    let date = date.split("</p>").next().expect("a first part");
    let date = date.trim_start_matches("<!>");
    let parts: Vec<_> = date.split(' ').collect();
    let [day, month, year] = parts[..] else {
        panic!("{date:?}")
    };
    assert!(
        day.parse().is_ok_and(|day| (1..=31).contains(&day)),
        "{date}"
    );
    assert!(MONTHS.split(' ').any(|name| name == month), "{date}");
    assert!(year.parse().is_ok_and(|year: u16| year >= 2026), "{date}");
}

#[tokio::test]
async fn unknown_path_is_a_404_with_a_way_home() {
    let (status, headers, body) = get("/nope").await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    assert_eq!(headers[header::CONTENT_TYPE], "text/html; charset=utf-8");
    assert!(body.contains(r#"href="/""#), "{body}");
}

#[tokio::test]
async fn assets_have_types_and_are_checked_before_reuse() {
    let (status, headers, _) = get("/assets/site.css").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::CONTENT_TYPE], "text/css; charset=utf-8");
    assert_eq!(headers[header::CACHE_CONTROL], "no-cache");

    let (status, headers, _) = get("/assets/favicon.svg").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(headers[header::CONTENT_TYPE], "image/svg+xml");

    let (status, _, _) = get("/assets/nope").await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

/// A browser keeps one tag for a file, in whichever encoding it came.
#[tokio::test]
async fn an_asset_has_one_weak_tag_in_every_encoding() {
    let mut tags = BTreeSet::new();
    for name in [
        "site.css",
        "favicon.svg",
        "shochan-en.webp",
        "shochan-ja.webp",
    ] {
        let mut sent = BTreeSet::new();
        for encoding in ["identity", "gzip", "br"] {
            let request = Request::get(format!("/assets/{name}"))
                .header(header::ACCEPT_ENCODING, encoding)
                .body(Body::empty())
                .expect("a request");
            let (_, headers, _) = fetch(request).await;
            if name == "site.css" && encoding != "identity" {
                assert_eq!(headers[header::CONTENT_ENCODING], encoding);
            }
            let tag = headers.get(header::ETAG).expect("a tag");
            sent.insert(tag.to_str().expect("a text tag").to_owned());
        }
        assert_eq!(sent.len(), 1, "{name}: {sent:?}");
        let tag = sent.pop_first().expect("one tag");
        assert!(tag.starts_with("W/\"") && tag.ends_with('"'), "{tag}");
        assert!(tags.insert(tag), "{name} shares its tag with another file");
    }
}

#[tokio::test]
async fn an_asset_the_browser_has_is_not_sent_again() {
    let path = "/assets/site.css";
    let (_, full, _) = get(path).await;
    let weak = full.get(header::ETAG).expect("a tag");
    let weak = weak.to_str().expect("a text tag");
    let strong = weak.strip_prefix("W/").expect("a weak tag");
    let (_, other, _) = get("/assets/favicon.svg").await;
    let other = other[header::ETAG].to_str().expect("a text tag");

    for (tags, known) in [
        (vec![weak.to_owned()], true),
        (vec![strong.to_owned()], true),
        (vec!["*".to_owned()], true),
        (vec![format!("{other}, {weak}")], true),
        (vec![format!("\"a,b\",{strong},{other}")], true),
        (vec![other.to_owned(), weak.to_owned()], true),
        (vec![other.to_owned()], false),
        (vec![format!("{other}, \"a,*,b\"")], false),
        (vec![strong.trim_matches('"').to_owned()], false),
        (vec![String::new()], false),
    ] {
        let mut request = Request::get(path).header(header::ACCEPT_ENCODING, "gzip");
        for value in &tags {
            request = request.header(header::IF_NONE_MATCH, value);
        }
        let request = request.body(Body::empty()).expect("a request");
        let (status, headers, body) = fetch(request).await;
        if known {
            assert_eq!(status, StatusCode::NOT_MODIFIED, "{tags:?}");
            assert!(body.is_empty(), "{tags:?}");
            assert!(!headers.contains_key(header::CONTENT_ENCODING), "{tags:?}");
        } else {
            assert_eq!(status, StatusCode::OK, "{tags:?}");
            assert!(!body.is_empty(), "{tags:?}");
        }
        assert_eq!(headers[header::ETAG], weak, "{tags:?}");
        assert_eq!(headers[header::CACHE_CONTROL], "no-cache", "{tags:?}");
        assert_eq!(headers[header::VARY], "accept-encoding", "{tags:?}");
        for name in [
            header::CONTENT_SECURITY_POLICY,
            header::X_CONTENT_TYPE_OPTIONS,
            header::REFERRER_POLICY,
        ] {
            assert_eq!(headers.get(&name), full.get(&name), "{tags:?}: {name}");
            assert!(headers.contains_key(&name), "{tags:?}: {name}");
        }
    }
}

#[tokio::test]
async fn every_response_has_the_security_headers() {
    for path in ["/", "/licence", "/nope", "/assets/site.css"] {
        let (_, headers, _) = get(path).await;
        assert_eq!(
            headers[header::CONTENT_SECURITY_POLICY],
            "default-src 'none'; img-src 'self'; font-src 'self'; style-src 'self'; \
             base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
            "{path}"
        );
        assert_eq!(headers[header::X_CONTENT_TYPE_OPTIONS], "nosniff", "{path}");
        assert_eq!(headers[header::REFERRER_POLICY], "no-referrer", "{path}");
    }
}

#[tokio::test]
async fn healthz_answers() {
    let (status, _, body) = get("/healthz").await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(body, "ok");
}

#[tokio::test]
async fn text_is_compressed_and_fonts_are_not() {
    for (path, encoding) in [("/", Some("gzip")), ("/assets/zen-400.woff2", None)] {
        let request = Request::get(path)
            .header(header::ACCEPT_ENCODING, "gzip")
            .body(Body::empty())
            .expect("a request");
        let (status, headers, body) = fetch(request).await;
        assert_eq!(status, StatusCode::OK, "{path}");
        let sent = headers.get(header::CONTENT_ENCODING);
        assert_eq!(
            sent.map(HeaderValue::as_bytes),
            encoding.map(str::as_bytes),
            "{path}"
        );
        assert_eq!(
            body.starts_with(&[0x1f, 0x8b]),
            encoding.is_some(),
            "{path}"
        );
    }
}
