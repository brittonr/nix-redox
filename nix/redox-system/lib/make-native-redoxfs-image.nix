# Archive a complete, prepared Redox root tree from inside a Redox guest.
# The caller owns tree assembly, including its closure, generation manifest,
# /usr/lib/boot files, ownership, and modes. Output is a partition, not a disk.
{ tools, redoxfsArchive, cpython }:
{
  rootTree,
  sizeMiB,
}:
assert builtins.isInt sizeMiB && sizeMiB > 0;
derivation {
  name = "redox-native-root-partition";
  system = "x86_64-unknown-redox";
  builder = "${tools.bash}/bin/bash";
  inherit rootTree;
  args = [
    "--noprofile"
    "--norc"
    "-c"
    ''
      set -eu
      export LD_LIBRARY_PATH=${tools.rustc}/lib:/usr/lib/rustc:/lib
      ${cpython}/bin/python3 -c 'import sys; f = open(sys.argv[1], "xb"); f.truncate(int(sys.argv[2]) << 20); f.close()' "$out" ${toString sizeMiB}
      ${redoxfsArchive}/bin/redoxfs-ar "$out" "$rootTree"
    ''
  ];
}
