//! port-forwarder <podman.sock> <gvproxy.sock> <vm-ip> <allowed-ports file>
//!
//! Make `docker run -p HOST:GUEST` reach the Mac. The guest's podman knows nothing about the
//! host, so this watches the Docker-compatible events stream on the VM's API socket and asks
//! gvproxy (host-side unix API, no token needed) to expose / unexpose 127.0.0.1:HOST ->
//! VM_IP:HOST. A port listed in the allowed-ports file (`network port allow`) is bound on all of
//! the Mac's addresses instead. The address is chosen here, from that file alone: what the
//! container asked for (`-p 0.0.0.0:...`) plays no part, since podman reports 0.0.0.0 for a
//! port published without an address as well.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use http_body_util::BodyExt;
use hyper::Method;
use serde_json::{Value, json};
use tokio::signal::unix::{Signal, SignalKind, signal};

use crate::kit::{http, network};
use crate::ui::{Context, Result, bail};

const LOOPBACK: &str = "127.0.0.1";
const ALL_ADDRESSES: &str = "0.0.0.0";

fn say(msg: impl std::fmt::Display) {
    eprintln!("virtgpu-container forwarder: {msg}");
}

fn short(id: &str) -> &str {
    id.get(..12).unwrap_or(id)
}

/// The Mac address that the forward of `port` listens on.
fn listen_host(allowed: &[u16], port: u16) -> &'static str {
    if allowed.contains(&port) {
        ALL_ADDRESSES
    } else {
        LOOPBACK
    }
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

/// A forward that gvproxy holds.
struct Forward {
    /// the container that publishes the port
    owner: String,
    /// the Mac address it listens on
    host: &'static str,
}

struct Forwarder {
    podman: PathBuf,
    gvproxy: PathBuf,
    vm_ip: String,
    /// the file of `network port allow`
    allowed: PathBuf,
    /// (protocol, host port) -> its forward
    exposed: HashMap<(String, u16), Forward>,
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

    /// Ask gvproxy for the forward of `key` on `host`, and record it.
    async fn expose_on(&mut self, id: &str, key: &(String, u16), host: &'static str) -> Result<()> {
        let (proto, port) = (&key.0, key.1);
        let req = json!({
            "local": format!("{host}:{port}"),
            "remote": format!("{}:{port}", self.vm_ip),
            "protocol": proto,
        });
        self.gvproxy_post("expose", req).await?;
        say(format!(
            "published {host}:{port}/{proto} -> {} (container {})",
            self.vm_ip,
            short(id)
        ));
        let owner = id.to_owned();
        self.exposed.insert(key.clone(), Forward { owner, host });
        Ok(())
    }

    async fn expose(&mut self, id: &str, ports: Vec<(String, String)>) {
        let allowed = network::read(&self.allowed);
        for (proto, port) in ports {
            let Some(port) = network::host_port(&port) else {
                say(format!(
                    "refusing to publish host port {port} for container {} (ports below 1024 are not forwarded)",
                    short(id)
                ));
                continue;
            };
            let key = (proto, port);
            if self.exposed.contains_key(&key) {
                continue;
            }
            let host = listen_host(&allowed, port);
            if let Err(e) = self.expose_on(id, &key, host).await {
                say(format!(
                    "expose {host}:{port}/{} for {}: {e}",
                    key.0,
                    short(id)
                ));
            }
        }
    }

    /// Take the forward of `key` away from gvproxy. It stays recorded when gvproxy fails to.
    async fn unexpose(&mut self, key: &(String, u16)) -> Result<()> {
        let Some(forward) = self.exposed.get(key) else {
            return Ok(());
        };
        let (proto, port, host) = (&key.0, key.1, forward.host);
        let req = json!({"local": format!("{host}:{port}"), "protocol": proto});
        self.gvproxy_post("unexpose", req).await?;
        say(format!(
            "unpublished {host}:{port}/{proto} (container {})",
            short(&forward.owner)
        ));
        self.exposed.remove(key);
        Ok(())
    }

    async fn unexpose_container(&mut self, id: &str) {
        let keys: Vec<(String, u16)> = self
            .exposed
            .iter()
            .filter(|(_, forward)| forward.owner == id)
            .map(|(key, _)| key.clone())
            .collect();
        for key in keys {
            if let Err(e) = self.unexpose(&key).await {
                // the container is gone: its port is free for the next one either way
                say(format!("unexpose {}/{}: {e}", key.1, key.0));
                self.exposed.remove(&key);
            }
        }
    }

