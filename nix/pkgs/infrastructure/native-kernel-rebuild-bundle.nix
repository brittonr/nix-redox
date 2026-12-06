# native-kernel-rebuild-bundle - Guest-visible recipes for native Redox
# kernel/bootloader rebuild validation.
#
# Layout on guest:
#   /usr/src/native-kernel-rebuild/
#     bundle-manifest.json
#     run-native-kernel-rebuild-test.sh
#     stage0-tools.nix
#     kernel/      build.nix, build-redox-kernel.sh
#     bootloader/  build.nix, build-redox-bootloader.sh
#     sources/
#       default.nix, guest.nix, cargo-vendor.nix, kernel.patch, bootloader.patch,
#       rust-src-Cargo.lock (unmodified; checked against the fetched rust-src),
#       initfs-tools.patch, initfs-tools-workspace.toml, initfs-tools-Cargo.lock,
#       base.patch, acpi.patch, bootstrap.patch, bootstrap-Cargo.lock,
#       ion.patch, ion-Cargo.lock, redoxfs.patch (redoxfsTarget's patches,
#       concatenated), netutils.patch,
#       relibc.patch (the host's relibc patch series, concatenated),
#       llvm-runtimes.patch (libc++, libc++abi and libunwind),
#       llvm-native.patch (Redox fork's ELF/COFF LLD selection),
#       ninja.patch (nixpkgs' ninja patches, then ninja-redox.patch),
#       cpython.patch (nixpkgs' python3 patches, then cpython-redox.patch),
#       cpython/ (pyconfig.h, config.c and steps, from CPython's configure)
#       pins.json  — upstream revisions and hashes from flake.lock and
#                    native-sources' pin files
#
# The guest fetches the pinned sources, rust-src and crates itself, applies the
# patches and assembles the vendor directories. No host-prepared tree is staged.

{
  pkgs,
  lib,
  redoxTarget,
  sourcePins,
  seedPackages,
}:

let
  targetArch = builtins.head (lib.splitString "-" redoxTarget);
  stage0Tools = import ./stage0-tools.nix { inherit seedPackages; };
  relibcPatches = import ../system/patches/relibc/series.nix;
  # nixpkgs' ninja patches (the host's ninja), then the Redox port's.
  ninjaPatches = pkgs.ninja.patches ++ [ ./native-sources/ninja-redox.patch ];
  # nixpkgs' python3 patches (the host's python3), then the Redox port's.
  cpythonPatches = pkgs.python3.patches ++ [ ./native-sources/cpython-redox.patch ];
