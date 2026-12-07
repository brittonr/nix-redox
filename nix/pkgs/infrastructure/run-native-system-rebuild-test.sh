#!/nix/system/profile/bin/bash
# Real guest acceptance: no bridge, fake boot bytes, or host build step. The
# seed fetches pinned upstream sources over the network for the rebuild.
set -Eeuo pipefail

export PATH=/nix/system/profile/bin:/bin:/usr/bin
export LD_LIBRARY_PATH=/nix/system/profile/lib:/usr/lib/rustc:/lib
export CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 RAYON_NUM_THREADS=4
export RUST_BACKTRACE=1
# Eval-time fetchGit uses the guest's git; crate downloads use Snix's rustls.
export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
export GIT_SSL_CAINFO=$SSL_CERT_FILE
# Keep isolation enabled by default. The caller may explicitly opt into trusted
# bootstrap execution using the existing SNIX_NO_SANDBOX=1 escape hatch.

SNIX=/bin/snix
work=/var/lib/redox-native-proof
manifest=/etc/redox-system/manifest.json
failures=0
phase=preflight
restart_requested=0

pass() { printf 'FUNC_TEST:%s:PASS\n' "$1"; }
fail() {
  printf 'FUNC_TEST:%s:FAIL:%s\n' "$1" "$2"
  failures=$((failures + 1))
}
fatal() {
  fail "$1" "$2"
  exit 1
}
check() {
  local name=$1
  shift
  if "$@"; then pass "$name"; else fail "$name" "assertion failed"; fi
}
require() {
  local name=$1
  shift
  if "$@"; then pass "$name"; else fatal "$name" "required assertion failed"; fi
}
artifact() { printf 'FUNC_ARTIFACT:%s:%s\n' "$1" "$2"; }

link_target() {
  local metadata
  [[ -L $1 ]] || return 1
  metadata=$(ls -ld "$1") || return 1
  [[ $metadata == *' -> '* ]] || return 1
  printf '%s' "${metadata##* -> }"
}
trap 'rc=$?; trap - ERR; fatal "$phase-unexpected-error" "exit=$rc line=$LINENO"' ERR
# A cold-restart request is not suite completion. Errors still terminate the
# suite immediately, including errors while persisting the next boot phase.
trap 'if [[ $restart_requested == 0 ]]; then printf "FUNC_TESTS_COMPLETE\n"; fi' EXIT
printf 'FUNC_TESTS_START\n'
printf 'Native system bootstrap isolation: SNIX_NO_SANDBOX=%s\n' "${SNIX_NO_SANDBOX:-unset}"

