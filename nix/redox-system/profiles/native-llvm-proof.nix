{ pkgs, lib }:
let
  base = import ./self-hosting.nix { inherit pkgs lib; };
in
base
// {
  "/boot" = base."/boot" // {
    # Seed, fetched LLVM tree, patched sources and the static toolchain build.
    diskSizeMB = 24576;
  };
  "/networking" = (base."/networking" or { }) // {
    enable = true;
    mode = "dhcp";
  };
  "/environment" = base."/environment" // {
    etc = (base."/environment".etc or { }) // {
      "var/lib/native-llvm-proof/build.sh" = {
        text = builtins.readFile ../../pkgs/infrastructure/run-native-llvm-proof.sh;
        mode = "0755";
      };
    };
  };
  "/services" = (base."/services" or { }) // {
    services = (base."/services".services or { }) // {
      native-llvm-proof = {
        description = "Build and exercise native LLVM, Clang, and LLD";
        command = "${pkgs.redox-bash}/bin/bash";
        args = "/var/lib/native-llvm-proof/build.sh";
        type = "oneshot";
        wantedBy = "rootfs";
        enable = true;
        after = [ ];
        environment = { };
        priority = 90;
      };
    };
  };
  "/filesystem" = (base."/filesystem" or { }) // {
    extraPaths = (base."/filesystem".extraPaths or [ ]) ++ [
      { source = pkgs.native-system-bundle; target = "usr/src/nix-redox"; }
      { source = pkgs.native-kernel-rebuild-bundle; target = "usr/src/native-kernel-rebuild"; }
    ];
  };
}
