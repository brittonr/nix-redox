# RedoxOS system configurations module (adios-flake)
#
# Integrates the RedoxOS module system (nix/redox-system/) with the flake.
# Produces disk images, runners, and test scripts for each profile.
#
# Access:
#   nix build .#redox-default     # Default system (development profile)
#   nix build .#redox-minimal     # Minimal system
#   nix build .#redox-graphical   # Graphical system
#   nix build .#redox-cloud       # Cloud Hypervisor optimized

{
  pkgs,
  system,
  lib,
  self,
  self',
  ...
}:
let
  inputs = self.inputs;
  sharedEnv = self'.legacyPackages.redoxEnv;

  inherit (sharedEnv)
    rustToolchain
    craneLib
    sysrootVendor
    redoxTarget
    redoxLib
    modularPkgs
    ;

  # Import the RedoxOS module system factory
  redoxSystemFactory = import ../redox-system { inherit lib; };

  # Build a flat package set from modular packages.
  # The per-crate kernel (kernelPerCrate) replaces the monolithic crane build —
  # same output layout ($out/boot/{kernel,kernel.sym}), but each of the 43
  # crates is a separate Nix derivation for incremental caching.
  mkFlatPkgs =
    {
      extraPkgs ? { },
    }:
    modularPkgs.host
    // modularPkgs.system
    // {
      kernel = self'.packages.kernelPerCrate;
      kernelSyscallDebug = self'.packages.kernelSyscallDebug;
      base = self'.packages.basePerCrate;
    }
    // modularPkgs.userspace
    // {
      ion = self'.packages.ion;
      userutils = self'.packages.userutils;
    }
    // modularPkgs.infrastructure
    // extraPkgs;

  # Helper to create a system configuration
  mkSystem =
    {
      modules,
      extraPkgs ? { },
    }:
    let
      flatPkgs = mkFlatPkgs { inherit extraPkgs; };
    in
    redoxSystemFactory.redoxSystem {
      inherit modules;
      pkgs = flatPkgs;
      hostPkgs = pkgs;
    };

  # Collect extra packages from the packages module via self'
  extraPkgs = lib.filterAttrs (_: v: v != null) {
    sodium = self'.packages.sodium or null;
    orbital = self'.packages.orbital or null;
    orbdata = self'.packages.orbdata or null;
    orbterm = self'.packages.orbterm or null;
    orbutils = self'.packages.orbutils or null;
    userutils = self'.packages.userutils or null;
    ripgrep = self'.packages.ripgrep or null;
    fd = self'.packages.fd or null;
    bat = self'.packages.bat or null;
    hexyl = self'.packages.hexyl or null;
    zoxide = self'.packages.zoxide or null;
    dust = self'.packages.dust or null;
    tokei = self'.packages.tokei or null;
    lsd = self'.packages.lsd or null;
    shellharden = self'.packages.shellharden or null;
    smith = self'.packages.smith or null;
    exampled = self'.packages.exampled or null;
    tree = self'.packages.tree or null;
    wasmtime-redox = self'.packages.wasmtime-redox or null;
    irohd = self'.packages.irohd or null;
    snix = self'.packages.snix or null;
    browser-demo-flush = self'.packages.browser-demo-flush or null;
    cache-closure-fixture = self'.packages.cache-closure-fixture or null;
    nixtamal = self'.packages.nixtamal or null;
    stored = self'.packages.stored or null;
    ca-certificates = self'.packages.ca-certificates or null;
    redox-curl = self'.packages.redox-curl or null;
    openssh = self'.packages.openssh or null;
    redox-openssl3 = self'.packages.redox-openssl3 or null;
    pkgutils = self'.packages.pkgutils or null;

    # Bare metal / ecosystem libraries
    gdb-protocol = self'.packages.gdb-protocol or null;
    redox-intelflash = self'.packages.redox-intelflash or null;
    redox-buffer-pool = self'.packages.redox-buffer-pool or null;
    gdbstub = self'.packages.gdbstub or null;

    # Self-hosting: build tools
    redox-bash = self'.packages.redox-bash or null;
    gnu-make = self'.packages.gnu-make or null;
    redox-git = self'.packages.redox-git or null;
    redox-diffutils = self'.packages.redox-diffutils or null;
    redox-sed = self'.packages.redox-sed or null;
    redox-patch = self'.packages.redox-patch or null;
    redox-nasm = self'.packages.redox-nasm or null;
    redox-cbindgen = self'.packages.redox-cbindgen or null;
    strace-redox = self'.packages.strace-redox or null;

    # Self-hosting: LLVM + Rust toolchain
    redox-llvm = self'.packages.redox-llvm or null;
    redox-cmake = self'.packages.redox-cmake or null;
    redox-rustc = self'.packages.redox-rustc or null;
    redox-libstdcxx-shim = self'.packages.redox-libstdcxx-shim or null;
    redox-sysroot = self'.packages.redox-sysroot or null;
    lld-wrapper = self'.packages.lld-wrapper or null;
    proc-dump = self'.packages.proc-dump or null;
    waitpid-stress = self'.packages.waitpid-stress or null;
    dso-fault-test = self'.packages.dso-fault-test or null;
  };

  # Pre-built system configurations using profiles
  systems = {
    default = mkSystem {
      modules = [ ../redox-system/profiles/development.nix ];
      inherit extraPkgs;
    };

    minimal = mkSystem {
      modules = [ ../redox-system/profiles/minimal.nix ];
      inherit extraPkgs;
    };

    graphical = mkSystem {
      modules = [ ../redox-system/profiles/graphical.nix ];
      inherit extraPkgs;
    };

    cloud-hypervisor = mkSystem {
      modules = [ ../redox-system/profiles/cloud-hypervisor.nix ];
      inherit extraPkgs;
    };

    self-hosting = mkSystem {
      modules = [ ../redox-system/profiles/self-hosting.nix ];
      inherit extraPkgs;
    };

    bare-metal-gmktec = mkSystem {
      modules = [ ../redox-system/profiles/bare-metal-gmktec.nix ];
      inherit extraPkgs;
    };
  };

  redoxSubstrate = import ../substrate {
    inherit
      lib
      pkgs
      redoxSystemFactory
      ;
    target = redoxTarget;
    mkRedoxSystem = { modules }: mkSystem { inherit modules extraPkgs; };
    mkQemuRunners = modularPkgs.infrastructure.mkQemuRunners;
    mkCloudHypervisorRunners = modularPkgs.infrastructure.mkCloudHypervisorRunners;
    packageIngredients = {
      runtime = [
        "relibc"
        "kernel"
        "bootloader"
        "base"
        "redoxfs"
      ];
      userspace = builtins.attrNames extraPkgs;
      infrastructure = [
        "initfsTools"
        "bootstrap"
        "qemu-runner"
        "cloud-hypervisor-runner"
      ];
    };
  };

  substrateVmProofPlan = import ../../examples/substrate-vm-proof/primitive-plan.nix;
  substrateVmProofRuntimeStatusLine =
    let
      status = (
        builtins.fromJSON substrateVmProofPlan.filesystem.files."onixos/runtime-status.json".text
      );
    in
    "ONIXOS_REDOX_RUNTIME_STATUS_JSON=${builtins.toJSON status}";
  substrateVmProofReceiptLine =
    let
      receipt = (builtins.fromJSON substrateVmProofPlan.filesystem.files."onixos/status.json".text);
    in
    "ONIXOS_REDOX_VM_RECEIPT_JSON=${builtins.toJSON receipt}";
  redoxSubstrateVmProof = import ../substrate {
    inherit
      lib
      pkgs
      redoxSystemFactory
      ;
    target = redoxTarget;
    mkRedoxSystem = { modules }: mkSystem { inherit modules; };
    mkQemuRunners = modularPkgs.infrastructure.mkQemuRunners;
    mkCloudHypervisorRunners = modularPkgs.infrastructure.mkCloudHypervisorRunners;
    packageIngredients = {
      runtime = [
        "kernel"
        "bootloader"
        "base"
        "redoxfs"
      ];
      userspace = [
        "ion"
        "uutils"
        "netutils"
      ];
      infrastructure = [
        "initfsTools"
        "bootstrap"
        "qemu-runner"
      ];
    };
  };

  # Runner factory functions from the infrastructure module
  mkCHRunners = modularPkgs.infrastructure.mkCloudHypervisorRunners;
  mkQemuRunners = modularPkgs.infrastructure.mkQemuRunners;
  mkBootTest = modularPkgs.infrastructure.mkBootTest;

  bootloader = modularPkgs.system.bootloader;

  substrateVmProofSystem = redoxSubstrateVmProof.builders.buildSystem {
    plan = substrateVmProofPlan;
    modules = [
      {
        "/boot" = {
          banner = ''
            ${substrateVmProofRuntimeStatusLine}
            ${substrateVmProofReceiptLine}
          '';
        };
      }
    ];
  };

  substrateVmProofQemuRunners = mkQemuRunners {
    diskImage = substrateVmProofSystem.diskImage;
    inherit bootloader;
    vmConfig = substrateVmProofSystem.vmConfig;
  };

  substrateVmProofExport = pkgs.runCommand "redox-substrate-vm-proof-export" { } ''
    set -eu
    mkdir -p "$out"
    ln -s ${substrateVmProofSystem.diskImage}/redox.img "$out/disk.img"
    ln -s ${substrateVmProofSystem.diskImage}/boot/kernel "$out/kernel"
    ln -s ${substrateVmProofSystem.initfs}/boot/initfs "$out/initfs"
    ln -s ${substrateVmProofSystem.redoxfsImage} "$out/redoxfs.img"
    ln -s ${substrateVmProofQemuRunners.headless}/bin/run-redox "$out/run-redox-qemu"
    cat > "$out/README.txt" <<'README'
    Repo-owned Redox substrate VM proof artifacts built through the public redoxSubstrate surface.
    This output is VM/build evidence only; it does not claim deploy, activation, physical install,
    rollback, power-loss, or OnixOS runtime lifecycle support.
    README
  '';

  # === Runners for each profile ===

  defaultRunners = mkCHRunners {
    diskImage = systems.default.diskImage;
    vmConfig = systems.default.vmConfig;
  };
  defaultQemuRunners = mkQemuRunners {
    diskImage = systems.default.diskImage;
    inherit bootloader;
    vmConfig = systems.default.vmConfig;
  };

  minimalRunners = mkCHRunners {
    diskImage = systems.minimal.diskImage;
    vmConfig = systems.minimal.vmConfig;
  };

  # Self-hosting profile runners
  selfHostingRunners = mkCHRunners {
    diskImage = systems.self-hosting.diskImage;
    vmConfig = systems.self-hosting.vmConfig;
  };
  selfHostingQemuRunners = mkQemuRunners {
    diskImage = systems.self-hosting.diskImage;
    inherit bootloader;
    vmConfig = systems.self-hosting.vmConfig;
  };

  # Shared FS profile: development + virtio-fsd driver
  sharedFsSystem = mkSystem {
    modules = [
      ../redox-system/profiles/development.nix
      (
        { pkgs, lib }:
        {
          "/hardware" = {
            storageDrivers = [
              "virtio-blkd"
              "virtio-fsd"
            ];
          };
        }
      )
    ];
    inherit extraPkgs;
  };
  sharedFsRunners = mkCHRunners {
    diskImage = sharedFsSystem.diskImage;
    vmConfig = sharedFsSystem.vmConfig;
  };

  cloudRunners = mkCHRunners {
    diskImage = systems.cloud-hypervisor.diskImage;
    diskImageNet = systems.cloud-hypervisor.diskImage;
    vmConfig = systems.cloud-hypervisor.vmConfig;
  };

  graphicalQemuRunners = mkQemuRunners {
    diskImage = systems.graphical.diskImage;
    inherit bootloader;
    vmConfig = systems.graphical.vmConfig;
  };
  graphicalCHRunners = mkCHRunners {
    diskImage = systems.graphical.diskImage;
    vmConfig = systems.graphical.vmConfig;
  };

  bootTest = mkBootTest {
    diskImage = systems.minimal.diskImage;
    inherit bootloader;
    vmConfig = systems.minimal.vmConfig;
  };

  mkFunctionalTest = modularPkgs.infrastructure.mkFunctionalTest;
  functionalTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/functional-test.nix ];
    inherit extraPkgs;
  };
  functionalTest = mkFunctionalTest {
    diskImage = functionalTestSystem.diskImage;
    inherit bootloader;
  };

  functionalSmokeTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/functional-smoke-test.nix ];
    extraPkgs = { };
  };
  functionalSmokeTest = mkFunctionalTest {
    diskImage = functionalSmokeTestSystem.diskImage;
    inherit bootloader;
    defaultTimeout = 60;
    defaultMode = "ch";
    enableQemu = false;
  };

  mkNetworkTest = modularPkgs.infrastructure.mkNetworkTest;
  networkTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/network-test.nix ];
    inherit extraPkgs;
  };
  networkTest = mkNetworkTest {
    diskImage = networkTestSystem.diskImage;
    inherit bootloader;
  };

  mkSshTest = modularPkgs.infrastructure.mkSshTest;
  sshTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/ssh-test.nix ];
    inherit extraPkgs;
  };
  sshTest = mkSshTest {
    diskImage = sshTestSystem.diskImage;
    inherit bootloader;
    vmConfig = sshTestSystem.vmConfig;
  };

  # Network install test: boots with networking, serves cache via HTTP
  mkNetworkInstallTest = modularPkgs.infrastructure.mkNetworkInstallTest;
  networkInstallTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/network-install-test.nix ];
    inherit extraPkgs;
  };
  testBinaryCache = import ../pkgs/infrastructure/test-binary-cache.nix {
    inherit pkgs lib;
    ripgrep = self'.packages.ripgrep or null;
  };
  networkInstallTest = mkNetworkInstallTest {
    diskImage = networkInstallTestSystem.diskImage;
    inherit bootloader;
    testCache = testBinaryCache;
  };

  # Channel update test: boots with networking, tests channel add/update/upgrade
  mkChannelUpdateTest = modularPkgs.infrastructure.mkChannelUpdateTest;
  channelUpdateTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/channel-update-test.nix ];
    inherit extraPkgs;
  };
  channelUpdateCache = import ../pkgs/infrastructure/channel-update-cache.nix {
    inherit pkgs lib;
    rootTree = channelUpdateTestSystem.rootTree;
    inherit testBinaryCache;
  };
  channelUpdateTest = mkChannelUpdateTest {
    diskImage = channelUpdateTestSystem.diskImage;
    inherit bootloader;
    channelCache = channelUpdateCache;
  };

  # snix self-compile recipes; the guest prepares the sources (native-sources/)
  snixSourceBundle = import ../pkgs/infrastructure/snix-source-bundle.nix {
    inherit pkgs;
    snix-redox-src = ../../snix-redox;
    seedPackages = systems.self-hosting.nativeBuildSeed.seedPackages;
    sourcePins = nativeSourcePins;
  };

  # ripgrep source bundle for flake-build-ripgrep test
  ripgrepSourceBundle = import ../pkgs/infrastructure/ripgrep-source-bundle.nix {
    inherit pkgs;
    ripgrep-src = inputs.ripgrep-src;
    seedPackages = systems.self-hosting.nativeBuildSeed.seedPackages;
  };

  # test flake bundle for `snix build .#hello` VM test
  testFlakeBundle = import ../pkgs/infrastructure/test-flake-bundle.nix {
    inherit pkgs rustToolchain;
  };

  # cc-dep and workspace test bundles for complex build VM tests
  ccDepTestBundle = import ../pkgs/infrastructure/cc-dep-test-bundle.nix {
    inherit pkgs;
    seedPackages = systems.self-hosting.nativeBuildSeed.seedPackages;
  };
  workspaceTestBundle = import ../pkgs/infrastructure/workspace-test-bundle.nix {
    inherit pkgs;
    seedPackages = systems.self-hosting.nativeBuildSeed.seedPackages;
  };

  # Upstream pins for guest-side source preparation (native-sources/).
  nativeSourcePins = import ../pkgs/infrastructure/native-sources/pins.nix {
    lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
    inherit (sharedEnv.config) rustNightlyDate;
  };
  # QEMU user-mode NIC for guests that fetch pinned sources. The runner's
  # --source-mirror replaces REDOX_NETDEV with a restricted network that
  # reaches only a local mirror.
  guestSourceNetArgs = "-netdev \${REDOX_NETDEV:-user,id=net0} -device e1000,netdev=net0";

  nativeKernelRebuildBundle = import ../pkgs/infrastructure/native-kernel-rebuild-bundle.nix {
    inherit pkgs lib redoxTarget;
    seedPackages = systems.self-hosting.nativeBuildSeed.seedPackages;
    sourcePins = nativeSourcePins;
  };

  nativeSystemBundle = modularPkgs.infrastructure.mkNativeSystemSourceBundle (
    systems.self-hosting.nativeBuildSeed
    // {
      inherit nativeKernelRebuildBundle;
      nixpkgsLib = inputs.nixpkgs.outPath + "/lib";
    }
  );

  nativeSeedSystem = mkSystem {
    modules = [
      (
        args:
        let
          seed = import ../redox-system/profiles/self-hosting.nix args;
        in
        seed
        // {
          "/boot" = seed."/boot" // {
            diskSizeMB = 16384;
          };
          "/snix" = (seed."/snix" or { }) // {
            systemSource = "/usr/src/nix-redox/build.nix";
          };
          "/filesystem" = (seed."/filesystem" or { }) // {
            extraPaths = (seed."/filesystem".extraPaths or [ ]) ++ [
              {
                source = nativeSystemBundle;
                target = "usr/src/nix-redox";
              }
              {
                source = nativeKernelRebuildBundle;
                target = "usr/src/native-kernel-rebuild";
              }
              {
                source = snixSourceBundle;
                target = "usr/src/snix-redox";
              }
            ];
          };
        }
      )
    ];
    inherit extraPkgs;
  };

  auditSnixSourceBundle = pkgs.writeShellScriptBin "audit-snix-source-bundle" ''
        set -euo pipefail
        bundle="''${1:-}"
        if [ -z "$bundle" ]; then
          bundle=${snixSourceBundle}
        fi
        echo "[audit-snix-source-bundle] bundle=$bundle"
        ${pkgs.python3}/bin/python3 - "$bundle" <<'PY'
    from pathlib import Path
    import json
    import sys
    import tomllib

    bundle = Path(sys.argv[1])
    crate = Path("sources/snix-redox")
    manifest_path = bundle / crate / "Cargo.toml"
    if not manifest_path.is_file():
        print(f"[audit-snix-source-bundle] missing manifest: {manifest_path}", file=sys.stderr)
        sys.exit(1)

    missing: list[str] = []
    checked: list[str] = []


    def expect(rel: str, kind: str = "file") -> None:
        path = bundle / rel
        checked.append(rel)
        ok = path.is_dir() if kind == "dir" else path.is_file()
        if not ok:
            missing.append(rel)


    for rel in (
        "build.nix",
        "build-snix.sh",
        "stage0-tools.nix",
        "sources/default.nix",
        "sources/guest.nix",
        "sources/cargo-vendor.nix",
        "sources/snix-upstream.patch",
        "sources/snix-redox-cargo.patch",
        "sources/snix-protos/Cargo.toml",
        "sources/snix-protos/Cargo.lock",
        "sources/snix-protos/src/main.rs",
        "sources/pins.json",
        f"{crate}/Cargo.lock",
    ):
        expect(rel)
    for rel in (f"{crate}/src", f"{crate}/vendor-patches"):
        expect(rel, "dir")
    # The guest prepares the upstream crates, descriptor sets and vendor
    # directory itself; host-prepared copies must not reappear.
    for rel in ("vendor", "upstream", ".cargo", f"{crate}/vendor", f"{crate}/upstream"):
        checked.append(rel)
        if (bundle / rel).exists():
            missing.append(f"{rel} (host-prepared tree present)")
    for path in bundle.rglob("*.bin"):
        missing.append(f"{path.relative_to(bundle)} (host-prepared descriptor set present)")
    pins_path = bundle / "sources/pins.json"
    if pins_path.is_file() and "snix" not in json.loads(pins_path.read_text()):
        missing.append("sources/pins.json has no snix pin")

    manifest = tomllib.loads(manifest_path.read_text())
    bins = manifest.get("bin", [])
    snix_bin = next((entry for entry in bins if entry.get("name") == "snix"), None)
    if snix_bin is None:
        print("[audit-snix-source-bundle] Cargo.toml has no [[bin]] named snix", file=sys.stderr)
        sys.exit(1)

    snix_bin_path = snix_bin.get("path")
    if snix_bin_path:
        expect(f"{crate}/{snix_bin_path}")

    if missing:
        print("[audit-snix-source-bundle] missing paths:", file=sys.stderr)
        for rel in missing:
            print(f"  - {rel}", file=sys.stderr)
        sys.exit(1)

    print(f"[audit-snix-source-bundle] ok: checked {len(checked)} paths")
    print(f"  bin snix: {snix_bin_path}")
    for entry in bins:
        if entry.get("name") == "snix":
            continue
        rel = entry.get("path")
        if rel:
            status = "present" if (bundle / crate / rel).exists() else "not bundled"
            print(f"  skipped bin {entry.get('name', '<unnamed>')}: {rel} ({status})")
    PY
  '';

  auditNativeKernelRebuildBundle = pkgs.writeShellScriptBin "audit-native-kernel-rebuild-bundle" ''
        set -euo pipefail
        bundle="''${1:-}"
        if [ -z "$bundle" ]; then
          bundle=${nativeKernelRebuildBundle}
        fi
        echo "[audit-native-kernel-rebuild-bundle] bundle=$bundle"
        ${pkgs.python3}/bin/python3 - "$bundle" <<'PY'
    from pathlib import Path
    import json
    import sys

    bundle = Path(sys.argv[1])
    manifest_path = bundle / "bundle-manifest.json"
    if not manifest_path.is_file():
        print(f"[audit-native-kernel-rebuild-bundle] missing manifest: {manifest_path}", file=sys.stderr)
        sys.exit(1)

    manifest = json.loads(manifest_path.read_text())
    missing: list[str] = []
    checked: list[str] = []


    def expect(rel: str, kind: str = "file") -> None:
        path = bundle / rel
        checked.append(rel)
        ok = path.is_dir() if kind == "dir" else path.is_file()
        if not ok:
            missing.append(rel)


    expect("bundle-manifest.json")
    expect("run-native-kernel-rebuild-test.sh")
    for rel in (
        "stage0-tools.nix",
        "kernel/build.nix",
        "kernel/build-redox-kernel.sh",
        "bootloader/build.nix",
        "bootloader/build-redox-bootloader.sh",
        "sources/default.nix",
        "sources/cargo-vendor.nix",
        "sources/kernel.patch",
        "sources/guest.nix",
        "sources/bootloader.patch",
        "sources/rust-src-Cargo.lock",
        "sources/initfs-tools.patch",
        "sources/initfs-tools-workspace.toml",
        "sources/initfs-tools-Cargo.lock",
        "sources/base.patch",
        "sources/acpi.patch",
        "sources/bootstrap.patch",
        "sources/bootstrap-Cargo.lock",
        "sources/ion.patch",
        "sources/ion-Cargo.lock",
        "sources/redoxfs.patch",
        "sources/netutils.patch",
        "sources/relibc.patch",
        "sources/llvm-runtimes.patch",
        "sources/ninja.patch",
        "sources/cpython.patch",
        "sources/cpython/pyconfig.h",
        "sources/cpython/config.c",
        "sources/cpython/steps",
        "sources/pins.json",
    ):
        expect(rel)
    # The guest prepares sources itself; host-prepared trees must not reappear.
    for rel in ("rust-src", "kernel/vendor", "kernel/src", "bootloader/vendor", "bootloader/src"):
        checked.append(rel)
        if (bundle / rel).exists():
            missing.append(f"{rel} (host-prepared tree present)")
    pins = json.loads((bundle / "sources/pins.json").read_text()) if (bundle / "sources/pins.json").is_file() else {}
    for pin in ("bootloader", "kernel", "base", "relibc", "redox-log", "orbclient", "redox-scheme", "openlibm", "dlmalloc-rs", "ion", "redoxfs", "netutils", "userutils"):
        checked.append(f"sources/pins.json:{pin}")
        if not isinstance(pins.get(pin), dict) or "rev" not in pins[pin]:
            missing.append(f"sources/pins.json:{pin} (no pinned revision)")
    llvm = pins.get("llvm") if isinstance(pins.get("llvm"), dict) else {}
    for part in ("libcxx", "libcxxabi", "libunwind"):
        checked.append(f"sources/pins.json:llvm.{part}")
        if not isinstance(llvm.get(part), dict) or "narHash" not in llvm[part]:
            missing.append(f"sources/pins.json:llvm.{part} (no pinned release hash)")
    checked.append("sources/pins.json:llvm.libc")
    if not isinstance(llvm.get("libc"), dict) or not llvm["libc"].get("files"):
        missing.append("sources/pins.json:llvm.libc (no pinned libc headers)")
    checked.append("sources/pins.json:ninja")
    if not isinstance(pins.get("ninja"), dict) or "narHash" not in pins["ninja"]:
        missing.append("sources/pins.json:ninja (no pinned release hash)")
    checked.append("sources/pins.json:cpython")
    if not isinstance(pins.get("cpython"), dict) or "narHash" not in pins["cpython"]:
        missing.append("sources/pins.json:cpython (no pinned release hash)")

    required_manifest_paths = {
        "kernel": ["build_file", "build_script", "guest_dir", "target", "patch"],
        "bootloader": ["build_file", "build_script", "guest_dir", "target", "patch"],
        "toolchain": ["guest_bins"],
    }
    for section, keys in required_manifest_paths.items():
        section_value = manifest.get(section)
        if not isinstance(section_value, dict):
            print(f"[audit-native-kernel-rebuild-bundle] missing manifest section: {section}", file=sys.stderr)
            sys.exit(1)
        for key in keys:
            if key not in section_value:
                print(f"[audit-native-kernel-rebuild-bundle] missing manifest key: {section}.{key}", file=sys.stderr)
                sys.exit(1)

    if missing:
        print("[audit-native-kernel-rebuild-bundle] missing paths:", file=sys.stderr)
        for rel in missing:
            print(f"  - {rel}", file=sys.stderr)
        sys.exit(1)

    print(f"[audit-native-kernel-rebuild-bundle] ok: checked {len(checked)} paths")
    print(f"  kernel target: {manifest['kernel']['target']}")
    print(f"  bootloader target: {manifest['bootloader']['target']}")
    print(f"  sources: {manifest['sources']} pinned by {manifest['pins']}")
    PY
  '';

  selfHostingProofCapture = "${pkgs.python3}/bin/python3 ${../../scripts/self-hosting-proof-capture.py}";

  wrapFunctionalTest =
    {
      base,
      label,
      auditBundle ? null,
      auditCommand ? null,
    }:
    pkgs.writeShellScriptBin "functional-test" ''
      set -uo pipefail

      REPO_ROOT=$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || pwd)
      COMMAND_STR=$(printf "%q " "${base}/bin/functional-test" "$@")
      COMMAND_STR="''${COMMAND_STR% }"

      init_args=(
        init
        --capture-root /var/tmp/redox-self-hosting-captures
        --flow ${label}
        --repo-root "$REPO_ROOT"
        --command "$COMMAND_STR"
        --shell-output
      )
      if [ -n "''${REDOX_CAPTURE_DIR:-}" ]; then
        init_args+=(--run-dir "$REDOX_CAPTURE_DIR")
      fi
      ${lib.optionalString (auditBundle != null) ''init_args+=(--bundle "${auditBundle}")''}
      eval "$(${selfHostingProofCapture} "''${init_args[@]}")"

      status=125
      finalize_capture() {
        ${selfHostingProofCapture} finalize \
          --run-dir "$RUN_DIR" \
          --exit-code "$status" || true
      }
      trap finalize_capture EXIT

      : > "$RUN_DIR/runner.log"
      exec > >(${pkgs.coreutils}/bin/tee -a "$RUN_DIR/runner.log") 2>&1

      export REDOX_VM_MONITOR_DIR="$RUN_DIR"
      echo "[capture] run_dir=$RUN_DIR"
      echo "[capture] run_id=$RUN_ID"
      ${lib.optionalString (auditCommand != null) ''
        if ${auditCommand}; then
          :
        else
          status=$?
          exit $status
        fi
      ''}
      ${lib.optionalString (auditCommand == null && auditBundle != null) ''
        if ${auditSnixSourceBundle}/bin/audit-snix-source-bundle ${auditBundle}; then
          :
        else
          status=$?
          exit $status
        fi
      ''}

      ${base}/bin/functional-test "$@"
      status=$?
      exit $status
    '';

  buildToolsTestFixtures = import ../pkgs/infrastructure/build-tools-test-fixtures.nix {
    inherit pkgs;
    inherit (inputs) kernel-src relibc-src;
  };

  # Bundles shared by every self-hosting proof image.
  selfHostingTestExtraPkgs = extraPkgs // {
    build-tools-test-fixtures = buildToolsTestFixtures;
    snix-source-bundle = snixSourceBundle;
    ripgrep-source-bundle = ripgrepSourceBundle;
    test-flake-bundle = testFlakeBundle;
    cc-dep-test-bundle = ccDepTestBundle;
    workspace-test-bundle = workspaceTestBundle;
    snix-second-build-marker = pkgs.runCommand "snix-second-build-marker" { } ''
      mkdir -p $out
      printf '%s\n' 1 > $out/marker
    '';
    snix-install-built-fixtures = pkgs.runCommand "snix-install-built-fixtures" { } ''
      mkdir -p $out
      cp ${pkgs.writeText "snix-install-built-packages.nix" (builtins.readFile ../redox-system/fixtures/snix-install-built-packages.nix)} $out/packages.nix
      cp ${pkgs.writeText "snix-install-built-configuration.nix" (builtins.readFile ../redox-system/fixtures/snix-install-configuration.nix)} $out/configuration.nix
    '';
  };

  # Focused guest build-tools parity & capability test
  buildToolsTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/build-tools-test.nix ];
    extraPkgs = extraPkgs // {
      build-tools-test-fixtures = buildToolsTestFixtures;
    };
  };
  buildToolsTestRaw = mkFunctionalTest {
    diskImage = buildToolsTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    defaultTimeout = 600;
  };
  buildToolsTest = wrapFunctionalTest {
    base = buildToolsTestRaw;
    label = "build-tools-test";
  };

  # Self-hosting test: boots self-hosting image, tests cargo build
  selfHostingTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/self-hosting-test.nix ];
    extraPkgs = selfHostingTestExtraPkgs;
  };
  selfHostingTestRaw = mkFunctionalTest {
    diskImage = selfHostingTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    # snix self-compile can spend more than 5600s in a CPU-bound final phase
    # without producing stderr progress. The full suite runs dozens of smoke
    # tests before that phase and rebuilds the whole system from source after
    # it; a 4h budget cut the 2026-10-26 run off inside source-rebuild.
    defaultTimeout = 21600;
    # The guest fetches the pinned Snix checkout and crates over SLiRP.
    qemuExtraArgs = guestSourceNetArgs;
    defaultMode = "qemu"; # Cloud Hypervisor runs have no NIC.
  };
  selfHostingTest = wrapFunctionalTest {
    base = selfHostingTestRaw;
    label = "self-hosting-test";
    auditBundle = snixSourceBundle;
  };

  # Opt-in: installed guest-built Snix builds Snix again from source.
  snixSecondBuildTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/snix-second-build-test.nix ];
    extraPkgs = selfHostingTestExtraPkgs;
  };
  snixSecondBuildTestRaw = mkFunctionalTest {
    diskImage = snixSecondBuildTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    defaultTimeout = 25200;
    # The guest fetches the pinned Snix checkout and crates over SLiRP.
    qemuExtraArgs = guestSourceNetArgs;
    defaultMode = "qemu"; # Cloud Hypervisor runs have no NIC.
  };
  snixSecondBuildTest = wrapFunctionalTest {
    base = snixSecondBuildTestRaw;
    label = "snix-second-build-test";
    auditBundle = snixSourceBundle;
  };

  # Focused snix self-compile test — skips the 70 earlier smoke tests
  snixCompileTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/snix-compile-test.nix ];
    extraPkgs = extraPkgs // {
      snix-source-bundle = snixSourceBundle;
    };
  };
  snixCompileTestRaw = mkFunctionalTest {
    diskImage = snixCompileTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    # Focused self-compile may be CPU-bound and silent for more than an hour
    # after stderr progress stops; keep enough timeout to distinguish slow
    # completion from a real hang.
    defaultTimeout = 9000;
    # The guest fetches the pinned Snix checkout and crates over SLiRP.
    qemuExtraArgs = guestSourceNetArgs;
    defaultMode = "qemu"; # Cloud Hypervisor runs have no NIC.
  };
  snixCompileTest = wrapFunctionalTest {
    base = snixCompileTestRaw;
    label = "snix-compile-test";
    auditBundle = snixSourceBundle;
  };

  # Focused snix sandbox build test — skips the 42 quick tests
  snixSandboxTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/snix-sandbox-test.nix ];
    extraPkgs = extraPkgs // {
      snix-source-bundle = snixSourceBundle;
      ripgrep-source-bundle = ripgrepSourceBundle;
      test-flake-bundle = testFlakeBundle;
      cc-dep-test-bundle = ccDepTestBundle;
      workspace-test-bundle = workspaceTestBundle;
    };
  };
  snixSandboxTestRaw = mkFunctionalTest {
    diskImage = snixSandboxTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    # 4 sandbox builds, ~2 min each, after the guest assembles the Snix
    # vendor directory over SLiRP for the proc-macro fixture.
    defaultTimeout = 2400;
    qemuExtraArgs = guestSourceNetArgs;
    defaultMode = "qemu"; # Cloud Hypervisor runs have no NIC.
  };
  snixSandboxTest = wrapFunctionalTest {
    base = snixSandboxTestRaw;
    label = "snix-sandbox-test";
    auditBundle = snixSourceBundle;
  };

  snixInstallTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/snix-install-test.nix ];
    extraPkgs = extraPkgs // {
      snix-install-fixtures = pkgs.runCommand "snix-install-fixtures" { } ''
        mkdir -p $out
        cp ${pkgs.writeText "snix-install-packages.nix" (builtins.readFile ../redox-system/fixtures/snix-install-packages.nix)} $out/packages.nix
        cp ${pkgs.writeText "snix-install-configuration.nix" (builtins.readFile ../redox-system/fixtures/snix-install-configuration.nix)} $out/configuration.nix
      '';
    };
  };
  snixInstallTestRaw = mkFunctionalTest {
    diskImage = snixInstallTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 4096;
    cpus = 2;
    defaultTimeout = 600;
  };
  snixInstallTest = wrapFunctionalTest {
    base = snixInstallTestRaw;
    label = "snix-install-test";
  };

  # Focused native kernel rebuild test — builds the kernel on a Redox guest
  kernelRebuildTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/kernel-rebuild-test.nix ];
    extraPkgs = extraPkgs // {
      native-kernel-rebuild-bundle = nativeKernelRebuildBundle;
    };
  };
  kernelRebuildTestRaw = mkFunctionalTest {
    diskImage = kernelRebuildTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    defaultTimeout = 3600;
    # The guest fetches pinned bootloader sources and crates over SLiRP.
    qemuExtraArgs = guestSourceNetArgs;
    defaultMode = "qemu"; # Cloud Hypervisor runs have no NIC.
  };
  kernelRebuildTest = wrapFunctionalTest {
    base = kernelRebuildTestRaw;
    label = "kernel-rebuild-test";
    auditBundle = nativeKernelRebuildBundle;
    auditCommand = "${auditNativeKernelRebuildBundle}/bin/audit-native-kernel-rebuild-bundle ${nativeKernelRebuildBundle}";
  };

  nativeBootProofArtifacts = import ../pkgs/infrastructure/native-boot-proof-artifacts.nix {
    inherit pkgs;
    kernel = modularPkgs.system.kernel;
    bootloader = modularPkgs.system.bootloader;
  };

  nativeRebuildTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/native-rebuild-test.nix ];
    extraPkgs = extraPkgs // {
      native-system-bundle = nativeSystemBundle;
      native-kernel-rebuild-bundle = nativeKernelRebuildBundle;
      native-boot-proof-kernel = nativeBootProofArtifacts.kernel;
      native-boot-proof-bootloader = nativeBootProofArtifacts.bootloader;
    };
  };
  nativeRebuildTestRaw = mkFunctionalTest {
    diskImage = nativeRebuildTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 8192;
    cpus = 4;
    # The guest also builds ion, redoxfs and base (~260 crates, one Cargo job).
    defaultTimeout = 43200;
    # The seed fetches pinned bootloader sources and crates over SLiRP.
    qemuExtraArgs = guestSourceNetArgs;
    defaultMode = "qemu"; # Cloud Hypervisor runs have no NIC; --ch still works for --resume-disk.
    nativeBootProof = {
      seedIdentities = {
        kernel = toString nativeBootProofArtifacts.kernel;
        bootloader = toString nativeBootProofArtifacts.bootloader;
        initfs = toString nativeRebuildTestSystem.initfs;
      };
    };
  };
  nativeRebuildTest = wrapFunctionalTest {
    base = nativeRebuildTestRaw;
    label = "native-rebuild-test";
    auditBundle = nativeKernelRebuildBundle;
    auditCommand = "${auditNativeKernelRebuildBundle}/bin/audit-native-kernel-rebuild-bundle ${nativeKernelRebuildBundle}";
  };

  nativeLlvmProofSystem = mkSystem {
    modules = [ ../redox-system/profiles/native-llvm-proof.nix ];
    extraPkgs = extraPkgs // {
      native-system-bundle = nativeSystemBundle;
      native-kernel-rebuild-bundle = nativeKernelRebuildBundle;
    };
  };
  nativeLlvmProof = wrapFunctionalTest {
    base = mkFunctionalTest {
      diskImage = nativeLlvmProofSystem.diskImage;
      inherit bootloader;
      memoryMB = 8192;
      cpus = 4;
      defaultTimeout = 43200;
      qemuExtraArgs = guestSourceNetArgs;
      defaultMode = "qemu";
    };
    label = "native-llvm-proof";
  };
  nativeSourceMirror =
    includeLlvm:
    import ../pkgs/infrastructure/native-source-mirror.nix {
      inherit pkgs includeLlvm;
      bundles = [
        nativeKernelRebuildBundle
        snixSourceBundle
      ];
    };

  # Parallel build test: JOBS=1 baseline + JOBS=2 validation
  parallelBuildTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/parallel-build-test.nix ];
    inherit extraPkgs;
  };
  parallelBuildTest = mkFunctionalTest {
    diskImage = parallelBuildTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 4096;
    cpus = 4;
    defaultTimeout = 1800; # graduated workspace tests up to 100 crates — 30 min max
  };

  # Multi-user test: per-user namespaces, file ownership, sudo escalation
  multiUserTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/multi-user-test.nix ];
    inherit extraPkgs;
  };
  multiUserTest = mkFunctionalTest {
    diskImage = multiUserTestSystem.diskImage;
    inherit bootloader;
  };

  # iroh P2P networking test: irohd scheme daemon
  irohTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/iroh-test.nix ];
    inherit extraPkgs;
  };
  irohTest = mkFunctionalTest {
    diskImage = irohTestSystem.diskImage;
    inherit bootloader;
  };

  # Scheme daemon test: stored + profiled daemons serve store: and profile: schemes
  schemeDaemonTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/scheme-daemon-test.nix ];
    inherit extraPkgs;
  };
  schemeDaemonTest = mkFunctionalTest {
    diskImage = schemeDaemonTestSystem.diskImage;
    inherit bootloader;
  };

  # Scheme-native E2E test: daemons auto-start via init, live install/remove
  schemeNativeTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/scheme-native-test.nix ];
    inherit extraPkgs;
  };
  schemeNativeTest = mkFunctionalTest {
    diskImage = schemeNativeTestSystem.diskImage;
    inherit bootloader;
  };

  # Stored lazy extraction test: lazy install, first store: read extracts on demand
  storedLazyTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/stored-lazy-test.nix ];
    inherit extraPkgs;
  };
  storedLazyTest = mkFunctionalTest {
    diskImage = storedLazyTestSystem.diskImage;
    inherit bootloader;
  };

  # Offline fixtures are genuine archives and a deterministic local Git repo.
  # The guest must run upstream Nixtamal and native Snix to pin/evaluate them.
  nixtamalTestFixtures =
    pkgs.runCommand "nixtamal-test-fixtures"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.gnutar
          pkgs.gzip
          pkgs.git
        ];
      }
      ''
        mkdir -p "$out"
        cp ${../redox-system/test-scripts/nixtamal}/manifest.kdl "$out/manifest.kdl"
        cp ${../redox-system/test-scripts/nixtamal}/verify-lock.nix "$out/verify-lock.nix"
        cp ${../redox-system/test-scripts/nixtamal}/verify-roots.sh "$out/verify-roots.sh"
        for version in one two; do
          mkdir -p "archive-$version/source"
          printf '"nixtamal-archive-%s"\n' "$version" > "archive-$version/source/default.nix"
          tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner \
            --format=gnu --mode='u=rwX,go=rX' -C "archive-$version" -cf - source \
            | gzip -n > "$out/archive-$version.tar.gz"
        done

        export HOME="$TMPDIR/home"
        export GIT_CONFIG_NOSYSTEM=1
        export GIT_AUTHOR_DATE='2000-01-01T00:00:00Z'
        export GIT_COMMITTER_DATE="$GIT_AUTHOR_DATE"
        mkdir -p "$HOME"
        git init --object-format=sha1 --initial-branch=pinned git-work
        printf '"nixtamal-git-pinned"\n' > git-work/default.nix
        git -C git-work add default.nix
        git -C git-work -c user.name='Nixtamal fixture' \
          -c user.email='nixtamal-fixture@invalid' commit -m 'Pinned local input'
        git -C git-work rev-parse HEAD > "$out/git-revision"
        # HEAD advances after the pin: ignoring the requested revision must fail.
        printf '"nixtamal-git-moving-head"\n' > git-work/default.nix
        git -C git-work add default.nix
        git -C git-work -c user.name='Nixtamal fixture' \
          -c user.email='nixtamal-fixture@invalid' commit -m 'Advance unpinned HEAD'
        git init --bare --object-format=sha1 --initial-branch=pinned "$out/pinned.git"
        git -C git-work push "$out/pinned.git" pinned
      '';
  nixtamalTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/nixtamal-test.nix ];
    extraPkgs = extraPkgs // {
      nixtamal = self'.packages.nixtamal;
      nixtamal-test-fixtures = nixtamalTestFixtures;
    };
  };
  nixtamalTest = mkFunctionalTest {
    diskImage = nixtamalTestSystem.diskImage;
    inherit bootloader;
    memoryMB = 2048;
    defaultTimeout = 300;
  };

  # Rebuild & generations test: snix system rebuild, generations, rollback
  rebuildGenerationsTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/rebuild-generations-test.nix ];
    inherit extraPkgs;
  };
  rebuildGenerationsTest = mkFunctionalTest {
    diskImage = rebuildGenerationsTestSystem.diskImage;
    inherit bootloader;
    defaultTimeout = 300; # rebuild + rollback may take a while
  };

  bootGenerationSelectTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/boot-generation-select-test.nix ];
    inherit extraPkgs;
  };
  bootGenerationSelectTest = mkFunctionalTest {
    diskImage = bootGenerationSelectTestSystem.diskImage;
    inherit bootloader;
    defaultTimeout = 120;
  };

  # E2E rebuild test: full activate pipeline (etc files, activation scripts, no-op, rollback)
  e2eRebuildTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/e2e-rebuild-test.nix ];
    inherit extraPkgs;
  };
  e2eRebuildTest = mkFunctionalTest {
    diskImage = e2eRebuildTestSystem.diskImage;
    inherit bootloader;
    defaultTimeout = 300;
  };

  # Focused rebuild artifact test: generation dir + metadata + /nix/system/current
  rebuildArtifactsTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/rebuild-artifacts-test.nix ];
    inherit extraPkgs;
  };
  rebuildArtifactsTest = mkFunctionalTest {
    diskImage = rebuildArtifactsTestSystem.diskImage;
    inherit bootloader;
    defaultTimeout = 180;
  };

  # Activate toplevel test: /etc/static, /run/current-system, GC roots
  activateToplevelTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/activate-toplevel-test.nix ];
    inherit extraPkgs;
  };
  activateToplevelTest = mkFunctionalTest {
    diskImage = activateToplevelTestSystem.diskImage;
    inherit bootloader;
    defaultTimeout = 300;
  };

  mkBridgeTest = modularPkgs.infrastructure.mkBridgeTest;
  bridgeTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/bridge-test.nix ];
    inherit extraPkgs;
  };
  bridgeTest = mkBridgeTest {
    diskImage = bridgeTestSystem.diskImage;
    inherit pushToRedox;
  };

  # Bridge rebuild test: end-to-end with REAL build-bridge daemon
  mkBridgeRebuildTest = modularPkgs.infrastructure.mkBridgeRebuildTest;
  bridgeRebuildTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/bridge-rebuild-test.nix ];
    inherit extraPkgs;
  };
  bridgeRebuildTest = mkBridgeRebuildTest {
    diskImage = bridgeRebuildTestSystem.diskImage;
    inherit buildBridge;
  };

  # HTTPS upstream cache test: tests snix fetch from cache.nixos.org over TLS
  mkHttpsCacheTest = modularPkgs.infrastructure.mkHttpsCacheTest;
  httpsCacheTestSystem = mkSystem {
    modules = [ ../redox-system/profiles/https-cache-test.nix ];
    inherit extraPkgs;
  };
  httpsCacheTest = mkHttpsCacheTest {
    diskImage = httpsCacheTestSystem.diskImage;
    inherit bootloader;
  };

  # Standalone HTTP cache server
  serveCache = modularPkgs.infrastructure.serveCache;

  # redox-rebuild CLI tool
  redoxRebuild = import ../pkgs/infrastructure/redox-rebuild.nix {
    inherit pkgs lib;
  };

  # Build bridge: host-side tools for live package push
  pushToRedox = import ../pkgs/infrastructure/push-to-redox.nix {
    inherit pkgs lib self;
  };
  buildBridge = import ../pkgs/infrastructure/build-bridge.nix {
    inherit pkgs lib;
  };

