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

    # snix host-side unit tests (502 tests, runs on linux, no VM needed)
    snix-test = snixHostTests.test.check."snix-redox".overrideAttrs (old: {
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
