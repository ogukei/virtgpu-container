//! HTTP/1.1 over unix sockets (podman's Docker-compatible API, gvproxy's host API).

use std::path::Path;

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use tokio::net::UnixStream;

use crate::ui::{Context, Result};

async fn send(
    sock: &Path,
    method: Method,
    path: &str,
    body: Option<Vec<u8>>,
) -> Result<Response<Incoming>> {
    let stream = UnixStream::connect(sock)
        .await
        .ctx(format!("connect {}", sock.display()))?;
    let (mut sender, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .ctx(format!("handshake {}", sock.display()))?;
    tokio::spawn(async move {
        let _ = conn.await;
    });
    let mut req = Request::builder()
        .method(method)
        .uri(path)
        .header("Host", "d");
    if body.is_some() {
        req = req.header("Content-Type", "application/json");
    }
    let req = req
        .body(Full::new(Bytes::from(body.unwrap_or_default())))
        .ctx("building request")?;
    sender.send_request(req).await.ctx(path)
}

/// A complete request: status and the whole body.
pub async fn call(
    sock: &Path,
    method: Method,
    path: &str,
    body: Option<Vec<u8>>,
) -> Result<(StatusCode, Bytes)> {
    let resp = send(sock, method, path, body).await?;
    let status = resp.status();
    let bytes = resp
        .into_body()
        .collect()
        .await
        .ctx(format!("reading {path}"))?
        .to_bytes();
    Ok((status, bytes))
}

/// A streaming GET (the events endpoint): the response with its body still open.
pub async fn stream(sock: &Path, path: &str) -> Result<Response<Incoming>> {
    send(sock, Method::GET, path, None).await
}

/// Percent-encode a query value.
pub fn query_escape(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escape() {
        assert_eq!(
            query_escape(r#"{"a":["b"]}"#),
            "%7B%22a%22%3A%5B%22b%22%5D%7D"
        );
    }
}
