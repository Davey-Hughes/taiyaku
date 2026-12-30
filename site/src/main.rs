use std::{
    env::{self, VarError},
    error::Error,
    net::SocketAddr,
    process::ExitCode,
    time::Duration,
};
use taiyaku_site::server::router;
use tokio::{
    net::TcpListener,
    signal::unix::{SignalKind, signal},
    sync::oneshot,
    time::sleep,
};

const DEFAULT_ADDR: &str = "127.0.0.1:4100";

/// How long open requests may take to finish after a stop signal. `docker stop` kills the
/// server after 10 s, which a client that never finishes its request would otherwise use up.
const STOP_LIMIT: Duration = Duration::from_secs(3);

#[tokio::main]
async fn main() -> ExitCode {
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("taiyaku-site: {error}");
            ExitCode::FAILURE
        }
    }
}

async fn run() -> Result<(), Box<dyn Error>> {
    let addr = setting("SITE_ADDR")?.unwrap_or_else(|| DEFAULT_ADDR.to_owned());
    let addr: SocketAddr = addr
        .parse()
        .map_err(|error| format!("SITE_ADDR: {error}: {addr:?}"))?;

    // As process 1 in a container, the server would ignore a stop it has no handler for.
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let (stopping, stopped) = oneshot::channel();
    let stop = async move {
        tokio::select! {
            _ = terminate.recv() => {}
            _ = interrupt.recv() => {}
        }
        // Nobody listens any more once the server has ended by itself.
        let _ = stopping.send(());
    };
    let limit = async move {
        let _ = stopped.await;
        sleep(STOP_LIMIT).await;
    };

    let listener = TcpListener::bind(addr)
        .await
        .map_err(|error| format!("cannot listen on {addr}: {error}"))?;
    println!("listening on http://{}", listener.local_addr()?);
    let server = axum::serve(listener, router()).with_graceful_shutdown(stop);
    tokio::select! {
        ended = server => ended?,
        () = limit => {}
    }
    Ok(())
}

/// An environment variable, or `None` when it is not set. One that is not UTF-8 is an
/// error rather than unset, so a mistake in it does not pass in silence.
fn setting(name: &str) -> Result<Option<String>, String> {
    match env::var(name) {
        Ok(value) => Ok(Some(value)),
        Err(VarError::NotPresent) => Ok(None),
        Err(error) => Err(format!("{name}: {error}")),
    }
}
