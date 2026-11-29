# Nix derivation for rebuilding the Redox bootloader on a running Redox guest.
# Usage on guest: snix build --file /usr/src/native-kernel-rebuild/bootloader/build.nix

let
  tools = import ../stage0-tools.nix;
  sources = import ../sources {
    system = "x86_64-unknown-redox";
    inherit tools;
    pins = builtins.fromJSON (builtins.readFile ../sources/pins.json);
  };
in
derivation {
  name = "redox-bootloader-native-rebuild";
  system = "x86_64-unknown-redox";
  builder = "${tools.bash}/bin/bash";
  NIX_BASH = "${tools.bash}/bin/bash";
  NIX_RUSTC = "${tools.rustc}/bin/rustc";
  NIX_AR = "${tools.llvm}/bin/llvm-ar";
  NIX_CC = "${tools.sysroot}/bin/cc";
  NIX_LLD_WRAPPER = "${tools.lldWrapper}/bin/lld-wrapper";
  NIX_OBJCOPY = "${tools.llvm}/bin/llvm-objcopy";
  NIX_SYSROOT = "${tools.sysroot}";
  NIX_TOOL_PATH = "${tools.rustc}/bin:${tools.llvm}/bin:${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin";
  NIX_LD_LIBRARY_PATH = "${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib";
  args = [ "--noprofile" "--norc" "${./build-redox-bootloader.sh}" ];
  source = sources.bootloader;
  vendor = sources.bootloaderVendor;
  rustSource = sources.rustSource;
  bootstrapInputs = builtins.readFile ../bundle-manifest.json;
}
