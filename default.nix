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
  inherit (pkgs) lib tclPackages;
  # Tk computes screen positions (where menus and drop-downs open) without
  # the border a non-reparenting window manager like dwm gives the window,
  # so they appear that many pixels up and left.
  tk = pkgs.tk.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./tk-wm-border.patch ];
  });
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
    fileset = lib.fileset.unions [
      ./tkincus.tcl
      ./docs/icon.png
      ./docs/icon.svg
    ];
  };

  nativeBuildInputs = [
    pkgs.makeWrapper
    pkgs.copyDesktopItems
  ];
  # wish, and the json package (tcllib's setup hook sets TCLLIBPATH, which
  # makes them available in nix-shell too)
  buildInputs = [
    tk
    tclPackages.tcllib
  ];

  # bin/tkincus runs wish on the script, which finds its icon in docs/ next
  # to it.  --suffix PATH: an incus or ssh already on PATH (e.g. the
  # system's) is used in preference.
  installPhase = ''
    runHook preInstall
    install -Dm644 tkincus.tcl $out/share/tkincus/tkincus.tcl
    install -Dm644 docs/icon.png $out/share/tkincus/docs/icon.png
    install -Dm644 docs/icon.svg $out/share/icons/hicolor/scalable/apps/tkincus.svg
    install -Dm644 docs/icon.png $out/share/icons/hicolor/64x64/apps/tkincus.png
    makeWrapper ${tk}/bin/wish $out/bin/tkincus \
      --add-flags $out/share/tkincus/tkincus.tcl \
      --prefix TCLLIBPATH " " ${tclPackages.tcllib}/lib \
      --suffix PATH : ${runtimePath}
    runHook postInstall
  '';

  desktopItems = [
    (pkgs.makeDesktopItem {
      name = "tkincus";
      desktopName = "tkincus";
      genericName = "Incus manager";
      comment = "Manage Incus containers and VMs on several machines";
      exec = "tkincus";
      icon = "tkincus";
      categories = [
        "System"
        "Utility"
      ];
    })
  ];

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
