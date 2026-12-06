#!/nix/system/profile/bin/bash
set -euo pipefail
export PATH=/nix/system/profile/bin:/bin:/usr/bin
export LD_LIBRARY_PATH=/nix/system/profile/lib:/usr/lib/rustc:/lib
export CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 RAYON_NUM_THREADS=4

printf 'FUNC_TESTS_START\n'
fail() {
  printf 'FUNC_TEST:%s:FAIL:%s\nFUNC_TESTS_COMPLETE\n' "$1" "$2"
  exit 1
}
export REDOX_SOURCE_MIRROR=http://10.0.2.100
for ((attempt = 0; attempt < 30; attempt++)); do
  if curl --max-time 3 -fsS -o /dev/null "$REDOX_SOURCE_MIRROR/redox-source-mirror"; then
    break
  fi
  sleep 1
done
((attempt < 30)) || fail guest-source-mirror 'Run with --source-mirror and a populated LLVM mirror'
printf 'FUNC_TEST:guest-source-mirror:PASS\n'

proof=$(/bin/snix build --expr '
  let userspace = import /usr/src/nix-redox/userspace.nix;
  in (import /usr/src/nix-redox/llvm.nix {
    inherit (userspace) relibc libcxx ninja cpython;
  }).proof
') || fail guest-llvm-proof 'Native LLVM build or compile/link/run check failed'
[[ $proof == /nix/store/* && -s $proof/llvm-version ]] || fail guest-llvm-proof 'Missing proof output'
printf 'Native LLVM proof: %s (%s)\n' "$proof" "$(cat "$proof/llvm-version")"
printf 'FUNC_TEST:guest-llvm-proof:PASS\nFUNC_TESTS_COMPLETE\n'
