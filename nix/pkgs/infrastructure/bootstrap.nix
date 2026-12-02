# Bootstrap - Minimal loader for initfs
#
# The bootstrap loader is the first program that runs in the initfs.
# It's built as a staticlib and linked with a custom linker script
# to create an ELF binary that can be prepended to the initfs archive.
#
# == Lockfile Regeneration ==
# When relibc-src or base-src deps change (e.g., after `nix flake update`),
# regenerate bootstrap-Cargo.lock:
#   1. Copy base-src bootstrap/ and initfs/ to a temp dir
#   2. Patch bootstrap/Cargo.toml: replace redox-rt git dep with path to relibc-src/redox-rt
#   3. Apply native-sources/bootstrap.patch (explicit initfs dependencies, no workspace lints)
#   4. Start from upstream bootstrap/Cargo.lock, dropping git sources for local redox-rt/generic-rt
#   5. Resolve with Cargo, preserving upstream's locked kernel syscall revision
#   6. Copy Cargo.lock here and refresh the vendor hash from the build's mismatch error
# This avoids Nix FOD reference checks that fail when store paths appear in source.

{
  pkgs,
  lib,
  rustToolchain,
  sysrootVendor,
  redoxTarget,
  base-src,
  relibc-src,
  vendor,
}:

let
  # Prepare source with patches
  patchedSrc = pkgs.stdenv.mkDerivation {
    name = "bootstrap-src-patched";
    src = base-src;

    phases = [
      "unpackPhase"
      "patchPhase"
      "installPhase"
    ];

    patchPhase = ''
      runHook prePatch

      # Patch redox-rt git dependency to use our relibc source
      substituteInPlace bootstrap/Cargo.toml \
        --replace-fail 'redox-rt = { git = "https://gitlab.redox-os.org/redox-os/relibc.git", default-features = false }' \
                       'redox-rt = { path = "${relibc-src}/redox-rt", default-features = false }'

      # Init's environment from init.env; initfs without base's workspace
      # root. Shared with the guest build (native-sources/default.nix).
      patch -p1 < ${./native-sources/bootstrap.patch}

      # Forward ptrace handle opens (trace, mem) from procmgr to kernel
      ${pkgs.python3}/bin/python3 ${../system/patches/bootstrap/patch-procmgr-ptrace-forward.py} .

      runHook postPatch
    '';

    nativeBuildInputs = [ pkgs.python3 ];

    installPhase = ''
      mkdir -p $out
      cp -r bootstrap $out/
      cp -r initfs $out/

      # Copy pre-generated lockfile over the stale upstream one.
      # See bootstrap-Cargo.lock regen procedure in comment below.
      cp ${./bootstrap-Cargo.lock} $out/bootstrap/Cargo.lock
    '';
  };

  # Vendor dependencies using fetchCargoVendor (FOD)
  bootstrapVendor = pkgs.rustPlatform.fetchCargoVendor {
    name = "bootstrap-cargo-vendor";
    src = patchedSrc;
    sourceRoot = "bootstrap-src-patched/bootstrap";
    hash = "sha256-ykxYOhkKxAj9cXFnrilS4aeaUlxuNu97xrQPhG8wkD0=";
  };

  # Create merged vendor directory (cached as separate derivation)
  mergedVendor = vendor.mkMergedVendor {
    name = "bootstrap";
    projectVendor = bootstrapVendor;
    inherit sysrootVendor;
  };

in
pkgs.stdenv.mkDerivation {
  pname = "redox-bootstrap";
  version = "unstable";

  dontUnpack = true;

  nativeBuildInputs = [
    rustToolchain
    pkgs.llvmPackages.clang
    pkgs.llvmPackages.bintools
    pkgs.llvmPackages.lld
    pkgs.python3
  ];

  TARGET = redoxTarget;
  RUST_SRC_PATH = "${rustToolchain}/lib/rustlib/src/rust/library";

  configurePhase = ''
    runHook preConfigure

    export BUILD_ROOT=$PWD
    export BOOTSTRAP_DIR=$BUILD_ROOT/workspace/bootstrap
    export INITFS_DIR=$BUILD_ROOT/workspace/initfs

    # Create workspace layout
    mkdir -p $BOOTSTRAP_DIR $INITFS_DIR
    cp -r ${patchedSrc}/bootstrap/* $BOOTSTRAP_DIR/
    cp -r ${patchedSrc}/initfs/* $INITFS_DIR/
    chmod -R u+w $PWD/workspace

    # Use pre-merged vendor directory
    cp -rL ${mergedVendor} $BOOTSTRAP_DIR/vendor-combined
    chmod -R u+w $BOOTSTRAP_DIR/vendor-combined

    cd $BOOTSTRAP_DIR
    mkdir -p .cargo
    cat > .cargo/config.toml << 'CARGOCONF'
    ${vendor.mkCargoConfig {
      gitSources = [
        {
          url = "git+https://gitlab.redox-os.org/redox-os/kernel/";
          git = "https://gitlab.redox-os.org/redox-os/kernel/";
        }
      ];
      target = redoxTarget;
      linker = "ld.lld";
      panic = "abort";
      lto = "fat";
    }}
  CARGOCONF

    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild

    export HOME=$(mktemp -d)

    cd $BOOTSTRAP_DIR

    # Build bootstrap directly for Redox.
    RUSTFLAGS="-Ctarget-feature=+crt-static" cargo \
      -Z build-std=core,alloc,compiler_builtins \
      -Z build-std-features=compiler-builtins-mem \
      build \
      --target ${redoxTarget} \
      --release

    cp target/${redoxTarget}/release/bootstrap bootstrap

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    cp $BOOTSTRAP_DIR/bootstrap $out/bin/
    runHook postInstall
  '';

  passthru.src = patchedSrc;

  meta = with lib; {
    description = "Redox bootstrap loader";
    license = licenses.mit;
  };
}
