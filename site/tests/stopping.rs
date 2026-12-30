use std::{
    io::{BufRead, BufReader, Read, Write},
    net::TcpStream,
    process::{Command, Stdio},
    thread::sleep,
    time::{Duration, Instant},
};

/// Above the 3 s that the server gives open requests, and below the 10 s after which
/// `docker stop` kills it.
const LIMIT: Duration = Duration::from_secs(7);

/// Process 1 in a container ignores a signal it has no handler for, so without one
/// `docker stop` waits out its timeout and kills the server. A client that never finishes
/// its request must not hold the server up for that long either.
#[test]
fn a_stop_signal_ends_the_server_cleanly() {
    for signal in ["TERM", "INT"] {
        let mut server = Command::new(env!("CARGO_BIN_EXE_taiyaku-site"))
            .env("SITE_ADDR", "127.0.0.1:0")
            .stdout(Stdio::piped())
            .spawn()
            .expect("the server starts");
        let mut line = String::new();
        BufReader::new(server.stdout.take().expect("its output"))
            .read_line(&mut line)
            .expect("a line of output");
        let addr = line
            .trim()
            .strip_prefix("listening on http://")
            .expect("an address");
        // One client that connects and sends nothing, and one that stops halfway through
        // its request.
        let _silent = TcpStream::connect(addr).expect("a connection");
        let mut half = TcpStream::connect(addr).expect("a connection");
        half.write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n")
            .expect("half a request is sent");
        // Connections are accepted in order, so an answer on a later one means that the
        // server has the first two.
        let mut whole = TcpStream::connect(addr).expect("a connection");
        whole
            .write_all(b"GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .expect("a request is sent");
        let mut answer = String::new();
        whole.read_to_string(&mut answer).expect("an answer");
        assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");

        // Through the shell, whose own `kill` is there on a system without procps.
        let sent = Command::new("sh")
            .args(["-c", &format!("kill -{signal} {}", server.id())])
            .status()
            .expect("a shell");
        assert!(sent.success(), "SIG{signal} was not sent");

        let deadline = Instant::now() + LIMIT;
        let status = loop {
            if let Some(status) = server.try_wait().expect("a status") {
                break status;
            }
            if Instant::now() > deadline {
                server.kill().expect("the server is killed");
                panic!("still running {LIMIT:?} after SIG{signal}");
            }
            sleep(Duration::from_millis(10));
        };
        assert!(status.success(), "SIG{signal}: {status}");
    }
}
