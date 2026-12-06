# Evaluated on the host (`nix eval --impure --json`) against a staged
# sources/ directory: the upstream locations a --source-mirror must provide.
# Builds nothing; host Nix fetches the pinned trees to read their lock files.
{ sources }:
let
  pins = builtins.fromJSON (builtins.readFile (sources + "/pins.json"));
  set = import sources {
    system = "x86_64-linux";
    # Only store-path strings in derivations; nothing here is built.
    tools = { bash = "/"; uutils = "/"; git = "/"; snix = "/"; };
    inherit pins;
  };
  has = file: builtins.pathExists (sources + "/${file}");
  # Each bundle stages the inputs of the vendors it uses.
  vendors =
    (if has "rust-src-Cargo.lock" then [ set.bootloaderVendor set.kernelVendor ] else [ ])
    ++ (if has "initfs-tools-Cargo.lock" then [ set.initfsToolsVendor ] else [ ])
    ++ (if has "base.patch" then [ set.baseVendor ] else [ ])
    ++ (if has "ion-Cargo.lock" then [ set.ionVendor set.redoxfsVendor ] else [ ])
    ++ (if has "bootstrap-Cargo.lock" then [ set.bootstrapVendor ] else [ ])
    ++ (if has "relibc.patch" then [ set.relibcVendor ] else [ ])
    ++ (if has "netutils.patch" then [ set.netutilsVendor set.userutilsVendor ] else [ ])
    ++ (if has "esp-writer-Cargo.lock" then [ set.espWriterVendor ] else [ ])
    ++ (if has "snix-redox/Cargo.lock" then [ set.snixVendor set.snixProtosVendor ] else [ ]);
  # LLVM uses a sparse source archive from the opt-in LLVM mirror command.
  gitPins = builtins.filter (pin: pin ? rev) (builtins.attrValues (removeAttrs pins [ "llvm-native" ]));
  # The LLVM release tarballs and libc headers (llvm-pin.nix) for libc++.
  llvmFiles =
    if has "llvm-runtimes.patch" then
      map (name: { inherit (pins.llvm.${name}) url narHash; }) [ "libcxx" "libcxxabi" "libunwind" ]
      ++ map (path: { url = "${pins.llvm.libc.url}/${path}"; sha256 = pins.llvm.libc.files.${path}; })
        (builtins.attrNames pins.llvm.libc.files)
    else [ ];
  # nixpkgs' ninja release tarball (ninja-pin.nix).
  ninjaFiles = if has "ninja.patch" then [ { inherit (pins.ninja) url narHash; } ] else [ ];
  # nixpkgs' python3 release tarball (cpython-pin.nix).
  cpythonFiles = if has "cpython.patch" then [ { inherit (pins.cpython) url narHash; } ] else [ ];
in
{
  git = map (pin: { inherit (pin) url rev; }) gitPins
    ++ builtins.concatMap (v: v.mirrorSources.git) vendors;
  # sha256 is the hex file hash; narHash is the hash of the unpacked tree.
  files = builtins.concatMap (v: v.mirrorSources.files) vendors
    ++ [ { inherit (pins.rust-src) url; narHash = pins.rust-src.sha256; } ]
    ++ llvmFiles ++ ninjaFiles ++ cpythonFiles;
}