    /// The allowed ports changed: move the forwards that listen on the address they no longer
    /// should. gvproxy closes the listener only; connections that are open stay until they end.
    ///
    /// A move that fails must not leave a port open that should be closed, nor take away a
    /// port that worked. A forward that gvproxy does not give up stays recorded where it is,
    /// and the next change tries again. A port that cannot be opened on all addresses (another
    /// program has it there) goes back to 127.0.0.1.
    async fn rebind(&mut self) {
        let allowed = network::read(&self.allowed);
        let moved: Vec<((String, u16), String)> = self
            .exposed
            .iter()
            .filter(|(key, forward)| forward.host != listen_host(&allowed, key.1))
            .map(|(key, forward)| (key.clone(), forward.owner.clone()))
            .collect();
        for (key, owner) in moved {
            let (host, port, proto) = (listen_host(&allowed, key.1), key.1, &key.0);
            if let Err(e) = self.unexpose(&key).await {
                say(format!("moving {port}/{proto} to {host}: {e}"));
                continue;
            }
            if let Err(e) = self.expose_on(&owner, &key, host).await {
                say(format!("moving {port}/{proto} to {host}: {e}"));
                if host == ALL_ADDRESSES
                    && let Err(e) = self.expose_on(&owner, &key, LOOPBACK).await
                {
                    say(format!("expose {LOOPBACK}:{port}/{proto}: {e}"));
                }
            }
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
            .map(|forward| forward.owner.clone())
            .filter(|owner| !ids.contains(owner))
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

    /// Follow the events stream until it ends, and the allowed ports as `hup` reports changes.
    async fn watch(&mut self, hup: &mut Signal) -> Result<()> {
        let filters = http::query_escape(
            r#"{"type":["container"],"event":["start","die","stop","kill","remove"]}"#,
        );
        let resp = http::stream(&self.podman, &format!("/events?filters={filters}")).await?;
        if !resp.status().is_success() {
            bail!("events: {}", resp.status());
        }
        let mut body = resp.into_body();
        let mut buf: Vec<u8> = Vec::new();
        loop {
            // Only waiting is raced: SIGHUP never interrupts a forward that is being made.
            let frame = tokio::select! {
                frame = body.frame() => frame,
                _ = hup.recv() => {
                    self.rebind().await;
                    continue;
                }
            };
            let Some(frame) = frame else {
                bail!("events stream ended");
            };
            let frame = frame.ctx("events stream")?;
            let Some(data) = frame.data_ref() else {
                continue;
            };
            buf.extend_from_slice(data);
            for ev in take_events(&mut buf)? {
                self.handle(&ev).await;
            }
        }
    }
}

pub async fn run(podman: &Path, gvproxy: &Path, vm_ip: &str, allowed: &Path) -> Result<()> {
    let mut f = Forwarder {
        podman: podman.to_path_buf(),
        gvproxy: gvproxy.to_path_buf(),
        vm_ip: vm_ip.to_owned(),
        allowed: allowed.to_path_buf(),
        exposed: HashMap::new(),
    };
    let mut term = signal(SignalKind::terminate()).ctx("SIGTERM handler")?;
    let mut int = signal(SignalKind::interrupt()).ctx("SIGINT handler")?;
    let mut hup = signal(SignalKind::hangup()).ctx("SIGHUP handler")?;
    say(format!(
        "{} -> gvproxy {} (published ports bind on {LOOPBACK}, those listed in {} on {ALL_ADDRESSES})",
        podman.display(),
        gvproxy.display(),
        allowed.display()
    ));
    loop {
        let cycle = async {
            match f.reconcile().await {
                Err(e) => say(format!("reconcile: {e} (retrying)")),
                Ok(()) => {
                    if let Err(e) = f.watch(&mut hup).await {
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
    fn only_allowed_ports_listen_on_all_addresses() {
        assert_eq!(listen_host(&[], 8080), "127.0.0.1");
        assert_eq!(listen_host(&[8080], 8080), "0.0.0.0");
        assert_eq!(listen_host(&[8080], 8081), "127.0.0.1");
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