in
{
  packages = {
    # Disk images
    redox-substrate-vm-proof = substrateVmProofExport;
    redox-substrate-vm-proof-disk = substrateVmProofSystem.diskImage;
    redox-substrate-vm-proof-initfs = substrateVmProofSystem.initfs;
    redox-substrate-vm-proof-root-tree = substrateVmProofSystem.rootTree;
    run-redox-substrate-vm-proof-qemu = substrateVmProofQemuRunners.headless;

    redox-default = systems.default.diskImage;
    redox-minimal = systems.minimal.diskImage;
    redox-graphical = systems.graphical.diskImage;
    redox-cloud = systems.cloud-hypervisor.diskImage;
    redox-self-hosting = systems.self-hosting.diskImage;

    # System identity (toplevel)
    redox-default-toplevel = systems.default.toplevel;
    redox-minimal-toplevel = systems.minimal.toplevel;
    redox-graphical-toplevel = systems.graphical.toplevel;
    redox-cloud-toplevel = systems.cloud-hypervisor.toplevel;
    redox-self-hosting-toplevel = systems.self-hosting.toplevel;
    toplevel = systems.default.toplevel;

    # Default profile runners
    run-redox-default = defaultRunners.headless;
    run-redox-default-qemu = defaultQemuRunners.headless;

    # Minimal profile
    run-redox-minimal = minimalRunners.headless;

    # Cloud Hypervisor profile
    run-redox-cloud = cloudRunners.headless;
    run-redox-cloud-net = cloudRunners.withNetwork;

    # Self-hosting profile
    run-redox-self-hosting = selfHostingRunners.headless;
    run-redox-self-hosting-qemu = selfHostingQemuRunners.headless;

    # Shared filesystem (virtio-fs)
    run-redox-shared = sharedFsRunners.withSharedFs;

    # Graphical profile
    run-redox-graphical-desktop = graphicalQemuRunners.graphical;
    run-redox-graphical-headless = graphicalCHRunners.headless;

    # Default: graphical disk image (what `nix build` produces)
    default = systems.graphical.diskImage;

    # Bare metal images
    diskImage-gmktec = systems.bare-metal-gmktec.diskImage;

    # === Backward-compatible aliases ===
    diskImage = systems.default.diskImage;
    diskImageCloudHypervisor = systems.cloud-hypervisor.diskImage;
    diskImageGraphical = systems.graphical.diskImage;

    initfs = systems.default.initfs;
    initfsGraphical = systems.graphical.initfs;

    runQemu = defaultQemuRunners.headless;
    runQemuGraphical = graphicalQemuRunners.graphical;
    runQemuGraphicalHeadless = graphicalQemuRunners.headless;
    inherit bootTest;

    runCloudHypervisor = defaultRunners.headless;
    runCloudHypervisorNet = cloudRunners.withNetwork;
    runCloudHypervisorDev = defaultRunners.withDev;
    runCloudHypervisorShared = sharedFsRunners.withSharedFs;
    setupCloudHypervisorNetwork = defaultRunners.setupNetwork;

    pauseRedox = defaultRunners.pauseVm;
    resumeRedox = defaultRunners.resumeVm;
    snapshotRedox = defaultRunners.snapshotVm;
    infoRedox = defaultRunners.infoVm;
    resizeMemoryRedox = defaultRunners.resizeMemory;

    redox-functional-test = functionalTestSystem.diskImage;
    inherit functionalTest;

    redox-functional-smoke-test = functionalSmokeTestSystem.diskImage;
    inherit functionalSmokeTest;

    redox-network-test = networkTestSystem.diskImage;
    inherit networkTest;

    redox-ssh-test = sshTestSystem.diskImage;
    ssh-test = sshTest;

    redox-network-install-test = networkInstallTestSystem.diskImage;
    inherit networkInstallTest testBinaryCache;

    redox-channel-update-test = channelUpdateTestSystem.diskImage;
    inherit channelUpdateTest channelUpdateCache;

    redox-bridge-test = bridgeTestSystem.diskImage;
    inherit bridgeTest;

    redox-bridge-rebuild-test = bridgeRebuildTestSystem.diskImage;
    inherit bridgeRebuildTest;

    redox-self-hosting-test = selfHostingTestSystem.diskImage;
    self-hosting-test = selfHostingTest;
    redox-build-tools-test = buildToolsTestSystem.diskImage;
    build-tools-test = buildToolsTest;

    native-kernel-rebuild-bundle = nativeKernelRebuildBundle;
    redox-kernel-rebuild-test = kernelRebuildTestSystem.diskImage;
    kernel-rebuild-test = kernelRebuildTest;
    native-system-source-bundle = nativeSystemBundle;
    redox-native-rebuild-test = nativeRebuildTestSystem.diskImage;
    redox-native-seed = nativeSeedSystem.diskImage;
    native-rebuild-test = nativeRebuildTest;
    redox-native-llvm-proof = nativeLlvmProofSystem.diskImage;
    native-llvm-proof = nativeLlvmProof;
    native-source-mirror = nativeSourceMirror false;
    native-llvm-source-mirror = nativeSourceMirror true;

    redox-snix-compile-test = snixCompileTestSystem.diskImage;
    snix-compile-test = snixCompileTest;

    snix-sandbox-test = snixSandboxTest;
    redox-snix-install-test = snixInstallTestSystem.diskImage;
    snix-install-test = snixInstallTest;
    snix-source-bundle = snixSourceBundle;
    redox-snix-second-build-test = snixSecondBuildTestSystem.diskImage;
    snix-second-build-test = snixSecondBuildTest;

    redox-parallel-build-test = parallelBuildTestSystem.diskImage;
    parallel-build-test = parallelBuildTest;

    redox-multi-user-test = multiUserTestSystem.diskImage;
    multi-user-test = multiUserTest;

    redox-scheme-daemon-test = schemeDaemonTestSystem.diskImage;
    scheme-daemon-test = schemeDaemonTest;
    redox-iroh-test = irohTestSystem.diskImage;
    iroh-test = irohTest;

    redox-scheme-native-test = schemeNativeTestSystem.diskImage;
    scheme-native-test = schemeNativeTest;
    redox-stored-lazy-test = storedLazyTestSystem.diskImage;
    stored-lazy-test = storedLazyTest;

    redox-nixtamal-test = nixtamalTestSystem.diskImage;
    nixtamal-test = nixtamalTest;

    redox-rebuild-generations-test = rebuildGenerationsTestSystem.diskImage;
    rebuild-generations-test = rebuildGenerationsTest;

    redox-boot-generation-select-test = bootGenerationSelectTestSystem.diskImage;
    boot-generation-select-test = bootGenerationSelectTest;

    redox-e2e-rebuild-test = e2eRebuildTestSystem.diskImage;
    e2e-rebuild-test = e2eRebuildTest;

    redox-rebuild-artifacts-test = rebuildArtifactsTestSystem.diskImage;
    rebuild-artifacts-test = rebuildArtifactsTest;

    redox-activate-toplevel-test = activateToplevelTestSystem.diskImage;
    activate-toplevel-test = activateToplevelTest;

    redox-https-cache-test = httpsCacheTestSystem.diskImage;
    inherit httpsCacheTest;

    serve-cache = serveCache;

    redox-rebuild = redoxRebuild;
    push-to-redox = pushToRedox;
    build-bridge = buildBridge;
  };

  # Expose the system builder for advanced use
  legacyPackages = {
    inherit (redoxSystemFactory) redoxSystem;
    inherit redoxSubstrate;
    redoxConfigurations = systems;

    # Build a Redox system from a list of profile modules.
    # Returns { diskImage, initfs, rootTree, vmConfig, ... }
    mkRedoxSystem =
      { modules }:
      mkSystem {
        inherit modules extraPkgs;
      };

    # Create QEMU runner scripts from a system's disk image.
    # Returns { graphical, headless }
    mkQemuRunners =
      {
        diskImage,
        vmConfig ? { },
      }:
      mkQemuRunners {
        inherit diskImage vmConfig;
        inherit bootloader;
      };

    # Create Cloud Hypervisor runner scripts from a system's disk image.
    # Returns { headless, withNetwork, withDev }
    mkCloudHypervisorRunners =
      {
        diskImage,
        vmConfig ? { },
      }:
      mkCHRunners {
        inherit diskImage vmConfig;
      };

    # The bootloader derivation (needed for custom QEMU setups)
    inherit bootloader;
  };
}
