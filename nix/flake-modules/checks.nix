# RedoxOS checks module (adios-flake)
#
# Provides build and quality checks organized in tiers:
#
#   Tier 1 — eval (seconds):   Module system tests with mock packages
#   Tier 2 — host (minutes):   + snix host-side unit tests, devshells, host tools
#   Tier 3 — cross (minutes):  + cross-compiled packages
#   Tier 4 — vm (sub-tiered by cost, needs KVM):
#     fast:  8 tests — boot, functional, daemons, schemes (<3 min each)
#     full: 13 tests — + rebuild pipelines, networking (3-10 min each)
#     heavy: 16 tests — + self-hosting, parallel builds (15-30 min each)
#
# Quick iteration:
#   nix build .#checks.x86_64-linux.tier-eval      # seconds
#   nix build .#checks.x86_64-linux.tier-host      # minutes
#   nix build .#checks.x86_64-linux.tier-cross     # many minutes
#   nix build .#checks.x86_64-linux.tier-vm        # = tier-vm-fast (backward compat)
#   nix build .#checks.x86_64-linux.tier-vm-fast   # 8 quick VM tests
#   nix build .#checks.x86_64-linux.tier-vm-full   # 13 VM tests (+ rebuild, network)
#   nix build .#checks.x86_64-linux.tier-vm-heavy  # 16 VM tests (+ self-hosting)
#   nix build .#checks.x86_64-linux.tier-vm-all    # all 16 VM tests
#
# Individual checks:
#   nix build .#checks.x86_64-linux.eval-profile-default
#   nix build .#checks.x86_64-linux.snix-test
#   nix build .#checks.x86_64-linux.functional-test
#   nix build .#checks.x86_64-linux.network-test
#
# All checks:
#   nix flake check

