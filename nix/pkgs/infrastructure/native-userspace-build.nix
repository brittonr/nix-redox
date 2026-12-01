# Evaluated by Snix inside Redox: base, bootstrap, ion, redoxfs, netutils,
# userutils and relibc for the native system. Their sources, locks and vendor
# directories are prepared in the guest from pinned upstream sources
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
  # -Z build-std reads rust-src under the sysroot rustc reports, so rustc runs
  # with a writable copy of the seed's rustlib.
  buildStdRustc = ''
    sysroot="$TMPDIR/sysroot"
    mkdir -p "$sysroot/lib/rustlib/src"
    cp -r ${tools.rustc}/lib/rustlib/. "$sysroot/lib/rustlib/"
    rm -rf "$sysroot/lib/rustlib/src/rust"
    cp -r ${sources.rustSource} "$sysroot/lib/rustlib/src/rust"
    # A copy of bash keeps its executable mode on Redox.
    cp ${tools.bash}/bin/bash "$TMPDIR/rustc"
    printf '%s\n' '#!${tools.bash}/bin/bash' "exec ${tools.rustc}/bin/rustc --sysroot $sysroot \"\$@\"" > "$TMPDIR/rustc"
    export RUSTC="$TMPDIR/rustc"
  '';
  # The seed's clang: on Redox it cannot find its own resource directory.
  clang = ''
    resource=(${tools.llvm}/lib/clang/*)
    clang="${tools.llvm}/bin/clang --target=x86_64-unknown-redox -no-canonical-prefixes -resource-dir $resource"
  '';

  # The C library, as nix/pkgs/system/relibc.nix builds it with relibc's
  # Makefile (`make all install`): the steps of the pinned Makefile and
  # renamesyms.sh written out in bash, since the seed has no find or awk.
  # Headers come from the seed's cbindgen (the host's version). libc.so is
  # linked by ld.lld itself with the flags the host's compiler driver gives
  # it. The relibc-source-agreement check fails when the pinned Makefile or
  # scripts change.
  relibc = cargoBuild "relibc-native" sources.relibc sources.relibcVendor (buildStdRustc + clang + ''
    export TARGET=x86_64-unknown-redox
    build="$CARGO_TARGET_DIR/$TARGET"
    headers="$build/include"
    # The variables the Makefile exports, with relibc.nix's tool overrides.
    export CC="$clang" LD=${tools.llvm}/bin/ld.lld NM=${tools.llvm}/bin/llvm-nm
    export OBJCOPY=${tools.llvm}/bin/llvm-objcopy CFLAGS="-I$headers" CPPFLAGS=
    # relibc.nix's prefix map for build-std's units.
    export CARGO_TARGET_X86_64_UNKNOWN_REDOX_RUSTFLAGS="--remap-path-prefix=$sysroot/lib/rustlib/src/rust=/rustc-src"
    relibc_rustc() {
      cargo rustc --offline --frozen --release "$@"
    }
    buildstd=(-Z build-std=core,alloc,compiler_builtins --target=$TARGET)
    # renamesyms.sh: the dependencies' global text symbols, the allocator
    # shims and the mangled __rustc allocator symbols gain a __relibc_ prefix.
    renamesyms() {
      local target=$1 deps=$2 dep line symbol
      {
        for dep in "$deps"/*.rlib; do
          "$NM" --format=posix -g "$dep" > "$TMPDIR/nm.txt" 2>/dev/null || true
          while IFS= read -r line; do
            if [[ $line != *:* && $line =~ ^[[:space:]]*([^[:space:]]+)[[:space:]]+T([[:space:]]|$) ]]; then
              printf '%s __relibc_%s\n' "''${BASH_REMATCH[1]}" "''${BASH_REMATCH[1]}"
            fi
          done < "$TMPDIR/nm.txt"
        done
        for symbol in __rdl_oom __rg_alloc __rg_alloc_zeroed __rg_dealloc __rg_oom __rg_realloc \
          __rust_alloc __rust_alloc_error_handler __rust_alloc_error_handler_should_panic \
          __rust_alloc_zeroed __rust_dealloc __rust_no_alloc_shim_is_unstable __rust_realloc; do
          printf '%s __relibc_%s\n' "$symbol" "$symbol"
        done
        "$NM" --format=posix -g "$target" > "$TMPDIR/nm.txt" 2>/dev/null || true
        while IFS= read -r line; do
          line=''${line#"''${line%%[![:space:]]*}"}
          symbol=''${line%%[[:space:]]*}
          if [[ $symbol == *7___rustc* ]]; then
            printf '%s __relibc_%s\n' "$symbol" "$symbol"
          fi
        done < "$TMPDIR/nm.txt"
      } > "$TMPDIR/symbols.txt"
      sort -u "$TMPDIR/symbols.txt" > "$TMPDIR/symbols-sorted.txt"
      "$OBJCOPY" --redefine-syms="$TMPDIR/symbols-sorted.txt" "$target"
    }

    relibc_rustc "''${buildstd[@]}" -- --emit link="$build/release/librelibc.a"
    renamesyms "$build/release/librelibc.a" "$build/release/deps"
    bash stripcore.sh "$build/release/librelibc.a"
    for crt in crt0 crti crtn; do
      relibc_rustc --manifest-path src/$crt/Cargo.toml "''${buildstd[@]}" -- --emit obj="$build/release/$crt.o" -C panic=abort
    done
    relibc_rustc --manifest-path ld_so/Cargo.toml "''${buildstd[@]}" -- --emit obj="$build/release/ld_so.o" -C panic=abort

    # Every src/header directory but math (openlibm's) with a cbindgen.toml.
    rm -rf "$headers"
    mkdir -p "$headers"
    cp -r include/* "$headers"
    cp openlibm/include/*.h openlibm/src/*.h "$headers"
    for dir in src/header/*/; do
      header=''${dir%/}
      header=''${header#src/header/}
      if [[ $header != _* && $header != math && -f src/header/$header/cbindgen.toml ]]; then
        cat "src/header/$header/cbindgen.toml" cbindgen.globdefs.toml > "$TMPDIR/cbindgen.toml"
        ${tools.cbindgen}/bin/cbindgen "src/header/$header/mod.rs" --config="$TMPDIR/cbindgen.toml" \
          --output "$headers/''${header//_//}.h"
      fi
    done

    # openlibm's ARCH comes from `$(CC) -dumpmachine | sed`.
    rm -rf "$build/openlibm"
    cp -r openlibm "$build/openlibm"
    # Options first: the seed's make stops parsing options at the first
    # variable assignment.
    ${tools.make}/bin/make -s -C "$build/openlibm" SHELL=${tools.bash}/bin/bash ARCH=x86_64 AR="$AR" CC=" $CC" \
      LD="$LD" CPPFLAGS=" -fno-stack-protector -I$PWD/include -I$headers" libopenlibm.a
    renamesyms "$build/openlibm/libopenlibm.a" "$build/release/deps"

    printf '%s\n' "create $build/release/libc.a" "addlib $build/release/librelibc.a" \
      "addlib $build/openlibm/libopenlibm.a" save end > "$build/release/libc.a.mri"
    "$AR" -M < "$build/release/libc.a.mri"
    export PI_LLD_REAL="$LD"
    ${tools.lldWrapper}/bin/lld-wrapper -shared --eh-frame-hdr -m elf_x86_64 --hash-style=both \
      -z relro -z now --gc-sections --dynamic-list=dynlst.txt -z pack-relative-relocs --sort-common \
      --whole-archive "$build/release/ld_so.o" "$build/release/libc.a" --no-whole-archive \
      -soname libc.so.6 -o "$build/release/libc.so"

    # make install, then relibc.nix's copy of the dependencies' rlibs.
    # The seed's uutils has no rmdir; cargoBuild made this directory empty.
    rm -r "$out/bin"
    lib="$out/$TARGET/lib"
    mkdir -p "$out/$TARGET/include" "$lib/rustlib/$TARGET/lib"
    cp -r "$headers"/. "$out/$TARGET/include/"
    for file in libc.a libc.so crt0.o crti.o crtn.o; do
      cp "$build/release/$file" "$lib/"
    done
    ln -s libc.so "$lib/libc.so.6"
    ln -s libc.so "$lib/ld64.so.1"
    ln -s crt0.o "$lib/crt1.o"
    ln -s crt0.o "$lib/Scrt1.o"
    cp "$build/openlibm/libopenlibm.a" "$lib/libm.a"
    for empty in libdl libpthread librt; do
      "$AR" -rcs "$lib/$empty.a"
    done
    cp "$build/release/deps/"*.rlib "$lib/rustlib/$TARGET/lib/"
  '');

  # Programs linked against the guest-built relibc rather than the seed's
  # sysroot: C hello static and dynamic (the guest ld.so and libc.so through
  # PT_INTERP and RUNPATH), and Rust hello from the seed's rustc and std. Each
  # runs here and again in run-native-system-rebuild-test.sh.
  relibcProof = derivation {
    name = "relibc-native-proof";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    inherit relibc;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
    '' + clang + ''
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      export HOME="$TMPDIR/home" RAYON_NUM_THREADS=4 PI_LLD_REAL=${tools.llvm}/bin/ld.lld
      lib="$relibc/x86_64-unknown-redox/lib"
      include="$relibc/x86_64-unknown-redox/include"
      ld=${tools.lldWrapper}/bin/lld-wrapper
      mkdir -p "$HOME" "$out/bin" "$TMPDIR/unwind"
      cd "$TMPDIR"
      # std's unwind crate links libgcc_eh; the seed's unwind stubs provide it.
      cp ${tools.sysroot}/sysroot/lib/libgcc_eh.a unwind/

      printf '%s\n' '#include <stdio.h>' \
        'int main(int argc, char **argv) {' \
        '  printf("relibc-native-proof: c %d %d\n", argc, argv[0][0] != 0);' \
        '  return 0;' '}' > hello.c
      $clang -nostdlibinc -isystem "$include" -O2 -c hello.c -o hello.o
      $clang -nostdlibinc -isystem "$include" -O2 -fPIE -c hello.c -o hello-pie.o
      "$ld" -static -o "$out/bin/hello-c-static" "$lib/crt0.o" "$lib/crti.o" hello.o \
        -L "$lib" -L unwind -l:libc.a -l:libpthread.a -l:libgcc_eh.a "$lib/crtn.o"
      # libc.so leaves openlibm's __mul[sdx]c3 undefined, as the host's does;
      # ld.so binds PLT entries lazily, so programs that never call them load.
      "$ld" -pie --eh-frame-hdr --allow-shlib-undefined -dynamic-linker "$lib/ld64.so.1" -rpath "$lib" \
        -o "$out/bin/hello-c-dynamic" "$lib/crt0.o" "$lib/crti.o" hello-pie.o -L "$lib" -lc "$lib/crtn.o"

      printf '%s\n' 'fn main() {' \
        '    println!("relibc-native-proof: rust {}", std::env::args().count());' '}' > hello.rs
      ${tools.rustc}/bin/rustc --edition 2021 -O --target x86_64-unknown-redox hello.rs -o "$out/bin/hello-rust" \
        -C linker="$ld" -C linker-flavor=ld \
        -Z pre-link-arg="$lib/crt0.o" -Z pre-link-arg="$lib/crti.o" -C link-arg="$lib/crtn.o" \
        -L native="$lib" -L native=unwind

      ${tools.llvm}/bin/llvm-readelf -l -d "$out/bin/hello-c-dynamic" > "$out/hello-c-dynamic.elf"
      [[ $(<"$out/hello-c-dynamic.elf") == *"[Requesting program interpreter: $lib/ld64.so.1]"* ]]
      for program in hello-c-static hello-c-dynamic hello-rust; do
        "$out/bin/$program" > "$out/$program.out"
      done
      [[ $(<"$out/hello-c-static.out") == "relibc-native-proof: c 1 1" ]]
      [[ $(<"$out/hello-c-dynamic.out") == "relibc-native-proof: c 1 1" ]]
      [[ $(<"$out/hello-rust.out") == "relibc-native-proof: rust 1" ]]
    '') ];
  };
in
{
  inherit relibc relibcProof;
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
  # panic=abort with fat LTO.
  bootstrap = cargoBuild "redox-bootstrap-native" sources.bootstrap sources.bootstrapVendor (buildStdRustc + ''
    # Target flags only, so build scripts still link through the sysroot's cc.
    # lld-wrapper runs ld.lld with the stack it needs on Redox; the ld flavor
    # gets the arguments bootstrap.nix's `linker = "ld.lld"` gets.
    export PI_LLD_REAL=${tools.llvm}/bin/ld.lld
    export CARGO_TARGET_X86_64_UNKNOWN_REDOX_RUSTFLAGS="-C target-feature=+crt-static -C linker=${tools.lldWrapper}/bin/lld-wrapper -C linker-flavor=ld"
    cd bootstrap
    cargo -Z build-std=core,alloc,compiler_builtins -Z build-std-features=compiler-builtins-mem \
      build --offline --frozen --target x86_64-unknown-redox --release
    cp "${release}/bootstrap" "$out/bin/"
  '');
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
