# Host staging only: every derivation evaluated by build.nix runs on Redox.
{
  pkgs,
  nativeKernelRebuildBundle,
  nixpkgsLib,
  seedConfig,
  seedInputs,
  seedEtc,
  seedPackages,
}:
let
  stage0Tools = import ./stage0-tools.nix { inherit seedPackages; };
  seed = pkgs.writeText "native-system-seed.json" (builtins.toJSON {
    cfg = seedConfig;
    inputs = seedInputs;
    packages = seedPackages;
    # These identities remain part of every native derivation.
    bootstrapInputs = map toString (
      [ nativeKernelRebuildBundle seedEtc ]
      ++ map (p: p.storePath) seedPackages
    );
  });
in
pkgs.runCommand "native-system-source-bundle" { } ''
  mkdir -p $out/renderers $out/lib
  cp ${./native-system-build.nix} $out/build.nix
  cp ${./native-initfs-tools-build.nix} $out/tools.nix
  cp ${./native-userspace-build.nix} $out/userspace.nix
  cp ${../../redox-system/lib/make-native-install-media.nix} $out/install-media.nix
  cp ${../../redox-system/lib/native-install-media.rs} $out/native-install-media.rs
  cp ${../../redox-system/lib/make-native-redoxfs-image.nix} $out/install-root.nix
  cp ${../../redox-system/lib/make-native-esp-image.nix} $out/install-esp.nix
  cp -r ${../../redox-system/lib/esp-writer} $out/esp-writer
  cp ${../../redox-system/lib/create-native-install-media.nix} $out/create-install-media.nix
  cp ${./native-llvm-build.nix} $out/llvm.nix
  cp ${seed} $out/seed.json
  printf '%s\n' ${pkgs.lib.escapeShellArg ("{\n" + pkgs.lib.concatStrings (pkgs.lib.mapAttrsToList (name: value: "  ${name} = builtins.storePath \"${value}\";\n") stage0Tools) + "}")} > $out/stage0-tools.nix
  cp -r ${nixpkgsLib}/. $out/lib/
  cp ${../../redox-system/modules/build/init-scripts.nix} $out/renderers/init-scripts.nix
  cp ${../../redox-system/modules/build/pcid.nix} $out/renderers/pcid.nix
  cp ${../../redox-system/modules/build/initfs.nix} $out/renderers/initfs.nix
  cp -r ${seedEtc} $out/seed-etc
''
