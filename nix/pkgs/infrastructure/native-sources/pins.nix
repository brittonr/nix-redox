# Upstream source pins for guest-side bundle preparation, rendered into the
# bundle as sources/pins.json. Git revisions and NAR hashes come from
# flake.lock, so the guest fetches exactly the sources the host build locks.
{ lock, rustNightlyDate }:
let
  locked = input: lock.nodes.${lock.nodes.root.inputs.${input}}.locked;
  git = input:
    let l = locked input; in {
      url = if l.type == "github" then "https://github.com/${l.owner}/${l.repo}.git" else l.url;
      inherit (l) rev narHash;
    };
in
{
  bootloader = git "bootloader-src";
  uefi = git "uefi-src";
  fdt = git "fdt-src";
  kernel = git "kernel-src";
  redox-path = git "redox-path-src";
  kernel-fdt = git "kernel-fdt-src";
  base = git "base-src";
  # base's path dependencies (base.patch), as base.nix uses them.
  relibc = git "relibc-src";
  redox-log = git "redox-log-src";
  orbclient = git "orbclient-src";
  redox-scheme = git "redox-scheme-src";
  # relibc's submodules (nix/pkgs/system/relibc.nix).
  openlibm = git "openlibm-src";
  dlmalloc-rs = git "dlmalloc-rs-src";
  # libc++, libc++abi and libunwind: LLVM release tarballs and libc headers.
  llvm = import ./llvm-pin.nix;
  # Compiler, Clang and LLD from the same Redox fork as the host toolchain.
  # The Git revision pins the complete checkout (not the host's sparse NAR).
  llvm-native = import ./llvm-native-pin.nix;
  # Ninja: nixpkgs' release tarball.
  ninja = import ./ninja-pin.nix;
  # CPython: nixpkgs' python3 release tarball.
  cpython = import ./cpython-pin.nix;
  ion = git "ion-src";
  redoxfs = git "redoxfs-src";
  netutils = git "netutils-src";
  userutils = git "userutils-src";
  # Not a flake input: the host fetches it in snix-upstream-source.nix.
  snix = import ./snix-pin.nix;
  # The `rust-src` component of the pinned nightly. Update the hash with
  # `rustNightlyDate` in redox-env.nix.
  rust-src = {
    url = "https://static.rust-lang.org/dist/${rustNightlyDate}/rust-src-nightly.tar.xz";
    sha256 = "sha256-7a41D9W9A9+l3dE0A1LUqDlpdUXgK2GpqRKGdU+nAkI=";
  };
}