{
  pkgs,
  lib,
  self',
  self,
  ...
}:
let
  packages = self'.packages;

  # Import the module system test suite
  moduleSystemTests = import ../tests { inherit pkgs lib; };

  # Host-side snix tests via unit2nix
  # Builds snix-redox per-crate for x86_64-unknown-linux-gnu and runs #[test]s.
  # The build plan was generated with:
  #   cd snix-redox && CARGO_BUILD_TARGET=x86_64-unknown-linux-gnu \
  #     unit2nix --include-dev --force -o build-plan.json
  # (with test=false temporarily removed from Cargo.toml)
  snixHostTests =
    let
      unit2nix = self.inputs.unit2nix;
      buildFromUnitGraph = unit2nix.lib.${pkgs.system}.buildFromUnitGraph;
      snixUpstreamSource = import ../pkgs/infrastructure/snix-upstream-source.nix {
        inherit pkgs;
      };
      # Same source tree as the host cross-build and guest bundle.
      snixCombinedSrc = import ../pkgs/infrastructure/snix-combined-src.nix {
        inherit pkgs;
        snix-redox-src = ../../snix-redox;
      };
      ws = buildFromUnitGraph {
        inherit pkgs;
        src = snixCombinedSrc;
        resolvedJson = ../../snix-redox/build-plan.json;
        extraCrateOverrides = {
          snix-castore = _: {
            nativeBuildInputs = [ pkgs.protobuf ];
            PROTO_ROOT = snixUpstreamSource;
            SNIX_BUILD_SANDBOX_SHELL = "/bin/sh";
          };
          snix-store = _: {
            nativeBuildInputs = [ pkgs.protobuf ];
            PROTO_ROOT = snixUpstreamSource;
            SNIX_BUILD_SANDBOX_SHELL = "/bin/sh";
          };
          snix-build = _: {
            nativeBuildInputs = [ pkgs.protobuf ];
            PROTO_ROOT = snixUpstreamSource;
            SNIX_BUILD_SANDBOX_SHELL = "/bin/sh";
          };
          prost-wkt-types = _: {
            nativeBuildInputs = [ pkgs.protobuf ];
          };
          # snix-redox tests construct SnixStoreIO which creates a reqwest
          # client that needs CA certificates. Tests don't do HTTP but
          # reqwest with native-roots panics on missing certs at client init.
          snix-redox = attrs: {
            nativeBuildInputs = (attrs.nativeBuildInputs or [ ]) ++ [ pkgs.git ];
            SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          };
        };
      };
    in
    ws;

  # ── Tier 1: eval (seconds) ──────────────────────────────────────
  # Module system tests with mock packages. No builds, just Nix evaluation.
  nixosIntegrationEval = import "${self.inputs.nixpkgs}/nixos/lib/eval-config.nix" {
    system = pkgs.system;
    modules = [
      self.nixosModules.default
      {
        programs.redox.enable = true;
        services.redox-vm = {
          enable = true;
          profile = "graphical";
        };
      }
    ];
  };

  nixosIntegrationCacheEval = import "${self.inputs.nixpkgs}/nixos/lib/eval-config.nix" {
    system = pkgs.system;
    modules = [
      self.nixosModules.default
      {
        programs.redox = {
          enable = true;
          binaryCacheUrl = "https://cache.example";
          binaryCachePublicKey = "cache.example-1:test-key";
        };
        services.redox-vm.enable = true;
      }
    ];
  };

  evalChecks =
    moduleSystemTests.eval
    // moduleSystemTests.types
    // moduleSystemTests.artifacts
    // moduleSystemTests.lib
    // moduleSystemTests.substrate
    // {
      options-docs = pkgs.runCommand "check-options-docs" { } ''
        diff -u ${../../docs/options.md} ${packages.optionsMarkdown}
        touch $out
      '';

      # The host cross-build and host unit tests consume snix-upstream-source;
      # the guest prepares the same crates from the pinned checkout with
      # native-sources/snix-upstream.patch. A drift between the host
      # transforms and the guest patch fails here instead of surfacing as a
      # guest-only build bug. Descriptor sets and the snix/ proto links are
      # generated on each side.
      snix-source-agreement =
        let
          upstream = import ../pkgs/infrastructure/snix-upstream-source.nix { inherit pkgs; };
          patches = ../pkgs/infrastructure/native-sources;
        in
        pkgs.runCommand "check-snix-source-agreement" { nativeBuildInputs = [ pkgs.git ]; } ''
          mkdir -p guest/cli
          for crate in nix-compat nix-compat-derive eval glue store castore build serde tracing cli/base; do
            cp -r ${upstream.src}/snix/$crate guest/$crate
          done
          chmod -R u+w guest
          (cd guest && git apply -p1 ${patches + "/snix-upstream.patch"})
          cp -r ${upstream} host
          chmod -R u+w host
          rm -r host/snix
          find host -name '*.bin' -delete
          diff -r host guest

          cp ${../../snix-redox/Cargo.toml} Cargo.toml
          git apply --check -p1 ${patches + "/snix-redox-cargo.patch"}
          touch $out
        '';

      # The host builds base from base-src-patched (nix/pkgs/system/base.nix)
      # and patches the vendored acpi crate with a script; the guest applies
      # native-sources/base.patch to pristine base-src and acpi.patch to the
      # vendored crate. The guest checks out base's Redox git dependencies at
      # the tree root where the host names their store paths, and carries
      # cargo's lock for them; everything else must match.
      base-source-agreement =
        let
          inherit (self) inputs;
          patches = ../pkgs/infrastructure/native-sources;
          lock = builtins.fromTOML (builtins.readFile "${inputs.base-src}/Cargo.lock");
          acpiSource = (lib.findFirst (p: p.name == "acpi") null lock.package).source;
          acpi = builtins.fetchGit {
            url = "https://gitlab.redox-os.org/redox-os/acpi.git";
            rev = lib.last (lib.splitString "#" acpiSource);
            allRefs = true;
          };
          inTree = [
            {
              store = "${inputs.relibc-src}/";
              path = "relibc/";
            }
            {
              store = "${inputs.redox-log-src}";
              path = "redox-log";
            }
            {
              store = "${inputs.orbclient-src}";
              path = "orbclient";
            }
            {
              store = "${inputs.redox-scheme-src}";
              path = "redox-scheme";
            }
          ];
        in
        pkgs.runCommand "check-base-source-agreement"
          {
            nativeBuildInputs = [
              pkgs.git
              pkgs.python3
            ];
          }
          ''
            cp -r ${inputs.base-src} guest
            chmod -R u+w guest
            (cd guest && git apply -p1 ${patches + "/base.patch"})
            cp -r ${packages.base.src} host
            chmod -R u+w host
            ${lib.concatMapStrings (dep: ''
              sed -i 's|"${dep.store}|"${dep.path}|' host/Cargo.toml
              sed -i 's|"${dep.store}|"../${dep.path}|' host/bootstrap/Cargo.toml
            '') inTree}
            sed -i 's|^exclude = \["bootstrap"\]$|exclude = ["bootstrap", "orbclient", "redox-log", "redox-scheme", "relibc"]|' host/Cargo.toml
            rm host/Cargo.lock guest/Cargo.lock
            diff -r host guest

            cp -r ${acpi} acpi-host
            cp -r ${acpi} acpi-guest
            chmod -R u+w acpi-host acpi-guest
            python3 ${../pkgs/patches/patch-acpi-match-opcode.py} acpi-host
            (cd acpi-guest && git apply -p1 ${patches + "/acpi.patch"})
            diff -r acpi-host acpi-guest
            touch $out
          '';

      # The host builds bootstrap from pristine base-src with its own redox-rt
      # path and procmgr script (nix/pkgs/infrastructure/bootstrap.nix); the
      # guest takes bootstrap/ and initfs/ from the tree base.patch prepares.
      # Both then apply bootstrap.patch and use bootstrap-Cargo.lock; only the
      # redox-rt path may differ.
      bootstrap-source-agreement =
        let
          inherit (self) inputs;
          patches = ../pkgs/infrastructure/native-sources;
        in
        pkgs.runCommand "check-bootstrap-source-agreement" { nativeBuildInputs = [ pkgs.git ]; } ''
          cp -r ${inputs.base-src} base
          chmod -R u+w base
          (cd base && git apply -p1 ${patches + "/base.patch"})
          mkdir guest
          cp -r base/bootstrap base/initfs guest/
          cp ${../pkgs/infrastructure/bootstrap-Cargo.lock} guest/bootstrap/Cargo.lock
          (cd guest && git apply -p1 ${patches + "/bootstrap.patch"})
          cp -r ${packages.bootstrap.src} host
          chmod -R u+w host
          sed -i 's|"${inputs.relibc-src}/redox-rt"|"../relibc/redox-rt"|' host/bootstrap/Cargo.toml
          diff -r host guest
          touch $out
        '';

      # The host patches relibc with GNU patch (nix/pkgs/system/relibc.nix);
      # the guest places the same submodule checkouts and `git apply`s the
      # series concatenated, as native-kernel-rebuild-bundle.nix stages it.
      # Only the host's shebang rewrites and patch backups may differ. The
      # guest recipe (native-userspace-build.nix) writes out the steps of
      # relibc's Makefile, config.mk, renamesyms.sh and openlibm's Make.inc;
      # a change to them fails here until the recipe is updated.
      relibc-source-agreement =
        let
          inherit (self) inputs;
          series = import ../pkgs/system/patches/relibc/series.nix;
          mirrored = [
            {
              file = "${inputs.relibc-src}/Makefile";
              sha256 = "8bc355d0f00f814e173c094275d948ba7726835d5b541087e004bd8ac7f3eaeb";
            }
            {
              file = "${inputs.relibc-src}/config.mk";
              sha256 = "9e63742b3029438dfcc5cdcf63bc672ee18f0685633e42b00bc992bcb7e8d626";
            }
            {
              file = "${inputs.relibc-src}/renamesyms.sh";
              sha256 = "852d1d2c03fa3cc763a84c26a5c51fcec0644160210c62ca0f4e40395301f110";
            }
            {
              file = "${inputs.openlibm-src}/Make.inc";
              sha256 = "6a4e06729133e38d411407e97d1456f634ac198ea8f1f96cd50af69c79e260b9";
            }
          ];
          changed = lib.filter (m: builtins.hashFile "sha256" m.file != m.sha256) mirrored;
        in
        pkgs.runCommand "check-relibc-source-agreement" { nativeBuildInputs = [ pkgs.git ]; } ''
          ${lib.concatMapStrings (m: ''
            echo "${m.file} changed: update the relibc recipe in native-userspace-build.nix and its hash here" >&2
          '') changed}
          test ${toString (builtins.length changed)} = 0
          cp -r ${inputs.relibc-src} guest
          chmod -R u+w guest
          rm -rf guest/openlibm guest/dlmalloc-rs
          cp -r ${inputs.openlibm-src} guest/openlibm
          cp -r ${inputs.dlmalloc-rs-src} guest/dlmalloc-rs
          chmod -R u+w guest
          cat ${lib.concatMapStringsSep " " (patch: "${patch}") series} > relibc.patch
          (cd guest && git apply -p1 ../relibc.patch)
          patchShebangs guest
          cp -r ${packages.relibc.src} host
          chmod -R u+w host
          find host -name '*.orig' -delete
          diff -r host guest
          touch $out
        '';

      # The guest takes libc++'s, libc++abi's and libunwind's directories from
      # the LLVM release the host's fork is based on and the libc headers
      # llvm-pin.nix names, then applies llvm-runtimes.patch; the host builds
      # its fork checkout after its recipe's source edits (configurePhase up
      # to cmake) with its wchar_compat.h. The trees must agree. The guest
      # recipe (native-userspace-build.nix) writes out the runtimes build's
      # steps, so a change to the build files it follows or to the host
      # recipe's phases fails here until the recipe and these hashes are
      # updated.
      libcxx-source-agreement =
        let
          host = packages.redox-libcxx;
          pin = import ../pkgs/infrastructure/native-sources/llvm-pin.nix;
          release =
            name:
            pkgs.fetchzip {
              inherit (pin.${name}) url;
              hash = pin.${name}.narHash;
            };
          libcFile =
            path:
            pkgs.fetchurl {
              url = "${pin.libc.url}/${path}";
              sha256 = pin.libc.files.${path};
            };
          libcFiles = builtins.attrNames pin.libc.files;
          mirrored = {
            "libcxx/CMakeLists.txt" = "be5dfd07d984548013b1d5a31c9ae20a9e50e27eb183b2050932cd12b24bac19";
            "libcxx/include/CMakeLists.txt" =
              "87d4948c453756efdb3d5d871cb7ea2f1fcbf6708a16275c23ad26dbe6d6ddfe";
            "libcxx/include/__config_site.in" =
              "a607aacbbe7ffca81cb3f4dbd1481829df80cdeee27f3108e5307d9eb17e1dc1";
            "libcxx/src/CMakeLists.txt" = "2d461ae86a13dcde49004cc90fe4c9cc8954b48b085f65080d3d53a458f8fd30";
            "libcxx/modules/CMakeLists.txt" =
              "152f91182582c5bb38e5f7c052f805d64837262b61a265c01162e4e5000c0b81";
            "libcxx/utils/generate_iwyu_mapping.py" =
              "3a9c758cbcd52303f221a255252f3454812a11d74be4b8deaef245c97b1193ef";
            "libcxx/utils/libcxx/header_information.py" =
              "5bfddd34ee2bef39c8868e9d42c975fbc5db862384c09a3bfc0e202de50a566b";
            "libcxxabi/CMakeLists.txt" = "bda155abae5bab843d7cd6dc0a485959ae51b2a72d261639b2a47f466b376be8";
            "libcxxabi/include/CMakeLists.txt" =
              "c385a2b92db7b5441f457034a89175a58714bad5cc18719b14a2035d8c152747";
            "libcxxabi/src/CMakeLists.txt" = "4b6920fac0fb1faa78e12f8da347660cb233e1e8ffb5f4cdc5b13534d99ab507";
            "libunwind/CMakeLists.txt" = "3e1dbc8cfca55611bd10ba7b3923da7353f0d0256a55367fe738e9da3417dfff";
            "libunwind/include/CMakeLists.txt" =
              "e39285768ad096f8e673e9fb9e385d5f56f7361277e82dc198479d032966708a";
            "libunwind/src/CMakeLists.txt" = "f5179e5978c76634498026ee9a402bc5bdefbc05c7b03c636aae33af2690a46f";
            "runtimes/CMakeLists.txt" = "041bf69b40a71359736c20a0dbc162be62a9f59ace9f89c87d0bc612956a1c7d";
            "runtimes/cmake/Modules/WarningFlags.cmake" =
              "94bee3b10a654a967a85a7bc48304dc6a0de470094a3c044be9dd3b524ffb39f";
          };
          # The host recipe's phases with store paths elided, which change with
          # every input while the recipe text does not.
          phases = builtins.unsafeDiscardStringContext (
            lib.concatMapStrings (part: if builtins.isList part then "/nix/store/<hash>" else part) (
              builtins.split "/nix/store/[0-9a-z]{32}" (host.configurePhase + host.buildPhase + host.installPhase)
            )
          );
          phasesChanged =
            builtins.hashString "sha256" phases
            != "7063f0fe81fb33a63f1af862fed2fe047cd7133356b884b68c3c27ddaa1792a0";
          # Its source edits: configurePhase from SRCDIR up to cmake.
          edits = builtins.head (
            lib.splitString "mkdir -p build && cd build" (lib.last (lib.splitString "SRCDIR=\"$(pwd)\"" phases))
          );
        in
        pkgs.runCommand "check-libcxx-source-agreement" { nativeBuildInputs = [ pkgs.git ]; } ''
          ${lib.optionalString phasesChanged ''
            echo "libcxx-redox.nix's phases changed: update the libc++ recipe in native-userspace-build.nix and the hash here" >&2
            exit 1
          ''}
          ${lib.concatStrings (
            lib.mapAttrsToList (file: sha256: ''
              echo "${sha256}  ${host.src}/${file}" | sha256sum -c --quiet - || {
                echo "${file} changed: update the libc++ recipe in native-userspace-build.nix and its hash here" >&2
                exit 1
              }
            '') mirrored
          )}
          mkdir -p guest/libcxx guest/libcxxabi guest/libunwind
          for dir in include src modules vendor; do
            cp -r ${release "libcxx"}/$dir guest/libcxx/
          done
          for dir in include src; do
            cp -r ${release "libcxxabi"}/$dir guest/libcxxabi/
            cp -r ${release "libunwind"}/$dir guest/libunwind/
          done
          ${lib.concatMapStrings (path: ''
            mkdir -p guest/${builtins.dirOf path}
            cp ${libcFile path} guest/${path}
          '') libcFiles}
          chmod -R u+w guest
          (cd guest && git apply -p1 ${../pkgs/infrastructure/native-sources/llvm-runtimes.patch})
          for dir in libcxx/include libcxx/src libcxx/modules libcxx/vendor libcxxabi/include libcxxabi/src \
            libunwind/include libunwind/src ${toString libcFiles}; do
            mkdir -p host/$(dirname $dir)
            cp -r ${host.src}/$dir host/$dir
          done
          chmod -R u+w host
          (
            cd host
            SRCDIR=$PWD
            ${edits}
          )
          cp ${host.wcharCompat} host/wchar_compat.h
          diff -r host guest
          touch $out
        '';

      # The guest builds the host's ninja (nixpkgs'): the release ninja-pin.nix
      # names with nixpkgs' patches, then ninja-redox.patch, `git apply`d
      # concatenated as native-kernel-rebuild-bundle.nix stages them. Without
      # the Redox patch its tree must equal nixpkgs' patched source. The guest
      # recipe (native-userspace-build.nix) writes out configure.py's build,
      # so a change to configure.py fails here until the recipe and the hash
      # are updated.
      ninja-source-agreement =
        let
          pin = import ../pkgs/infrastructure/native-sources/ninja-pin.nix;
          host = pkgs.ninja;
          redoxPatch = ../pkgs/infrastructure/native-sources/ninja-redox.patch;
          release = pkgs.fetchzip {
            inherit (pin) url;
            hash = pin.narHash;
          };
          pinned = host.src.url == pin.url && host.src.outputHash == pin.narHash;
          # As native-kernel-rebuild-bundle.nix concatenates them.
          guestPatches = lib.concatMapStringsSep " " (patch: "${patch}") (host.patches ++ [ redoxPatch ]);
        in
        pkgs.runCommand "check-ninja-source-agreement" { nativeBuildInputs = [ pkgs.git ]; } ''
          ${lib.optionalString (!pinned) ''
            echo "nixpkgs' ninja ${host.version} is not ninja-pin.nix's release: update the pin and the ninja recipe in native-userspace-build.nix" >&2
            exit 1
          ''}
          echo "6fc95ecba127c4151e42a896368b035215544da8971022ebfdf70b07004472b1  ${release}/configure.py" \
            | sha256sum -c --quiet - || {
            echo "configure.py changed: update the ninja recipe in native-userspace-build.nix and its hash here" >&2
            exit 1
          }
          cp -r ${release} guest
          chmod -R u+w guest
          cat ${guestPatches} > ninja.patch
          (cd guest && git apply -p1 ../ninja.patch && git apply -R -p1 ${redoxPatch})
          cp -r ${host.src} host
          chmod -R u+w host
          ${lib.concatMapStrings (patch: ''
            (cd host && patch -p1 < ${patch})
          '') host.patches}
          diff -r host guest
          touch $out
        '';

      # The guest builds the host's python3 (nixpkgs'): the release
      # cpython-pin.nix names with nixpkgs' patches, then cpython-redox.patch,
      # `git apply`d concatenated as native-kernel-rebuild-bundle.nix stages
      # them. Without the Redox patch its tree must equal nixpkgs' patched
      # source. The guest compiles without configure, from what configure
      # writes for x86_64-unknown-redox (native-sources/cpython/): this runs
      # that configure with clang against the host's relibc (the guest's
      # relibc sources and patches) and fails when pyconfig.h, the builtin
      # module table or the Makefile's build steps differ. After reviewing
      # the diff, copy the regenerated files from
      # .#checks.x86_64-linux.cpython-source-agreement.generated.
      cpython-source-agreement =
        let
          pin = import ../pkgs/infrastructure/native-sources/cpython-pin.nix;
          host = pkgs.python3;
          dir = ../pkgs/infrastructure/native-sources;
          redoxPatch = dir + "/cpython-redox.patch";
          release = pkgs.fetchzip {
            inherit (pin) url;
            hash = pin.narHash;
          };
          pinned = host.version == pin.version && host.src.url == pin.url;
          # As native-kernel-rebuild-bundle.nix concatenates them.
          guestPatches = lib.concatMapStringsSep " " (patch: "${patch}") (host.patches ++ [ redoxPatch ]);
          sysroot = "${packages.relibc}/x86_64-unknown-redox";
          # configure's compiler: clang for Redox with relibc's headers (the
          # guest recipe's flags); links compile each source, then ld.lld
          # links statically with relibc's start files, as the recipe does.
          cc = pkgs.writeShellScript "redox-cc" ''
            cc=(${pkgs.llvmPackages.clang-unwrapped}/bin/clang --target=x86_64-unknown-redox -D__redox__ -nostdlibinc
              -isystem ${sysroot}/include)
            for arg in "$@"; do
              case $arg in
                -c | -S | -E | -M | -MM) exec "''${cc[@]}" "$@" ;;
              esac
            done
            flags=() sources=() inputs=() link=() out=a.out
            while (($#)); do
              case $1 in
                -o) out=$2; shift ;;
                *.c | *.s | *.S) sources+=("$1") ;;
                *.o | *.a) inputs+=("$1") ;;
                -l* | -L*) link+=("$1") ;;
                -Wl,*) IFS=, read -ra words <<<"''${1#-Wl,}"; link+=("''${words[@]}") ;;
                -Xlinker) link+=("$2"); shift ;;
                -static | -shared | -pthread | -rdynamic) ;;
                *) flags+=("$1") ;;
              esac
              shift
            done
            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT
            for source in "''${sources[@]}"; do
              "''${cc[@]}" "''${flags[@]}" -c "$source" -o "$tmp/''${#inputs[@]}.o" || exit
              inputs+=("$tmp/''${#inputs[@]}.o")
            done
            ${pkgs.llvmPackages.lld}/bin/ld.lld -static --eh-frame-hdr -o "$out" ${sysroot}/lib/crt0.o \
              ${sysroot}/lib/crti.o "''${inputs[@]}" -L ${sysroot}/lib "''${link[@]}" -l:libc.a -l:libpthread.a \
              ${sysroot}/lib/crtn.o
          '';
          generated =
            pkgs.runCommand "cpython-redox-configure"
              {
                nativeBuildInputs = [
                  pkgs.git
                  pkgs.gnumake
                  host
                  pkgs.llvmPackages.bintools-unwrapped
                ];
              }
              ''
                cp -r ${release} src
                chmod -R u+w src
                cat ${guestPatches} > cpython.patch
                cd src
                git apply -p1 ../cpython.patch
                # Every module configure enables is built in; none needs a
                # library beyond relibc (pkg-config would find the host's).
                CC=${cc} AR=llvm-ar RANLIB=llvm-ranlib READELF=llvm-readelf PKG_CONFIG=false \
                  MODULE_BUILDTYPE=static ./configure --host=x86_64-unknown-redox \
                  --build=${pkgs.stdenv.buildPlatform.config} --with-build-python=python3 --prefix=/usr \
                  --disable-shared --disable-ipv6 --disable-test-modules --without-ensurepip \
                  ac_cv_file__dev_ptmx=no ac_cv_file__dev_ptc=no
                make -n Programs/_freeze_module python > ../make-n.out
                printf 'print-cflags:\n\t@echo $(PY_STDMODULE_CFLAGS)\n' > ../print.mk
                mkdir $out
                cp pyconfig.h Modules/config.c $out/
                python3 ${dir + "/cpython/generate.py"} ${cc} "$(make -s -f Makefile -f ../print.mk print-cflags)" \
                  < ../make-n.out > $out/steps
              '';
        in
        pkgs.runCommand "check-cpython-source-agreement"
          {
            nativeBuildInputs = [ pkgs.git ];
            passthru = { inherit generated; };
          }
          ''
            ${lib.optionalString (!pinned) ''
              echo "nixpkgs' python3 ${host.version} is not cpython-pin.nix's release: update the pin and regenerate native-sources/cpython" >&2
              exit 1
            ''}
            cp -r ${release} guest
            chmod -R u+w guest
            cat ${guestPatches} > cpython.patch
            (cd guest && git apply -p1 ../cpython.patch && git apply -R -p1 ${redoxPatch})
            mkdir host
            tar xf ${host.src} -C host --strip-components=1
            ${lib.concatMapStrings (patch: ''
              (cd host && patch --no-backup-if-mismatch -p1 < ${patch})
            '') host.patches}
            diff -r host guest
            for file in pyconfig.h config.c steps; do
              diff -u ${dir + "/cpython"}/$file ${generated}/$file || {
                echo "native-sources/cpython/$file is not what configure writes for Redox" >&2
                exit 1
              }
            done
            touch $out
          '';

      # nix/tamal pins exactly the sources flake.lock pins (docs/nixtamal.md).
      nixtamal-pins = pkgs.runCommand "check-nixtamal-pins" { nativeBuildInputs = [ pkgs.jq ]; } ''
        jq -nr \
          --slurpfile flake ${../../flake.lock} \
          --slurpfile tamal ${../tamal/lock.json} \
          '($flake[0].nodes | del(.[$flake[0].root]) | map_values(.locked.narHash)) as $want
          | ($tamal[0].i | map_values(.ha.vl)) as $have
          | ($want + $have | keys[])
          | select($want[.] != $have[.])
          | "\(.): flake.lock \($want[.] // "has no such node"), nix/tamal \($have[.] // "has no pin")"' \
          > mismatches
        if [ -s mismatches ]; then
          echo "nix/tamal/lock.json and flake.lock pin different sources:" >&2
          cat mismatches >&2
          echo "Re-pin with \`nixtamal refresh\` from the repository root (docs/nixtamal.md)." >&2
          exit 1
        fi
        touch $out
      '';

      nixos-integration = pkgs.runCommand "check-nixos-integration" { } ''
        test "${builtins.toJSON nixosIntegrationEval.config.programs.redox.enable}" = "true"
        test "${nixosIntegrationEval.config.services.redox-vm.profile}" = "graphical"
        test "${nixosIntegrationEval.config.programs.redox.binaryCacheUrl}" = ""
        test "${
          builtins.toString (
            builtins.length (nixosIntegrationEval.config.nix.settings.extra-substituters or [ ])
          )
        }" = "0"
        test "${nixosIntegrationCacheEval.config.programs.redox.binaryCacheUrl}" = "https://cache.example"
        test "${
          builtins.toJSON (
            builtins.elem "https://cache.example" (
              nixosIntegrationCacheEval.config.nix.settings.extra-substituters or [ ]
            )
          )
        }" = "true"
        test "${
          builtins.toJSON (
            builtins.elem "cache.example-1:test-key" (
              nixosIntegrationCacheEval.config.nix.settings.extra-trusted-public-keys or [ ]
            )
          )
        }" = "true"
        touch $out
      '';
    };

  # ── Tier 2: host (minutes) ──────────────────────────────────────
  # Native host-side builds and tests. No cross-compilation.
  hostChecks = {
    # DevShell validation
    devshell-default = self'.devShells.default;
    devshell-minimal = self'.devShells.minimal;

    # Host tools (native builds)
    cookbook-build = packages.cookbook;
    redoxfs-build = packages.redoxfs;
    installer-build = packages.installer;

    self-hosting-proof-capture = pkgs.runCommand "test-self-hosting-proof-capture" { } ''
      mkdir tests
      cp ${../../scripts/self-hosting-proof-capture.py} tests/self-hosting-proof-capture.py
      cp ${../../scripts/test-self-hosting-proof-capture.py} tests/test-self-hosting-proof-capture.py
      ${pkgs.python3}/bin/python3 tests/test-self-hosting-proof-capture.py
      touch "$out"
    '';

    # Host unit tests, including local Git fixtures, run without a VM.
    snix-test = snixHostTests.test.check."snix-redox".overrideAttrs (old: {
      nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
        pkgs.git
        pkgs.which
      ];
      # Upstream snix-glue Fetcher::new() creates a reqwest Client that
      # needs CA certificates (rustls-platform-verifier). Tests don't do HTTP
      # but reqwest panics without certs at client init.
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    });

    # snix clippy lint
    snix-clippy = snixHostTests.clippy.allWorkspaceMembers;
  };

  # ── Tier 3: cross (many minutes) ───────────────────────────────
  # Cross-compiled packages for x86_64-unknown-redox.
  crossChecks = {
    # Core system components
    relibc-build = packages.relibc;
    kernel-build = packages.kernel;
    bootloader-build = packages.bootloader;
    base-build = packages.base;

    unwind-stub-archives =
      let
        inherit (self'.legacyPackages.redoxEnv.redoxLib) stubLibs;
      in
      pkgs.runCommand "check-unwind-stub-archives" { } ''
        set -euo pipefail
        for archive in \
          ${stubLibs}/lib/lib{gcc,gcc_eh,unwind}.a \
          ${packages.redox-sysroot}/sysroot/lib/lib{gcc,gcc_eh}.a; do
          echo "Checking $archive"
          ${lib.getExe' pkgs.llvmPackages.llvm "llvm-nm"} --format=posix --defined-only --extern-only "$archive" \
            | ${lib.getExe pkgs.gawk} -f ${../../scripts/check-unwind-stubs.awk}
        done
        touch "$out"
      '';

    # Userspace packages
    ion-build = packages.ion;
    uutils-build = packages.uutils;
    sodium-build = packages.sodium;
    netutils-build = packages.netutils;

    # snix and Nixtamal (cross-compiled for Redox)
    snix-build = packages.snix;
    nixtamal-build = packages.nixtamal;

    # Guest build tools (cross-compiled for Redox)
    nasm-build = packages.redox-nasm;
    cbindgen-build = packages.redox-cbindgen;

    # CLI tools
    ripgrep-cross = packages.ripgrep;
    dust-cross = packages.dust;
    hexyl-cross = packages.hexyl;
    shellharden-cross = packages.shellharden;
    tree-cross = packages.tree;
    smith-cross = packages.smith;
    exampled-cross = packages.exampled;
    tokei-cross = packages.tokei;
    zoxide-cross = packages.zoxide;
    lsd-cross = packages.lsd;
    bat-cross = packages.bat;
    fd-cross = packages.fd;

    # Complete system image
    redox-default-build = packages.redox-default;
  };

  # ── Tier 4: vm (many minutes, needs KVM) ───────────────────────
  # Full VM boot + test execution, split into sub-tiers by cost.

  # Fast: core smoke tests + quick offline daemon/scheme tests (<3 min each)
  vmChecksFast = {
    boot-test = packages.bootTest;
    functional-test = packages.functionalTest;
    nixtamal-test = packages.nixtamal-test;
    multi-user-test = packages.multi-user-test;
    bridge-test = packages.bridgeTest;
    scheme-daemon-test = packages.scheme-daemon-test;
    iroh-test = packages.iroh-test;
    scheme-native-test = packages.scheme-native-test;
    boot-generation-select-test = packages.boot-generation-select-test;
  };

  # Full: medium-duration rebuild/upgrade tests + QEMU SLiRP network tests (3-10 min each)
  vmChecksFull = vmChecksFast // {
    rebuild-generations-test = packages.rebuild-generations-test;
    e2e-rebuild-test = packages.e2e-rebuild-test;
    network-test = packages.networkTest;
    ssh-vm-test = packages.ssh-test;
    network-install-test = packages.networkInstallTest;
    channel-update-test = packages.channelUpdateTest;
  };

  # Heavy: self-hosting, parallel builds, bridge rebuild (15-30 min each)
  vmChecksHeavy = vmChecksFull // {
    bridge-rebuild-test = packages.bridgeRebuildTest;
    self-hosting-test = packages.self-hosting-test;
    parallel-build-test = packages.parallel-build-test;
  };

  # ── Tier aggregation helpers ────────────────────────────────────
  # Creates a derivation that depends on all checks in a tier.
  # Building tier-X ensures all tier-X checks pass.
  mkTierCheck =
    name: description: checks:
    pkgs.runCommand "tier-${name}"
      {
        preferLocalBuild = true;
        passthru = { inherit checks; };
      }
      ''
        echo "=== Tier: ${name} ==="
        echo "${description}"
        echo ""
        echo "All ${toString (builtins.length (builtins.attrNames checks))} checks passed:"
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (n: drv: ''
            echo "  ✓ ${n}"
          '') checks
        )}
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (n: drv: ''
            # Reference the derivation to force it to build
            test -e ${drv} || true
          '') checks
        )}
        touch $out
      '';