# Pin external commands to immutable package paths before activation swaps the
# profile. All parsing, assertions and loop control stay in this running Bash.
if [[ -f $work/tools.sh ]]; then source "$work/tools.sh"; fi
for cmd in ls mkdir cp cmp cat sleep git llvm-readobj; do
  resolved=$(command -v "$cmd") || fatal preflight-tools "missing $cmd"
  while [[ -L $resolved ]]; do
    target=$(link_target "$resolved") || fatal preflight-tools "cannot resolve $resolved"
    case $target in
    /*) resolved=$target ;;
    *) resolved=${resolved%/*}/$target ;;
    esac
    resolved=${resolved#file:}
  done
  hash -p "$resolved" "$cmd"
done
mkdir -p "$work"
# Use Snix's JSON parser, not line-oriented extraction of nested manifest JSON.
eval_raw() { "$SNIX" eval --raw --expr "$1"; }
json_value() {
  eval_raw "let m = builtins.fromJSON (builtins.readFile $1); in builtins.toString ($2)"
}
nix_check() {
  local name=$1 predicate=$2 result
  if result=$(eval_raw "let m = builtins.fromJSON (builtins.readFile $manifest); original = builtins.fromJSON (builtins.readFile $work/original.json); in if ($predicate) then \"ok\" else \"wrong\""); then
    check "$name" test "$result" = ok
  else
    fail "$name" "manifest evaluation failed"
  fi
}
same_link() { [[ $(link_target "$1") == "$2" ]]; }
contains() {
  local text
  text=$(<"$1")
  [[ $text == *"$2"* ]]
}
absent() { [[ -f $1 ]] && ! contains "$@"; }
store_dir() {
  local rest=${1#/nix/store/}
  [[ $rest != "$1" ]] || return 1
  printf '/nix/store/%s' "${rest%%/*}"
}
generation_has_root() {
  local candidate
  for candidate in /nix/var/snix/gcroots/gen-"$native_id"-*; do
    if [[ -L $candidate ]] && same_link "$candidate" "$1"; then
      return 0
    fi
  done
  return 1
}
generation_dirs() {
  local dir
  for dir in /etc/redox-system/generations/*; do
    [[ -d $dir ]] && printf '%s\n' "$dir"
  done
  return 0
}
unit_with_marker() {
  local marker=$1 directory=$2 file text
  for file in "$directory"/*.service; do
    [[ -f $file ]] || continue
    text=$(<"$file")
    if [[ $text == *"$marker"* ]]; then
      printf '%s' "$file"
      return 0
    fi
  done
}

proof_esp_device() (
  # The proof attaches exactly one virtio disk. Production callers supply a
  # verified partition explicitly, and never infer the target from this glob.
  shopt -s nullglob
  local esps=(/scheme/disk.*_virtio_blk/0p0)
  [[ ${#esps[@]} == 1 ]] || fatal "$phase-esp-device" 'expected one virtio ESP partition'
  printf '%s\n' "${esps[0]}"
)

interrupted_output_retry() {
  local fixture output marker hash info retry_dir attempt=0
  # Redox has no mktemp. A resumed seed disk keeps an earlier attempt's fixture,
  # whose output may already be registered, so each attempt takes the next free
  # directory: its marker path gives a new derivation and output path.
  while [[ -e $work/interrupted-output-retry-$attempt ]]; do
    attempt=$((attempt + 1))
  done
  retry_dir=$work/interrupted-output-retry-$attempt
  mkdir "$retry_dir"
  fixture=$retry_dir/retry.nix
  marker=$retry_dir/mode
  cat >"$fixture" <<NIX
derivation {
  name = "native-interrupted-output-proof";
  system = "x86_64-unknown-redox";
  builder = "/nix/system/profile/bin/bash";
  args = [ "-c" ''
    # Bash builtins only: the guest's multicall uutils need their own argv[0].
    if [[ \$(<"$marker") == interrupt ]]; then
      printf partial >"\$out"
      kill -KILL "\$\$"
    fi
    printf complete >"\$out"
  '' ];
}
NIX
  output=$(eval_raw "(import $fixture).outPath")
  hash=${output##*/}
  info=/nix/var/snix/pathinfo/${hash%%-*}.json
  # This fixture alone uses --no-sandbox so an external marker can change
  # between invocations without changing the derivation or output path.
  printf interrupt >"$marker"
  if "$SNIX" build --no-sandbox --file "$fixture" >"$work/interrupted-build.out" 2>"$work/interrupted-build.err"; then
    fatal interrupted-build 'killed builder unexpectedly succeeded'
  fi
  if [[ ! -f $output ]]; then
    printf 'expected output: %s\n' "$output"
    cat "$work/interrupted-build.out" "$work/interrupted-build.err"
  fi
  require interrupted-output-left-on-disk test "$(<"$output")" = partial
  require interrupted-output-unregistered test ! -e "$info"
  printf complete >"$marker"
  "$SNIX" build --no-sandbox --file "$fixture" >"$work/retried-build.out" 2>"$work/retried-build.err" || {
    cat "$work/retried-build.err"
    fatal interrupted-build-retried 'retry failed'
  }
  require interrupted-build-retried test "$(<"$output")" = complete
  require retried-output-registered test -f "$info"
  printf interrupt >"$marker"
  require retried-output-reused "$SNIX" build --no-sandbox --file "$fixture"
  printf complete >"$marker"
}

