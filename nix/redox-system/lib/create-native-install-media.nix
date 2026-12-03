# Import this guest entry point from a `snix build --expr` expression and
# pass a complete bootable root tree with its closure, generation manifest,
# and /usr/lib/boot copies for the selected kernel and initfs.
{
  rootTree,
  rootSizeMiB,
  bootloader,
  kernel,
  initfs,
  espSizeMiB ? 200,
}:
let
  tools = import ./stage0-tools.nix;
  userspace = import ./userspace.nix;
  sources = import /usr/src/native-kernel-rebuild/sources/guest.nix;
  makeEsp = import ./install-esp.nix { inherit tools; vendor = sources.espWriterVendor; };
  makeRoot = import ./install-root.nix { inherit tools; inherit (userspace) redoxfsArchive cpython; };
  assemble = import ./install-media.nix { inherit tools; };
in
assemble {
  espImage = makeEsp { inherit bootloader kernel initfs; sizeMiB = espSizeMiB; };
  redoxfsImage = makeRoot { inherit rootTree; sizeMiB = rootSizeMiB; };
}
