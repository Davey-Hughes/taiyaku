use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};

use super::*;

/// What one request looked like on the wire.
struct Captured {
    line: String,
    headers: Vec<String>,
    body: String,
}

/// A one-shot HTTP server on a loopback port, answering `reply` and handing
/// back what it was sent.
///
/// Hand-rolled on `TcpListener` rather than pulled in as a dependency: what
/// is under test is the `ureq` configuration in `http.rs`, and a test server
/// needs nothing beyond `std`. `UreqTransport` is the one thing in `stump` that
/// talks to the outside world, and it is exactly the thing `Transport` exists
/// to let every other test avoid, so an offline test of it needs a real socket.
fn serve_once(
    status: u16,
    content_type: &str,
    body: &[u8],
) -> (String, std::sync::mpsc::Receiver<Captured>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback port");
    let port = listener.local_addr().unwrap().port();
    let (tx, rx) = std::sync::mpsc::channel();
    let status_line = format!("HTTP/1.1 {status} X");
    let ct = content_type.to_string();
    let body = body.to_vec();

    std::thread::spawn(move || {
        let (stream, _) = listener.accept().expect("one connection");
        let captured = read_request(&stream);
        let mut stream = stream;
        let _ = write!(
            stream,
            "{status_line}\r\nContent-Type: {ct}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        let _ = stream.write_all(&body);
        let _ = stream.flush();
        let _ = tx.send(captured);
    });

    (format!("http://127.0.0.1:{port}"), rx)
}

fn read_request(stream: &TcpStream) -> Captured {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();

    let mut headers = Vec::new();
    let mut length = 0usize;
    loop {
        let mut header = String::new();
        reader.read_line(&mut header).unwrap();
        let header = header.trim_end().to_string();
        if header.is_empty() {
            break;
        }
        if let Some(v) = header.to_ascii_lowercase().strip_prefix("content-length:") {
            length = v.trim().parse().unwrap_or(0);
        }
        headers.push(header);
    }

    let mut body = vec![0u8; length];
    if length > 0 {
        reader.read_exact(&mut body).unwrap();
    }
    Captured {
        line: line.trim_end().to_string(),
        headers,
        body: String::from_utf8_lossy(&body).to_string(),
    }
}

fn header<'a>(c: &'a Captured, name: &str) -> Option<&'a str> {
    let name = format!("{}:", name.to_ascii_lowercase());
    c.headers
        .iter()
        .find(|h| h.to_ascii_lowercase().starts_with(&name))
        .map(|h| h[name.len()..].trim())
}

/// The two limits are bounds on how much of a reply is read, and a bound
/// nothing asserts is a bound every arithmetic mutation of it survives.
///
/// The page limit has to clear this corpus's largest pages, which is what
/// the comment above it claims and what `ureq`'s 10 MB default does not.
#[test]
fn the_read_limits_are_the_sizes_the_comments_claim() {
    assert_eq!(MAX_PAGE_BYTES, 536_870_912, "512 MiB");
    assert_eq!(MAX_REPLY_BYTES, 16_777_216, "16 MiB");
    // Through bindings rather than as literal constant expressions:
    // `assert!` on a wholly-constant condition is `clippy::assertions_on_constants`,
    // and its suggested `const { assert!(…) }` would move the check to
    // compile time — which sounds better and is worse here, because a
    // mutated constant would then fail to *build* and be reported as an
    // unviable mutant rather than a caught one.
    let largest_corpus_page: u64 = 430 * 1024 * 1024;
    let (page_limit, reply_limit) = (MAX_PAGE_BYTES, MAX_REPLY_BYTES);
    assert!(
        page_limit > largest_corpus_page,
        "the corpus reaches 430 MB a page; ureq's 10 MB default would truncate one"
    );
    assert!(reply_limit < page_limit, "a metadata reply is not an image");
}

/// `url` joins, `bearer` spells the header. A wrong `url` sends every request
/// to the wrong place while a wrong `bearer` fails every one.
///
/// The trailing-slash trim is the part with judgement in it: `new` takes a
/// configured base that a person typed, and paths already start with `/`.
#[test]
fn the_base_url_is_joined_without_doubling_the_slash() {
    let t = UreqTransport::new("http://stump.example:10801/", "sekrit");
    assert_eq!(
        t.url("/api/graphql"),
        "http://stump.example:10801/api/graphql"
    );
    assert_eq!(t.bearer(), "Bearer sekrit");

    let untrimmed = UreqTransport::new("http://stump.example:10801", "k");
    assert_eq!(
        untrimmed.url("/x"),
        "http://stump.example:10801/x",
        "a base with no trailing slash joins the same way"
    );
}

