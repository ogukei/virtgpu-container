//! port-forwarder <podman.sock> <gvproxy.sock> <vm-ip>
//!
//! Make `docker run -p HOST:GUEST` reach the Mac. The guest's podman knows nothing about the
//! host, so this watches the Docker-compatible events stream on the VM's API socket and asks
//! gvproxy (host-side unix API, no token needed) to expose / unexpose 127.0.0.1:HOST ->
//! VM_IP:HOST. Published ports are only ever bound on the loopback address.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use http_body_util::BodyExt;
use hyper::Method;
use serde_json::{Value, json};
use tokio::signal::unix::{SignalKind, signal};

use crate::kit::http;
use crate::ui::{Context, Result, bail};

fn say(msg: impl std::fmt::Display) {
    eprintln!("virtgpu-container forwarder: {msg}");
}

fn short(id: &str) -> &str {
    id.get(..12).unwrap_or(id)
}

/// Ports the guest may take on the Mac's loopback: not the privileged ones.
fn port_allowed(p: &str) -> bool {
    !p.is_empty()
        && p.bytes().all(|b| b.is_ascii_digit())
        && p.parse::<u32>().is_ok_and(|n| (1024..=65535).contains(&n))
}

/// (protocol, host port) pairs a container publishes, from `NetworkSettings.Ports`.
fn published(inspect: &Value) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let Some(ports) = inspect
        .pointer("/NetworkSettings/Ports")
        .and_then(Value::as_object)
    else {
        return out;
    };
    for (spec, bindings) in ports {
        let proto = if spec.ends_with("/udp") { "udp" } else { "tcp" };
        for b in bindings.as_array().into_iter().flatten() {
            if let Some(port) = b
                .get("HostPort")
                .and_then(Value::as_str)
                .filter(|p| !p.is_empty())
            {
                out.push((proto.to_owned(), port.to_owned()));
            }
        }
    }
    out
}

/// The events stream is a sequence of JSON objects: take every complete one off the front of
/// `buf`, leaving a partial object (if any) for the next chunk.
fn take_events(buf: &mut Vec<u8>) -> Result<Vec<Value>> {
    let mut events = Vec::new();
    let mut it = serde_json::Deserializer::from_slice(buf).into_iter::<Value>();
    let mut used = 0;
    loop {
        match it.next() {
            Some(Ok(ev)) => {
                used = it.byte_offset();
                events.push(ev);
            }
            Some(Err(e)) if e.is_eof() => break,
            Some(Err(e)) => bail!("events stream: {e}"),
            None => {
                used = buf.len();
                break;
            }
        }
    }
    buf.drain(..used.min(buf.len()));
    Ok(events)
}

struct Forwarder {
    podman: PathBuf,
    gvproxy: PathBuf,
    vm_ip: String,
    /// "proto:port" -> container id
    exposed: HashMap<String, String>,
}

impl Forwarder {
    async fn container_ports(&self, id: &str) -> Result<Vec<(String, String)>> {
        let (status, body) = http::call(
            &self.podman,
            Method::GET,
            &format!("/containers/{id}/json"),
            None,
        )
        .await?;
        if !status.is_success() {
            bail!("inspect {}: {status}", short(id));
        }
        let v: Value = serde_json::from_slice(&body).ctx("inspect JSON")?;
        Ok(published(&v))
    }

    async fn gvproxy_post(&self, path: &str, body: Value) -> Result<()> {
        let (status, resp) = http::call(
            &self.gvproxy,
            Method::POST,
            &format!("/services/forwarder/{path}"),
            Some(body.to_string().into_bytes()),
        )
        .await?;
        if !status.is_success() {
            bail!("{path}: {status} {}", String::from_utf8_lossy(&resp).trim());
        }
        Ok(())
    }

    async fn expose(&mut self, id: &str, ports: Vec<(String, String)>) {
        for (proto, port) in ports {
            if !port_allowed(&port) {
                say(format!(
                    "refusing to publish host port {port} for container {} (ports below 1024 are not forwarded)",
                    short(id)
                ));
                continue;
            }
            let key = format!("{proto}:{port}");
            if self.exposed.contains_key(&key) {
                continue;
            }
            let req = json!({
                "local": format!("127.0.0.1:{port}"),
                "remote": format!("{}:{port}", self.vm_ip),
                "protocol": proto,
            });
            match self.gvproxy_post("expose", req).await {
                Ok(()) => {
                    self.exposed.insert(key, id.to_owned());
                    say(format!(
                        "published 127.0.0.1:{port}/{proto} -> {} (container {})",
                        self.vm_ip,
                        short(id)
                    ));
                }
                Err(e) => say(format!("expose {key} for {}: {e}", short(id))),
            }
        }
    }

    async fn unexpose_container(&mut self, id: &str) {
        let keys: Vec<String> = self
            .exposed
            .iter()
            .filter(|(_, owner)| owner.as_str() == id)
            .map(|(k, _)| k.clone())
            .collect();
        for key in keys {
            let Some((proto, port)) = key.split_once(':') else {
                continue;
            };
            let req = json!({"local": format!("127.0.0.1:{port}"), "protocol": proto});
            if let Err(e) = self.gvproxy_post("unexpose", req).await {
                say(format!("unexpose {key}: {e}"));
            }
            say(format!(
                "unpublished 127.0.0.1:{port}/{proto} (container {})",
                short(id)
            ));
            self.exposed.remove(&key);
        }
    }

