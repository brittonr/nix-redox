# CPython for the guest recipe (native-userspace-build.nix): the release
# nixpkgs' python3 builds, the Python the host's LLVM and rustc builds run.
# There is no host Redox Python package. The flake check
# cpython-source-agreement fails when nixpkgs' python3 moves off this pin.
{
  version = "3.13.12";
  url = "https://www.python.org/ftp/python/3.13.12/Python-3.13.12.tar.xz";
  # NAR hash of the unpacked tree (`fetchzip`'s hash).
  narHash = "sha256-9SB2CfIGrOty4a1rAwZ+7FqbjGEuvHh9iE3QiPm7mNM=";
}
