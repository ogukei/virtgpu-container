//! `network port allow PORT` / `network port deny PORT` / `network port ls`.

use rustix::process::Signal;

use crate::kit::network;
use crate::kit::paths::Kit;
use crate::kit::units::{self, Unit};
use crate::ui::{Result, bail, log};

const USAGE: &str =
    "usage: virtgpu-container network port allow PORT | network port deny PORT | network port ls";

pub fn network(kit: &Kit, args: &[String]) -> Result<()> {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["port", "allow", port] => {
            let port = network::allow(kit, port)?;
            // the forwarder moves the port now if a running container publishes it
            units::signal(kit, Unit::Forwarder, Signal::HUP);
            log(format!(
                "port {port}: other machines can reach it while a container publishes it"
            ));
        }
        ["port", "deny", port] => {
            let port = network::deny(kit, port)?;
            units::signal(kit, Unit::Forwarder, Signal::HUP);
            log(format!("port {port}: only this Mac can reach it"));
        }
        ["port", "ls"] => {
            for port in network::allowed(kit) {
                println!("{port}");
            }
        }
        _ => bail!("{USAGE}"),
    }
    Ok(())
}