wait_for_network() {
  local list=/scheme/netcfg/ifaces/eth0/addr/list address attempt
  for ((attempt = 0; attempt < 120; attempt++)); do
    if [[ -f $list ]]; then
      address=$(<"$list")
      if [[ -n $address && $address != 0.0.0.0* && $address != "Not configured"* ]]; then
        printf 'Guest network address: %s\n' "$address"
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

seed_phase() {
  # Redox uutils does not provide sync. Use the real filesystem fsync operation,
  # compiled with the same offline guest toolchain as the native rebuild.
  cat >"$work/flush.rs" <<'RUST'
use std::{env, fs, io, path::Path};
fn flush(path: &Path) -> io::Result<()> {
    let metadata = fs::symlink_metadata(path)?;
    if metadata.is_dir() {
        for entry in fs::read_dir(path)? {
            flush(&entry?.path())?;
        }
    } else if metadata.is_file() {
        fs::File::open(path)?.sync_all()?;
    }
    Ok(())
}
fn main() -> io::Result<()> {
    for path in env::args_os().skip(1) {
        flush(Path::new(&path))?;
    }
    Ok(())
}
RUST
  if rustc "$work/flush.rs" --edition=2021 -o "$work/flush" \
    -C linker=/nix/system/profile/bin/cc \
    -C link-arg=-L/usr/lib/redox-sysroot/lib >"$work/flush-build.out" 2>"$work/flush-build.err"; then
    pass durable-flush-helper-built
  else
    cat "$work/flush-build.out" "$work/flush-build.err"
    fatal durable-flush-helper-built 'offline guest fsync helper compilation failed'
  fi
  require native-inputs test -f /usr/src/nix-redox/build.nix
  require no-build-bridge test ! -d /scheme/shared
  require original-manifest test -f "$manifest"
  cp "$manifest" "$work/original.json"
  cp /usr/lib/boot/kernel "$work/original-kernel"
  cp /usr/lib/boot/initfs "$work/original-initfs"
  original_id=$(json_value "$work/original.json" m.generation.id)
  local esp
  esp=$(proof_esp_device)
  require seed-guest-efi-access "$SNIX" system boot "$original_id" --esp "$esp"
  original_hostname=$(</etc/hostname)
  # Older bootstrap manifests have no toplevel; activation deliberately uses
  # /etc/redox-system as their identity rather than leaving a native identity.
  original_identity=$(json_value "$work/original.json" 'if (m.toplevel or null) == null then "/etc/redox-system" else m.toplevel')
  original_etc=$(json_value "$work/original.json" m.etcSource)
  original_removed_unit=$(unit_with_marker native-proof-remove-marker /usr/lib/init.d)
  original_retained_unit=$(unit_with_marker native-proof-retain-marker /usr/lib/init.d)
  require initial-removal-service test -n "$original_removed_unit"
  require initial-retained-service test -n "$original_retained_unit"
  cp "$original_removed_unit" "$work/original-removed.service"
  cp "$original_retained_unit" "$work/original-retained.service"

  # The two dependency-free fixtures are real init services in the booted image.
  # Remove one while retaining every unrelated declaration and storage driver.
  "$SNIX" eval --raw --expr "
  let m = builtins.fromJSON (builtins.readFile $work/original.json);
  in builtins.toJSON {
    systemSource = \"/usr/src/nix-redox/build.nix\";
    hostname = \"native-system-proof\";
    timezone = \"Etc/UTC\";
    services = builtins.filter (n: n != \"native-proof-remove\")
      (builtins.attrNames m.services.declared);
    hardware = { networkDrivers = []; usbEnabled = false; };
  }
" >"$work/config.json"
  nix_check service-fixtures 'm.services.declared ? native-proof-remove && m.services.declared ? native-proof-retain && m.services.declared ? native-proof-runner'
  nix_check driver-fixture 'builtins.elem "e1000d" m.configuration.hardware.networkDrivers && m.configuration.hardware.usbEnabled'
  [[ $failures == 0 ]] || exit 1

  phase=interrupted-output-retry
  interrupted_output_retry

  # Snapshot the store before the rebuild. Derive identity only from the actual
  # built manifest: Rust serializes absent config fields as null, so evaluating
  # our abbreviated input JSON separately could yield a different derivation.
  pre_store_paths=(/nix/store/*)
  not_prebuilt() {
    local previous
    for previous in "${pre_store_paths[@]}"; do
      [[ $previous != "$1" ]] || return 1
    done
  }
  artifact configuration "$work/config.json"

  # Long native compilation is intentionally bounded by the host runner's timeout.
  # Heartbeats report the latest builder line without reading unbounded logs.
  run_rebuild() {
    local config=$1 label=$2 pid rc=0
    "$SNIX" system rebuild --config "$config" >"$work/$label.out" 2>"$work/$label.err" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      sleep 30
      if kill -0 "$pid" 2>/dev/null; then
        # Redox's seed has no tail; keep only the final line in Bash.
        local last=
        [[ ! -f $work/$label.err ]] || last=$(<"$work/$label.err")
        last=${last##*$'\n'}
        printf '[native-system:%s] elapsed=%ss pid=%s last=%s\n' "$label" "$SECONDS" "$pid" "${last:0:160}"
      fi
    done
    wait "$pid" || rc=$?
    artifact "$label-stdout" "$work/$label.out"
    artifact "$label-stderr" "$work/$label.err"
    if [[ $rc != 0 ]]; then
      cat "$work/$label.out" "$work/$label.err"
    fi
    return "$rc"
  }
  require guest-network-address wait_for_network
  # Fail fast, with output on the console, if guest HTTPS or source fetching
  # cannot work, rather than inside the silent multi-hour rebuild.
  bounded() {
    local seconds=$1 pid i
    shift
    "$@" &
    pid=$!
    for ((i = 0; i < seconds; i++)); do
      if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid"
        return
      fi
      if ((i % 30 == 29)); then printf '[bounded] %ss: %s\n' "$((i + 1))" "$1"; fi
      sleep 1
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    printf '[bounded] timed out after %ss: %s\n' "$seconds" "$*"
    return 124
  }
  phase=source-fetch-preflight
  # A runner started with --source-mirror serves pristine sources at
  # 10.0.2.100 and blocks every other address; the recipes read this variable.
  local upstream_git
  upstream_git=$(json_value /usr/src/native-kernel-rebuild/sources/pins.json m.bootloader.url)
  if curl -sf -o /dev/null http://10.0.2.100/redox-source-mirror; then
    export REDOX_SOURCE_MIRROR=http://10.0.2.100
    upstream_git=$REDOX_SOURCE_MIRROR/${upstream_git#https://}
    pass guest-source-mirror
  fi
  require guest-git-https bounded 300 git ls-remote "$upstream_git" HEAD
  local sources='import /usr/src/native-kernel-rebuild/sources/guest.nix' part
  # One bounded step per source so a stall names the fetch or patch it is in.
  # userutils is the pinned checkout itself, fetched while evaluating its vendor.
  for part in bootloaderVendor bootloader kernelVendor kernel initfsToolsVendor initfsTools \
    baseVendor base bootstrapVendor bootstrap relibcVendor relibc llvmRuntimes ninja cpython ionVendor ion \
    redoxfsVendor redoxfs netutilsVendor netutils userutilsVendor; do
    require "guest-source-$part" bounded 1800 "$SNIX" build --expr "($sources).$part"
  done
  # Evaluate each graph piece, then the whole system, before the long build.
  local recipe
  for recipe in kernel bootloader; do
    require "guest-eval-$recipe" bounded 900 "$SNIX" eval --raw \
      --expr "(import /usr/src/native-kernel-rebuild/$recipe/build.nix).drvPath"
  done
  require guest-eval-system bounded 1800 "$SNIX" system rebuild --dry-run --config "$work/config.json"
  # relibc and libc++ from the guest's sources, programs linked against them,
  # ninja built against both and CPython against relibc, which the system
  # graph links into the toplevel; named and bounded here.
  require guest-relibc-proof bounded 10800 "$SNIX" build \
    --expr "(import /usr/src/nix-redox/userspace.nix).relibcProof"
  require guest-libcxx-proof bounded 10800 "$SNIX" build \
    --expr "(import /usr/src/nix-redox/userspace.nix).libcxxProof"
  require guest-ninja-proof bounded 7200 "$SNIX" build \
    --expr "(import /usr/src/nix-redox/userspace.nix).ninjaProof"
  require guest-cpython-proof bounded 10800 "$SNIX" build \
    --expr "(import /usr/src/nix-redox/userspace.nix).cpythonProof"
  phase=native-rebuild
  if run_rebuild "$work/config.json" rebuild; then
    pass native-system-rebuild
  else
    fatal native-system-rebuild 'ordinary snix system rebuild failed'
  fi
  expected=$(json_value "$manifest" m.toplevel)
  require native-output-is-store test "$(store_dir "$expected")" = "$expected"
  require graph-not-prebuilt not_prebuilt "$expected"
  require native-output-identity same_link /run/current-system "$expected"
  artifact native-toplevel "$expected"
  native_id=$(json_value "$manifest" m.generation.id)
  native_etc=$(json_value "$manifest" m.etcSource)
  kernel=$(json_value "$manifest" m.boot.kernel)
  initfs=$(json_value "$manifest" m.boot.initfs)
  bootloader=$(json_value "$manifest" m.boot.bootloader)
  check generation-advanced test "$native_id" -gt "$original_id"
  check current-generation same_link /nix/system/current "/etc/redox-system/generations/$native_id"
  check saved-manifest cmp -s "$manifest" "/etc/redox-system/generations/$native_id/manifest.json"
  nix_check native-output-manifest "let built = builtins.fromJSON (builtins.readFile ($expected + \"/manifest.json\")); in built.boot == m.boot && built.etcSource == m.etcSource && built.packages == m.packages"
  nix_check package-toolchain-retained 'builtins.all (p: builtins.elem p m.packages) original.packages'
  nix_check native-services-and-drivers '!(m.services.declared ? native-proof-remove) && m.services.declared ? native-proof-retain && m.services.declared ? native-proof-runner && m.configuration.hardware.networkDrivers == [] && !m.configuration.hardware.usbEnabled && m.configuration.hardware.storageDrivers == original.configuration.hardware.storageDrivers && !(builtins.elem "e1000d" m.drivers.all) && !(builtins.elem "xhcid" m.drivers.all)'
  check hostname-generated test "$(</etc/hostname)" = native-system-proof
  check timezone-generated test "$(</etc/timezone)" = Etc/UTC
  check etc-generation-identity same_link /etc/static "$native_etc"
  check etc-generated-hostname cmp -s /etc/hostname "$native_etc/etc/hostname"

  # Real parsers validate machine code containers, not just non-empty files.
  phase=compiled-artifacts
  if llvm-readobj --file-headers --program-headers --sections "$kernel" >"$work/kernel.headers" 2>&1; then
    check kernel-elf-machine contains "$work/kernel.headers" EM_X86_64
    check kernel-executable-load contains "$work/kernel.headers" PF_X
  else
    fail kernel-elf-machine 'llvm-readobj rejected compiled kernel'
  fi
  if llvm-readobj --file-headers --sections "$bootloader" >"$work/bootloader.headers" 2>&1; then
    check bootloader-pe-machine contains "$work/bootloader.headers" IMAGE_FILE_MACHINE_AMD64
    check bootloader-efi-subsystem contains "$work/bootloader.headers" IMAGE_SUBSYSTEM_EFI_APPLICATION
  else
    fail bootloader-pe-machine 'llvm-readobj rejected compiled bootloader'
  fi
  artifact kernel-headers "$work/kernel.headers"
  artifact bootloader-headers "$work/bootloader.headers"
  check active-kernel-compiled-bytes cmp -s "$kernel" /usr/lib/boot/kernel
  check active-initfs-generated-bytes cmp -s "$initfs" /usr/lib/boot/initfs
  check native-kernel-not-seed test "$kernel" != "$(json_value "$work/original.json" m.boot.kernel)"
  check native-initfs-not-seed test "$initfs" != "$(json_value "$work/original.json" m.boot.initfs)"
  check native-bootloader-not-seed test "$bootloader" != "$(json_value "$work/original.json" m.boot.bootloader)"

  # Every built output must be registered against a real local .drv. Boot GC roots
  # name package roots, not files inside them.
  for component in kernel initfs bootloader; do
    case $component in
    kernel) path=$kernel ;;
    initfs) path=$initfs ;;
    bootloader) path=$bootloader ;;
    esac
    root=$(store_dir "$path")
    hash=${root#/nix/store/}
    hash=${hash%%-*}
    info=/nix/var/snix/pathinfo/$hash.json
    check "$component-generation-root" same_link "/nix/var/snix/gcroots/gen-$native_id-boot-$component" "$root"
    result=$(eval_raw "let p = builtins.fromJSON (builtins.readFile $info); in if p.storePath == \"$root\" && p.deriver != null && builtins.pathExists p.deriver && p.narSize > 0 then \"ok\" else \"wrong\"")
    check "$component-local-build-registration" test "$result" = ok
    if [[ $result != ok ]]; then
      printf 'pathinfo[%s]=%s\n' "$component" "$(<"$info")"
      printf 'pathinfo-eval[%s]=%s\n' "$component" "$result"
    fi
    artifact "$component-pathinfo" "$info"
  done
  check native-toplevel-root generation_has_root "$expected"
  check native-etc-root generation_has_root "$native_etc"
  top_hash=${expected#/nix/store/}
  top_hash=${top_hash%%-*}
  top_info=/nix/var/snix/pathinfo/$top_hash.json
  result=$(eval_raw "let p = builtins.fromJSON (builtins.readFile $top_info); in if
  p.deriver != null && builtins.pathExists p.deriver &&
  builtins.all (ref: builtins.elem ref p.references)
    [\"$(store_dir "$kernel")\" \"$(store_dir "$initfs")\" \"$(store_dir "$bootloader")\" \"$native_etc\"]
  then \"ok\" else \"wrong\"")
  check native-graph-references test "$result" = ok
  if [[ $result != ok ]]; then
    printf 'pathinfo[toplevel]=%s\n' "$(<"$top_info")"
    printf 'pathinfo-eval[toplevel]=%s\n' "$result"
  fi
  artifact native-toplevel-pathinfo "$top_info"

  # Consume the tool already built as a dependency of the system graph; a separate
  # snix build here would mask an omitted tools dependency in the system recipe.
  tools="$expected/native-tools"
  require native-initfs-consumer test -x "$tools/bin/redox-initfs-dump"

  if "$tools/bin/redox-initfs-dump" "$initfs" >"$work/initfs.dump" 2>"$work/initfs-dump.err"; then
    pass initfs-consumer-parses-image
  else
    cat "$work/initfs-dump.err"
    fatal initfs-consumer-parses-image 'native archive consumer rejected generated initfs'
  fi
  check initfs-pci-config contains "$work/initfs.dump" '`initfs.toml`'
  check initfs-network-driver-removed absent "$work/initfs.dump" '`e1000d`'
  check initfs-usb-driver-removed absent "$work/initfs.dump" '`xhcid`'
  check initfs-usb-config-removed absent "$work/initfs.dump" '`xhcid.d`'
  storage_drivers=$(eval_raw "let m = builtins.fromJSON (builtins.readFile $manifest); in builtins.concatStringsSep \" \" m.configuration.hardware.storageDrivers")
  for driver in $storage_drivers; do
    check "initfs-storage-$driver-retained" contains "$work/initfs.dump" "\`$driver\`"
  done
  artifact initfs-dump "$work/initfs.dump"

  # Programs linked against the guest-built relibc (not the seed's sysroot),
  # taken from the toplevel the graph built; each runs bounded.
  local relibc_proof="$expected/native-relibc-proof" program expected_output
  require native-relibc-proof test -x "$relibc_proof/bin/hello-c-static"
  run_to() {
    local out=$1
    shift
    "$@" >"$out" 2>&1
  }
  for program in hello-c-static hello-c-dynamic hello-rust; do
    case $program in
    hello-rust) expected_output='relibc-native-proof: rust 1' ;;
    *) expected_output='relibc-native-proof: c 1 1' ;;
    esac
    check "relibc-$program-runs" bounded 120 run_to "$work/relibc-$program.out" "$relibc_proof/bin/$program"
    check "relibc-$program-output" test "$(<"$work/relibc-$program.out")" = "$expected_output"
    artifact "relibc-$program" "$work/relibc-$program.out"
  done
  # The dynamic program's ld.so is the guest-built one, not the seed's /lib.
  check relibc-dynamic-interpreter contains "$relibc_proof/hello-c-dynamic.elf" \
    '-relibc-native/x86_64-unknown-redox/lib/ld64.so.1]'

  # C++ programs linked against the guest-built libc++ and relibc.
  local libcxx_proof="$expected/native-libcxx-proof"
  require native-libcxx-proof test -x "$libcxx_proof/bin/hello-cxx-static"
  for program in hello-cxx-static hello-cxx-dynamic; do
    check "libcxx-$program-runs" bounded 120 run_to "$work/libcxx-$program.out" "$libcxx_proof/bin/$program"
    check "libcxx-$program-output" test "$(<"$work/libcxx-$program.out")" = 'libcxx-native-proof: caught 1'
    artifact "libcxx-$program" "$work/libcxx-$program.out"
  done
  check libcxx-dynamic-interpreter contains "$libcxx_proof/hello-cxx-dynamic.elf" \
    '-relibc-native/x86_64-unknown-redox/lib/ld64.so.1]'

  # The guest-built ninja: its version, then build.ninja's three steps
  # (compile, link and run a C program against the guest-built relibc) in a
  # fresh copy of the proof's project, then a second run with nothing to do.
  # bin/ holds ninja and the `sh` it runs each command with.
  local ninja_proof="$expected/native-ninja-proof" ninja_dir="$work/ninja-project.$$"
  require native-ninja-proof test -x "$ninja_proof/bin/ninja"
  run_ninja() { PATH="$ninja_proof/bin:$PATH" "$ninja_proof/bin/ninja" "$@"; }
  check ninja-version-runs bounded 120 run_to "$work/ninja-version.out" run_ninja --version
  check ninja-version test "$(<"$work/ninja-version.out")" = "$(<"$ninja_proof/version.out")"
  mkdir -p "$ninja_dir"
  cp "$ninja_proof/project/hello.c" "$ninja_proof/project/build.ninja" "$ninja_dir/"
  check ninja-build-runs bounded 600 run_to "$work/ninja-build.out" run_ninja -C "$ninja_dir"
  check ninja-build-steps contains "$work/ninja-build.out" '[3/3] ./hello > hello.out'
  check ninja-build-output test "$(<"$ninja_dir/hello.out")" = 'ninja-native-proof: built'
  check ninja-rebuild-runs bounded 120 run_to "$work/ninja-rebuild.out" run_ninja -C "$ninja_dir"
  check ninja-rebuild-no-work contains "$work/ninja-rebuild.out" 'ninja: no work to do.'
  artifact ninja-build "$work/ninja-build.out"
  artifact ninja-rebuild "$work/ninja-rebuild.out"

  # The guest-built CPython: `python3 -c` printing a computed value, the
  # proof's modules.py as -c's program (math, _struct, select over a pipe and
  # subprocess running python3 as a child) and its proof.py script, each with
  # the output the proof's own run checked.
  local cpython_proof="$expected/native-cpython-proof" python
  python="$cpython_proof/cpython/bin/python3"
  require native-cpython-proof test -x "$python"
  check cpython-compute-runs bounded 120 run_to "$work/cpython-compute.out" \
    "$python" -c 'print(sum(i * i for i in range(10)))'
  check cpython-compute-output test "$(<"$work/cpython-compute.out")" = 285
  check cpython-modules-runs bounded 300 run_to "$work/cpython-modules.out" \
    "$python" -c "$(<"$cpython_proof/modules.py")"
  check cpython-modules-output test "$(<"$work/cpython-modules.out")" = "$(<"$cpython_proof/modules.out")"
  check cpython-subprocess contains "$work/cpython-modules.out" 'subprocess 0 redox 42'
  check cpython-script-runs bounded 120 run_to "$work/cpython-script.out" "$python" "$cpython_proof/proof.py" redox
  check cpython-script-output test "$(<"$work/cpython-script.out")" = "script redox ('the', 3) f9845f79878081c8"
  artifact cpython-modules "$work/cpython-modules.out"
  artifact cpython-script "$work/cpython-script.out"

  # Compare actual init consumer files against the generated root-files tree,
  # including content and removal. An /etc shadow copy alone is insufficient:
  # upstream init searches /usr/lib/init.d before /etc/init.d.
  retained_unit=$(unit_with_marker native-proof-retain-marker /usr/lib/init.d)
  check retained-service-generated test -n "$retained_unit"
  if [[ -n $retained_unit ]]; then
    check retained-service-command contains "$retained_unit" /bin/echo
  fi
  check removed-service-not-loaded test -z "$(unit_with_marker native-proof-remove-marker /usr/lib/init.d)"
  for unit in "$expected"/root-files/usr/lib/init.d/*.service; do
    [[ -f $unit ]] || continue
    check "live-unit-${unit##*/}" cmp -s "$unit" "/usr/lib/init.d/${unit##*/}"
  done
  check pci-config-generated cmp -s /etc/pcid.d/initfs.toml "$native_etc/etc/pcid.d/initfs.toml"
  check pci-network-driver-removed absent /etc/pcid.d/initfs.toml e1000d
  check pci-usb-driver-removed absent /etc/pcid.d/initfs.toml xhcid

  phase=failure-before-activation
  cp "$manifest" "$work/pre-failure.json"
  cp /usr/lib/boot/kernel "$work/pre-failure-kernel"
  cp /usr/lib/boot/initfs "$work/pre-failure-initfs"
  cp /etc/redox-system/boot-default "$work/pre-failure-boot-default"
  pre_current=$(link_target /nix/system/current)
  pre_dirs=$(generation_dirs)
  "$SNIX" eval --raw --expr "
  let c = builtins.fromJSON (builtins.readFile $work/config.json);
  in builtins.toJSON (c // {
    hostname = \"must-not-activate\";
    hardware = c.hardware // { storageDrivers = [\"definitely-missing-driver\"]; };
  })
" >"$work/failing-config.json"
  if run_rebuild "$work/failing-config.json" failure; then
    fail native-build-failure 'missing storage driver unexpectedly built and activated'
  else
    pass native-build-failure
  fi
  check failure-reason contains "$work/failure.err" definitely-missing-driver
  check failure-manifest-unchanged cmp -s "$manifest" "$work/pre-failure.json"
  check failure-no-generation test "$(generation_dirs)" = "$pre_dirs"
  check failure-current-generation same_link /nix/system/current "$pre_current"
  check failure-current-system same_link /run/current-system "$expected"
  check failure-etc-identity same_link /etc/static "$native_etc"
  check failure-hostname test "$(</etc/hostname)" = native-system-proof
  check failure-active-kernel cmp -s /usr/lib/boot/kernel "$work/pre-failure-kernel"
  check failure-active-initfs cmp -s /usr/lib/boot/initfs "$work/pre-failure-initfs"
  check failure-boot-default cmp -s /etc/redox-system/boot-default "$work/pre-failure-boot-default"
  check failure-active-service cmp -s "$retained_unit" "$expected/root-files$retained_unit"
  check failure-removed-service-stays-absent test -z "$(unit_with_marker native-proof-remove-marker /usr/lib/init.d)"
  check failure-pci-config cmp -s /etc/pcid.d/initfs.toml "$native_etc/etc/pcid.d/initfs.toml"

  # Retain the boot-default consumer coverage before asking firmware to restart.
  phase=boot-selection
  if "$SNIX" system boot "$native_id" >"$work/boot.out" 2>"$work/boot.err" &&
    "$SNIX" system activate-boot --generation "$original_id" >"$work/activate-original.out" 2>"$work/activate-original.err" &&
    "$SNIX" system activate-boot >"$work/activate-native.out" 2>"$work/activate-native.err"; then
    pass boot-default-consumer
  else
    fail boot-default-consumer 'generation boot selection failed'
  fi
  [[ $failures == 0 ]] || exit 1
  cp "$manifest" "$work/native.json"
  : >"$work/expected-identities"
  original_bootloader=$(json_value "$work/original.json" m.boot.bootloader)
  for component in bootloader kernel initfs; do
    seed_path=$(json_value "$work/original.json" "m.boot.$component")
    native_path=$(json_value "$work/native.json" "m.boot.$component")
    seed_identity=$(store_dir "$seed_path")
    native_identity=$(store_dir "$native_path")
    require "$component-proof-distinct" test "$seed_identity" != "$native_identity"
    require "$component-seed-proof-metadata" test "$(<"$seed_identity/boot-proof-id")" = "$seed_identity"
    require "$component-native-proof-metadata" test "$(<"$native_identity/boot-proof-id")" = "$native_identity"
    printf 'FUNC_EXPECT:seed:%s:%s\n' "$component" "$seed_identity" >>"$work/expected-identities"
    printf 'FUNC_EXPECT:native:%s:%s\n' "$component" "$native_identity" >>"$work/expected-identities"
  done
  save_state
  cat "$work/expected-identities"
  request_restart native "$bootloader"
}

native_phase() {
  phase=native-boot
  # Runtime BOOT_PROOF lines come only from the loaded bootloader, kernel and
  # initfs. The host checks all three against the persisted first-boot declarations.
  require native-boot-generation test "$(json_value "$manifest" m.generation.id)" = "$native_id"
  require native-boot-manifest cmp -s "$manifest" "$work/native.json"
  require native-boot-default test "$(</etc/redox-system/boot-default)" = "$native_id"
  require native-boot-current-generation same_link /nix/system/current "/etc/redox-system/generations/$native_id"
  check boot-selected-native-identity same_link /run/current-system "$expected"
  check boot-selected-native-hostname test "$(</etc/hostname)" = native-system-proof
  check boot-selected-kernel cmp -s "$kernel" /usr/lib/boot/kernel
  check boot-selected-initfs cmp -s "$initfs" /usr/lib/boot/initfs
  check boot-selection-no-generation test "$(generation_dirs)" = "$pre_dirs"
  check native-boot-timezone test "$(</etc/timezone)" = Etc/UTC
  check native-boot-etc same_link /etc/static "$native_etc"
  check native-boot-removed-service test -z "$(unit_with_marker native-proof-remove-marker /usr/lib/init.d)"
  retained_unit=$(unit_with_marker native-proof-retain-marker /usr/lib/init.d)
  require native-boot-retained-service test -n "$retained_unit"
  check native-boot-retained-bytes cmp -s "$retained_unit" "$expected/root-files$retained_unit"
  check native-boot-pci-config cmp -s /etc/pcid.d/initfs.toml "$native_etc/etc/pcid.d/initfs.toml"
  check native-boot-network-driver-removed absent /etc/pcid.d/initfs.toml e1000d
  check native-boot-usb-driver-removed absent /etc/pcid.d/initfs.toml xhcid
  [[ $failures == 0 ]] || exit 1

  phase=rollback
  if "$SNIX" system rollback --generation "$original_id" >"$work/rollback.out" 2>"$work/rollback.err"; then
    pass native-system-rollback
  else
    cat "$work/rollback.out" "$work/rollback.err"
    fatal native-system-rollback 'rollback failed'
  fi
  # rollback deliberately records a new generation. Select the exact previous
  # generation afterwards, rather than claiming its replacement has the old ID.
  require rollback-select-previous "$SNIX" system switch-generation "$original_id"
  require rollback-boot-previous "$SNIX" system boot "$original_id"
  require rollback-selected-generation test "$(json_value "$manifest" m.generation.id)" = "$original_id"
  require rollback-selected-efi test "$(json_value "$manifest" m.boot.bootloader)" = "$original_bootloader"
  save_state
  request_restart rollback "$original_bootloader"
}

rollback_phase() {
  phase=rollback-boot
  require rollback-running-generation test "$(json_value "$manifest" m.generation.id)" = "$original_id"
  require rollback-current-generation same_link /nix/system/current "/etc/redox-system/generations/$original_id"
  require rollback-boot-default test "$(</etc/redox-system/boot-default)" = "$original_id"
  nix_check rollback-manifest 'm.boot == original.boot && m.packages == original.packages && m.services == original.services && m.configuration == original.configuration && m.drivers == original.drivers && (m.toplevel or null) == (original.toplevel or null) && m.etcSource == original.etcSource'
  check rollback-hostname test "$(</etc/hostname)" = "$original_hostname"
  check rollback-kernel-bytes cmp -s /usr/lib/boot/kernel "$work/original-kernel"
  check rollback-initfs-bytes cmp -s /usr/lib/boot/initfs "$work/original-initfs"
  check rollback-removed-service-restored cmp -s "$original_removed_unit" "$work/original-removed.service"
  check rollback-retained-service-restored cmp -s "$original_retained_unit" "$work/original-retained.service"
  check rollback-system-identity same_link /run/current-system "$original_identity"
  check rollback-etc-identity same_link /etc/static "$original_etc"
  check saved-native-still-rooted generation_has_root "$expected"
  check no-build-bridge-after-rebuild test ! -d /scheme/shared
  artifact native-generation "/etc/redox-system/generations/$native_id/manifest.json"
  artifact rollback-log "$work/rollback.out"
  if [[ $failures != 0 ]]; then exit 1; fi
  printf 'complete\n' >"$work/phase"
  "$work/flush" "$work"
}

save_state() {
  declare -p original_id original_hostname original_identity original_etc \
    original_removed_unit original_retained_unit original_bootloader \
    expected native_id native_etc kernel initfs bootloader pre_dirs >"$work/state.sh"
  hash -l >"$work/tools.sh"
}

request_restart() {
  local next=$1 efi=$2
  [[ $failures == 0 ]] || exit 1
  require "$next-restart-efi" test -f "$efi"
  printf '%s\n' "$next" >"$work/phase"
  local esp id
  esp=$(proof_esp_device)
  id=$(json_value "$manifest" m.generation.id)
  require "$next-guest-efi-installed" "$SNIX" system boot "$id" --esp "$esp"
  # The seed keeps PCI configuration inside initfs; only the native generation
  # also materializes it under /etc. Flush the active tree, not optional leaves.
  "$work/flush" "$work" /etc /usr/lib/boot /usr/lib/init.d "$efi"
  restart_requested=1
  printf 'FUNC_REBOOT:%s:%s\n' "$next" "$efi"
}

boot_phase=seed
if [[ -f $work/phase ]]; then
  boot_phase=$(<"$work/phase")
  require persisted-boot-state test -f "$work/state.sh"
  source "$work/state.sh"
fi
printf 'Native proof boot phase: %s\n' "$boot_phase"
case $boot_phase in
seed) seed_phase ;;
native) native_phase ;;
rollback) rollback_phase ;;
*) fatal boot-phase "unexpected persisted phase: $boot_phase" ;;
esac