in
{
  checks =
    # All individual checks (flat namespace for nix flake check)
    evalChecks
    // hostChecks
    // crossChecks
    // vmChecksHeavy # Heavy is cumulative — includes fast + full + heavy

    # Tier aggregation targets
    // {
      tier-eval =
        mkTierCheck "eval" "Module system tests (evaluation, types, artifacts, library functions)"
          evalChecks;

      tier-host =
        mkTierCheck "host" "Host-side builds and tests (devshells, host tools, snix unit tests)"
          (evalChecks // hostChecks);

      tier-cross = mkTierCheck "cross" "Cross-compiled packages for Redox" (
        evalChecks // hostChecks // crossChecks
      );

      # VM sub-tiers by cost
      tier-vm-fast =
        mkTierCheck "vm-fast" "Quick VM tests: boot, functional, daemons, schemes"
          vmChecksFast;
      tier-vm-full = mkTierCheck "vm-full" "VM tests + rebuild pipelines and networking" vmChecksFull;
      tier-vm-heavy =
        mkTierCheck "vm-heavy" "All VM tests including self-hosting and parallel builds"
          vmChecksHeavy;
      tier-vm-all = mkTierCheck "vm-all" "All 16 VM tests" vmChecksHeavy;

      # Backward compatibility: tier-vm = tier-vm-fast
      tier-vm = mkTierCheck "vm" "Quick VM tests (alias for tier-vm-fast)" vmChecksFast;
    };
}
