# snix-source-bundle - Recipes for self-compiling snix on Redox
#
# Layout on guest:
#   /usr/src/snix-redox/
#     build.nix, build-snix.sh, stage0-tools.nix
#     sources/
#       default.nix, guest.nix, cargo-vendor.nix
#       snix-upstream.patch    — Redox changes to the pinned Snix crates
#       snix-redox-cargo.patch — the guest build's [patch.crates-io] entries
#       snix-protos/           — pure-Rust descriptor-set compiler (no protoc)
#       snix-redox/            — this repository's crate: Cargo.toml,
#                                Cargo.lock, src, vendor-patches
#       pins.json              — upstream revisions and hashes
#
# The guest fetches the pinned Snix monorepo and every crate itself, applies
# the patches, writes the descriptor sets and assembles the vendor directory.
# No host-prepared upstream tree, vendor directory or descriptor set is staged.

{ pkgs, snix-redox-src, seedPackages, sourcePins }:

let
  stage0Tools = import ./stage0-tools.nix { inherit seedPackages; };
in
pkgs.runCommand "snix-source-bundle" { } ''
  mkdir -p $out/sources/snix-redox
  cp ${./build-snix.sh} $out/build-snix.sh
  cp ${./build-snix.nix} $out/build.nix
  printf '%s\n' ${pkgs.lib.escapeShellArg ("{\n" + pkgs.lib.concatStrings (pkgs.lib.mapAttrsToList (name: value: "  ${name} = builtins.storePath \"${value}\";\n") stage0Tools) + "}")} > $out/stage0-tools.nix

  cp ${./native-sources/default.nix} $out/sources/default.nix
  cp ${./native-sources/guest.nix} $out/sources/guest.nix
  cp ${./native-sources/cargo-vendor.nix} $out/sources/cargo-vendor.nix
  cp ${./native-sources/snix-upstream.patch} $out/sources/snix-upstream.patch
  cp ${./native-sources/snix-redox-cargo.patch} $out/sources/snix-redox-cargo.patch
  cp -r ${./native-sources/snix-protos} $out/sources/snix-protos
  cp ${pkgs.writeText "pins.json" (builtins.toJSON sourcePins)} $out/sources/pins.json

  cp ${snix-redox-src}/Cargo.toml ${snix-redox-src}/Cargo.lock $out/sources/snix-redox/
  cp -r ${snix-redox-src}/src $out/sources/snix-redox/src
  cp -r ${snix-redox-src}/vendor-patches $out/sources/snix-redox/vendor-patches
''
