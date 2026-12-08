# Native LLVM/Clang/LLD build, evaluated by Snix in the Redox guest.
# Source preparation and its patch live in native-sources; the compiler,
# runtimes, Ninja and Python used here are all guest-visible store paths.
{ relibc, libcxx, ninja, cpython }:
let
  tools = import ./stage0-tools.nix;
  sources = import /usr/src/native-kernel-rebuild/sources/guest.nix;
  seed = builtins.fromJSON (builtins.readFile ./seed.json);
  cmakePackages = builtins.filter (p: p.name == "cmake-redox") seed.packages;
  cmake = if cmakePackages == [ ] then
    throw "llvm-native: seed must contain cmake-redox 3.31.0"
  else (builtins.head cmakePackages).storePath;
  target = "x86_64-unknown-redox";
  sysroot = "${relibc}/${target}";
  clang = "${tools.llvm}/bin/clang";
  linker = "${tools.llvm}/bin/ld.lld";
  lib = "${sysroot}/lib";
  resourceFlags = "-no-canonical-prefixes -resource-dir ${tools.llvm}/lib/clang/21";
  cxxFlags = "--driver-mode=g++ ${resourceFlags} -U__unix__ -U__unix -Uunix -U__FLOAT128__ -U__SIZEOF_FLOAT128__ -D__redox__ -D_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE -nostdlibinc -isystem ${libcxx}/include/c++/v1 -isystem ${sysroot}/include -include ${sources.llvmRuntimes}/wchar_compat.h -std=gnu++17 -fPIC";
  # Assembler sources (LLVM's BLAKE3 .S files) need these too: a bare clang
  # cannot locate itself on Redox to run its -cc1as job.
  cFlags = "${resourceFlags} -D__redox__ -nostdlibinc -isystem ${sysroot}/include -fPIC";
  # Keep CRT objects before objects and the libraries after them. Unlike a
  # cross build, native tablegen uses the same compiler and target as LLVM.
  linkFlags = "-nostdlib -static -fuse-ld=lld ${lib}/crt0.o ${lib}/crti.o -L${libcxx}/lib -L${lib} -L${tools.sysroot}/sysroot/lib";
  cLibraries = "-l:libc.a -l:libpthread.a -l:libgcc_eh.a ${lib}/crtn.o";
  cxxLibraries = "-lc++ -lc++abi -lunwind ${cLibraries}";
  bootstrapInputs = builtins.readFile ./seed.json;
  environment = ''
    set -eu
    export PATH=${cmake}/bin:${ninja}/bin:${cpython}/bin:${tools.llvm}/bin:${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
    export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
    export CMAKE_GENERATOR=Ninja
    export CMAKE_BUILD_PARALLEL_LEVEL=2
    lib=${lib}
  '';
  llvm = derivation {
    name = "llvm-native";
    system = target;
    builder = "${tools.bash}/bin/bash";
    source = sources.llvmNative;
    inherit relibc libcxx ninja cpython cmake bootstrapInputs;
    args = [ "--noprofile" "--norc" "-c" (environment + ''
      # This probe is intentional: cmake-redox 3.31.0 currently replaces
      # libuv's process and filesystem functions with failure stubs. LLVM's
      # configure cannot be emulated by hand without omitting build targets.
      cat > "$TMPDIR/cmake-capabilities.cmake" <<'CMAKE'
      cmake_minimum_required(VERSION 3.31)
      if(NOT -1 EQUAL -1 OR NOT -1.25e2 LESS -1 OR "not-a-number" EQUAL 0)
        message(FATAL_ERROR "CMake numeric comparisons are not functional on Redox")
      endif()
      file(MAKE_DIRECTORY "$ENV{TMPDIR}/cmake-probe")
      file(WRITE "$ENV{TMPDIR}/cmake-probe/input" "file-works")
      file(READ "$ENV{TMPDIR}/cmake-probe/input" input)
      if(NOT input STREQUAL "file-works")
        message(FATAL_ERROR "CMake file API is not functional on Redox")
      endif()
      execute_process(COMMAND "${cpython}/bin/python3" -c "import json, pathlib, subprocess, sysconfig; print('python-works')"
        RESULT_VARIABLE status OUTPUT_VARIABLE output ERROR_VARIABLE error
        OUTPUT_STRIP_TRAILING_WHITESPACE)
      if(NOT status STREQUAL "0" OR NOT output STREQUAL "python-works")
        message(FATAL_ERROR "CMake process API cannot launch guest Python: ''${status}: ''${error}")
      endif()
      CMAKE
      ${cmake}/bin/cmake -P "$TMPDIR/cmake-capabilities.cmake"

      # CMake re-reads the toolchain in each try_compile project. Command-line
      # CMAKE_<LANG>_STANDARD_LIBRARIES alone disappear in those projects.
      # Leave the system name to the running Redox host so LLVM builds and
      # executes TableGen in this tree rather than a cross-build subproject.
      cat > "$TMPDIR/llvm-toolchain.cmake" <<'CMAKE'
      set(CMAKE_C_STANDARD_LIBRARIES_INIT "${cLibraries}")
      set(CMAKE_CXX_STANDARD_LIBRARIES_INIT "${cxxLibraries}")
      CMAKE

      mkdir -p "$TMPDIR/build"
      cd "$TMPDIR/build"
      ${cmake}/bin/cmake -S "$source/llvm" -B . -G Ninja \
        -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_INSTALL_PREFIX="$out" \
        "-DCMAKE_TOOLCHAIN_FILE=$TMPDIR/llvm-toolchain.cmake" \
        -DCMAKE_C_COMPILER="${clang}" -DCMAKE_CXX_COMPILER="${clang}" \
        -DCMAKE_C_COMPILER_TARGET=${target} -DCMAKE_CXX_COMPILER_TARGET=${target} \
        -DCMAKE_AR=${tools.llvm}/bin/llvm-ar -DCMAKE_RANLIB=${tools.llvm}/bin/llvm-ranlib \
        -DCMAKE_NM=${tools.llvm}/bin/llvm-nm -DCMAKE_LINKER=${linker} \
        "-DCMAKE_C_FLAGS=${cFlags}" "-DCMAKE_CXX_FLAGS=${cxxFlags}" \
        "-DCMAKE_ASM_FLAGS=${cFlags}" -DCMAKE_ASM_COMPILER_TARGET=${target} \
        "-DCMAKE_EXE_LINKER_FLAGS=${linkFlags}" \
        -DPython3_EXECUTABLE=${cpython}/bin/python3 \
        '-DLLVM_ENABLE_PROJECTS=clang;lld' -DLLVM_TARGETS_TO_BUILD=X86 \
        -DLLVM_HOST_TRIPLE:STRING=${target} -DLLVM_DEFAULT_TARGET_TRIPLE=${target} \
        -DLLVM_TARGET_ARCH=x86_64 \
        -DLLVM_BUILD_LLVM_DYLIB=OFF -DBUILD_SHARED_LIBS=OFF \
        -DLLVM_BUILD_STATIC=ON -DLLVM_ENABLE_RTTI=ON -DLLVM_ENABLE_THREADS=ON \
        -DLLVM_ENABLE_LIBCXX=ON \
        -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF \
        -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_LIBEDIT=OFF \
        -DLLVM_BUILD_EXAMPLES=OFF -DLLVM_BUILD_TESTS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_TESTS=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DCLANG_TOOL_C_INDEX_TEST_BUILD=OFF \
        -DCLANG_TOOL_CLANG_REPL_BUILD=OFF \
        -DLLVM_TOOLS_INSTALL_DIR=bin -DLLVM_UTILS_INSTALL_DIR=bin \
        -DUNIX=1 -DHAVE_CXX_ATOMICS_WITHOUT_LIB=ON \
        -DHAVE_CXX_ATOMICS64_WITHOUT_LIB=ON \
        -DHAVE_SYSEXITS_H=1 -DHAVE_PTHREAD_H=1 -DHAVE_SYS_MMAN_H=1 \
        -DHAVE_UNISTD_H=1 -DHAVE_SYS_IOCTL_H=1 -DHAVE_DLFCN_H=1 \
        -DHAVE_FENV_H=1 -DHAVE_GETPAGESIZE=1 -DHAVE_SYSCONF=1 \
        -DHAVE_GETRUSAGE=1 -DHAVE_ISATTY=1 -DHAVE_FUTIMENS=1 \
        -DHAVE_SETENV=1 -DHAVE_PREAD=1 -DHAVE_STRERROR_R=1 \
        -DHAVE_SIGALTSTACK=1 -DHAVE_SBRK=1 -DHAVE_GETAUXVAL=1 \
        -DHAVE_STRUCT_STAT_ST_MTIM_TV_NSEC=1 -DHAVE_FE_ALL_EXCEPT=1 \
        -DHAVE_FE_INEXACT=1 -DHAVE_PTHREAD_MUTEX_LOCK=1 \
        -DHAVE_PTHREAD_RWLOCK_INIT=1 -DLLVM_HAS_ATOMICS=1 -Wno-dev
      ${ninja}/bin/ninja -j 2
      ${ninja}/bin/ninja install
      # Rust's subsequent bootstrap needs llvm-config and the matching
      # static archives and headers. Never trim the install to executables.
      for path in bin/clang bin/ld.lld bin/lld-link bin/llvm-config \
        include/llvm/Config/llvm-config.h lib/libLLVMCore.a; do
        [[ -e "$out/$path" ]] || { echo "LLVM install missing $path" >&2; exit 1; }
      done
    '') ];
  };
  proof = derivation {
    name = "llvm-native-proof";
    system = target;
    builder = "${tools.bash}/bin/bash";
    inherit llvm relibc libcxx bootstrapInputs;
    args = [ "--noprofile" "--norc" "-c" (environment + ''
      export PATH="$llvm/bin:$PATH"
      export LD_LIBRARY_PATH="$llvm/lib:$LD_LIBRARY_PATH"
      mkdir -p "$out/bin"
      cd "$TMPDIR"
      printf '%s\n' '#include <stdio.h>' 'int main(void) {' \
        '  puts("llvm-native-proof: compiler and linker");' '  return 0;' '}' > hello.c
      "$llvm/bin/clang" --target=${target} -no-canonical-prefixes \
        -resource-dir "$llvm/lib/clang/21" -nostdlibinc \
        -isystem ${sysroot}/include -c hello.c -o hello.o
      # Invoke the newly built ELF linker, not the seed linker or wrapper.
      "$llvm/bin/ld.lld" -static --eh-frame-hdr -o "$out/bin/hello-llvm" \
        "$lib/crt0.o" "$lib/crti.o" hello.o -L "$lib" \
        -l:libc.a -l:libpthread.a ${tools.sysroot}/sysroot/lib/libgcc_eh.a "$lib/crtn.o"
      "$out/bin/hello-llvm" > "$out/result"
      [[ $(<"$out/result") == 'llvm-native-proof: compiler and linker' ]]
      printf '%s\n' '#include <string>' '#include <iostream>' \
        'int main() { std::cout << std::string("llvm-native-proof: c++") << std::endl; }' > hello.cpp
      "$llvm/bin/clang++" --target=${target} -no-canonical-prefixes \
        -resource-dir "$llvm/lib/clang/21" -nostdlibinc \
        -U__unix__ -U__unix -Uunix -U__FLOAT128__ -U__SIZEOF_FLOAT128__ \
        -D__redox__ -isystem ${libcxx}/include/c++/v1 -isystem ${sysroot}/include \
        -include ${sources.llvmRuntimes}/wchar_compat.h \
        -D_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE -c hello.cpp -o hello-cxx.o
      "$llvm/bin/ld.lld" -static --eh-frame-hdr -o "$out/bin/hello-llvm-cxx" \
        "$lib/crt0.o" "$lib/crti.o" hello-cxx.o -L ${libcxx}/lib \
        -lc++ -lc++abi -lunwind -L "$lib" -l:libc.a -l:libpthread.a \
        ${tools.sysroot}/sysroot/lib/libgcc_eh.a "$lib/crtn.o"
      "$out/bin/hello-llvm-cxx" > "$out/result-cxx"
      [[ $(<"$out/result-cxx") == 'llvm-native-proof: c++' ]]
      "$llvm/bin/llvm-config" --version > "$out/llvm-version"
      [[ $(<"$out/llvm-version") == 21.1.2* ]]
    '') ];
  };
in
{ inherit llvm proof; }
