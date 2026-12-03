# Guest-native assembly of prepared partition images into a *new* EFI/GPT disk.
#
# Import on Redox with:
#   mkInstallMedia = import ./make-native-install-media.nix {
#     tools = import /usr/src/nix-redox/stage0-tools.nix;
#   };
#   media = mkInstallMedia { inherit espImage redoxfsImage; };
#
# espImage and redoxfsImage are raw, regular, sector-aligned partition images,
# not an existing disk. The caller must prepare the ESP with the selected
# BOOTX64.EFI, kernel and initfs, and the RedoxFS partition with the complete
# selected root closure, generation manifest and /usr/lib/boot copies. This
# recipe never reads the booted disk or constructs either filesystem. It uses
# seed rustc and uutils (no guest parted, mkfs.vfat or redoxfs-ar is seeded).
# The single-file output is a raw disk suitable for a *separate* EFI VM.
{ tools }:

{
  espImage,
  redoxfsImage,
  name ? "redox-native-install-media",
}:

derivation {
  inherit name;
  system = "x86_64-unknown-redox";
  builder = "${tools.bash}/bin/bash";
  esp = espImage;
  root = redoxfsImage;
  source = ./native-install-media.rs;
  args = [
    "--noprofile"
    "--norc"
    "-c"
    ''
      set -eu
      export PATH=${tools.rustc}/bin:${tools.sysroot}/bin:${tools.llvm}/bin:${tools.uutils}/bin:${tools.bash}/bin:/bin:/usr/bin
      export LD_LIBRARY_PATH=${tools.rustc}/lib:${tools.llvm}/lib:/usr/lib/rustc:/lib
      rustc --edition=2021 --target x86_64-unknown-redox -C opt-level=2 \
        -C linker=${tools.sysroot}/bin/cc "$source" -o "$TMPDIR/assemble-install-media"
      "$TMPDIR/assemble-install-media" "$esp" "$root" "$out"
    ''
  ];
}
