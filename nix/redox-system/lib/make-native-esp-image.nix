# Format and populate a fresh EFI partition in a Redox guest.
{ tools, vendor }:
{
  bootloader,
  kernel,
  initfs,
  sizeMiB ? 200,
}:
assert builtins.isInt sizeMiB && sizeMiB >= 64;
derivation {
  name = "redox-native-efi-partition";
  system = "x86_64-unknown-redox";
  builder = "${tools.bash}/bin/bash";
  source = ./esp-writer;
  inherit bootloader kernel initfs;
  inherit (vendor) cargoConfig;
  args = [
    "--noprofile"
    "--norc"
    "-c"
    ''
      set -eu
      export PATH=${tools.sysroot}/bin:${tools.rustc}/bin:${tools.llvm}/bin:${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      export HOME="$TMPDIR/home" CARGO_HOME="$TMPDIR/cargo-home" CARGO_TARGET_DIR="$TMPDIR/target"
      export CARGO_INCREMENTAL=0 CARGO_BUILD_JOBS=1 RAYON_NUM_THREADS=4
      mkdir -p "$HOME" "$CARGO_HOME"
      printf '%s\n' "$cargoConfig" > "$CARGO_HOME/config.toml"
      cargo build --offline --frozen --release --target x86_64-unknown-redox --manifest-path "$source/Cargo.toml"
      "$CARGO_TARGET_DIR/x86_64-unknown-redox/release/redox-esp-writer" "$out" ${toString sizeMiB} \
        "$bootloader/boot/EFI/BOOT/BOOTX64.EFI" "$kernel/boot/kernel" "$initfs/boot/initfs"
    ''
  ];
}
