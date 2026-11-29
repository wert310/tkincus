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

| Variable        | Default      | Meaning |
|-----------------|--------------|---------|
| `TKINCUS_INCUS` | `incus`      | command prefix for incus, e.g. `sudo -n incus` |
| `TKINCUS_TERM`  | auto-detect  | terminal prefix for Shell/Console; the incus argv is appended (e.g. `foot`, `kitty`, `xterm -e`) |

## Features

- Tree: remote → instances, with state, type, project, IPv4, memory
  (used / `limits.memory`), `limits.cpu`, snapshot count.
- Remote rows: server version, address, host RAM used/total, CPU cores;
  unreachable remotes are greyed out (timeout 20 s) without blocking the UI.
- All `incus` calls are asynchronous; every command is shown in the log pane.
- Actions (toolbar, *Instance* menu, right click; multi-selection works):
  start, stop, force stop, restart, pause, resume, shell, text console,
  VGA console (VMs), info, snapshot, copy/move between remotes, delete.
- New instance (launch/init) on any remote with image, VM, CPU/memory limits, profiles.
- Details window (double-click, Enter, *Details* button), one per instance:
  - **Info**: `incus info`.
  - **Base**: description, `limits.cpu`, `limits.memory`, `boot.autostart`,
    profiles. Shows the effective value when it comes from a profile; an empty
    field unsets the key. Only changed fields are sent (`config set/unset`,
    `config set --property description=`, `profile assign`), in sequence,
    stopping at the first error.
  - **YAML**: `incus config show` / `incus config edit`. Unsaved edits survive
    background reloads and failed saves; closing asks before discarding.
  - **Snapshots**: list, create, restore, rename, delete (multi-select).
- *All projects* toggle (`--all-projects`), auto-refresh interval (0 = off).

Keys: F5 refresh, Ctrl+N new, Del delete, Enter/double-click details,
Esc closes the details window, Ctrl+Q quit.
