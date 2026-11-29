# Host staging only: every derivation evaluated by build.nix runs on Redox.
{
  pkgs,
  lib,
  nativeKernelRebuildBundle,
  nixpkgsLib,
  seedConfig,
  seedInputs,
  seedEtc,
  seedPackages,
  bootstrap,
  base,
  netutils ? null,
  userutils ? null,
}:
let
  stage0Tools = import ./stage0-tools.nix { inherit seedPackages; };
  seed = pkgs.writeText "native-system-seed.json" (builtins.toJSON {
    cfg = seedConfig;
    inputs = seedInputs;
    packages = seedPackages;
    # These identities remain part of every native derivation, even when the
    # bootstrap packages are provided through the initial system profile.
    bootstrapInputs = map toString (
      [ nativeKernelRebuildBundle seedEtc bootstrap base ]
      ++ map (p: p.storePath) seedPackages
      ++ lib.optional (netutils != null) netutils
      ++ lib.optional (userutils != null) userutils
    );
  });
in
pkgs.runCommand "native-system-source-bundle" { } ''
  mkdir -p $out/renderers $out/packages $out/lib
  cp ${./native-system-build.nix} $out/build.nix
  cp ${./native-initfs-tools-build.nix} $out/tools.nix
  cp ${./native-userspace-build.nix} $out/userspace.nix
  cp ${seed} $out/seed.json
  printf '%s\n' ${pkgs.lib.escapeShellArg ("{\n" + pkgs.lib.concatStrings (pkgs.lib.mapAttrsToList (name: value: "  ${name} = builtins.storePath \"${value}\";\n") stage0Tools) + "}")} > $out/stage0-tools.nix
  cp -r ${nixpkgsLib}/. $out/lib/
  cp ${../../redox-system/modules/build/init-scripts.nix} $out/renderers/init-scripts.nix
  cp ${../../redox-system/modules/build/pcid.nix} $out/renderers/pcid.nix
  cp ${../../redox-system/modules/build/initfs.nix} $out/renderers/initfs.nix
  cp -r ${seedEtc} $out/seed-etc
  cp -r ${base} $out/packages/base
  cp -r ${bootstrap} $out/packages/bootstrap
  ${lib.optionalString (netutils != null) "cp -r ${netutils} $out/packages/netutils"}
  ${lib.optionalString (userutils != null) "cp -r ${userutils} $out/packages/userutils"}
''
