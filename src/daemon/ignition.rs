//! serve-ignition <unix-socket> <ignition.json>
//!
//! Serve the Ignition JSON over HTTP on a unix socket. krunkit exposes the socket to the guest as
//! vsock port 1024; Fedora CoreOS (applehv) fetches its Ignition config from there on first boot.
//! Every request path returns the file. Runs until SIGTERM/SIGINT.

use std::convert::Infallible;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use bytes::Bytes;
use http_body_util::Full;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Request, Response};
use hyper_util::rt::TokioIo;
use tokio::net::UnixListener;
use tokio::signal::unix::{SignalKind, signal};

use crate::ui::{Context, Result};

pub async fn serve(sock: &Path, file: &Path) -> Result<()> {
    let body = Bytes::from(fs::read(file).ctx(format!("reading {}", file.display()))?);
    match fs::remove_file(sock) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
            return Err(e).ctx(format!("removing {}", sock.display()));
        }
        _ => {}
    }
    let listener = UnixListener::bind(sock).ctx(format!("listening on {}", sock.display()))?;
    fs::set_permissions(sock, fs::Permissions::from_mode(0o600)).ctx("chmod the socket")?;
    let mut term = signal(SignalKind::terminate()).ctx("SIGTERM handler")?;
    let mut int = signal(SignalKind::interrupt()).ctx("SIGINT handler")?;
    eprintln!(
        "virtgpu-container ignition: serving {} ({} bytes) on {}",
        file.display(),
        body.len(),
        sock.display()
    );
    loop {
        tokio::select! {
            accepted = listener.accept() => {
                let Ok((stream, _)) = accepted else { continue };
                let body = body.clone();
                tokio::spawn(async move {
                    let service = service_fn(move |req: Request<hyper::body::Incoming>| {
                        let body = body.clone();
                        async move {
                            eprintln!("virtgpu-container ignition: {} {} -> {} bytes", req.method(), req.uri().path(), body.len());
                            let resp = Response::builder()
                                .header("Content-Type", "application/json")
                                .body(Full::new(body))
                                .unwrap_or_default();
                            Ok::<_, Infallible>(resp)
                        }
                    });
                    let _ = http1::Builder::new().serve_connection(TokioIo::new(stream), service).await;
                });
            }
            _ = term.recv() => break,
            _ = int.recv() => break,
        }
    }
    let _ = fs::remove_file(sock);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kit::http;
    use hyper::Method;

    #[test]
    fn serves_the_file_on_any_path() {
        let dir =
            std::env::temp_dir().join(format!("virtgpu-container-ign-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let sock = dir.join("ign.sock");
        let file = dir.join("ignition.json");
        let _ = fs::write(&file, b"{\"ignition\":{}}\n");
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
        let Ok(rt) = rt else { return };
        let got = rt.block_on(async {
            let server = tokio::spawn({
                let (sock, file) = (sock.clone(), file.clone());
                async move { serve(&sock, &file).await }
            });
            for _ in 0..50 {
                if sock.exists() {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
            let r = http::call(&sock, Method::GET, "/config", None).await;
            server.abort();
            r
        });
        let _ = fs::remove_dir_all(&dir);
        let (status, body) = got.unwrap_or_default();
        assert!(status.is_success());
        assert_eq!(&body[..], b"{\"ignition\":{}}\n");
    }
}
