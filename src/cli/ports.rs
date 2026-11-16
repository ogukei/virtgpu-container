//! `ports` / `ports --publish ADDRESS:PORT` / `ports --unpublish ADDRESS:PORT`.

use rustix::process::Signal;

use crate::kit::paths::Kit;
use crate::kit::ports::{self, Address, Port};
use crate::kit::units::{self, Unit};
use crate::ui::{Result, bail, log};

const USAGE: &str =
    "usage: virtgpu-container ports [--publish ADDRESS:PORT | --unpublish ADDRESS:PORT]";

pub fn ports(kit: &Kit, args: &[String]) -> Result<()> {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        [] => {
            for rule in ports::rules(kit)? {
                println!("{rule}");
            }
        }
        ["--publish", spec] => {
            let rule = ports::publish(kit, spec)?;
            // the forwarder moves the ports of running containers now
            units::signal(kit, Unit::Forwarder, Signal::HUP);
            log(match (rule.address, rule.port) {
                (Address::All, _) => {
                    format!("{rule}: other machines can reach it while a container publishes it")
                }
                (Address::Loopback, Port::Number(_)) => {
                    format!("{rule}: this Mac can reach it while a container publishes it")
                }
                (Address::Loopback, Port::Any) => {
                    format!("{rule}: this Mac can reach every port that a container publishes")
                }
            });
        }
        ["--unpublish", spec] => {
            let rule = ports::unpublish(kit, spec)?;
            units::signal(kit, Unit::Forwarder, Signal::HUP);
            log(format!("{rule}: removed"));
        }
        _ => bail!("{USAGE}"),
    }
    Ok(())
}
