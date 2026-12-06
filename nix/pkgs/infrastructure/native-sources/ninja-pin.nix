# Ninja for the guest recipe (native-userspace-build.nix): nixpkgs' ninja
# source, the release the host's LLVM and rustc builds run. There is no host
# Redox ninja package. The flake check ninja-source-agreement fails when
# nixpkgs' ninja moves off this pin.
{
  url = "https://github.com/ninja-build/ninja/archive/refs/tags/v1.13.2.tar.gz";
  # NAR hash of the unpacked tree (`fetchFromGitHub`'s hash).
  narHash = "sha256-D9HsIjv8EJ1qAdXFAKy260K77cCvopgQ2Fx6uXpt6VI=";
}
