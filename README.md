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

## Code layout

Async calls use coroutines: `go cmd args` starts `cmd` in a coroutine, and
inside it `incus ?-t ms? ?-in data? args` runs the CLI without blocking the
GUI and returns `{ok output}`. Tree item ids are `remote` and
`remote/project/instance`. Toolbar and context menu are built from the
`ACTIONS` table.

## Tests

`tests/smoke.tcl` drives the GUI end-to-end against a real daemon under Xvfb
(see the header for the instances it expects):

```sh
TKINCUS_INCUS="sudo -n incus" tests/run.sh
```
