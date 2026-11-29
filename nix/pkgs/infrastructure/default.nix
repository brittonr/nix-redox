# Infrastructure packages for RedoxOS
#
# This module provides:
# - initfs-tools: Host tools for creating initfs archives
# - bootstrap: Minimal loader prepended to initfs
# - mkQemuRunners: QEMU runner script factory
# - mkCloudHypervisorRunners: Cloud Hypervisor runner script factory
#
# Disk images and initfs are built by the module system (nix/redox-system/).

{
  pkgs,
  lib,
  rustToolchain,
  sysrootVendor,
  redoxTarget ? "x86_64-unknown-redox",
  vendor,
  base-src,
  relibc-src,
  # Host redoxfs tool (for creating RedoxFS images)
  redoxfs ? null,
  # System packages required for boot
  systemPkgs ? { },
  # Userspace packages to include in rootfs
  userspacePkgs ? { },
}:

let
  # Import initfs-tools (host tool)
  initfsTools = import ./initfs-tools.nix {
    inherit
      pkgs
      lib
      rustToolchain
      base-src
      vendor
      ;
  };

  # Import bootstrap (cross-compiled)
  bootstrap = import ./bootstrap.nix {
    inherit
      pkgs
      lib
      rustToolchain
      sysrootVendor
      redoxTarget
      base-src
      relibc-src
      vendor
      ;
  };

in
{
  inherit initfsTools bootstrap;

  # Host-evaluated bootstrap data is explicit; build.nix itself runs on Redox.
  mkNativeSystemSourceBundle = args: import ./native-system-source-bundle.nix (
    { inherit pkgs lib initfsTools; } // args
  );

  # QEMU runners factory - requires diskImage and bootloader
  # Optional vmConfig from /virtualisation module for resource defaults
  mkQemuRunners =
    {
      diskImage,
      bootloader,
      vmConfig ? { },
    }:
    import ./qemu-runners.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        vmConfig
        ;
    };

  # Cloud Hypervisor runners factory - requires diskImage only
  # (bootloader is loaded from ESP partition on disk)
  # Optional diskImageNet for network-optimized image with static IP config
  # Optional vmConfig from /virtualisation module for resource defaults
  mkCloudHypervisorRunners =
    {
      diskImage,
      diskImageNet ? null,
      vmConfig ? { },
    }:
    import ./cloud-hypervisor-runners.nix {
      inherit
        pkgs
        lib
        diskImage
        diskImageNet
        vmConfig
        ;
    };

  # Boot test factory - requires diskImage and bootloader
  # Produces a script that boots the image and verifies milestones
  # Optional vmConfig from /virtualisation module for VM resource defaults
  mkBootTest =
    {
      diskImage,
      bootloader,
      vmConfig ? { },
    }:
    import ./boot-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        vmConfig
        ;
    };

  # Functional test factory - requires diskImage with test startup script
  # Produces a script that boots the image, watches for FUNC_TEST results
  # Optional vmConfig from /virtualisation module for VM resource defaults
  mkFunctionalTest =
    {
      diskImage,
      bootloader,
      memoryMB ? 1024,
      cpus ? 2,
      defaultTimeout ? 300,
      vmConfig ? { },
      defaultMode ? null,
      enableQemu ? true,
      enableCH ? true,
      nativeBootProof ? null,
      qemuExtraArgs ? "",
    }:
    import ./functional-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        memoryMB
        cpus
        defaultTimeout
        vmConfig
        defaultMode
        enableQemu
        enableCH
        nativeBootProof
        qemuExtraArgs
        ;
    };

  # Network test factory - requires diskImage with network test startup script
  # Uses QEMU SLiRP by default (no root/TAP needed)
  # Optional vmConfig from /virtualisation module for VM resource defaults
  mkNetworkTest =
    {
      diskImage,
      bootloader,
      vmConfig ? { },
    }:
    import ./network-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        vmConfig
        ;
    };

  # SSH test factory - boots a VM, forwards host port 2222 to guest 22,
  # and verifies a host-side OpenSSH client can connect.
  mkSshTest =
    {
      diskImage,
      bootloader,
      vmConfig ? { },
    }:
    import ./ssh-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        vmConfig
        ;
    };

  # Network install test factory - requires diskImage with network install test script
  # + a pre-built test binary cache. Starts HTTP server + boots QEMU with SLiRP.
  mkNetworkInstallTest =
    {
      diskImage,
      bootloader,
      testCache,
    }:
    import ./network-install-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        testCache
        ;
    };

  # Channel update test factory - requires diskImage with channel update test script
  # + a pre-built channel cache. Starts HTTP server + boots QEMU with SLiRP.
  mkChannelUpdateTest =
    {
      diskImage,
      bootloader,
      channelCache,
    }:
    import ./channel-update-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        channelCache
        ;
    };

  # Bridge test factory - requires diskImage with virtio-fsd + test script
  # Orchestrates host-side package push + guest-side snix install via virtio-fs
  mkBridgeTest =
    {
      diskImage,
      pushToRedox,
    }:
    import ./bridge-test.nix {
      inherit
        pkgs
        lib
        diskImage
        pushToRedox
        ;
    };

  # Standalone HTTP cache server for interactive use
  serveCache = import ./serve-cache.nix { inherit pkgs lib; };

  # HTTPS upstream cache test factory - tests snix fetch from cache.nixos.org over TLS
  mkHttpsCacheTest =
    { diskImage, bootloader }:
    import ./https-cache-test.nix {
      inherit
        pkgs
        lib
        diskImage
        bootloader
        ;
    };

  # Bridge rebuild test factory - end-to-end test with REAL build-bridge daemon
  # Guest sends config, host builds via nix, exports to shared cache, guest activates
  mkBridgeRebuildTest =
    {
      diskImage,
      buildBridge,
    }:
    import ./bridge-rebuild-test.nix {
      inherit
        pkgs
        lib
        diskImage
        buildBridge
        ;
    };
}
