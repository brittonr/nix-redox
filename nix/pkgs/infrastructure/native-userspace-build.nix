# Evaluated by Snix inside Redox: base, bootstrap, ion, redoxfs, netutils and
# userutils for the native system. Their sources, locks and vendor directories
# are prepared in the guest from pinned upstream sources
# (native-kernel-rebuild's sources/), like the initfs tools.
let
  tools = import ./stage0-tools.nix;
  sources = import /usr/src/native-kernel-rebuild/sources/guest.nix;
  cargoBuild = name: source: vendor: build: derivation {
    inherit name source;
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    # crates.io and the git sources, replaced by the vendor directory.
    inherit (vendor) cargoConfig;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
      export PATH=${tools.sysroot}/bin:${tools.rustc}/bin:${tools.llvm}/bin:${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      export HOME="$TMPDIR/home"
      export CARGO_HOME="$TMPDIR/cargo-home"
      export CARGO_TARGET_DIR="$TMPDIR/target"
      export CARGO_INCREMENTAL=0 CARGO_BUILD_JOBS=1
      # rustc on Redox panics when it asks for the processor count.
      export RAYON_NUM_THREADS=4
      export RUSTC=${tools.rustc}/bin/rustc
      export AR=${tools.llvm}/bin/llvm-ar
      export CC=${tools.sysroot}/bin/cc
      mkdir -p "$HOME" "$CARGO_HOME" "$out/bin"
      printf '%s\n' "$cargoConfig" > "$CARGO_HOME/config.toml"
      cp -r "$source" "$TMPDIR/source"
      chmod -R u+w "$TMPDIR/source"
      cd "$TMPDIR/source"
    '' + build) ];
  };
  release = "$CARGO_TARGET_DIR/x86_64-unknown-redox/release";
  binary = bin: ''
    cargo build --offline --frozen --target x86_64-unknown-redox --release --bin ${bin}
    cp "${release}/${bin}" "$out/bin/"
  '';
in
{
  # Every driver and daemon, laid out as nix/pkgs/system/base.nix installs
  # them. The target flags are base.nix's (rust-flags.nix systemRustFlags and
  # its panic=abort release profile); the sysroot's cc links, adding the CRT
  # objects, static relibc and unwind stubs base.nix passes to ld.lld itself.
  base = cargoBuild "redox-base-native" sources.base sources.baseVendor ''
    export CARGO_PROFILE_RELEASE_PANIC=abort
    export CARGO_TARGET_X86_64_UNKNOWN_REDOX_RUSTFLAGS="-C target-cpu=x86-64 -C link-arg=--allow-multiple-definition"
    cargo build --offline --frozen --target x86_64-unknown-redox --release --workspace
    for file in "${release}"/*; do
      if [[ -f $file && -x $file ]]; then
        cp "$file" "$out/bin/"
      fi
    done
    # xhcid discovers USB class drivers from runtime configuration.
    mkdir -p "$out/usr/lib/xhcid.d"
    cp drivers/usb/xhcid/drivers.toml "$out/usr/lib/xhcid.d/"
  '';
  # The initfs loader, as nix/pkgs/infrastructure/bootstrap.nix builds it:
  # core and alloc from the pinned rust-src (-Z build-std), crt-static, and
  # ld.lld with build.rs's linker script; the crate's release profile is
  # panic=abort with fat LTO. -Z build-std reads rust-src under the sysroot
  # rustc reports, so rustc runs with a writable copy of the seed's rustlib.
  bootstrap = cargoBuild "redox-bootstrap-native" sources.bootstrap sources.bootstrapVendor ''
    sysroot="$TMPDIR/sysroot"
    mkdir -p "$sysroot/lib/rustlib/src"
    cp -r ${tools.rustc}/lib/rustlib/. "$sysroot/lib/rustlib/"
    rm -rf "$sysroot/lib/rustlib/src/rust"
    cp -r ${sources.rustSource} "$sysroot/lib/rustlib/src/rust"
    # A copy of bash keeps its executable mode on Redox.
    cp ${tools.bash}/bin/bash "$TMPDIR/rustc"
    printf '%s\n' '#!${tools.bash}/bin/bash' "exec ${tools.rustc}/bin/rustc --sysroot $sysroot \"\$@\"" > "$TMPDIR/rustc"
    export RUSTC="$TMPDIR/rustc"
    # Target flags only, so build scripts still link through the sysroot's cc.
    # lld-wrapper runs ld.lld with the stack it needs on Redox; the ld flavor
    # gets the arguments bootstrap.nix's `linker = "ld.lld"` gets.
    export PI_LLD_REAL=${tools.llvm}/bin/ld.lld
    export CARGO_TARGET_X86_64_UNKNOWN_REDOX_RUSTFLAGS="-C target-feature=+crt-static -C linker=${tools.lldWrapper}/bin/lld-wrapper -C linker-flavor=ld"
    cd bootstrap
    cargo -Z build-std=core,alloc,compiler_builtins -Z build-std-features=compiler-builtins-mem \
      build --offline --frozen --target x86_64-unknown-redox --release
    cp "${release}/bootstrap" "$out/bin/"
  '';
  ion = cargoBuild "ion-native" sources.ion sources.ionVendor (binary "ion");
  redoxfs = cargoBuild "redoxfs-native" sources.redoxfs sources.redoxfsVendor (binary "redoxfs");
  # The binaries nix/pkgs/default.nix installs (dhcpd now comes from base).
  netutils = cargoBuild "netutils-native" sources.netutils sources.netutilsVendor ''
    cargo build --offline --frozen --target x86_64-unknown-redox --release
    for bin in dns nc ping ifconfig; do
      cp "${release}/$bin" "$out/bin/"
    done
  '';
  # userutilsPerCrate's binaries.
  userutils = cargoBuild "userutils-native" sources.userutils sources.userutilsVendor ''
    cargo build --offline --frozen --target x86_64-unknown-redox --release
    for bin in groupadd groupdel groupmod id login passwd su sudo useradd userdel usermod; do
      cp "${release}/$bin" "$out/bin/"
    done
  '';
}
