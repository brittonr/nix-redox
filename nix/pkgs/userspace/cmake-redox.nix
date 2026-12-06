# cmake — cross-compiled build system for Redox OS
#
# CMake bootstraps itself: it has a ./bootstrap script that builds a
# minimal cmake, then uses that to build the full cmake.
#
# For cross-compilation, we:
# 1. Build a native cmake on the host (already in nixpkgs)
# 2. Use it to cross-compile cmake for Redox
#
# We use cmake's bundled third-party libraries (curl, zlib, etc.) rather
# than system versions to minimize cross-compilation dependencies.
# The bundled versions are well-tested and avoid pkg-config issues.

{
  pkgs,
  lib,
  redoxTarget,
  relibc,
  stubLibs,
  redox-zlib,
  redox-zstd,
  redox-openssl,
  redox-expat,
  redox-bzip2,
  redox-libcxx,
  ...
}:

let
  mkCLibrary = import ./mk-c-library.nix {
    inherit
      pkgs
      lib
      redoxTarget
      relibc
      ;
  };

  targetArch = builtins.head (lib.splitString "-" redoxTarget);
  sysroot = "${relibc}/${redoxTarget}";

  cc = "${pkgs.llvmPackages.clang-unwrapped}/bin/clang";
  cxx = "${pkgs.llvmPackages.clang-unwrapped}/bin/clang++";
  ar = "${pkgs.llvmPackages.bintools-unwrapped}/bin/llvm-ar";
  ranlib = "${pkgs.llvmPackages.bintools-unwrapped}/bin/llvm-ranlib";
  ld = "${pkgs.llvmPackages.lld}/bin/ld.lld";
  nm = "${pkgs.llvmPackages.bintools-unwrapped}/bin/llvm-nm";
  strip = "${pkgs.llvmPackages.bintools-unwrapped}/bin/llvm-strip";

  baseCFlags = builtins.concatStringsSep " " [
    "--target=${redoxTarget}"
    "--sysroot=${sysroot}"
    "-D__redox__"
    "-U_FORTIFY_SOURCE"
    "-D_FORTIFY_SOURCE=0"
    "-I${sysroot}/include"
    "-fPIC"
    "-D_GNU_SOURCE"
  ];

  deps = [
    redox-zlib
    redox-zstd
    redox-openssl
    redox-expat
    redox-bzip2
  ];

  depCFlags = lib.concatMapStringsSep " " (d: "-I${d}/include") deps;
  depLdFlags = lib.concatMapStringsSep " " (d: "-L${d}/lib") deps;

  # Compat header for libc++ on relibc — provides locale_t stubs, wchar funcs, etc.
  # Same header used by LLVM cross-compilation (see llvm-redox.nix).
  wcharCompat = pkgs.writeText "wchar_compat.h" ''
    #ifndef REDOX_WCHAR_COMPAT_H
    #define REDOX_WCHAR_COMPAT_H
    #if defined(__redox__)
    #ifndef _LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE
    #define _LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE
    #endif
    #endif
    /* C declarations needed by relibc (works in both C and C++) */
    #if defined(__redox__)
    #include <sys/types.h>
    #include <time.h>
    #ifdef __cplusplus
    extern "C" {
    #endif
    int openat(int, const char *, int, ...);
    int unlinkat(int, const char *, int);
    int utimensat(int, const char *, const struct timespec[2], int);
    extern char **environ;
    #ifdef __cplusplus
    }
    #endif
    #endif

    #if defined(__redox__) && defined(__cplusplus)
    #include <bits/locale-t.h>
    #include <wctype.h>
    #include <time.h>
    extern "C" {
    float wcstof(const wchar_t * __restrict__ ptr, wchar_t ** __restrict__ end);
    long double wcstold(const wchar_t * __restrict__ ptr, wchar_t ** __restrict__ end);
    int iswspace_l(wint_t, locale_t);
    int iswprint_l(wint_t, locale_t);
    int iswcntrl_l(wint_t, locale_t);
    int iswupper_l(wint_t, locale_t);
    int iswlower_l(wint_t, locale_t);
    int iswalpha_l(wint_t, locale_t);
    int iswblank_l(wint_t, locale_t);
    int iswdigit_l(wint_t, locale_t);
    int iswpunct_l(wint_t, locale_t);
    int iswxdigit_l(wint_t, locale_t);
    int iswctype_l(wint_t, wctype_t, locale_t);
    wint_t towupper_l(wint_t, locale_t);
    wint_t towlower_l(wint_t, locale_t);
    float strtof_l(const char *, char **, locale_t);
    double strtod_l(const char *, char **, locale_t);
    long double strtold_l(const char *, char **, locale_t);
    long long strtoll_l(const char *, char **, int, locale_t);
    unsigned long long strtoull_l(const char *, char **, int, locale_t);
    int wcscoll_l(const wchar_t *, const wchar_t *, locale_t);
    size_t wcsxfrm_l(wchar_t *, const wchar_t *, size_t, locale_t);
    size_t strftime_l(char *, size_t, const char *, const struct tm *, locale_t);
    int snprintf_l(char *, size_t, locale_t, const char *, ...);
    int asprintf_l(char **, locale_t, const char *, ...);
    int sscanf_l(const char *, locale_t, const char *, ...);
    }
    #endif
    #endif
  '';

  src = pkgs.fetchurl {
    url = "https://github.com/Kitware/CMake/releases/download/v3.31.0/cmake-3.31.0.tar.gz";
    hash = "sha256-MAtx221p3MGrfFquYcvBqid4o+AMvZGLxyAgPjEUaMM=";
  };

  # CMake toolchain file for cross-compilation
  #
  # Key: uses -nostdlib to prevent host glibc CRT contamination, then
  # explicitly links relibc's crt0.o/crti.o/crtn.o + libc.a.
  # This matches the ccWrapper pattern from mk-c-library.nix.
  toolchainFile = pkgs.writeText "redox-toolchain.cmake" ''
    # Use "Linux" as system name so cmake selects POSIX code paths
    # (ProcessUNIX.c instead of ProcessWin32.c, etc.)
    # Redox is POSIX-like enough for cmake's platform abstractions.
    set(CMAKE_SYSTEM_NAME Linux)
    set(CMAKE_SYSTEM_PROCESSOR ${targetArch})

    # Use the CC/CXX wrappers that handle CRT startup files automatically
    set(CMAKE_C_COMPILER ${mkCLibrary.ccWrapper})
    set(CMAKE_CXX_COMPILER ${mkCLibrary.cxxWrapper})
    set(CMAKE_AR ${ar})
    set(CMAKE_RANLIB ${ranlib})
    set(CMAKE_NM ${nm})
    set(CMAKE_STRIP ${strip})
    set(CMAKE_LINKER ${ld})

    set(CMAKE_C_FLAGS_INIT "${baseCFlags} ${depCFlags} -include ${wcharCompat}")
    # C++ needs libc++ headers and -nostdlibinc to avoid host headers.
    set(CMAKE_CXX_FLAGS_INIT "${baseCFlags} ${depCFlags} -nostdlibinc -isystem ${redox-libcxx}/include/c++/v1 -isystem ${sysroot}/include -include ${wcharCompat} -std=c++17")
    # Link flags: order matters! -lc++ -lc++abi must come after cmake objects.
    # CMAKE_EXE_LINKER_FLAGS_INIT goes before object files, so put libs in
    # CMAKE_CXX_STANDARD_LIBRARIES instead (goes after objects).
    set(CMAKE_EXE_LINKER_FLAGS_INIT "--target=${redoxTarget} --sysroot=${sysroot} -L${sysroot}/lib -L${redox-libcxx}/lib -L${stubLibs}/lib ${depLdFlags} -static -fuse-ld=lld")
    set(CMAKE_CXX_STANDARD_LIBRARIES "-lc++ -lc++abi -lunwind -lgcc" CACHE STRING "")

    set(CMAKE_FIND_ROOT_PATH ${sysroot} ${lib.concatStringsSep " " deps})
    set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
    set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
    set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)

    # Tell cmake we're cross-compiling (so it doesn't try to run target binaries)
    set(CMAKE_CROSSCOMPILING TRUE)

    # Provide results for try_run() tests that can't execute on the host.
    # Redox is a 64-bit Unix-like OS — type sizes match Linux x86_64.
    set(KWSYS_LFS_WORKS 0)
    set(HAVE_ELF_H 0)
    set(HAVE_UNISTD_H 1)
    set(HAVE_ENVIRON_NOT_REQUIRE_PROTOTYPE 1)

    # Type sizes for libarchive's CHECK_TYPE_SIZE macro.
    # Format: HAVE_<NAME> = 1, <NAME> = <size_in_bytes>
    # These match Redox x86_64 (same as Linux x86_64).
    set(HAVE_DEV_T 1 CACHE INTERNAL "")
    set(DEV_T 8 CACHE INTERNAL "")
    set(HAVE_GID_T 1 CACHE INTERNAL "")
    set(GID_T 4 CACHE INTERNAL "")
    set(HAVE_ID_T 1 CACHE INTERNAL "")
    set(ID_T 4 CACHE INTERNAL "")
    set(HAVE_MODE_T 1 CACHE INTERNAL "")
    set(MODE_T 4 CACHE INTERNAL "")
    set(HAVE_OFF_T 1 CACHE INTERNAL "")
    set(OFF_T 8 CACHE INTERNAL "")
    set(HAVE_SIZE_T 1 CACHE INTERNAL "")
    set(SIZE_T 8 CACHE INTERNAL "")
    set(HAVE_SSIZE_T 1 CACHE INTERNAL "")
    set(SSIZE_T 8 CACHE INTERNAL "")
    set(HAVE_UID_T 1 CACHE INTERNAL "")
    set(UID_T 4 CACHE INTERNAL "")
    set(HAVE_PID_T 1 CACHE INTERNAL "")
    set(PID_T 4 CACHE INTERNAL "")
    set(HAVE_INTPTR_T 1 CACHE INTERNAL "")
    set(HAVE_UINTPTR_T 1 CACHE INTERNAL "")

    # Prevent try_run for libarchive's crypto checks
    set(HAVE_LIBMD 0 CACHE INTERNAL "")
    set(HAVE_LIBMD_MD5 0 CACHE INTERNAL "")
  '';

