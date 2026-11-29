#!/bin/sh
# Run the smoke test headless (Xvfb).  Screenshots go to $OUT (default /tmp/tkincus-test).
#   TKINCUS_INCUS="sudo -n incus" tests/run.sh
set -e
cd "$(dirname "$0")/.."
OUT=${OUT:-/tmp/tkincus-test}
mkdir -p "$OUT"
exec nix-shell -p xvfb-run imagemagick tcl tk tclPackages.tcllib --run \
  "timeout 300 xvfb-run -a -s '-screen 0 1280x800x24' wish tests/smoke.tcl $PWD/tkincus.tcl $OUT"
