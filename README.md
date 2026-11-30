# tkincus

Minimal virt-manager-like Tk GUI for several **non-clustered** Incus remotes.
It shells out to the `incus` CLI, so remotes, certificates and projects come
from your normal client config (`incus remote list`). Only remotes with
protocol `incus` are shown (image servers are skipped).

## Run

```sh
nix-shell          # tcl, tk, tcllib
wish tkincus.tcl
```

Without nix: `apt install tk tcllib` (or equivalent) and run `wish tkincus.tcl`.

| Variable        | Default                  | Meaning |
|-----------------|--------------------------|---------|
| `TKINCUS_INCUS` | `incus`                  | command prefix for incus, e.g. `sudo -n incus` |
| `TKINCUS_TERM`  | `x-terminal-emulator -e` | terminal prefix for Shell/Console; the incus argv is appended (e.g. `foot`, `kitty`, `xterm -e`) |
| `TKINCUS_SSH`   | `ssh`                    | ssh command prefix for SSH hosts (e.g. `ssh -F ~/.ssh/other_config`) |
| `TKINCUS_HOSTS` | `~/.config/tkincus/hosts` | list of SSH hosts |

## Features

- Tree: remote → instances, with state, type, IPv4, memory
  (used / `limits.memory`), `limits.cpu`; instances outside the
  `default` project show it next to the name. Columns scale with the window. Remote rows show
  address, host RAM used/total and CPU cores; unreachable remotes are greyed
  out after a 20 s timeout without blocking the UI.
- Every incus command runs asynchronously and is shown in the log pane.
- Toolbar / right-click (multi-selection works): start, stop, force stop,
  restart, pause, resume, shell, console (VGA for VMs, text in a terminal for
  containers), details, settings, delete.
- New instance on any remote: image, VM, CPU/memory limits, profiles, start or not.
- **Settings…**: CPU/memory limits, autostart, description, profiles; shows
  the value inherited from profiles; empty = unset. Only changed values are sent.
- **Details** window (double-click / Enter): Info (`incus info`), YAML
  (`incus config show` / `config edit`; unsaved edits survive reloads and
  failed saves), Snapshots (create, restore, delete).
- Copy/move between remotes is left to the CLI (`incus copy` / `incus move`).
- *All projects* toggle, auto-refresh interval (0 = off).

Keys: F5 refresh, Ctrl+N new, Del delete, Enter/double-click details,
Esc closes the details window, Ctrl+Q quit.

## SSH hosts

Hosts that don't expose the Incus API over HTTPS can be added over SSH
(toolbar *SSH host…*, or edit the hosts file; right-click a host to remove it):

```
# ~/.config/tkincus/hosts:  name  ssh-destination  ?incus-socket?
box1   alice@box1.example.org
box2   box2-alias                  /var/lib/incus/unix.socket.user
```

They are not incus remotes: tkincus runs the `incus` CLI on the host via
`ssh dest incus …`, where the host is its own `local:` remote. Everything
works as for remotes, including Shell and text console (`ssh -t`).

- Login must work without prompts (keys or an agent): ssh runs with
  `BatchMode=yes`; errors appear in the log and the host shows as offline.
- On the host the ssh user needs access to Incus (group `incus-admin` for
  full access, or `incus` for the restricted per-user socket).
- Port, key, jump host etc. come from `~/.ssh/config`.
- One shared ssh connection per host (`ControlMaster`, socket in
  `$XDG_RUNTIME_DIR/tkincus/`), closed after 10 idle minutes.
- VGA console of VMs: tkincus opens a temporary ssh forward of the host's
  incus socket (the third field) and runs the local `incus console --type=vga`
  through it with a throw-away client config; both are removed when the
  viewer closes. Needs the local `incus` client and `remote-viewer` or `spicy`.

## Code layout

Async calls use coroutines: `go cmd args` starts `cmd` in a coroutine, and
inside it `incus ?-t ms? ?-in data? args` runs the CLI without blocking the
GUI and returns `{ok output}`. Tree item ids are `remote` and
`remote/project/instance`. Toolbar and context menu are built from the
`ACTIONS` table.

## Tests

`tests/smoke.tcl` drives the GUI end-to-end against a real daemon under Xvfb.
`tests/run.sh` creates a container `tkt-1` and a throw-away sshd on
127.0.0.1:2222 (own keys and config in a temp dir) and removes both at the end;
your user must be able to use incus locally (e.g. in `incus-admin`):

```sh
TKINCUS_INCUS="sudo -n incus" tests/run.sh
```
