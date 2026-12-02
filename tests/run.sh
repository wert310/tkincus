#!/bin/sh
# Headless end-to-end test (Xvfb) against the local Incus daemon:
#   INCUS="sudo -n incus" tests/run.sh
# Creates container tkt-1 and a throw-away sshd on 127.0.0.1:2222 with its
# own keys and config under a temp dir; removes both at the end.  The ssh
# user must be able to use incus on this machine (e.g. in incus-admin).
# Screenshots go to $OUT (default /tmp/tkincus-test).
set -e
cd "$(dirname "$0")/.."
OUT=${OUT:-/tmp/tkincus-test}
mkdir -p "$OUT"
T=$(mktemp -d /tmp/tkincus-ssh.XXXXXX)
RUNDIR=${XDG_RUNTIME_DIR:-/tmp}/tkincus
export INCUS=${INCUS:-incus}

cleanup() {
    ssh -F "$T/ssh_config" -o ControlPath="$RUNDIR/%C" -O exit tktest 2>/dev/null || true
    [ -f "$T/sshd.pid" ] && sudo kill "$(cat "$T/sshd.pid")"
    $INCUS delete --force tkt-1 >/dev/null 2>&1 || true
    rm -rf "$T"
}
trap cleanup EXIT

# test container
$INCUS launch images:alpine/3.22 tkt-1 >/dev/null
for i in $(seq 30); do
    $INCUS list tkt-1 -f csv -c 4 | grep -q . && break
    sleep 1
done

# throw-away sshd and matching client config
ssh-keygen -q -t ed25519 -N '' -f "$T/host_key"
ssh-keygen -q -t ed25519 -N '' -f "$T/client_key"
cp "$T/client_key.pub" "$T/authorized_keys"
cat > "$T/sshd_config" <<EOF
Port 2222
ListenAddress 127.0.0.1
HostKey $T/host_key
AuthorizedKeysFile $T/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
StrictModes no
UsePAM yes
PidFile $T/sshd.pid
AllowUsers $(id -un)
EOF
sudo /usr/sbin/sshd -f "$T/sshd_config"
echo "[127.0.0.1]:2222 $(cut -d' ' -f1,2 "$T/host_key.pub")" > "$T/known_hosts"
cat > "$T/ssh_config" <<EOF
Host tktest
  Port 2222
Host tkdead
  Port 2223
Host *
  HostName 127.0.0.1
  User $(id -un)
  IdentityFile $T/client_key
  IdentitiesOnly yes
  UserKnownHostsFile $T/known_hosts
EOF
# tkincus preferences and SSH hosts, in a config dir of their own
mkdir -p "$T/xdg/tkincus"
printf '%s\n' "incus {$INCUS}" "ssh {ssh -F $T/ssh_config}" "interval 0" > "$T/xdg/tkincus/config"
printf 'sshhost tktest\nsshdead tkdead\n' > "$T/xdg/tkincus/hosts"

# fake VGA viewer, so tkincus does not refuse for lack of one
mkdir "$T/bin"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/remote-viewer"
chmod +x "$T/bin/remote-viewer"

# Tk and tcllib as in the package (default.nix), plus the test tools.
XDG_CONFIG_HOME="$T/xdg" PATH="$T/bin:$PATH" \
nix-shell -E 'with import <nixpkgs> {}; mkShell {
    inputsFrom = [ (import ./default.nix {}) ];
    packages = [ xvfb-run imagemagick xprop xwininfo ];
  }' --run \
  "timeout 360 xvfb-run -a -s '-screen 0 1280x800x24' wish tests/smoke.tcl $PWD/tkincus.tcl $OUT"
