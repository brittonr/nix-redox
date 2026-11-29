# Vendor Cargo.lock dependencies inside the guest into one directory source.
#
# crates.io: each crate is a fixed-output download verified against its lock
# checksum; the vendor directory is assembled offline from those outputs.
# Git: the locked commit is fetched while evaluating, the crate is located by
# name in the checkout and copied with a checksum file that pins no package
# hash, as `cargo vendor` writes for git crates.
#
# `stagedLocks` are lock files evaluated from the bundle rather than a fetched
# tree; each names the fetched copy it must equal byte for byte. Recipes whose
# patch turns git dependencies into path dependencies set `vendorGit = false`,
# or name those repositories in `pathSources` to vendor the other git sources.
# `patches` maps a vendored git crate (NAME-VERSION) to a patch applied to it.
#
# The result carries `cargoConfig`: the Cargo source replacement for crates.io
# and every vendored git source.
# `upstream` maps an https:// URL to where it is fetched (an optional mirror).
{ system, bash, uutils, git, snix, upstream ? (url: url) }:
{ name, lockFiles, stagedLocks ? [ ], vendorGit ? true, pathSources ? [ ], patches ? { } }:
let
  registry = "registry+https://github.com/rust-lang/crates.io-index";
  lockPackages = lock: (builtins.fromTOML (builtins.readFile lock)).package or [ ];
  packages = builtins.concatLists (map lockPackages (lockFiles ++ map (l: l.staged) stagedLocks));
  id = p: "${p.name}-${p.version}";
  # The same crate version may appear in several lock files.
  unique = key: ps: builtins.attrValues (builtins.listToAttrs
    (map (p: { name = key p; value = p; }) ps));

  # git+URL[?rev=|?tag=|?branch=VALUE]#COMMIT; lock v4 percent-encodes VALUE.
  parseGit = source: builtins.match "git\\+([^?#]+)(\\?(rev|tag|branch)=([^#]*))?#([0-9a-f]+)" source;
  decode = builtins.replaceStrings
    [ "%2F" "%23" "%3F" "%26" "%3D" "%2B" "%20" "%25" ]
    [ "/" "#" "?" "&" "=" "+" " " "%" ];
  sourced = builtins.filter (p: p ? source) packages;
  crates = unique id (builtins.filter (p: p.source == registry) sourced);
  gitPackages = builtins.filter (p: vendorGit && parseGit p.source != null
    && !builtins.elem (builtins.head (parseGit p.source)) pathSources) sourced;
  gitCrates = unique id gitPackages;
  gitSources = map (p: p.source) (unique (p: p.source) gitPackages);
  unsupported = builtins.filter (p: p.source != registry && parseGit p.source == null) sourced;
  collisions = builtins.filter (g: builtins.any (c: id c == id g) crates) gitCrates;
  unknownPatches = builtins.filter (n: !builtins.any (p: id p == n) gitCrates) (builtins.attrNames patches);

  gitSource = source:
    let m = parseGit source; in {
      url = builtins.elemAt m 0;
      kind = builtins.elemAt m 2;
      value = decode (builtins.elemAt m 3);
      tree = builtins.fetchGit { url = upstream (builtins.elemAt m 0); rev = builtins.elemAt m 4; };
    };

  # Like `cargo vendor`: the crate is the checkout root, a workspace member or,
  # failing those, another package in the checkout.
  manifestAt = dir: builtins.fromTOML (builtins.readFile "${dir}/Cargo.toml");
  gitCrateDir = p:
    let
      tree = (gitSource p.source).tree;
      members = (manifestAt tree).workspace.members or [ ];
      expand = member:
        let parent = builtins.substring 0 (builtins.stringLength member - 2) member; in
        if builtins.match ".*/\\*" member == null then [ member ]
        else map (entry: "${parent}/${entry}") (builtins.attrNames (builtins.readDir "${tree}/${parent}"));
      candidates = [ tree ] ++ map (member: "${tree}/${member}") (builtins.concatMap expand members);
      # Cargo finds a git dependency anywhere in the checkout (the kernel's
      # implicit workspace lists no members for syscall/), skipping hidden and
      # target directories.
      nested = dir:
        let entries = builtins.readDir dir; in
        builtins.concatMap (entry:
          (if builtins.pathExists "${dir}/${entry}/Cargo.toml" then [ "${dir}/${entry}" ] else [ ])
          ++ nested "${dir}/${entry}")
          (builtins.filter
            (entry: entries.${entry} == "directory" && builtins.substring 0 1 entry != "." && entry != "target")
            (builtins.attrNames entries));
      matching = builtins.filter
        (dir: builtins.pathExists "${dir}/Cargo.toml" && ((manifestAt dir).package.name or null) == p.name);
      inWorkspace = matching candidates;
      named = if inWorkspace != [ ] then inWorkspace else matching (nested tree);
      dir = builtins.head named;
    in
    if named == [ ] then throw "cargo-vendor: no crate ${p.name} in ${p.source}"
    # `cargo vendor` resolves inherited keys from the workspace root; a copied
    # member manifest would lose them.
    else if dir != tree && builtins.length (builtins.split "workspace[ \t]*=[ \t]*true" (builtins.readFile "${dir}/Cargo.toml")) > 1
    then throw "cargo-vendor: ${id p} from ${p.source} inherits workspace keys"
    else dir;

  download = p: derivation {
    name = "${id p}.crate";
    system = "builtin";
    builder = "builtin:fetchurl";
    url = upstream "https://static.crates.io/crates/${p.name}/${id p}.crate";
    outputHashMode = "flat";
    outputHashAlgo = "sha256";
    outputHash = p.checksum;
  };

  vendor = derivation {
    inherit name system;
    builder = "${bash}/bin/bash";
    # One argument per value: a script line per crate would exceed Linux's
    # 128 KiB limit on a single argument for large locks.
    args = [ "--noprofile" "--norc" "-c" (''
      set -eu
    '' + builtins.concatStringsSep "" (map (l: ''
      [[ "$(<${l.staged})" == "$(<${l.fetched})" ]] || { echo "staged ${l.staged} differs from ${l.fetched}" >&2; exit 1; }
    '') stagedLocks) + ''
      while (( $# > 0 )); do
        ${snix}/bin/snix vendor unpack-crate --checksum "$1" "$2" "$out/$3"
        shift 3
      done
    '' + builtins.concatStringsSep "" (map (p: ''
      ${uutils}/bin/mkdir -p "$out"
      ${uutils}/bin/cp -r ${gitCrateDir p} "$out/${id p}"
      ${uutils}/bin/chmod -R u+w "$out/${id p}"
      printf '%s' '{"files":{},"package":null}' > "$out/${id p}/.cargo-checksum.json"
    '' + (if patches ? ${id p} then ''
      (cd "$out/${id p}" && ${git}/bin/git apply -p1 ${patches.${id p}})
    '' else "")) gitCrates)) name ]
    ++ builtins.concatMap (p: [ p.checksum "${download p}" (id p) ]) crates;
  };

  gitReplacement = source:
    let g = gitSource source; in ''

      [source."${source}"]
      git = "${g.url}"
    '' + (if g.kind == null then "" else ''
      ${g.kind} = "${g.value}"
    '') + ''
      replace-with = "vendored-sources"
    '';
in
if unsupported != [ ] then throw "cargo-vendor: unsupported source ${(builtins.head unsupported).source}"
else if collisions != [ ] then throw "cargo-vendor: ${id (builtins.head collisions)} is both a crates.io and a git crate"
else if unknownPatches != [ ] then throw "cargo-vendor: no vendored git crate ${builtins.head unknownPatches} to patch"
else vendor // {
  cargoConfig = ''
    [source.crates-io]
    replace-with = "vendored-sources"

    [source.vendored-sources]
    directory = "${vendor}"
  '' + builtins.concatStringsSep "" (map gitReplacement gitSources);
  # Upstream locations a mirror must provide (mirror.nix).
  mirrorSources = {
    git = map (source: { url = (gitSource source).url; rev = builtins.elemAt (parseGit source) 4; }) gitSources;
    files = map (p: {
      url = "https://static.crates.io/crates/${p.name}/${id p}.crate";
      sha256 = p.checksum;
    }) crates;
  };
}