/// What actually goes out on the wire, against a real socket.
///
/// Everything else in `stump` runs against `FakeTransport`. This asserts the
/// four things the configuration is for: the path is below the base, the
/// bearer token is attached, the body is sent as typed, and the reply is
/// handed back rather than invented.
#[test]
fn post_json_sends_the_body_with_a_bearer_and_returns_the_reply() {
    let (base, rx) = serve_once(200, "application/json", br#"{"data":{"ok":true}}"#);
    let t = UreqTransport::new(base, "sekrit");

    let got = t
        .post_json("/api/graphql", r#"{"query":"x"}"#)
        .expect("the local server answers");

    assert_eq!(got, br#"{"data":{"ok":true}}"#.to_vec());
    let sent = rx.recv().expect("the server captured a request");
    assert_eq!(sent.line, "POST /api/graphql HTTP/1.1");
    assert_eq!(sent.body, r#"{"query":"x"}"#);
    assert_eq!(header(&sent, "authorization"), Some("Bearer sekrit"));
    assert_eq!(header(&sent, "content-type"), Some("application/json"));
}

/// A page fetch returns its status, its type and its bytes — all three,
/// and the status *as a value*.
#[test]
fn get_bytes_returns_the_status_content_type_and_body() {
    let (base, rx) = serve_once(200, "image/jpeg", &[0xFF, 0xD8, 0xFF, 0xE0]);
    let t = UreqTransport::new(base, "k");

    let (status, content_type, bytes) = t.get_bytes("/api/book/1/page/2").expect("answered");

    assert_eq!(status, 200);
    assert_eq!(content_type, "image/jpeg");
    assert_eq!(bytes, vec![0xFF, 0xD8, 0xFF, 0xE0]);
    let sent = rx.recv().expect("captured");
    assert_eq!(sent.line, "GET /api/book/1/page/2 HTTP/1.1");
    assert_eq!(header(&sent, "authorization"), Some("Bearer k"));
}

/// The one piece of judgement in `get_bytes`'s configuration:
/// `http_status_as_error(false)`, so a 404 from a page route comes back as
/// the number 404 rather than as a transport error. The caller says "this
/// book has no page N" better than an error string could — and without
/// this, `composite` would read a missing page as Stump being *down* and
/// trip the cooldown latch.
#[test]
fn a_404_is_an_answer_rather_than_a_transport_error() {
    let (base, _rx) = serve_once(404, "text/plain", b"no such page");
    let t = UreqTransport::new(base, "k");

    let (status, _, body) = t
        .get_bytes("/api/book/1/page/999")
        .expect("a 404 is returned, not raised");

    assert_eq!(status, 404);
    assert_eq!(body, b"no such page".to_vec());
}

/// A reply with no `Content-Type` gets the generic one rather than an
/// empty string, which would reach a browser as a header it cannot use.
#[test]
fn a_reply_with_no_content_type_falls_back_to_octet_stream() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let _ = read_request(&stream);
        let _ =
            stream.write_all(b"HTTP/1.1 200 X\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi");
    });

    let t = UreqTransport::new(format!("http://127.0.0.1:{port}"), "k");
    let (_, content_type, _) = t.get_bytes("/x").expect("answered");

    assert_eq!(content_type, "application/octet-stream");
}

/// What [`serve_connections`] does with a request it has read.
enum Does {
    Answer,
    /// Closes the connection with no answer, as a request meets that crosses
    /// the instance's own close.
    Close,
    /// Neither answers nor closes, as a path that has gone silent looks.
    Nothing,
}

/// A loopback server that keeps each connection open and does `on(c, r)` with
/// request `r` of connection `c`, both counted from 0, answering `body`. It
/// counts the connections it accepts.
///
/// The accept loop outlives the test, parked in `accept` until the process
/// ends: a test cannot say how many connections a transport will open, which
/// is the thing counted.
fn serve_connections(
    body: &'static [u8],
    on: fn(usize, usize) -> Does,
) -> (String, std::sync::Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback port");
    let port = listener.local_addr().unwrap().port();
    let accepted = std::sync::Arc::new(AtomicUsize::new(0));
    let counted = std::sync::Arc::clone(&accepted);

    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            // Counted before the first reply, so a request that has been
            // answered is one whose connection is in the count.
            let connection = counted.fetch_add(1, Ordering::SeqCst);
            std::thread::spawn(move || {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut request = 0;
                while let Some(length) = next_request(&mut reader) {
                    let mut sent = vec![0u8; length];
                    if reader.read_exact(&mut sent).is_err() {
                        return;
                    }
                    match on(connection, request) {
                        Does::Answer => {}
                        Does::Close => return,
                        Does::Nothing => continue,
                    }
                    request += 1;
                    let _ = write!(
                        stream,
                        "HTTP/1.1 200 X\r\nContent-Type: text/plain\r\nContent-Length: {}\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(body);
                    let _ = stream.flush();
                }
            });
        }
    });

    (format!("http://127.0.0.1:{port}"), accepted)
}

