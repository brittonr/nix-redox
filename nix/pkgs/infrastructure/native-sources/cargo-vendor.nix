# Vendor crates.io dependencies inside the guest from Cargo.lock checksums.
# Each crate is a fixed-output download verified against its lock checksum;
# the vendor directory is assembled offline from those outputs.
#
# `stagedLocks` are lock files evaluated from the bundle rather than a fetched
# tree; each names the fetched copy it must equal byte for byte.
{ system, bash, snix }:
{ name, lockFiles, stagedLocks ? [ ] }:
let
  registry = "registry+https://github.com/rust-lang/crates.io-index";
  lockPackages = lock: (builtins.fromTOML (builtins.readFile lock)).package or [ ];
  registryPackages = builtins.filter (p: (p.source or null) == registry)
    (builtins.concatLists (map lockPackages (lockFiles ++ map (l: l.staged) stagedLocks)));
  id = p: "${p.name}-${p.version}";
  # The same crate version may appear in several lock files.
  crates = builtins.attrValues (builtins.listToAttrs
    (map (p: { name = id p; value = p; }) registryPackages));
  download = p: derivation {
    name = "${id p}.crate";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = "https://static.crates.io/crates/${p.name}/${id p}.crate";
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = p.checksum;
  };
in
derivation {
  inherit name system;
  builder = "${bash}/bin/bash";
  args = [ "--noprofile" "--norc" "-c" (''
    set -eu
  '' + builtins.concatStringsSep "" (map (l: ''
    [[ "$(<${l.staged})" == "$(<${l.fetched})" ]] || { echo "staged ${l.staged} differs from ${l.fetched}" >&2; exit 1; }
  '') stagedLocks) + builtins.concatStringsSep "" (map (p: ''
    ${snix}/bin/snix vendor unpack-crate --checksum ${p.checksum} ${download p} "$out/${id p}"
  '') crates)) ];
}
