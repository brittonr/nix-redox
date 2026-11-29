# Guest-side preparation of the kernel and bootloader source bundles from
# pinned upstream sources. Evaluated by Snix inside Redox; the host supplies
# only `pins` (from flake.lock) and the patches in this directory.
{ system, tools, pins }:
let
  vendor = import ./cargo-vendor.nix { inherit system; inherit (tools) bash snix; };
  fetch = pin: builtins.fetchGit { inherit (pin) url rev narHash; };

  # Fetched while building, not while evaluating: Snix downloads, unpacks and
  # checks the NAR hash itself. The hash equals `fetchTarball`'s.
  rustComponent = derivation {
    name = "rust-src-nightly";
    system = "builtin";
    builder = "builtin:fetchurl";
    inherit (pins.rust-src) url;
    unpack = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = pins.rust-src.sha256;
  };
  # Sysroot for `-Z build-std`: the toolchain's pristine `rust-src` component.
  rustSource = "${rustComponent}/rust-src/lib/rustlib/src/rust";
  # Evaluation reads this unmodified copy of rust-src's lock; vendoring checks
  # it against the fetched component.
  rustLock = {
    staged = ./rust-src-Cargo.lock;
    fetched = "${rustSource}/library/Cargo.lock";
  };

  # Copy an upstream tree, replace its git dependencies with pinned checkouts
  # at `subtrees`, and apply the bundle patch.
  prepare = name: upstream: subtrees: patch: derivation {
    inherit name system;
    builder = "${tools.bash}/bin/bash";
    # Redox's GNU patch crashes; git's patch application works in the seed.
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
      cp -r ${upstream} "$out"
      chmod -R u+w "$out"
    '' + builtins.concatStringsSep "" (map (dir: ''
      rm -rf "$out/${dir}"
      cp -r ${subtrees.${dir}} "$out/${dir}"
    '') (builtins.attrNames subtrees)) + ''
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${patch}
    '') ];
  };

  bootloaderUpstream = fetch pins.bootloader;
  kernelUpstream = fetch pins.kernel;
in
{
  inherit rustSource;

  bootloader = prepare "redox-bootloader-source" bootloaderUpstream {
    uefi = fetch pins.uefi;
    fdt = fetch pins.fdt;
  } ./bootloader.patch;

  kernel = prepare "redox-kernel-source" kernelUpstream {
    redox-path = fetch pins.redox-path;
    fdt = fetch pins.kernel-fdt;
  } ./kernel.patch;

  # Git dependencies are path dependencies after patching; the upstream lock
  # files list every registry crate the component and build-std need.
  bootloaderVendor = vendor {
    name = "redox-bootloader-vendor";
    lockFiles = [ "${bootloaderUpstream}/Cargo.lock" ];
    stagedLocks = [ rustLock ];
  };
  kernelVendor = vendor {
    name = "redox-kernel-vendor";
    lockFiles = [ "${kernelUpstream}/Cargo.lock" ];
    stagedLocks = [ rustLock ];
  };
}
