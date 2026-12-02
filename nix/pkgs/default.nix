# Package aggregator for RedoxOS Nix build system
#
# This module provides a centralized entry point for all RedoxOS packages.
# It organizes packages into three categories:
# - host: Tools that run on the build machine (cookbook, redoxfs, installer)
# - system: Core OS components (relibc, kernel, bootloader, base)
# - userspace: Cross-compiled applications (ion, helix, binutils, etc.)
#
# Usage in flake.nix:
#   redoxPkgs = import ./nix/pkgs {
#     inherit pkgs lib;
#     inherit craneLib rustToolchain sysrootVendor;
#     inputs = { inherit relibc-src kernel-src ...; };
#   };
#
#   # Access packages:
#   inherit (redoxPkgs.host) cookbook redoxfs installer;
#   inherit (redoxPkgs.system) relibc kernel bootloader;
#   inherit (redoxPkgs.userspace) ion helix binutils;

{
  pkgs,
  lib,
  craneLib,
  rustToolchain,
  sysrootVendor,
  inputs,
  redoxTarget ? "x86_64-unknown-redox",
  # Optional: pass relibc from flake to avoid IFD issues with modular relibc
  relibc ? null,
}:

let
  # Import the shared library modules (with rustToolchain for sysroot support)
  redoxLib = import ../lib {
    inherit
      pkgs
      lib
      redoxTarget
      rustToolchain
      ;
  };

  # Common arguments passed to all package modules
  commonArgs = {
    inherit
      pkgs
      lib
      craneLib
      rustToolchain
      sysrootVendor
      redoxTarget
      ;
    inherit (redoxLib) stubLibs vendor;
  };

  # Host tools - run on build machine, no cross-compilation
  host = {
    cookbook = import ./host/cookbook.nix (
      commonArgs
      // {
        src = inputs.redox-src;
      }
    );

    redoxfs = import ./host/redoxfs.nix (
      commonArgs
      // {
        src = inputs.redoxfs-src;
      }
    );

    installer = import ./host/installer.nix (
      commonArgs
      // {
        src = inputs.installer-src;
      }
    );

    fix-elf-palign = import ./host/fix-elf-palign.nix { inherit pkgs; };
    hash-manifest = import ./host/hash-manifest.nix { inherit pkgs; };

    # Combined host tools
    fstools = pkgs.symlinkJoin {
      name = "redox-fstools";
      paths = [
        host.cookbook
        host.redoxfs
        host.installer
      ];
    };
  };

  # Use passed relibc if available (avoids IFD issues)
  # Otherwise build it from source
  resolvedRelibc =
    if relibc != null then
      relibc
    else
      import ./system/relibc.nix (
        commonArgs
        // {
          inherit (inputs)
            relibc-src
            openlibm-src
            dlmalloc-rs-src
            ;
        }
      );

  # System components - core OS requiring special build handling
  system = rec {
    relibc = resolvedRelibc;

    kernel = import ./system/kernel.nix (
      commonArgs
      // {
        inherit (inputs)
          kernel-src
          redox-path-src
          kernel-fdt-src
          ;
      }
    );

    bootloader = import ./system/bootloader.nix (
      commonArgs
      // {
        inherit (inputs) bootloader-src uefi-src fdt-src;
      }
    );

    # Automatic selection does not imply loading the filesystem into RAM.
    bootloaderAutoboot = import ./system/bootloader.nix (
      commonArgs
      // {
        inherit (inputs) bootloader-src uefi-src fdt-src;
        bootloaderFeatures = [ "autoboot" ];
      }
    );

    bootloaderLive = import ./system/bootloader.nix (
      commonArgs
      // {
        inherit (inputs) bootloader-src uefi-src fdt-src;
        bootloaderFeatures = [ "live" ];
      }
    );

    bootloaderLiveAutoboot = import ./system/bootloader.nix (
      commonArgs
      // {
        inherit (inputs) bootloader-src uefi-src fdt-src;
        bootloaderFeatures = [
          "live"
          "autoboot"
        ];
      }
    );

    base = import ./system/base.nix (
      commonArgs
      // {
        inherit relibc;
        inherit (inputs)
          base-src
          orbclient-src
          relibc-src
          redox-log-src
          redox-scheme-src
          ;
      }
    );
  };

  # Common args for userspace packages
  userspaceArgs = commonArgs // {
    relibc = resolvedRelibc;
  };

  # Userspace helper - creates cross-compiled packages with common settings
  mkUserspace = import ./userspace/mk-userspace.nix userspaceArgs;

  # Get vendor from redoxLib for use in userspace packages
  inherit (redoxLib) vendor;

  # Userspace applications - cross-compiled for Redox target
  userspace = {
    ion = mkUserspace.mkBinary {
      pname = "ion-shell";
      src = pkgs.runCommand "ion-src-with-lock" { } ''
        cp -r ${inputs.ion-src} $out
        chmod -R u+w $out
        cp ${./userspace/ion-Cargo.lock} $out/Cargo.lock
      '';
      vendorHash = "sha256-6h9onMvVr0nX3nB5UUERaPv/2tdkrMu7A0CKfgpWn2g=";
      binaryName = "ion";
      # Shared with the guest build (native-sources/default.nix).
      preConfigure = ''
        patch -p1 < ${./infrastructure/native-sources/ion.patch}
      '';
      gitSources = [
        {
          url = "git+https://gitlab.redox-os.org/redox-os/liner";
          git = "https://gitlab.redox-os.org/redox-os/liner";
        }
        {
          url = "git+https://gitlab.redox-os.org/redox-os/calc?rev=d2719efb67ab38c4c33ab3590822114453960da5";
          git = "https://gitlab.redox-os.org/redox-os/calc";
          rev = "d2719efb67ab38c4c33ab3590822114453960da5";
        }
        {
          url = "git+https://github.com/nix-rust/nix.git?rev=ff6f8b8a";
          git = "https://github.com/nix-rust/nix.git";
          rev = "ff6f8b8a";
        }
        {
          url = "git+https://gitlab.redox-os.org/redox-os/small";
          git = "https://gitlab.redox-os.org/redox-os/small";
        }
      ];
      meta = {
        description = "Ion Shell for Redox OS";
        homepage = "https://gitlab.redox-os.org/redox-os/ion";
        license = lib.licenses.mit;
      };
    };

    helix = mkUserspace.mkPackage {
      pname = "helix-editor";
      src = inputs.helix-src;
      vendorHash = "sha256-p82CxDgI6SNSfN1BTY/s8hLh7/nhg4UHFHA2b5vQZf0=";
      cargoBuildFlags = "--bin hx --manifest-path helix-term/Cargo.toml";
      # CC/CFLAGS are already set by mkPackage; only helix-specific env needed
      preBuild = ''
        export HELIX_DISABLE_AUTO_GRAMMAR_BUILD=1
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin
        cp target/${redoxTarget}/release/hx $out/bin/helix
        runHook postInstall
      '';
      gitSources = [
        {
          url = "git+https://github.com/nicholasbishop/helix-misc?branch=x86_64-unknown-redox";
          git = "https://github.com/nicholasbishop/helix-misc";
          branch = "x86_64-unknown-redox";
        }
        {
          url = "git+https://github.com/nicholasbishop/ropey?branch=x86_64-unknown-redox";
          git = "https://github.com/nicholasbishop/ropey";
          branch = "x86_64-unknown-redox";
        }
        {
          url = "git+https://github.com/nicholasbishop/gix?branch=x86_64-unknown-redox";
          git = "https://github.com/nicholasbishop/gix";
          branch = "x86_64-unknown-redox";
        }
        {
          url = "git+https://github.com/helix-editor/tree-sitter?rev=660481dbf71413eba5a928b0b0ab8da50c1109e0";
          git = "https://github.com/helix-editor/tree-sitter";
          rev = "660481dbf71413eba5a928b0b0ab8da50c1109e0";
        }
      ];
      meta = {
        description = "Helix Editor for Redox OS";
        homepage = "https://gitlab.redox-os.org/redox-os/helix";
        license = lib.licenses.mpl20;
      };
    };

    binutils = mkUserspace.mkPackage {
      pname = "redox-binutils";
      src = inputs.binutils-src;
      vendorHash = "sha256-RjHYE47M66f8vVAUINdi3yyB74nnKmzXuIHPc98QN5E=";
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin
        cp target/${redoxTarget}/release/strings $out/bin/ 2>/dev/null || true
        cp target/${redoxTarget}/release/hex $out/bin/ 2>/dev/null || true
        cp target/${redoxTarget}/release/hexdump $out/bin/ 2>/dev/null || true
        runHook postInstall
      '';
      gitSources = [
        {
          url = "git+https://gitlab.redox-os.org/redox-os/libextra.git";
          git = "https://gitlab.redox-os.org/redox-os/libextra.git";
        }
      ];
      meta = {
        description = "Binary utilities (strings, hex, hexdump) for Redox OS";
        homepage = "https://gitlab.redox-os.org/redox-os/binutils";
        license = lib.licenses.mit;
      };
    };

    sodium = import ./userspace/sodium.nix (userspaceArgs // { inherit (inputs) sodium-src; });

    netutils = mkUserspace.mkPackage {
      pname = "netutils";
      src = inputs.netutils-src;
      vendorHash = "sha256-Fs76XG6XcNLbhbvuNZquVIpDoZ+uqJQSBC2cGNqhN9M=";
      # nc -e/--exec; shared with the guest build (native-sources/default.nix).
      preConfigure = ''
        patch -p1 < ${./infrastructure/native-sources/netutils.patch}
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin
        for bin in dhcpd dns nc ping ifconfig; do
          if [ -f target/${redoxTarget}/release/$bin ]; then
            cp target/${redoxTarget}/release/$bin $out/bin/
          fi
        done
        runHook postInstall
      '';
      meta = {
        description = "Network utilities for Redox OS (dhcpd, dnsd, ping, ifconfig, nc)";
        homepage = "https://gitlab.redox-os.org/redox-os/netutils";
        license = lib.licenses.mit;
      };
    };

    # netcfg-setup - network configuration tool (replaces Ion scripts)
    netcfg-setup = import ./userspace/netcfg-setup.nix (userspaceArgs);

    # boot-log-sink - captures logd output to /var/log/boot.log
    boot-log-sink = import ./userspace/boot-log-sink.nix (userspaceArgs);

    # redoxfs compiled for Redox target (goes into initfs)
    redoxfsTarget = mkUserspace.mkPackage {
      pname = "redoxfs-target";
      src = pkgs.applyPatches {
        src = inputs.redoxfs-src;
        name = "redoxfs-src-fmap-generation";
        patches = [
          ../patches/redoxfs-fmap-generation.patch
          # open(O_TRUNC) of an existing empty file left its mtime unchanged.
          ../patches/redoxfs-truncate-mtime.patch
        ];
      };
      vendorHash = "sha256-/SLqa+H8yDdVE8XPfrt6z+lfLTT3vPCgGuqtQ/MHGTs=";
      gitSources = [
        {
          url = "git+https://gitlab.redox-os.org/redox-os/redox-buffer-pool.git";
          git = "https://gitlab.redox-os.org/redox-os/redox-buffer-pool.git";
        }
        {
          url = "git+https://gitlab.redox-os.org/redox-os/redox-rings.git";
          git = "https://gitlab.redox-os.org/redox-os/redox-rings.git";
        }
      ];
      cargoBuildFlags = "--bin redoxfs";
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin
        cp target/${redoxTarget}/release/redoxfs $out/bin/
        runHook postInstall
      '';
      meta = {
        description = "Redox filesystem driver for Redox target";
        homepage = "https://gitlab.redox-os.org/redox-os/redoxfs";
        license = lib.licenses.mit;
      };
    };

    # Extrautils - extended utilities (grep, gzip, less, etc.)
    extrautils = import ./userspace/extrautils.nix (
      userspaceArgs
      // {
        inherit (inputs) extrautils-src;
      }
    );

    uutils = mkUserspace.mkPackage {
      pname = "redox-uutils";
      version = "0.0.27";
      src = inputs.uutils-src;
      vendorHash = "sha256-Ucf4C9pXt2Gp125IwA3TuUWXTviHbyzhmfUX1GhuTko=";
      nativeBuildInputs = [ pkgs.jq ];
      cargoBuildFlags = "--features \"ls head cat echo mkdir touch rm cp mv pwd df du wc sort uniq sleep chmod ln base64\" --no-default-features";
      preConfigure = ''
        # Patch ctrlc to disable semaphore usage on Redox
        # This will be done after vendor-combined is created
      '';
      postConfigure = ''
                  # Patch ctrlc after vendor merge
                  if [ -d "vendor-combined/ctrlc" ]; then
                    rm -f vendor-combined/ctrlc/src/platform/unix/mod.rs
                    cat > vendor-combined/ctrlc/src/lib.rs << 'CTRLC_EOF'
          //! Cross-platform library for sending and receiving Unix signals (simplified for Redox)

          use std::sync::atomic::{AtomicBool, Ordering};

          #[derive(Debug)]
          pub enum Error {
              System(String),
          }

          impl std::fmt::Display for Error {
              fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                  match self {
                      Error::System(msg) => write!(f, "System error: {}", msg),
                  }
              }
          }

          impl std::error::Error for Error {}

          static SHOULD_TERMINATE: AtomicBool = AtomicBool::new(false);

          /// Register a handler for Ctrl-C signals (no-op on Redox)
          pub fn set_handler<F>(_handler: F) -> Result<(), Error>
          where
              F: FnMut() + 'static + Send,
          {
              // Ctrl-C handling not supported on Redox
              Ok(())
          }

          /// Check if a Ctrl-C signal has been received (always false on Redox)
          pub fn check() -> bool {
              SHOULD_TERMINATE.load(Ordering::SeqCst)
          }
        CTRLC_EOF
                    # Regenerate checksum for patched ctrlc
                    ${pkgs.python3}/bin/python3 << 'PYTHON_PATCH'
          ${vendor.regenerateSingleCrateChecksum { crateDir = "vendor-combined/ctrlc"; }}
        PYTHON_PATCH
                  fi
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out/bin
        find target/${redoxTarget}/release -maxdepth 1 -type f -executable \
          ! -name "*.d" ! -name "*.rlib" \
          -exec cp {} $out/bin/ \;
        # Create symlinks for multicall binary
        if [ -f "$out/bin/coreutils" ]; then
          cd $out/bin
          for util in ls head cat echo mkdir touch rm cp mv pwd df du wc sort uniq sleep chmod ln base64; do
            ln -sf coreutils $util
          done
        fi
        runHook postInstall
      '';
      meta = {
        description = "Rust implementation of GNU coreutils for Redox OS";
        homepage = "https://github.com/uutils/coreutils";
        license = lib.licenses.mit;
      };
    };
  };

  # Infrastructure packages (initfs-tools, bootstrap, runner factories)
  infrastructure = import ./infrastructure {
    inherit
      pkgs
      lib
      rustToolchain
      sysrootVendor
      redoxTarget
      ;
    inherit (redoxLib) vendor;
    base-src = inputs.base-src;
    relibc-src = inputs.relibc-src;
    # Pass the host redoxfs tool for disk image creation
    redoxfs = host.redoxfs;
  };

in
{
  inherit
    host
    system
    userspace
    infrastructure
    ;

  # Convenience: flatten all packages for direct access
  all = host // system // userspace;

  # Re-export library for advanced use
  lib = redoxLib;
}
