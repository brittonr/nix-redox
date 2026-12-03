# Evaluated by Snix inside Redox: base, bootstrap, ion, redoxfs, netutils,
# userutils, relibc, libc++, ninja and CPython for the native system. Their
# sources, locks and vendor directories are prepared in the guest from pinned
# upstream sources (native-kernel-rebuild's sources/), like the initfs tools.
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
  # The host's clang (nixpkgs' upstream LLVM) has no Redox target and
  # predefines neither the unix macros nor the float128 ones for it; the
  # seed's clang (the Redox fork) does. libc++ is built, and its users
  # compile, without them as on the host: with __unix__, libc++'s <locale>
  # needs <nl_types.h> and catopen, which relibc lacks.
  hostClangDefines = "-U__unix__ -U__unix -Uunix -U__FLOAT128__ -U__SIZEOF_FLOAT128__";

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

  # libc++, libc++abi and libunwind against the guest-built relibc, as
  # nix/pkgs/userspace/libcxx-redox.nix builds them with LLVM's runtimes cmake
  # build (static libraries with exceptions, threads and the Redox locale
  # stubs). The seed has cmake but not the Python that build requires, so its
  # steps are written out here: the compile commands of its static targets
  # (cmake's flags for the host recipe's options, CMAKE_C_FLAGS and
  # CMAKE_CXX_FLAGS among them), llvm-ar and llvm-ranlib over its member
  # order, the files it configures and its install layout. The sources are
  # the host's tree (llvm-runtimes.patch makes the host recipe's edits); the
  # libcxx-source-agreement check fails when the build files followed here
  # change.
  libcxx = derivation {
    name = "libcxx-native";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    source = sources.llvmRuntimes;
    inherit relibc;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      shopt -s globstar dotglob
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      # The seed's clang: on Redox it cannot find its own resource directory.
      resource=(${tools.llvm}/lib/clang/*)
      cc=(${tools.llvm}/bin/clang -no-canonical-prefixes -resource-dir "$resource" ${hostClangDefines})
      cxx=("''${cc[@]}" --driver-mode=g++)
      sysroot="$relibc/x86_64-unknown-redox"
      # cmake's source and build directories.
      R="$TMPDIR/llvm-project"
      B="$R/build"
      v1="$B/include/c++/v1"
      cp -r "$source" "$R"
      chmod -R u+w "$R"
      mkdir -p "$B/lib" "$B/unwind" "$B/cxxabi" "$B/cxx/filesystem" "$B/cxx/ryu" "$B/cxx/experimental"

      # A list in a CMakeLists.txt: the entries after `set(NAME` up to `)`.
      cmake_list() {
        local line found=0
        while IFS= read -r line; do
          line=''${line#"''${line%%[![:space:]]*}"}
          if ((found)); then
            [[ $line == ")"* ]] && return
            if [[ -n $line && $line != "#"* ]]; then printf '%s\n' "$line"; fi
          elif [[ $line == "set($2" ]]; then
            found=1
          fi
        done < "$1"
      }
      # cmake's install of listed files: the directory SRC is copied in one
      # step, then the files LIST does not name are removed.
      install_listed() {
        local src=$1 dest=$2 file
        shift 2
        local -A listed=()
        for file; do
          listed[$file]=1
          [[ -f $src/$file ]]
        done
        mkdir -p "$dest"
        cp -r "$src/." "$dest/"
        for file in "$dest"/**; do
          if [[ -f $file && -z ''${listed[''${file#"$dest/"}]:-} ]]; then rm "$file"; fi
        done
      }
      # configure_file(@ONLY) over these values: #cmakedefine and
      # #cmakedefine01 lines and @VAR@ references. __config_site's values are
      # those cmake derives from the host recipe's options.
      declare -A config=(
        [_LIBCPP_ABI_VERSION]=1 [_LIBCPP_ABI_NAMESPACE]=__1 [_LIBCPP_HAS_THREADS]=1
        [_LIBCPP_HAS_MONOTONIC_CLOCK]=1 [_LIBCPP_HAS_TERMINAL]=1 [_LIBCPP_HAS_THREAD_API_PTHREAD]=1
        [_LIBCPP_HAS_FILESYSTEM]=1 [_LIBCPP_HAS_RANDOM_DEVICE]=1 [_LIBCPP_HAS_LOCALIZATION]=1
        [_LIBCPP_HAS_WIDE_CHARACTERS]=1 [_LIBCPP_PSTL_BACKEND_STD_THREAD]=1
        [_LIBCPP_HARDENING_MODE_DEFAULT]=2
        [LIBCXX_CONFIG_SITE_MODULE_ENTRY]='textual header "__config_site"'
        [LIBCXX_MODULE_RELATIVE_PATH]=../share/libc++/v1
      )
      # Glob matching only: the guest's bash regex (relibc's regcomp) left
      # __config_site's #cmakedefine lines unconfigured.
      configure() {
        local line name rest out var
        while IFS= read -r line || [[ -n $line ]]; do
          if [[ $line == "#cmakedefine01 "* ]]; then
            name=''${line#"#cmakedefine01 "}
            name=''${name%% *}
            if [[ -n ''${config[$name]:-} ]]; then line="#define $name 1"; else line="#define $name 0"; fi
          elif [[ $line == "#cmakedefine "* ]]; then
            rest=''${line#"#cmakedefine "}
            name=''${rest%% *}
            rest=''${rest:''${#name}}
            if [[ -n ''${config[$name]:-} ]]; then line="#define $name$rest"; else line="/* #undef $name */"; fi
          fi
          out=
          while [[ $line == *@*@* ]]; do
            out+=''${line%%@*}
            rest=''${line#*@}
            var=''${rest%%@*}
            if [[ -n $var && $var != *[!A-Za-z0-9_]* ]]; then
              out+=''${config[$var]:-}
              line=''${rest#*@}
            else
              out+=@
              line=$rest
            fi
          done
          printf '%s\n' "$out$line"
        done < "$1" > "$2"
      }
      # generate_iwyu_mapping.py's IWYU_mapping: the public headers a libc++
      # header maps to, in `public`.
      iwyu() {
        public=()
        case $1 in
        __cxx03/?* | __debug_utils/?* | __fwd/get.h* | __pstl/?* | __support/?* | __utility/private_constructor_tag.h*) ;;
        __bits) public=(bits) ;;
        __bit_reference | __fwd/bit_reference.h) public=(bitset vector) ;;
        __configuration/?* | __config) public=(version) ;;
        __hash_table) public=(unordered_map unordered_set) ;;
        __locale | __locale_dir/?*) public=(locale) ;;
        __math/?*) public=(cmath) ;;
        __node_handle) public=(map set unordered_map unordered_set) ;;
        __split_buffer) public=(deque vector) ;;
        __thread/support.h* | __thread/support/?*) public=(atomic mutex semaphore thread) ;;
        __tree) public=(map set) ;;
        __fwd/byte.h) public=(cstddef) ;;
        __fwd/pair.h) public=(utility) ;;
        __fwd/subrange.h) public=(ranges) ;;
        __fwd/fstream.h* | __fwd/ios.h* | __fwd/istream.h* | __fwd/ostream.h* | __fwd/sstream.h* | __fwd/streambuf.h*)
          public=(iosfwd) ;;
        __fwd/?*.h*)
          name=''${1#__fwd/}
          public=("''${name%.h*}")
          ;;
        __[!/]*/?*)
          name=''${1#__}
          public=("''${name%%/*}")
          ;;
        esac
      }

      # generate-cxx-headers and generate-cxxabi-headers: the build's include
      # directory, which the libraries compile against and install.
      cmake_list "$R/libcxx/include/CMakeLists.txt" files > "$TMPDIR/headers.txt"
      mapfile -t headers < "$TMPDIR/headers.txt"
      install_listed "$R/libcxx/include" "$v1" "''${headers[@]}"
      configure "$R/libcxx/include/__config_site.in" "$v1/__config_site"
      # The host recipe's addition to the configured __config_site.
      printf '%s\n' "" "  // Redox OS (relibc) has clock_gettime with CLOCK_MONOTONIC" \
        "  #ifndef _LIBCPP_HAS_CLOCK_GETTIME" "  #define _LIBCPP_HAS_CLOCK_GETTIME" "  #endif" >> "$v1/__config_site"
      cp "$R/libcxx/vendor/llvm/default_assertion_handler.in" "$v1/__assertion_handler"
      configure "$R/libcxx/include/module.modulemap.in" "$v1/module.modulemap"
      for path in "$R"/libcxx/include/**; do
        name=''${path##*/}
        [[ -f $path && $name == [_a-z]* ]] || continue
        case $name in module.modulemap.in | CMakeLists.txt | libcxx.imp | __config_site.in) continue ;; esac
        header=''${path#"$R/libcxx/include/"}
        iwyu "$header"
        for name in "''${public[@]}"; do
          printf '%s\t%s\n' "$header" "$name"
        done
      done > "$TMPDIR/iwyu.txt"
      LC_ALL=C sort "$TMPDIR/iwyu.txt" > "$TMPDIR/iwyu-sorted.txt"
      {
        echo "["
        while IFS=$'\t' read -r header name; do
          printf '  { include: [ "<%s>", "private", "<%s>", "public" ] },\n' "$header" "$name"
        done < "$TMPDIR/iwyu-sorted.txt"
        echo "]"
      } > "$v1/libcxx.imp"
      cp "$R/libcxxabi/include/cxxabi.h" "$R/libcxxabi/include/__cxxabi_config.h" "$v1/"

      # The host recipe's CMAKE_C_FLAGS and CMAKE_CXX_FLAGS (its compiler
      # target and sysroot first), the runtimes build's LLVM and Release flags
      # for C and C++, and the libraries' shared warnings.
      target=(--target=x86_64-unknown-redox "--sysroot=$sysroot")
      cflags=("''${target[@]}" -D__redox__ -D_LIBUNWIND_USE_DL_ITERATE_PHDR=1 -fPIC "-I$sysroot/include"
        -include "$R/wchar_compat.h")
      cxxflags=("''${target[@]}" -D__redox__ -D_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE -D_LIBUNWIND_USE_DL_ITERATE_PHDR=1
        -fPIC "-I$sysroot/include" -include "$R/wchar_compat.h" "-I$R/libc" "-I$R/libc-stubs")
      llvmc=(-Werror=date-time -Werror=unguarded-availability-new -Wall -Wextra -Wno-unused-parameter
        -Wwrite-strings -Wcast-qual -Wmissing-field-initializers -Wimplicit-fallthrough -Wcovered-switch-default
        -Wstring-conversion -Wmisleading-indentation -Wctad-maybe-unsupported -ffunction-sections -fdata-sections
        -O3 -DNDEBUG)
      llvmcxx=(-fvisibility-inlines-hidden -Werror=date-time -Werror=unguarded-availability-new -Wall -Wextra
        -Wno-unused-parameter -Wwrite-strings -Wcast-qual -Wmissing-field-initializers -Wimplicit-fallthrough
        -Wcovered-switch-default -Wno-noexcept-type -Wnon-virtual-dtor -Wdelete-non-virtual-dtor -Wsuggest-override
        -Wstring-conversion -ffunction-sections -fdata-sections -O3 -DNDEBUG)
      warn=(-Wall -Wextra -Wnewline-eof -Wshadow -Wwrite-strings -Wno-unused-parameter -Wno-long-long
        -Werror=return-type -Wextra-semi -Wundef -Wunused-template -Wformat-nonliteral -Wzero-length-array
        -Wdeprecated-redundant-constexpr-static-def -Wno-nullability-completeness -Wno-user-defined-literals
        -Wno-covered-switch-default -Wno-suggest-override -Wno-error)
      stdc=(-D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS)
      prefixmap="-fdebug-prefix-map=$v1=$R/libcxx/include"
      # llvm-ar qc and llvm-ranlib, as cmake archives each library.
      archive() {
        ${tools.llvm}/bin/llvm-ar qc "$@"
        ${tools.llvm}/bin/llvm-ranlib "$1"
      }

      # unwind_static: C++, C and assembly. cmake gives the assembly neither
      # CMAKE_C_FLAGS nor a target, so it builds for the compiler's default.
      defs=(-D_LIBCPP_HAS_NO_PRAGMA_SYSTEM_HEADER -D_LIBUNWIND_LINK_DL_LIB -D_LIBUNWIND_LINK_PTHREAD_LIB "''${stdc[@]}"
        "-I$R/libunwind/include")
      opts=(-fPIC -Werror=return-type -funwind-tables -nostdinc++ -D_DEBUG -UNDEBUG -D_LIBUNWIND_IS_NATIVE_ONLY
        "''${warn[@]}" -pedantic -fno-rtti)
      objects=()
      for src in libunwind.cpp Unwind-EHABI.cpp Unwind-seh.cpp; do
        "''${cxx[@]}" "''${target[@]}" "''${defs[@]}" "''${cxxflags[@]}" "''${llvmcxx[@]}" -std=c++17 "''${opts[@]}" \
          -fstrict-aliasing -fno-exceptions -fno-rtti -o "$B/unwind/$src.obj" -c "$R/libunwind/src/$src"
        objects+=("$B/unwind/$src.obj")
      done
      for src in UnwindLevel1.c UnwindLevel1-gcc-ext.c Unwind-sjlj.c Unwind-wasm.c; do
        "''${cc[@]}" "''${target[@]}" "''${defs[@]}" "''${cflags[@]}" "''${llvmc[@]}" "''${opts[@]}" -std=c99 -fexceptions \
          -o "$B/unwind/$src.obj" -c "$R/libunwind/src/$src"
        objects+=("$B/unwind/$src.obj")
      done
      for src in UnwindRegistersRestore.S UnwindRegistersSave.S; do
        "''${cc[@]}" "--sysroot=$sysroot" "''${defs[@]}" -O3 -DNDEBUG "''${opts[@]}" \
          -o "$B/unwind/$src.obj" -c "$R/libunwind/src/$src"
        objects+=("$B/unwind/$src.obj")
      done
      archive "$B/lib/libunwind.a" "''${objects[@]}"

      # cxxabi_static.
      defs=(-DHAVE___CXA_THREAD_ATEXIT_IMPL -DLIBCXX_BUILDING_LIBCXXABI -D_LIBCPP_BUILDING_LIBRARY
        -D_LIBCPP_HAS_NO_PRAGMA_SYSTEM_HEADER -D_LIBCPP_HAS_THREAD_API_PTHREAD -D_LIBCXXABI_BUILDING_LIBRARY
        -D_LIBCXXABI_LINK_PTHREAD_LIB "''${stdc[@]}" "-I$R/libunwind/include" "-I$R/libcxxabi/../libcxx/src"
        "-I$R/libcxxabi/include" "-I$v1")
      objects=()
      for src in cxa_aux_runtime.cpp cxa_default_handlers.cpp cxa_demangle.cpp cxa_exception_storage.cpp \
        cxa_guard.cpp cxa_handlers.cpp cxa_vector.cpp cxa_virtual.cpp stdlib_exception.cpp stdlib_stdexcept.cpp \
        stdlib_typeinfo.cpp abort_message.cpp fallback_malloc.cpp private_typeinfo.cpp stdlib_new_delete.cpp \
        cxa_exception.cpp cxa_personality.cpp; do
        "''${cxx[@]}" "''${target[@]}" "''${defs[@]}" "''${cxxflags[@]}" "''${llvmcxx[@]}" -std=c++23 -nostdinc++ \
          -fstrict-aliasing -funwind-tables -D_DEBUG -UNDEBUG "''${warn[@]}" -fsized-deallocation "$prefixmap" \
          -o "$B/cxxabi/$src.obj" -c "$R/libcxxabi/src/$src"
        objects+=("$B/cxxabi/$src.obj")
      done
      archive "$B/lib/libc++abi.a" "''${objects[@]}"

      # cxx_static, with the host recipe's wchar_stubs_redox.cpp first, and
      # cxx_experimental.
      defs=(-DLIBCXX_BUILDING_LIBCXXABI -D_LIBCPP_BUILDING_LIBRARY -D_LIBCPP_HAS_NO_PRAGMA_SYSTEM_HEADER
        -D_LIBCPP_LINK_PTHREAD_LIB -D_LIBCPP_LINK_RT_LIB -D_LIBCPP_REMOVE_TRANSITIVE_INCLUDES "''${stdc[@]}")
      opts=(-std=c++23 -faligned-allocation -nostdinc++ -fvisibility-inlines-hidden -fvisibility=hidden
        -fsized-deallocation "''${warn[@]}")
      objects=()
      for src in wchar_stubs_redox.cpp algorithm.cpp any.cpp bind.cpp call_once.cpp charconv.cpp chrono.cpp \
        error_category.cpp exception.cpp expected.cpp filesystem/filesystem_clock.cpp \
        filesystem/filesystem_error.cpp filesystem/path.cpp functional.cpp hash.cpp memory.cpp \
        memory_resource.cpp new_handler.cpp new_helpers.cpp optional.cpp print.cpp random_shuffle.cpp \
        ryu/d2fixed.cpp ryu/d2s.cpp ryu/f2s.cpp stdexcept.cpp string.cpp system_error.cpp typeinfo.cpp \
        valarray.cpp variant.cpp vector.cpp verbose_abort.cpp atomic.cpp barrier.cpp \
        condition_variable_destructor.cpp condition_variable.cpp future.cpp mutex_destructor.cpp mutex.cpp \
        shared_mutex.cpp thread.cpp random.cpp fstream.cpp ios.cpp ios.instantiations.cpp iostream.cpp \
        locale.cpp ostream.cpp regex.cpp strstream.cpp filesystem/directory_entry.cpp \
        filesystem/directory_iterator.cpp filesystem/operations.cpp filesystem/int128_builtins.cpp; do
        "''${cxx[@]}" "''${target[@]}" "''${defs[0]}" -DLIBC_NAMESPACE=__llvm_libc_common_utils "''${defs[@]:1}" \
          "-I$R/libcxx/src" "-I$v1" "-I$R/libcxxabi/include" "''${cxxflags[@]}" "''${llvmcxx[@]}" "''${opts[@]}" \
          "$prefixmap" -o "$B/cxx/$src.obj" -c "$R/libcxx/src/$src"
        objects+=("$B/cxx/$src.obj")
      done
      archive "$B/lib/libc++.a" "''${objects[@]}"
      objects=()
      for src in experimental/keep.cpp experimental/log_hardening_failure.cpp; do
        "''${cxx[@]}" "''${target[@]}" "''${defs[@]}" "-I$v1" "-I$R/libcxxabi/include" "''${cxxflags[@]}" \
          "''${llvmcxx[@]}" "''${opts[@]}" -D_LIBCPP_ENABLE_EXPERIMENTAL "$prefixmap" \
          -o "$B/cxx/$src.obj" -c "$R/libcxx/src/$src"
        objects+=("$B/cxx/$src.obj")
      done
      archive "$B/lib/libc++experimental.a" "''${objects[@]}"

      # make install: libunwind's headers, the build's include directory, the
      # libraries, and the std modules with their manifest.
      mkdir -p "$out/include/c++" "$out/lib"
      cp -r "$R/libunwind/include/." "$out/include/"
      rm "$out/include/CMakeLists.txt"
      cp -r "$v1" "$out/include/c++/v1"
      cp "$B/lib/libunwind.a" "$B/lib/libc++abi.a" "$B/lib/libc++.a" "$B/lib/libc++experimental.a" "$out/lib/"
      configure "$R/libcxx/modules/modules.json.in" "$out/lib/libc++.modules.json"
      cmake_list "$R/libcxx/modules/CMakeLists.txt" LIBCXX_MODULE_STD_SOURCES > "$TMPDIR/std.txt"
      cmake_list "$R/libcxx/modules/CMakeLists.txt" LIBCXX_MODULE_STD_COMPAT_SOURCES > "$TMPDIR/std-compat.txt"
      mapfile -t std < "$TMPDIR/std.txt"
      mapfile -t compat < "$TMPDIR/std-compat.txt"
      modules="$out/share/libc++/v1"
      install_listed "$R/libcxx/modules" "$modules" "''${std[@]}" "''${compat[@]}"
      config[LIBCXX_MODULE_STD_INCLUDE_SOURCES]=$(printf '#include "%s"\n' "''${std[@]}")$'\n'
      config[LIBCXX_MODULE_STD_COMPAT_INCLUDE_SOURCES]=$(printf '#include "%s"\n' "''${compat[@]}")$'\n'
      configure "$R/libcxx/modules/std.cppm.in" "$modules/std.cppm"
      configure "$R/libcxx/modules/std.compat.cppm.in" "$modules/std.compat.cppm"
    '' ];
  };

  # The seed's clang++ for programs against the guest-built libc++ and relibc
  # ($libcxx, $relibc): the headers and Redox defines libc++ was built with,
  # and its static libraries to link.
  guestCxx = clang + ''
    cxx=($clang --driver-mode=g++ ${hostClangDefines} -nostdinc++ -nostdlibinc -isystem "$libcxx/include/c++/v1"
      -isystem "$relibc/x86_64-unknown-redox/include" -D__redox__ -D_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE
      -include ${sources.llvmRuntimes}/wchar_compat.h)
    cxxlibs=(-L "$libcxx/lib" -lc++ -lc++abi -lunwind)
  '';

  # A C++ program (iostream, std::string, an exception thrown and caught)
  # built with the seed's clang against the guest-built libc++ and relibc:
  # static, and dynamic with the guest's ld.so and libc.so through PT_INTERP
  # and RUNPATH (libc++ is static only, as on the host). Each runs here and
  # again in run-native-system-rebuild-test.sh.
  libcxxProof = derivation {
    name = "libcxx-native-proof";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    inherit relibc libcxx;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
    '' + guestCxx + ''
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      export PI_LLD_REAL=${tools.llvm}/bin/ld.lld
      lib="$relibc/x86_64-unknown-redox/lib"
      ld=${tools.lldWrapper}/bin/lld-wrapper
      mkdir -p "$out/bin"
      cd "$TMPDIR"
      printf '%s\n' '#include <iostream>' '#include <stdexcept>' '#include <string>' \
        'int main(int argc, char **argv) {' \
        '  std::string message = "libcxx-native-proof:";' \
        '  try {' \
        '    throw std::runtime_error(argv[0][0] != 0 ? "caught" : "empty");' \
        '  } catch (const std::exception &error) {' \
        '    message += std::string(" ") + error.what();' \
        '  }' \
        '  std::cout << message << " " << argc << std::endl;' \
        '  return 0;' '}' > hello.cpp
      "''${cxx[@]}" -O2 -c hello.cpp -o hello.o
      "''${cxx[@]}" -O2 -fPIE -c hello.cpp -o hello-pie.o
      "$ld" -static --eh-frame-hdr -o "$out/bin/hello-cxx-static" "$lib/crt0.o" "$lib/crti.o" hello.o \
        "''${cxxlibs[@]}" -L "$lib" -l:libc.a -l:libpthread.a "$lib/crtn.o"
      # libc.so leaves openlibm's __mul[sdx]c3 undefined (relibcProof).
      "$ld" -pie --eh-frame-hdr --allow-shlib-undefined -dynamic-linker "$lib/ld64.so.1" -rpath "$lib" \
        -o "$out/bin/hello-cxx-dynamic" "$lib/crt0.o" "$lib/crti.o" hello-pie.o "''${cxxlibs[@]}" -L "$lib" -lc \
        "$lib/crtn.o"

      ${tools.llvm}/bin/llvm-readelf -l -d "$out/bin/hello-cxx-dynamic" > "$out/hello-cxx-dynamic.elf"
      [[ $(<"$out/hello-cxx-dynamic.elf") == *"[Requesting program interpreter: $lib/ld64.so.1]"* ]]
      for program in hello-cxx-static hello-cxx-dynamic; do
        "$out/bin/$program" > "$out/$program.out"
        [[ $(<"$out/$program.out") == "libcxx-native-proof: caught 1" ]]
      done
    '') ];
  };

  # Ninja (native-sources' ninja: nixpkgs' release with nixpkgs' patches and
  # ninja-redox.patch) with the seed's clang against the guest-built libc++
  # and relibc, linked statically. The seed has no Python for configure.py,
  # so its build for a POSIX platform outside its list is written out:
  # configure's release cflags, the core sources with the re2c lexers checked
  # into src/, jobserver-posix and subprocess-posix (pselect, as without
  # USE_PPOLL) archived as libninja.a, then ninja.cc linked against it. The
  # browse tool is left out: it needs Python when it runs. The
  # ninja-source-agreement check fails when configure.py changes.
  ninja = derivation {
    name = "ninja-native";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    source = sources.ninja;
    inherit relibc libcxx;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
    '' + guestCxx + ''
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      export PI_LLD_REAL=${tools.llvm}/bin/ld.lld
      lib="$relibc/x86_64-unknown-redox/lib"
      cp -r "$source" "$TMPDIR/ninja"
      chmod -R u+w "$TMPDIR/ninja"
      mkdir "$TMPDIR/ninja/build"
      cd "$TMPDIR/ninja/build"
      cflags=(-g -Wall -Wextra -Wno-deprecated -Wno-missing-field-initializers -Wno-unused-parameter -fno-rtti
        -fno-exceptions -std=c++14 -fvisibility=hidden '-DNINJA_PYTHON="python"' -O2 -DNDEBUG)
      objects=()
      for name in depfile_parser lexer build build_log clean clparser debug_flags deps_log disk_interface \
        dyndep dyndep_parser edit_distance elide_middle eval_env graph graphviz jobserver json line_printer \
        manifest_parser metrics missing_deps parser real_command_runner state status_printer string_piece_util \
        util version jobserver-posix subprocess-posix; do
        "''${cxx[@]}" "''${cflags[@]}" -c "../src/$name.cc" -o "$name.o"
        objects+=("$name.o")
      done
      ${tools.llvm}/bin/llvm-ar crs libninja.a "''${objects[@]}"
      "''${cxx[@]}" "''${cflags[@]}" -c ../src/ninja.cc -o ninja.o
      mkdir -p "$out/bin"
      ${tools.lldWrapper}/bin/lld-wrapper -static --eh-frame-hdr -o "$out/bin/ninja" "$lib/crt0.o" "$lib/crti.o" \
        ninja.o libninja.a "''${cxxlibs[@]}" -L "$lib" -l:libc.a -l:libpthread.a "$lib/crtn.o"
    '') ];
  };

  # The guest-built ninja runs here and again in
  # run-native-system-rebuild-test.sh: its version against the source's, then
  # project/build.ninja's three steps over a C program against the guest-built
  # relibc (compile, link, run it), then again with nothing to do. Ninja runs
  # each command with `sh -c` from PATH (nixpkgs' patch): the seed's bash.
  ninjaProof = derivation {
    name = "ninja-native-proof";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    inherit relibc ninja;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
    '' + clang + ''
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      lib="$relibc/x86_64-unknown-redox/lib"
      # bin/: ninja and the `sh` it runs commands with (nixpkgs' patch spawns
      # `sh` from PATH), the seed's bash.
      mkdir -p "$out/bin" "$out/project"
      ln -s "$ninja/bin/ninja" "$out/bin/ninja"
      ln -s ${tools.bash}/bin/bash "$out/bin/sh"
      export PATH="$out/bin:$PATH"
      cd "$out/project"
      printf '%s\n' '#include <stdio.h>' 'int main(void) {' '  puts("ninja-native-proof: built");' '  return 0;' \
        '}' > hello.c
      # Self-contained: the guest test runs it with its own environment.
      env="LD_LIBRARY_PATH=${tools.llvm}/lib:/lib"
      cc="$env $clang -nostdlibinc -isystem $relibc/x86_64-unknown-redox/include -O2"
      ld="$env PI_LLD_REAL=${tools.llvm}/bin/ld.lld ${tools.lldWrapper}/bin/lld-wrapper -static"
      libs="-L $lib -l:libc.a -l:libpthread.a ${tools.sysroot}/sysroot/lib/libgcc_eh.a $lib/crtn.o"
      printf '%s\n' 'rule cc' "  command = $cc -c \$in -o \$out" \
        'rule link' "  command = $ld -o \$out $lib/crt0.o $lib/crti.o \$in $libs" \
        'rule run' '  command = ./$in > $out' \
        'build hello.o: cc hello.c' 'build hello: link hello.o' 'build hello.out: run hello' > build.ninja

      version=$(<"${sources.ninja}/src/version.cc")
      version=''${version#*'kNinjaVersion = "'}
      ninja --version > "$out/version.out"
      [[ $(<"$out/version.out") == "''${version%%'"'*}" ]]
      cp -r "$out/project" "$TMPDIR/project"
      cd "$TMPDIR/project"
      # Ninja prints a failed command and its output on stdout.
      ninja > "$out/build.out" || { cat "$out/build.out" >&2; exit 1; }
      cp hello.out "$out/hello.out"
      [[ $(<hello.out) == "ninja-native-proof: built" ]] || { cat "$out/build.out" hello.out >&2; exit 1; }
      ninja > "$out/rebuild.out"
      [[ $(<"$out/rebuild.out") == "ninja: no work to do." ]] || { cat "$out/rebuild.out" >&2; exit 1; }
    '') ];
  };

  # CPython (native-sources' cpython: nixpkgs' python3 release with nixpkgs'
  # patches and cpython-redox.patch) with the seed's clang against the
  # guest-built relibc, linked statically. The seed has no sed, awk or Python
  # for configure and its Makefile, so the tree carries what a host run of
  # configure for x86_64-unknown-redox writes (the cpython-source-agreement
  # check regenerates it): pyconfig.h, Modules/config.c with every module
  # configure enables built in (MODULE_BUILDTYPE=static), and
  # redox-build-steps, the Makefile's commands for Programs/_freeze_module
  # and python. They run here in order with the host's compiler flags; the
  # frozen modules come from the C freezer just linked, as a native build
  # freezes importlib's bootstrap, rather than from a build Python running
  # Programs/_freeze_module.py (the code objects are equal). The standard
  # library is installed without its tests.
  cpython = derivation {
    name = "cpython-native";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    source = sources.cpython;
    inherit relibc;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
    '' + clang + ''
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      export PI_LLD_REAL=${tools.llvm}/bin/ld.lld
      lib="$relibc/x86_64-unknown-redox/lib"
      # configure's compiler: the host's clang (hostClangDefines) with
      # -D__redox__ and relibc's headers.
      cc=($clang ${hostClangDefines} -D__redox__ -nostdlibinc -isystem "$relibc/x86_64-unknown-redox/include")
      cp -r "$source" "$TMPDIR/cpython"
      chmod -R u+w "$TMPDIR/cpython"
      cd "$TMPDIR/cpython"
      while read -r step rest; do
        eval "args=($rest)"
        case $step in
          cflags) cflags=("''${args[@]}") ;;
          compile) "''${cc[@]}" "''${args[@]:2}" -c "''${args[1]}" -o "''${args[0]}" ;;
          archive) ${tools.llvm}/bin/llvm-ar rcs "''${args[@]}" ;;
          link)
            ${tools.lldWrapper}/bin/lld-wrapper -static --eh-frame-hdr -o "''${args[0]}" "$lib/crt0.o" "$lib/crti.o" \
              "''${args[@]:1}" -L "$lib" -l:libc.a -l:libpthread.a "$lib/crtn.o"
            ;;
          freeze) ./Programs/_freeze_module "''${args[@]}" ;;
          *)
            echo "unknown step in redox-build-steps: $step" >&2
            exit 1
            ;;
        esac
      done < redox-build-steps
      # VERSION, as configure gave it to getpath.
      steps=$(<redox-build-steps)
      version=''${steps#*-DVERSION=\"}
      version=''${version%%\"*}
      stdlib="$out/lib/python$version"
      # getpath finds the prefix from os.py and the exec prefix from
      # lib-dynload (empty: every module is built in).
      mkdir -p "$out/bin" "$stdlib/lib-dynload"
      cp python "$out/bin/python$version"
      ln -s "python$version" "$out/bin/python3"
      for entry in Lib/*; do
        if [[ $entry != Lib/test ]]; then
          cp -r "$entry" "$stdlib/"
        fi
      done
    '') ];
  };

  # The guest-built CPython runs here and again in
  # run-native-system-rebuild-test.sh: `python3 -c` printing a computed
  # value; then, with modules.py as -c's program, built-in C modules (math,
  # _struct, select over a pipe) and subprocess running python3 as a child;
  # then proof.py, a script over re, collections, json and hashlib.
  cpythonProof = derivation {
    name = "cpython-native-proof";
    system = "x86_64-unknown-redox";
    builder = "${tools.bash}/bin/bash";
    inherit cpython;
    bootstrapInputs = builtins.readFile ./seed.json;
    args = [ "--noprofile" "--norc" "-c" ''
      set -eu
      export PATH=${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      mkdir -p "$out"
      ln -s "$cpython" "$out/cpython"
      python="$cpython/bin/python3"
      printf '%s\n' 'import math, _struct, os, select, subprocess, sys' \
        'print("math", math.factorial(20), math.isqrt(10**12), round(math.pi, 6))' \
        'print("struct", _struct.pack("<HI", 7, 65536).hex(), _struct.unpack(">h", b"\xff\xfe")[0])' \
        'r, w = os.pipe()' 'os.write(w, b"x")' \
        'print("select", select.select([r], [], [], 10)[0] == [r])' \
        'child = subprocess.run([sys.executable, "-c", "import sys; print(sys.platform, 6 * 7)"],' \
        '                       capture_output=True, text=True, timeout=60)' \
        'print("subprocess", child.returncode, child.stdout.strip())' > "$out/modules.py"
      printf '%s\n' 'import collections, hashlib, json, re, sys' \
        'words = re.findall(r"[a-z]+", "the quick brown fox jumps over the lazy dog and the end")' \
        'counts = collections.Counter(words)' \
        'digest = hashlib.sha256(json.dumps(counts.most_common(3)).encode()).hexdigest()' \
        'print("script", sys.argv[1], counts.most_common(1)[0], digest[:16])' > "$out/proof.py"
      # Every failure prints what Python wrote.
      run() {
        local name=$1
        shift
        "$python" "$@" > "$out/$name.out" 2>&1 || { cat "$out/$name.out" >&2; exit 1; }
      }
      run compute -c 'print(sum(i * i for i in range(10)))'
      run modules -c "$(<"$out/modules.py")"
      run script "$out/proof.py" redox
      expect() {
        [[ $(<"$out/$1.out") == "$2" ]] || { printf 'unexpected %s.out:\n' "$1" >&2; cat "$out/$1.out" >&2; exit 1; }
      }
      expect compute 285
      expect modules "$(printf '%s\n' 'math 2432902008176640000 1000000 3.141593' 'struct 070000000100 -2' \
        'select True' 'subprocess 0 redox 42')"
      expect script "script redox ('the', 3) f9845f79878081c8"
    '' ];
  };
in
{
  inherit relibc relibcProof libcxx libcxxProof ninja ninjaProof cpython cpythonProof;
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
  redoxfsArchive = cargoBuild "redoxfs-archive-native" sources.redoxfs sources.redoxfsVendor (binary "redoxfs-ar");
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
