# native-source-mirror DIR — fill DIR with every pristine upstream source the
# guest recipes fetch (pinned git repositories, crates, rust-src), laid out as
# HOST/PATH. Runners serve it with `--source-mirror DIR` for offline proofs.
# Each run fetches only what is missing and verifies every file and revision.
{ pkgs, bundles, includeLlvm ? false }:
let
  llvmPin = import ./native-sources/llvm-native-pin.nix;
  llvmSource = pkgs.fetchgit {
    inherit (llvmPin) url rev sparseCheckout;
    hash = llvmPin.sparseNarHash;
    fetchSubmodules = false;
  };
  name = if includeLlvm then "native-llvm-source-mirror" else "native-source-mirror";
in
pkgs.writeShellApplication {
  inherit name;
  runtimeInputs = [ pkgs.git pkgs.curl pkgs.jq pkgs.coreutils ]
    ++ pkgs.lib.optionals includeLlvm [ pkgs.gnutar pkgs.gzip ];
  text = ''
    [ $# -eq 1 ] || { echo "usage: ${name} DIR" >&2; exit 2; }
    out=$(realpath -m -- "$1")
    mkdir -p "$out"
    manifest=$(mktemp)
    trap 'rm -f "$manifest"' EXIT
    # Host Nix evaluates the recipes against each staged sources/ directory.
    for bundle in ${pkgs.lib.escapeShellArgs (map toString bundles)}; do
      nix eval --impure --json --expr \
        "import ${./native-sources/mirror.nix} { sources = $bundle/sources; }"
    done | jq -s '{git: (map(.git) | add | unique), files: (map(.files) | add | unique_by(.url))}' >"$manifest"

    local_path() { printf '%s/%s' "$out" "''${1#https://}"; }

    jq -r '.git[] | "\(.url) \(.rev)"' "$manifest" | while read -r url rev; do
      repo=$(local_path "$url")
      if [ ! -d "$repo" ]; then
        echo "mirror: cloning $url"
        git clone --quiet --mirror "$url" "$repo"
      fi
      if ! git -C "$repo" cat-file -e "$rev^{commit}" 2>/dev/null; then
        git -C "$repo" fetch --quiet origin "$rev"
        git -C "$repo" update-ref "refs/mirror/$rev" "$rev"
      fi
      git -C "$repo" cat-file -e "$rev^{commit}"
      # Dumb HTTP: the guest's git reads info/refs from a plain file server.
      git -C "$repo" update-server-info
    done

    # "-" marks a missing hash: read collapses adjacent separators.
    jq -r '.files[] | "\(.url) \(.sha256 // "-") \(.narHash // "-")"' "$manifest" | while read -r url sha256 narHash; do
      file=$(local_path "$url")
      [ -f "$file" ] && continue
      mkdir -p "$(dirname "$file")"
      curl -fsSL --retry 3 -o "$file.part" "$url"
      if [ "$sha256" != - ]; then
        echo "$sha256  $file.part" | sha256sum -c --quiet -
      else
        actual=$(nix-prefetch-url --unpack --type sha256 "file://$file.part" 2>/dev/null)
        [ "$(nix hash convert --hash-algo sha256 --to sri "$actual")" = "$narHash" ] || {
          echo "mirror: $url does not match $narHash" >&2; exit 1; }
      fi
      mv "$file.part" "$file"
    done

    ${pkgs.lib.optionalString includeLlvm ''
      llvmArchive="$out/llvm-native/${llvmPin.rev}.tar.gz"
      if [ ! -f "$llvmArchive" ]; then
        echo "mirror: packing pinned LLVM source ${llvmPin.rev}"
        mkdir -p "$(dirname "$llvmArchive")"
        part=$(mktemp "$llvmArchive.XXXXXXXX")
        trap 'rm -f -- "$manifest" "$part"' EXIT
        src=${llvmSource}
        tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner \
          -C "$(dirname "$src")" -cf - "$(basename "$src")" | gzip -n -3 >"$part"
        mv -T -- "$part" "$llvmArchive"
      fi
    ''}

    touch "$out/redox-source-mirror"
    echo "mirror: $(jq '.git | length' "$manifest") repositories, $(jq '.files | length' "$manifest") files in $out"
  '';
}
