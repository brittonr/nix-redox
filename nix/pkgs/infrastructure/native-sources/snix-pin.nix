# The Snix monorepo commit whose crates snix-redox builds against. The host
# (snix-upstream-source.nix) and the guest (pins.json) both read this pin.
# The GitHub mirror of git.snix.dev serves the same commit; `narHash` is the
# NAR hash of the checkout without `.git`, which `fetchgit`'s hash also is.
{
  url = "https://github.com/anthropics/snix.git";
  rev = "34604636d7e3adbad6f7f909c98bb493f26855f9";
  narHash = "sha256-of/rQYKmysPEqO2Snx199VcZjey+5YxJZD3QgLQanN4=";
}