in
pkgs.runCommand "native-kernel-rebuild-bundle" { } ''
  mkdir -p $out/kernel $out/bootloader $out/sources
  printf '%s\n' ${pkgs.lib.escapeShellArg ("{\n" + pkgs.lib.concatStrings (pkgs.lib.mapAttrsToList (name: value: "  ${name} = builtins.storePath \"${value}\";\n") stage0Tools) + "}")} > $out/stage0-tools.nix

  cp ${./build-redox-kernel.sh} $out/kernel/build-redox-kernel.sh
  cp ${./build-redox-kernel.nix} $out/kernel/build.nix
  cp ${./build-redox-bootloader.sh} $out/bootloader/build-redox-bootloader.sh
  cp ${./build-redox-bootloader.nix} $out/bootloader/build.nix
  cp ${./native-sources/default.nix} $out/sources/default.nix
  cp ${./native-sources/guest.nix} $out/sources/guest.nix
  cp ${./native-sources/cargo-vendor.nix} $out/sources/cargo-vendor.nix
  cp ${./native-sources/kernel.patch} $out/sources/kernel.patch
  cp ${./native-sources/bootloader.patch} $out/sources/bootloader.patch
  cp ${./native-sources/initfs-tools.patch} $out/sources/initfs-tools.patch
  cp ${./native-sources/initfs-tools-workspace.toml} $out/sources/initfs-tools-workspace.toml
  cp ${./initfs-tools-Cargo.lock} $out/sources/initfs-tools-Cargo.lock
  cp ${./native-sources/rust-src-Cargo.lock} $out/sources/rust-src-Cargo.lock
  cp ${../../redox-system/lib/esp-writer/Cargo.lock} $out/sources/esp-writer-Cargo.lock
  cp ${./native-sources/base.patch} $out/sources/base.patch
  cp ${./native-sources/acpi.patch} $out/sources/acpi.patch
  cp ${./native-sources/bootstrap.patch} $out/sources/bootstrap.patch
  cp ${./bootstrap-Cargo.lock} $out/sources/bootstrap-Cargo.lock
  cp ${./native-sources/ion.patch} $out/sources/ion.patch
  cp ${../userspace/ion-Cargo.lock} $out/sources/ion-Cargo.lock
  cat ${../../patches/redoxfs-fmap-generation.patch} ${../../patches/redoxfs-truncate-mtime.patch} > $out/sources/redoxfs.patch
  cp ${./native-sources/netutils.patch} $out/sources/netutils.patch
  cat ${lib.concatMapStringsSep " " (patch: "${patch}") relibcPatches} > $out/sources/relibc.patch
  cp ${./native-sources/llvm-runtimes.patch} $out/sources/llvm-runtimes.patch
  cp ${./native-sources/llvm-native.patch} $out/sources/llvm-native.patch
  cat ${lib.concatMapStringsSep " " (patch: "${patch}") ninjaPatches} > $out/sources/ninja.patch
  cat ${lib.concatMapStringsSep " " (patch: "${patch}") cpythonPatches} > $out/sources/cpython.patch
  mkdir $out/sources/cpython
  cp ${./native-sources/cpython/pyconfig.h} $out/sources/cpython/pyconfig.h
  cp ${./native-sources/cpython/config.c} $out/sources/cpython/config.c
  cp ${./native-sources/cpython/steps} $out/sources/cpython/steps
  cp ${pkgs.writeText "pins.json" (builtins.toJSON sourcePins)} $out/sources/pins.json

  cp ${./run-native-kernel-rebuild-test.sh} $out/run-native-kernel-rebuild-test.sh

  cat > $out/bundle-manifest.json <<EOF
  {
    "schema_version": 2,
    "redox_target": "${redoxTarget}",
    "bundle_root": "/usr/src/native-kernel-rebuild",
    "sources": "sources/default.nix",
    "pins": "sources/pins.json",
    "kernel": {
      "guest_dir": "kernel",
      "target": "targets/${targetArch}-unknown-kernel.json",
      "build_file": "kernel/build.nix",
      "build_script": "kernel/build-redox-kernel.sh",
      "patch": "sources/kernel.patch"
    },
    "bootloader": {
      "guest_dir": "bootloader",
      "target": "${targetArch}-unknown-uefi",
      "build_file": "bootloader/build.nix",
      "build_script": "bootloader/build-redox-bootloader.sh",
      "patch": "sources/bootloader.patch"
    },
    "toolchain": {
      "guest_bins": [
        "/bin/snix",
        "${stage0Tools.rustc}/bin/rustc",
        "${stage0Tools.llvm}/bin/llvm-ar",
        "${stage0Tools.llvm}/bin/llvm-objcopy",
        "${stage0Tools.llvm}/bin/ld.lld",
        "${stage0Tools.llvm}/bin/lld-link",
        "${stage0Tools.lldWrapper}/bin/lld-wrapper",
        "${stage0Tools.nasm}/bin/nasm",
        "${stage0Tools.sysroot}/bin/cc",
        "${stage0Tools.git}/bin/git",
        "${stage0Tools.snix}/bin/snix"
      ]
    },
    "guest_test_script": "run-native-kernel-rebuild-test.sh"
  }
  EOF
''
