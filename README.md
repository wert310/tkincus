# tkincus

Minimal virt-manager-like Tk GUI for Incus on several **non-clustered**
machines. It uses the `incus` CLI, so it works with your existing remotes,
and it can also connect to hosts over **SSH**, without exposing the Incus API
on the network.

![tkincus main window with a local remote and an SSH host, and the details window of an instance](docs/screen.png)

## Features

- All remotes and SSH hosts in one tree, with their instances: state, type,
  IPv4, memory used / limit, CPU limit; host RAM and cores per connection.
- Offline hosts are greyed out without blocking the UI; every command runs in
  the background and is shown in a log pane.
- Start, stop, force stop, restart, pause, resume and delete, also on several
  instances at once.
- Shell and text console in a terminal; graphical (VGA) console for VMs, also
  over SSH.
- New instances: image from the host's image server, container or VM,
  CPU/memory limits, profiles.
- Settings: CPU/memory limits, autostart, description, profiles.
- Details window: `incus info`, YAML editor for the instance configuration,
  snapshots (create, restore, delete).
- Add and remove SSH hosts from the UI.

## Install

With Nix:

```sh
nix-build && ./result/bin/tkincus   # build and run
nix-env -if .                       # or install for your user
```

On NixOS: `environment.systemPackages = [ (pkgs.callPackage ./tkincus { }) ];`
(`withVirtViewer = false` leaves out the VGA viewer). The package also
installs a desktop entry and the icon.

Without Nix: install Tk and tcllib, then run `wish tkincus.tcl`.

## Configuration

| Variable        | Default                   | Meaning |
|-----------------|---------------------------|---------|
| `TKINCUS_TERM`  | `xterm -e`                | terminal for Shell/Console |
| `TKINCUS_INCUS` | `incus`                   | incus command, e.g. `sudo -n incus` |
| `TKINCUS_SSH`   | `ssh`                     | ssh command, e.g. `ssh -F ~/.ssh/other_config` |
| `TKINCUS_HOSTS` | `~/.config/tkincus/hosts` | SSH hosts file |

SSH hosts (*Add SSH host…*, or edit the file):

```
# name  ssh-destination  ?incus-socket?
box1    alice@box1.example.org
box2    box2-alias               /var/lib/incus/unix.socket.user
```

SSH login must work without a password prompt (keys or an agent), and the
user needs access to Incus on the host (e.g. group `incus-admin`).

## Development

`nix-shell`, then `wish tkincus.tcl`. End-to-end tests (Xvfb, local Incus):
`tests/run.sh`.

The icon is `docs/icon.svg`, based on the "container" icon of the
[GNOME Icon Development Kit](https://gitlab.gnome.org/Teams/Design/icon-development-kit)
(CC0). Tk 8.6 reads only the PNG:
`rsvg-convert -w 64 -h 64 docs/icon.svg -o docs/icon.png`.