in
pkgs.stdenv.mkDerivation {
  pname = "cmake-redox";
  version = "3.31.0";

  inherit src;
  patches = [
    ./patches/cmake-libuv-redox.patch
    ./patches/cmake-numeric-conditions.patch
  ];
  dontFixup = true;

  nativeBuildInputs = with pkgs; [
    cmake
    llvmPackages.clang
    llvmPackages.bintools
    llvmPackages.lld
    openssl
    pkg-config
  ];

  configurePhase = ''
    runHook preConfigure

    mkdir -p build
    cd build

    # Keep CMake's Linux POSIX host defaults while selecting libuv's Redox
    # poll(2) backend instead of its Linux epoll/inotify implementation.
    cmake .. \
      -DCMAKE_TOOLCHAIN_FILE=${toolchainFile} \
      -DCMLIBUV_TARGET_REDOX=ON \
      -DCMAKE_INSTALL_PREFIX=$out \
      -DCMAKE_BUILD_TYPE=Release \
      -DBUILD_TESTING=OFF \
      \
      -DCMAKE_USE_SYSTEM_ZLIB=ON \
      -DZLIB_INCLUDE_DIR=${redox-zlib}/include \
      -DZLIB_LIBRARY=${redox-zlib}/lib/libz.a \
      \
      -DCMAKE_USE_SYSTEM_ZSTD=ON \
      -Dzstd_INCLUDE_DIR=${redox-zstd}/include \
      -Dzstd_LIBRARY=${redox-zstd}/lib/libzstd.a \
      \
      -DCMAKE_USE_SYSTEM_BZIP2=ON \
      -DBZIP2_INCLUDE_DIR=${redox-bzip2}/include \
      -DBZIP2_LIBRARIES=${redox-bzip2}/lib/libbz2.a \
      \
      -DCMAKE_USE_SYSTEM_EXPAT=ON \
      -DEXPAT_INCLUDE_DIR=${redox-expat}/include \
      -DEXPAT_LIBRARY=${redox-expat}/lib/libexpat.a \
      \
      -DCMAKE_USE_SYSTEM_CURL=OFF \
      -DCMAKE_USE_SYSTEM_LIBARCHIVE=OFF \
      -DCMAKE_USE_SYSTEM_LIBUV=OFF \
      -DCMake_HAVE_CXX_MAKE_UNIQUE=ON \
      -DCMAKE_USE_SYSTEM_NGHTTP2=OFF \
      \
      -DCMAKE_USE_OPENSSL=OFF \
      -DCMAKE_USE_SYSTEM_FORM=OFF \
      -DCMAKE_USE_SYSTEM_JSONCPP=OFF \
      -DCMAKE_USE_SYSTEM_CPPDAP=OFF \
      -DCMAKE_USE_SYSTEM_LIBRHASH=OFF \
      \
      -DBUILD_QtDialog=OFF \
      -DBUILD_CursesDialog=OFF \
      -DCMake_ENABLE_DEBUGGER=OFF

    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    make -j $NIX_BUILD_CORES
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    make install
    # Clean up docs
    rm -rf $out/share/man $out/share/doc 2>/dev/null || true
    runHook postInstall
  '';

  meta = {
    description = "CMake build system for Redox OS";
    homepage = "https://cmake.org";
  };
}