/// The next request's head read off `reader`, as its body's length; `None`
/// once the client has closed the connection.
fn next_request(reader: &mut BufReader<TcpStream>) -> Option<usize> {
    let mut length = 0;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).ok()? == 0 {
            return None;
        }
        if line.trim_end().is_empty() {
            return Some(length);
        }
        if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = v.trim().parse().unwrap_or(0);
        }
    }
}

/// One transport is one agent, so a page fetched after another travels the
/// connection the first left open: a reader turning pages through Stump pays
/// the TCP and TLS handshakes once, not once a page. `ureq`'s free functions
/// each run on an agent of their own, whose connection closes with it.
///
/// Counted at the server, as connections accepted, not timed.
#[test]
fn requests_after_the_first_reuse_its_connection() {
    let (base, accepted) = serve_connections(b"page", |_, _| Does::Answer);
    let t = UreqTransport::new(base, "k");

    for page in 1..=3 {
        let (status, _, bytes) = t
            .get_bytes(&format!("/api/book/1/page/{page}"))
            .expect("answered");
        assert_eq!((status, bytes.as_slice()), (200, b"page".as_slice()));
    }
    let reply = t
        .post_json("/api/graphql", r#"{"query":"x"}"#)
        .expect("answered");
    assert_eq!(reply, b"page".to_vec());

    assert_eq!(
        accepted.load(Ordering::SeqCst),
        1,
        "three page fetches and a query opened a connection apiece"
    );
}

/// A connection the instance closes as a request reaches it is no sign that
/// the instance is down: the request is sent again on a connection of its own.
/// Without that a page fetched after a pause is a transport failure, which
/// sends every page to disk for `composite::DOWN_COOLDOWN`, and a query lost
/// so ends the resolving of its work.
#[test]
fn a_request_lost_with_its_pooled_connection_is_sent_again_on_a_new_one() {
    let first_answers_once = |connection, request| match (connection, request) {
        (0, 1) => Does::Close,
        _ => Does::Answer,
    };

    let (base, accepted) = serve_connections(b"page", first_answers_once);
    let t = UreqTransport::new(base, "k");
    t.get_bytes("/api/book/1/page/1").expect("answered");
    let (status, _, bytes) = t.get_bytes("/api/book/1/page/2").expect("sent again");
    assert_eq!((status, bytes.as_slice()), (200, b"page".as_slice()));
    assert_eq!(accepted.load(Ordering::SeqCst), 2, "a page");

    let (base, accepted) = serve_connections(b"page", first_answers_once);
    let t = UreqTransport::new(base, "k");
    t.get_bytes("/api/book/1/page/1").expect("answered");
    let reply = t
        .post_json("/api/graphql", r#"{"query":"x"}"#)
        .expect("sent again");
    assert_eq!(reply, b"page".to_vec());
    assert_eq!(accepted.load(Ordering::SeqCst), 2, "a query");
}

/// The second connection is the last: an instance that drops every one is
/// down, and the caller is told so.
#[test]
fn a_request_is_sent_again_only_once() {
    let (base, accepted) = serve_connections(b"page", |_, _| Does::Close);
    let t = UreqTransport::new(base, "k");

    let lost = t.get_bytes("/api/book/1/page/1");

    assert!(lost.is_err(), "nothing was answered: {lost:?}");
    assert_eq!(accepted.load(Ordering::SeqCst), 2);
}

/// Makes `t`'s shared agent older by `by`, as that much time would.
fn grow_older(t: &UreqTransport, by: Duration) {
    let mut shared = t.shared.lock().unwrap();
    shared.made = shared.made.checked_sub(by).expect("an instant");
}

/// A server whose first connection answers one request and then nothing more,
/// and is never closed, so a second request on it waits out its whole timeout.
fn serve_going_silent() -> (String, std::sync::Arc<AtomicUsize>) {
    serve_connections(b"page", |connection, request| match (connection, request) {
        (0, 1) => Does::Nothing,
        _ => Does::Answer,
    })
}

/// After a pause of [`MAX_AGENT_AGE`] a request opens a connection of its own.
#[test]
fn a_request_after_a_long_pause_takes_no_pooled_connection() {
    let (base, accepted) = serve_going_silent();
    let t = UreqTransport::new(base, "k");
    t.get_bytes("/api/book/1/page/1").expect("answered");

    grow_older(&t, MAX_AGENT_AGE);
    let (status, _, bytes) = t
        .get_bytes("/api/book/1/page/2")
        .expect("answered on a connection of its own");

    assert_eq!((status, bytes.as_slice()), (200, b"page".as_slice()));
    assert_eq!(accepted.load(Ordering::SeqCst), 2);
}

/// Nor does one that arrives right behind it. The second here is sent once the
/// first has begun and before it has reached a pool, which is where `ureq`
/// looks the host up.
#[test]
fn a_request_behind_the_first_after_a_long_pause_takes_no_pooled_connection() {
    let (base, _) = serve_going_silent();
    let t = UreqTransport::new(base, "k");
    t.get_bytes("/api/book/1/page/1").expect("answered");

    grow_older(&t, MAX_AGENT_AGE);
    let first = t.answered(Duration::from_secs(GET_TIMEOUT_SECONDS), |agent, _| {
        t.get_bytes("/api/book/1/page/3")
            .expect("the second is answered on a connection opened since the pause");
        agent.get(t.url("/api/book/1/page/2")).call()
    });

    assert_eq!(first.expect("the first is answered").status(), 200);
}

/// The agent that replaces an old one is shared as the old one was: the first
/// request on it opens a connection and the later ones travel it.
#[test]
fn requests_after_a_replacement_share_the_new_agents_connection() {
    let (base, accepted) = serve_connections(b"page", |_, _| Does::Answer);
    let t = UreqTransport::new(base, "k");
    t.get_bytes("/api/book/1/page/1").expect("answered");

    grow_older(&t, MAX_AGENT_AGE);
    for page in 2..=4 {
        t.get_bytes(&format!("/api/book/1/page/{page}"))
            .expect("answered");
    }

    assert_eq!(accepted.load(Ordering::SeqCst), 2);
}

/// Requests that keep coming do not keep an old agent: no two here are
/// [`MAX_AGENT_AGE`] apart, and the last still opens a connection of its own.
#[test]
fn steady_requests_do_not_keep_an_old_agents_pool() {
    let (base, accepted) = serve_connections(b"page", |_, _| Does::Answer);
    let t = UreqTransport::new(base, "k");
    t.get_bytes("/api/book/1/page/1").expect("answered");

    for page in 2..=4 {
        grow_older(&t, MAX_AGENT_AGE / 3);
        t.get_bytes(&format!("/api/book/1/page/{page}"))
            .expect("answered");
    }

    assert_eq!(accepted.load(Ordering::SeqCst), 2);
}

/// The connection a lost request is sent again on is not another of the pool's:
/// two were left open here, and the instance closes each as a request reaches it.
#[test]
fn a_request_sent_again_takes_no_pooled_connection() {
    let (base, accepted) =
        serve_connections(b"page", |connection, request| match (connection, request) {
            (0 | 1, 1) => Does::Close,
            _ => Does::Answer,
        });
    let t = UreqTransport::new(base, "k");
    // The first answer's body is not read before the second request is sent, so
    // its connection is not in the pool and the second opens another.
    let first = t.answered(Duration::from_secs(GET_TIMEOUT_SECONDS), |agent, _| {
        let first = agent.get(t.url("/api/book/1/page/1")).call();
        t.get_bytes("/api/book/1/page/2").expect("answered");
        first
    });
    let body = first.expect("answered").body_mut().read_to_vec();
    assert_eq!(body.expect("read"), b"page".to_vec());
    assert_eq!(accepted.load(Ordering::SeqCst), 2, "both are left open");

    let (status, _, bytes) = t.get_bytes("/api/book/1/page/3").expect("sent again");

    assert_eq!((status, bytes.as_slice()), (200, b"page".as_slice()));
    assert_eq!(accepted.load(Ordering::SeqCst), 3);
}

/// Sent twice, a request still has the one timeout: `composite::DOWN_COOLDOWN`
/// is set against it. The second attempt has what the first left.
#[test]
fn a_request_sent_again_has_only_the_time_that_is_left() {
    let t = UreqTransport::new("http://127.0.0.1:1", "k");
    let whole = Duration::from_secs(GET_TIMEOUT_SECONDS);
    let spent = Duration::from_millis(20);
    let given = std::cell::RefCell::new(Vec::new());

    let lost = t.answered(whole, |_, timeout| {
        given.borrow_mut().push(timeout);
        std::thread::sleep(spent);
        Err(ureq::Error::Io(std::io::ErrorKind::ConnectionReset.into()))
    });

    assert!(lost.is_err());
    let given = given.into_inner();
    assert_eq!((given.len(), given[0]), (2, whole));
    assert!(given[1] <= whole.checked_sub(spent).unwrap(), "{given:?}");
}
