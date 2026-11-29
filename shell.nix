{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShell {
  packages = with pkgs; [
    tcl
    tk
    tclPackages.tcllib
  ];

  shellHook = ''
    echo "tkincus: run with  wish tkincus.tcl   (TKINCUS_INCUS / TKINCUS_TERM to override)"
  '';
}