    /// Expose the ports of every running container; drop forwards of containers that are gone.
    async fn reconcile(&mut self) -> Result<()> {
        let (status, body) =
            http::call(&self.podman, Method::GET, "/containers/json", None).await?;
        if !status.is_success() {
            bail!("list containers: {status}");
        }
        let list: Value = serde_json::from_slice(&body).ctx("container list JSON")?;
        let ids: Vec<String> = list
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|c| c.get("Id").and_then(Value::as_str).map(str::to_owned))
            .collect();
        for id in &ids {
            if let Ok(ports) = self.container_ports(id).await {
                self.expose(id, ports).await;
            }
        }
        let gone: Vec<String> = self
            .exposed
            .values()
            .filter(|owner| !ids.contains(owner))
            .cloned()
            .collect();
        for id in gone {
            self.unexpose_container(&id).await;
        }
        Ok(())
    }

    async fn handle(&mut self, ev: &Value) {
        let action = ev
            .get("Action")
            .and_then(Value::as_str)
            .or_else(|| ev.get("status").and_then(Value::as_str))
            .unwrap_or_default();
        let Some(id) = ev
            .get("id")
            .and_then(Value::as_str)
            .or_else(|| ev.pointer("/Actor/ID").and_then(Value::as_str))
        else {
            return;
        };
        let id = id.to_owned();
        match action {
            "start" => {
                if let Ok(ports) = self.container_ports(&id).await {
                    self.expose(&id, ports).await;
                }
            }
            "die" | "stop" | "kill" | "remove" => self.unexpose_container(&id).await,
            _ => {}
        }
    }

    /// Follow the events stream until it ends.
    async fn watch(&mut self) -> Result<()> {
        let filters = http::query_escape(
            r#"{"type":["container"],"event":["start","die","stop","kill","remove"]}"#,
        );
        let resp = http::stream(&self.podman, &format!("/events?filters={filters}")).await?;
        if !resp.status().is_success() {
            bail!("events: {}", resp.status());
        }
        let mut body = resp.into_body();
        let mut buf: Vec<u8> = Vec::new();
        while let Some(frame) = body.frame().await {
            let frame = frame.ctx("events stream")?;
            let Some(data) = frame.data_ref() else {
                continue;
            };
            buf.extend_from_slice(data);
            for ev in take_events(&mut buf)? {
                self.handle(&ev).await;
            }
        }
        bail!("events stream ended")
    }
}

pub async fn run(podman: &Path, gvproxy: &Path, vm_ip: &str) -> Result<()> {
    let mut f = Forwarder {
        podman: podman.to_path_buf(),
        gvproxy: gvproxy.to_path_buf(),
        vm_ip: vm_ip.to_owned(),
        exposed: HashMap::new(),
    };
    let mut term = signal(SignalKind::terminate()).ctx("SIGTERM handler")?;
    let mut int = signal(SignalKind::interrupt()).ctx("SIGINT handler")?;
    say(format!(
        "{} -> gvproxy {} (published ports bind on 127.0.0.1)",
        podman.display(),
        gvproxy.display()
    ));
    loop {
        let cycle = async {
            match f.reconcile().await {
                Err(e) => say(format!("reconcile: {e} (retrying)")),
                Ok(()) => {
                    if let Err(e) = f.watch().await {
                        say(format!("{e} (reconnecting)"));
                    }
                }
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        };
        tokio::select! {
            () = cycle => {}
            _ = term.recv() => break,
            _ = int.recv() => break,
        }
    }
    // leave gvproxy's forwards in place: `virtgpu-container down` stops gvproxy anyway
    say("stopped");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ports() {
        assert!(port_allowed("8080"));
        assert!(port_allowed("1024"));
        assert!(!port_allowed("80"));
        assert!(!port_allowed("65536"));
        assert!(!port_allowed("8o80"));
        assert!(!port_allowed(""));
    }

    #[test]
    fn short_ids() {
        assert_eq!(short("0123456789abcdef"), "0123456789ab");
        assert_eq!(short("abc"), "abc");
    }

    #[test]
    fn published_from_inspect() {
        let v = json!({"NetworkSettings": {"Ports": {
            "8080/tcp": [{"HostIp": "", "HostPort": "8080"}],
            "53/udp": [{"HostIp": "0.0.0.0", "HostPort": "5353"}],
            "9000/tcp": null
        }}});
        let mut p = published(&v);
        p.sort();
        assert_eq!(
            p,
            vec![
                ("tcp".to_owned(), "8080".to_owned()),
                ("udp".to_owned(), "5353".to_owned())
            ]
        );
    }

    #[test]
    fn events_split_across_chunks() {
        let mut buf = br#"{"Action":"start","id":"a"}  {"Action":"die","#.to_vec();
        let evs = take_events(&mut buf).unwrap_or_default();
        assert_eq!(evs.len(), 1);
        assert_eq!(buf, br#"  {"Action":"die","#.to_vec());
        buf.extend_from_slice(br#""id":"a"}"#);
        buf.push(b'\n');
        let evs = take_events(&mut buf).unwrap_or_default();
        assert_eq!(
            evs.first()
                .and_then(|e| e.get("Action"))
                .and_then(Value::as_str),
            Some("die")
        );
        assert!(buf.is_empty());
        let mut bad = b"{]".to_vec();
        assert!(take_events(&mut bad).is_err());
    }
}
