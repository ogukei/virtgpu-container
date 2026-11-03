# Owner setup for the development Mac

One-time tasks the Mac owner performs so that the agent (working from the sandbox VM) can use the
Mac only through the `agent` account wrapped in `dev.sb`. Design: workspace
`agent/tasks/ggml-virt/design/dev-environment/`.

## Done (2026-11-03)

1. Remote Login on; `sshd -T` shows `passwordauthentication no` and `kbdinteractiveauthentication no`
   (drop-in `/etc/ssh/sshd_config.d/010-virtgpu.conf` if needed; `sshd_config` itself untouched).
2. `agent` user created (non-admin, shell `/bin/zsh` for now).
3. Agent's public key registered with `restrict,pty` in `/Users/agent/.ssh/authorized_keys`.
4. `sbx secret set github --sandbox claude-ws -t "$(gh auth token)"`.
5. `ogukei/ggml-virt` (private) created; Actions spending limit set ($25 fail-safe).
6. Fine-grained read-only PAT (repo `ggml-virt`, Contents: Read-only) placed by the owner at
   `/Users/agent/virtgpu/state/secrets/github-pat` (0600, owned by agent).

## Step 7: install the sandbox and open SSH for `agent`

From a checkout of this repo on the Mac:

```sh
sudo dev/install-dev-sandbox.sh
```

It installs `sb-login` and `dev.sb` root-owned under `/usr/local/libexec/virtgpu-sb/`, creates the
kit area `/Users/agent/virtgpu/{releases,state/...}` (0700, agent-owned), switches the agent's login
shell to `sb-login`, runs a sandboxed smoke test, and finally adds `agent` to the Remote Login user
list. The order matters: the account becomes reachable only after its shell is the sandbox wrapper.

If the smoke test prints `!! owner home readable`, stop and report; do not add `agent` to Remote Login
(`--no-ssh`).

## Step 8: profile updates (later)

`dev.sb` enumerates Mach services and IOKit classes on purpose. The agent collects the violation log
from its first sessions and sends one consolidated list of additions; re-run
`sudo dev/install-dev-sandbox.sh --no-ssh` to apply the updated profile.

Violation log on the Mac (owner side):

```sh
log stream --predicate 'eventMessage CONTAINS "virtgpu-dev"' --style compact
```

## Removal

```sh
sudo dev/uninstall-dev-sandbox.sh      # keeps the account and /Users/agent
sudo sysadminctl -deleteUser agent     # optional: remove the account and its home
```
