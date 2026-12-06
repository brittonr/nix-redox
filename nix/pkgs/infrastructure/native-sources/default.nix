# Guest-side preparation of the kernel, bootloader, initfs tools, base,
# bootstrap, relibc, libc++, ninja, CPython, ion, redoxfs, netutils, userutils
# and Snix source bundles from pinned upstream sources. Evaluated by Snix
# inside Redox; the host supplies only `pins` (from flake.lock and the pin
# files beside this one), the patches, lock files and generated files in this
# directory and, for Snix, snix-redox's own source.
{ system, tools, pins, mirror ? null }:
let
  # With a mirror, https://HOST/PATH is fetched from MIRROR/HOST/PATH: a plain
  # copy of the upstream layout (bare git repositories, crate and rust-src
  # files). Pinned hashes keep every output identical to an upstream fetch.
  upstream = url:
    if mirror == null then url
    else mirror + "/" + builtins.substring 8 (builtins.stringLength url - 8) url;
  vendor = import ./cargo-vendor.nix {
    inherit system upstream;
    inherit (tools) bash uutils git snix;
  };
  fetch = pin: builtins.fetchGit { url = upstream pin.url; inherit (pin) rev narHash; };

  # Fetched while building, not while evaluating: Snix downloads, unpacks and
  # checks the NAR hash itself. The hash equals `fetchTarball`'s.
  rustComponent = derivation {
    name = "rust-src-nightly";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = upstream pins.rust-src.url;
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

  # Copy an upstream tree, replace the paths named in `subtrees` (pinned
  # checkouts of git dependencies, a lock file), and apply the bundle patch.
  prepare = name: upstream: subtrees: patch: derivation {
    inherit name system;
    builder = "${tools.bash}/bin/bash";
    # git apply needs only the seed's git; seeds built before relibc's strrchr
    # fix (patch-relibc-strrchr-nul.patch) crash GNU patch.
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
      cp -r ${upstream} "$out"
      chmod -R u+w "$out"
    '' + builtins.concatStringsSep "" (map (path: ''
      rm -rf "$out/${path}"
      cp -r ${subtrees.${path}} "$out/${path}"
    '') (builtins.attrNames subtrees)) + ''
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${patch}
    '') ];
  };

  bootloaderUpstream = fetch pins.bootloader;
  kernelUpstream = fetch pins.kernel;
  baseUpstream = fetch pins.base;
  # base.nix resolves these git dependencies to flake inputs; base.patch makes
  # them path dependencies on the same pinned checkouts at the tree root.
  baseDependencies = [ "relibc" "redox-log" "orbclient" "redox-scheme" ];
  # Every driver and daemon (nix/pkgs/system/base.nix). The patch carries the
  # lock cargo resolves for the path dependencies.
  base = prepare "redox-base-source" baseUpstream
    (builtins.listToAttrs (map (name: { inherit name; value = fetch pins.${name}; }) baseDependencies))
    ./base.patch;
  # The repository's committed lock for base/initfs/tools (initfs-tools.nix).
  initfsToolsLock = ./initfs-tools-Cargo.lock;
  # The repository's lock for bootstrap (nix/pkgs/infrastructure/bootstrap.nix),
  # which replaces upstream's.
  bootstrapLock = ./bootstrap-Cargo.lock;
  relibcUpstream = fetch pins.relibc;
  # A dumb HTTP mirror needs only the pinned source, not the fork's history.
  # The offline archive is the same fixed-output sparse tree as the host pin.
  llvmNativeUpstream =
    if mirror == null then builtins.fetchGit {
      inherit (pins.llvm-native) url ref rev;
    } else derivation {
      name = "llvm-redox-pinned-source";
      system = "builtin";
      builder = "builtin:fetchurl";
      url = "${mirror}/llvm-native/${pins.llvm-native.rev}.tar.gz";
      unpack = true;
      outputHashMode = "recursive";
      outputHashAlgo = "sha256";
      outputHash = pins.llvm-native.sparseNarHash;
    };
  # Fetched while building, like rust-src: an LLVM release tarball and the
  # LLVM libc headers libc++ includes, each checked against llvm-pin.nix.
  llvmRelease = name: derivation {
    name = "llvm-${name}-src";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = upstream pins.llvm.${name}.url;
    unpack = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = pins.llvm.${name}.narHash;
  };
  llvmLibcFile = path: derivation {
    name = "llvm-${builtins.baseNameOf path}";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = upstream "${pins.llvm.libc.url}/${path}";
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = pins.llvm.libc.files.${path};
  };
  # nixpkgs' ninja release tarball (ninja-pin.nix), fetched while building.
  ninjaRelease = derivation {
    name = "ninja-src";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = upstream pins.ninja.url;
    unpack = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = pins.ninja.narHash;
  };
  # nixpkgs' python3 release tarball (cpython-pin.nix), fetched while building.
  cpythonRelease = derivation {
    name = "cpython-src";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = upstream pins.cpython.url;
    unpack = true;
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = pins.cpython.narHash;
  };
  ionUpstream = fetch pins.ion;
  # The repository's lock for ion (nix/pkgs/userspace/ion-Cargo.lock), which
  # replaces upstream's.
  ionLock = ./ion-Cargo.lock;
  redoxfsUpstream = fetch pins.redoxfs;
  netutilsUpstream = fetch pins.netutils;
  userutilsUpstream = fetch pins.userutils;

  snixUpstreamCheckout = fetch pins.snix;
  # snix-redox's own crate (Cargo.toml, Cargo.lock, src, vendor-patches),
  # staged by snix-source-bundle.nix.
  snixRedox = ./snix-redox;
  snixProtosVendor = vendor {
    name = "snix-protos-vendor";
    lockFiles = [ ./snix-protos/Cargo.lock ];
  };
  # Redox has no protoc; this pure-Rust compiler writes the descriptor sets.
  snixProtos = derivation {
    name = "snix-protos";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.sysroot}/bin:${tools.rustc}/bin:${tools.llvm}/bin:${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin";
    LD_LIBRARY_PATH = "${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib";
    # The sysroot's cc reaches the seed's linker through these, as in
    # build-snix.nix.
    PI_LLD = "${tools.lldWrapper}/bin/lld-wrapper";
    PI_LLD_REAL = "${tools.llvm}/bin/ld.lld";
    PI_CLANG = "${tools.llvm}/bin/clang";
    # rustc on Redox panics when it asks for the processor count.
    RAYON_NUM_THREADS = "4";
    CARGO_INCREMENTAL = "0";
    cargoConfig = snixProtosVendor.cargoConfig;
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo-home"
      mkdir -p "$CARGO_HOME"
      printf '%s\n' "$cargoConfig" > "$CARGO_HOME/config.toml"
      cp -r ${./snix-protos} "$TMPDIR/snix-protos"
      chmod -R u+w "$TMPDIR/snix-protos"
      cargo build --offline --locked -j1 \
        --manifest-path "$TMPDIR/snix-protos/Cargo.toml" --target-dir "$TMPDIR/target"
      mkdir -p "$out/bin"
      cp "$TMPDIR/target/debug/snix-protos" "$out/bin/snix-protos"
    '' ];
  };
  # The crates snix-redox builds against, patched as snix-upstream-source.nix
  # patches them on the host, with the descriptor sets their build scripts load.
  snixUpstream = derivation {
    name = "snix-upstream-source";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      mkdir -p "$out/cli" "$out/snix"
      for crate in nix-compat nix-compat-derive eval glue store castore build serde tracing cli/base; do
        cp -r "${snixUpstreamCheckout}/snix/$crate" "$out/$crate"
      done
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${./snix-upstream.patch}
      # The build scripts name their protos snix/<crate>/protos/...
      for crate in castore store build; do
        ln -s "../$crate" "snix/$crate"
      done
      protos=${snixProtos}/bin/snix-protos
      "$protos" castore/protos/snix.castore.v1.bin "$out" \
        snix/castore/protos/castore.proto \
        snix/castore/protos/rpc_blobstore.proto \
        snix/castore/protos/rpc_directory.proto
      "$protos" store/protos/snix.store.v1.bin "$out" \
        snix/store/protos/pathinfo.proto \
        snix/store/protos/rpc_pathinfo.proto
      "$protos" build/protos/snix.build.v1.bin "$out" \
        snix/build/protos/build.proto \
        snix/build/protos/rpc_build.proto
    '' ];
  };
  # Apply the local Redox linker-flavor selection after selecting the pinned
  # fork's LLVM, Clang, LLD, CMake modules and third-party support.
  llvmNative = derivation {
    name = "llvm-native-source";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      mkdir -p "$out"
      for dir in llvm clang lld cmake third-party; do
        cp -r ${llvmNativeUpstream}/$dir "$out/$dir"
      done
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${./llvm-native.patch}
    '' ];
  };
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
    vendorGit = false;
  };
  kernelVendor = vendor {
    name = "redox-kernel-vendor";
    lockFiles = [ "${kernelUpstream}/Cargo.lock" ];
    stagedLocks = [ rustLock ];
    vendorGit = false;
  };

  # base/initfs/tools built on its own: base's initfs tree, a workspace root
  # for its inherited dependencies, the committed lock and the size patch.
  initfsTools = derivation {
    name = "redox-initfs-tools-source";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      mkdir -p "$out"
      cp -r ${baseUpstream}/initfs "$out/initfs"
      cp ${./initfs-tools-workspace.toml} "$out/Cargo.toml"
      cp ${initfsToolsLock} "$out/Cargo.lock"
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${./initfs-tools.patch}
    '' ];
  };
  initfsToolsVendor = vendor {
    name = "redox-initfs-tools-vendor";
    lockFiles = [ initfsToolsLock ];
  };

  # base's git sources other than its path dependencies are vendored at the
  # locked commits.
  inherit base;
  baseVendor = vendor {
    name = "redox-base-vendor";
    lockFiles = [ "${baseUpstream}/Cargo.lock" ];
    pathSources = map (name: pins.${name}.url) baseDependencies;
    patches."acpi-6.1.1" = ./acpi.patch;
  };

  # The initfs loader (nix/pkgs/infrastructure/bootstrap.nix): base's bootstrap
  # and initfs crates from the prepared tree, beside the relibc checkout its
  # redox-rt path names, with bootstrap.patch and the repository's lock. The
  # vendor holds build-std's crates as well; the kernel's syscall crate is
  # vendored at the locked commit.
  bootstrap = derivation {
    name = "redox-bootstrap-source";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      mkdir -p "$out"
      for dir in bootstrap initfs relibc; do
        cp -r ${base}/$dir "$out/$dir"
      done
      chmod -R u+w "$out"
      cp ${bootstrapLock} "$out/bootstrap/Cargo.lock"
      cd "$out"
      git apply -p1 ${./bootstrap.patch}
    '' ];
  };
  bootstrapVendor = vendor {
    name = "redox-bootstrap-vendor";
    lockFiles = [ bootstrapLock ];
    stagedLocks = [ rustLock ];
  };

  # The C library (nix/pkgs/system/relibc.nix): the pinned checkout with its
  # openlibm and dlmalloc-rs submodules and the host's patch series
  # (nix/pkgs/system/patches/relibc/series.nix, concatenated by the bundle).
  # Its git dependencies (object, the kernel's syscall crate, redox-rings,
  # redox-buffer-pool) are vendored at the locked commits, beside build-std's
  # crates.
  relibc = prepare "relibc-source" relibcUpstream {
    openlibm = fetch pins.openlibm;
    dlmalloc-rs = fetch pins.dlmalloc-rs;
  } ./relibc.patch;
  relibcVendor = vendor {
    name = "relibc-vendor";
    lockFiles = [ "${relibcUpstream}/Cargo.lock" ];
    stagedLocks = [ rustLock ];
  };

  inherit llvmNative;

  # libc++, libc++abi and libunwind (nix/pkgs/userspace/libcxx-redox.nix): the
  # directories of the release trees the guest recipe builds and installs
  # from, the LLVM libc headers libc++'s from_chars includes, then
  # llvm-runtimes.patch (the Redox fork's changes and the host recipe's source
  # edits).
  llvmRuntimes = derivation {
    name = "llvm-runtimes-source";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
      mkdir -p "$out/libcxx" "$out/libcxxabi" "$out/libunwind"
      for dir in include src modules vendor; do
        cp -r ${llvmRelease "libcxx"}/$dir "$out/libcxx/$dir"
      done
      for dir in include src; do
        cp -r ${llvmRelease "libcxxabi"}/$dir "$out/libcxxabi/$dir"
        cp -r ${llvmRelease "libunwind"}/$dir "$out/libunwind/$dir"
      done
    '' + builtins.concatStringsSep "" (map (path: ''
      mkdir -p "$out/${builtins.dirOf path}"
      cp ${llvmLibcFile path} "$out/${path}"
    '') (builtins.attrNames pins.llvm.libc.files)) + ''
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${./llvm-runtimes.patch}
    '') ];
  };

  # Ninja: the release nixpkgs builds, with nixpkgs' patches and
  # native-sources/ninja-redox.patch, concatenated by
  # native-kernel-rebuild-bundle.nix.
  ninja = prepare "ninja-source" ninjaRelease { } ./ninja.patch;

  # CPython: the release nixpkgs builds, with what its configure writes for
  # Redox (cpython/: pyconfig.h, the builtin-module table Modules/config.c
  # and the Makefile's build as `steps`), then nixpkgs' patches and
  # cpython-redox.patch, concatenated by native-kernel-rebuild-bundle.nix.
  # The cpython-source-agreement check regenerates cpython/ on the host.
  cpython = prepare "cpython-source" cpythonRelease {
    "pyconfig.h" = ./cpython/pyconfig.h;
    "Modules/config.c" = ./cpython/config.c;
    "redox-build-steps" = ./cpython/steps;
  } ./cpython.patch;

  # Userspace for the native initfs. Their git dependencies (liner, calc, nix,
  # small; redox-buffer-pool, redox-rings; libextra, the kernel's syscall
  # crate) are vendored at the locked commits.
  ion = prepare "ion-source" ionUpstream { "Cargo.lock" = ionLock; } ./ion.patch;
  ionVendor = vendor {
    name = "ion-vendor";
    lockFiles = [ ionLock ];
  };
  redoxfs = prepare "redoxfs-source" redoxfsUpstream { } ./redoxfs.patch;
  redoxfsVendor = vendor {
    name = "redoxfs-vendor";
    lockFiles = [ "${redoxfsUpstream}/Cargo.lock" ];
  };
  espWriterVendor = vendor {
    name = "esp-writer-vendor";
    lockFiles = [ ./esp-writer-Cargo.lock ];
  };

  # nc gains -e/--exec (nix/pkgs/default.nix applies the same patch).
  netutils = prepare "netutils-source" netutilsUpstream { } ./netutils.patch;
  netutilsVendor = vendor {
    name = "netutils-vendor";
    lockFiles = [ "${netutilsUpstream}/Cargo.lock" ];
  };
  # Built unmodified, as userutilsPerCrate builds it.
  userutils = userutilsUpstream;
  userutilsVendor = vendor {
    name = "userutils-vendor";
    lockFiles = [ "${userutilsUpstream}/Cargo.lock" ];
  };

  inherit snixProtos snixProtosVendor snixUpstream;
  # snix-redox with the prepared crates as upstream/ and its [patch] edit.
  snixSource = derivation {
    name = "snix-redox-source";
    inherit system;
    builder = "${tools.bash}/bin/bash";
    PATH = "${tools.uutils}/bin:${tools.git}/bin";
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      cp -r ${snixRedox} "$out"
      cp -r ${snixUpstream} "$out/upstream"
      chmod -R u+w "$out"
      cd "$out"
      git apply -p1 ${./snix-redox-cargo.patch}
    '' ];
  };
  # Its crates.io dependencies and git dependencies.
  snixVendor = vendor {
    name = "snix-redox-vendor";
    lockFiles = [ ./snix-redox/Cargo.lock ];
  };
}
