# tkincus

Minimal virt-manager-like Tk GUI for several **non-clustered** Incus remotes.
It shells out to the `incus` CLI, so remotes, certificates and projects come
from your normal client config (`incus remote list`). Only remotes with
protocol `incus` are shown (image servers are skipped).

![tkincus main window with a local remote and an SSH host, and the details window of an instance](docs/screen.png)

## Install and run

With Nix:

```sh
nix-build && ./result/bin/tkincus   # build and run
nix-env -if .                       # or install for your user
```

On NixOS, or in an overlay:
`environment.systemPackages = [ (pkgs.callPackage ./tkincus { }) ];`.
The `tkincus` wrapper brings Tk and tcllib, and appends the incus client,
ssh, xterm and remote-viewer to `PATH` (versions already on your `PATH` win).
`withVirtViewer = false` leaves out remote-viewer and its GTK/SPICE closure.

`default.nix` is also the development shell: `nix-shell` gives tk and
tcllib, then `wish tkincus.tcl`.

Without Nix: `apt install tk tcllib` (or equivalent) and run `wish tkincus.tcl`.

| Variable        | Default                  | Meaning |
|-----------------|--------------------------|---------|
| `TKINCUS_INCUS` | `incus`                  | command prefix for incus, e.g. `sudo -n incus` |
| `TKINCUS_TERM`  | `xterm -e`               | terminal prefix for Shell/Console; the incus argv is appended (e.g. `foot`, `kitty`, `alacritty -e`) |
| `TKINCUS_SSH`   | `ssh`                    | ssh command prefix for SSH hosts (e.g. `ssh -F ~/.ssh/other_config`) |
| `TKINCUS_HOSTS` | `~/.config/tkincus/hosts` | list of SSH hosts |

## Features

- Tree: remote → instances, with state, type, IPv4, memory
  (used / `limits.memory`), `limits.cpu`; instances outside the
  `default` project show it next to the name. Columns scale with the window. Connection rows show
  address, host RAM used/total and CPU cores; unreachable remotes are greyed
  out after a 20 s timeout without blocking the UI.
- Every incus command runs asynchronously and is shown in the log pane.
- Toolbar / right-click (multi-selection works): start, stop, force stop,
  restart, pause, resume, shell, console (VGA for VMs, text in a terminal for
  containers), details, settings, delete.
- New instance on any connection: image, VM, CPU/memory limits, profiles, start
  or not. The image list comes from the connection's `images:` server (for its
  host's architecture), fetched when the dialog is first opened; any other
  image can be typed in.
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
(toolbar *Add SSH host…*, or edit the hosts file; right-click a host to
remove it). The dialogs rewrite the file, so comments in it are lost:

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
  `$XDG_RUNTIME_DIR/tkincus/`). It is closed when you quit tkincus or remove
  the host (and after 10 idle minutes if tkincus crashed). Quitting also ends
  open VGA consoles of SSH hosts, which use that connection.
- VGA console of VMs: tkincus adds a forward of the host's incus socket (the
  third field) to the shared ssh connection (`ssh -O forward`) and runs the
  local `incus console --type=vga` through it with a throw-away client config;
  both are removed when the viewer closes. Needs the local `incus` client and
  `remote-viewer` or `spicy`.

## Code layout

`tkincus.tcl` is one file, top-down; the comment at its top explains the
design. In short:

- **Connections** are incus remotes or SSH hosts. `incus_argv conn …` decides
  how to run the CLI for a connection (`incus …` or `ssh host incus …`), and
  `ref conn` how that CLI names it (`conn:` or `local:`).
- **Async calls** use coroutines: `go proc args` runs a proc as a coroutine;
  inside it `incus conn args` (changes), `incus_get` (reads, with timeout) and
  `incus_json` (reads JSON) yield until the command finishes.
- **Tree ids** are `conn` and `conn/project/instance`.
- **Actions** (toolbar buttons and context menus) come from the `ACTIONS` table.

## Tests

`tests/smoke.tcl` drives the GUI end-to-end against a real daemon under Xvfb.
`tests/run.sh` creates a container `tkt-1` and a throw-away sshd on
127.0.0.1:2222 (own keys and config in a temp dir) and removes both at the end;
your user must be able to use incus locally (e.g. in `incus-admin`):

```sh
TKINCUS_INCUS="sudo -n incus" tests/run.sh
```
