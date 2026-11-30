# tkincus package; `nix-shell` on this file is also the development shell.
#   nix-build && ./result/bin/tkincus       build and run
#   nix-env -if .                           install for the current user
#   pkgs.callPackage ./tkincus { }          from NixOS or an overlay
#   nix-shell, then  wish tkincus.tcl       development
{
  pkgs ? import <nixpkgs> { },
  # remote-viewer for the VGA console of VMs (pulls in GTK and SPICE)
  withVirtViewer ? true,
}:

let
  inherit (pkgs) lib tk tclPackages;
  runtimePath = lib.makeBinPath (
    [
      pkgs.incus.client
      pkgs.openssh
      pkgs.xterm # default terminal for Shell/Console (TKINCUS_TERM)
    ]
    ++ lib.optional withVirtViewer pkgs.virt-viewer
  );
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "tkincus";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = ./tkincus.tcl;
  };

  nativeBuildInputs = [ pkgs.makeWrapper ];
  # wish, and the json package (tcllib's setup hook sets TCLLIBPATH, which
  # makes them available in nix-shell too)
  buildInputs = [
    tk
    tclPackages.tcllib
  ];

  # bin/tkincus runs wish on the script.  --suffix PATH: an incus or ssh
  # already on PATH (e.g. the system's) is used in preference.
  installPhase = ''
    runHook preInstall
    install -Dm644 tkincus.tcl $out/share/tkincus/tkincus.tcl
    makeWrapper ${tk}/bin/wish $out/bin/tkincus \
      --add-flags $out/share/tkincus/tkincus.tcl \
      --prefix TCLLIBPATH " " ${tclPackages.tcllib}/lib \
      --suffix PATH : ${runtimePath}
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    echo 'package require json' | TCLLIBPATH=${tclPackages.tcllib}/lib ${pkgs.tcl}/bin/tclsh
  '';

  shellHook = ''
    echo "tkincus: run with  wish tkincus.tcl   (see README for TKINCUS_* variables)"
  '';

  meta = {
    description = "Minimal virt-manager-like GUI for Incus on several machines";
    mainProgram = "tkincus";
    platforms = lib.platforms.linux;
  };
}
