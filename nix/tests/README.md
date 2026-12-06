# RedoxOS Module System Test Suite

List and run the current module, type, artifact and library checks from the repo root:

```sh
nix eval .#checks.x86_64-linux --apply builtins.attrNames
nix build .#checks.x86_64-linux.tier-eval --no-link
nix build .#checks.x86_64-linux.eval-profile-default --show-trace -L
```

Use [evaluation tests](eval.nix) for composition and [type tests](types.nix)
for early rejection. If a change affects what a guest sees, assert on the
[materialized files](artifacts.nix) rather than the expression that produced
them. [Library tests](lib.nix) cover pure formatters in isolation.
[Mock packages](mock-pkgs.nix) keep these checks independent of the Redox
cross-toolchain; a mock build does not prove guest behavior.

The [CI workflow](../../.github/workflows/ci.yml) selects the PR gates.
