# Self-hosting proof artifacts

Self-hosting proof wrappers now write one capture contract for focused and full VM validation flows.

## Entry points

These host-side wrappers create capture artifacts automatically:

- `nix run .#snix-compile-test -- --verbose`
- `nix run .#snix-sandbox-test -- --verbose`
- `nix run .#self-hosting-test -- --verbose`
- `nix run .#kernel-rebuild-test -- --qemu --accel kvm --verbose`
- `TMPDIR=/var/tmp nix run .#native-rebuild-test -- --qemu --accel kvm --verbose`
- `nix run .#native-llvm-proof -- --source-mirror /var/tmp/redox-llvm-mirror --verbose`

The kernel and native rebuild tests fetch pinned sources from inside the guest.
Their QEMU runs attach a user-mode network (SLiRP) and need host internet access;
Cloud Hypervisor runs have no guest network and cannot run them.
The LLVM proof requires a mirror populated by `native-llvm-source-mirror`.
It uses the same capture format but does not replace the three-boot proof.

Each wrapper creates a timestamped run directory under `/var/tmp/redox-self-hosting-captures/` unless `REDOX_CAPTURE_DIR` overrides it.

Guest `snix eval --file`, local `snix build --file`, and bridge builds retain the
input file's source location. Relative path literals, imports, and
`builtins.readFile` therefore resolve beside that file, not against the launching
shell's directory. Expression-only evaluation retains its current-directory
semantics. The kernel proof intentionally uses relative source, builder, and
bootstrap-manifest paths.

## Capture layout

Each run directory uses this layout:

- `meta.txt` — human-readable run metadata and required-file checklist
- `runner.log` — raw host wrapper output
- `serial.log` — guest serial log copied from the VM runner
- `vmm.log` — VMM stdout/stderr when the VM runner produced it
- `host-monitor.log` — host-side VM sidecar log when the wrapper collected it
- `summary.json` — machine-readable run summary
- `excerpt.txt` — short human-readable excerpt for evidence notes

The native three-boot flow additionally retains:

- `boot-0-seed.serial.log`, `boot-1-native.serial.log`, `boot-2-rollback.serial.log` — separate serial evidence from each firmware launch
- `boot-0-seed.vmm.log`, `boot-1-native.vmm.log`, `boot-2-rollback.vmm.log` — matching VMM output
- `expected-identities.log` — seed/native artifact identities frozen from the first boot before either restart

For this flow, `serial.log` combines all three guest logs and the host's identity
and restart assertions. `host-monitor.log` retains samples across the launches.

The wrapper may also keep internal helper state such as `.capture-state.json` inside the run directory.

## Summary schema

`summary.json` uses one field set for focused and full proof flows:

- `flow`
- `run_id`
- `started_at`
- `finished_at`
- `duration_seconds`
- `exit_code`
- `verdict`
- `capture_dir`
- `command`
- `git_rev`
- `git_dirty`
- `test_counts`
- `boot_cycles` — ordered firmware boots with phase, observed bootloader/kernel/initfs identities, and per-boot log metadata; empty for single-boot flows
- `runner`
- `files`

This keeps focused and full proof evidence comparable without custom per-wrapper parsing.

`boot_cycles[*].identities` records every observed identity for each component.
Missing markers remain empty lists; duplicates are retained, not overwritten.
The native host runner checks these identities against its frozen expectations;
the capture parser does not invent identities from staged files or guest phase
names.

## Latest-success index

Successful proof wrappers refresh these repo files:

- `docs/self-hosting/latest-success.json`
- `docs/self-hosting/latest-success.md`

Only a zero-exit capture with an ordered start, passing check and completion
from the same serial protocol can update the indexes. A recognized failure
anywhere vetoes publication. The [capture regression test](../../scripts/test-self-hosting-proof-capture.py)
exercises non-passing, crossed and multi-boot logs against both indexes.

## Notes for evidence and roadmap docs

Use the generated latest-success index when you want the current canonical capture path.
Use archived OpenSpec evidence when you need an exact historical run tied to a specific change.

## Snix self-build proof scope

The guest-native Snix build uses a source bundle with additional dependency
replacements and host-generated protobuf Rust modules. Some replacements are
functional compatibility shims, not semantics-preserving portability patches;
the native Serde derive shim, for example, cannot deserialize at runtime. See
[Snix Redox port](../snix-redox.md) for the upstream/local boundary, active
dependency overrides, and native-build limitations.

The self-built binary is checked with `--version` and
`eval --expr "1 + 1"`. Subsequent source/system rebuild checks use the seed
`/bin/snix`, not that newly built binary. A passing suite therefore proves native
compilation and those smoke checks, not full package-manager equivalence or a
second-generation bootstrap using the self-built Snix.

## Native system proof scope

`native-rebuild-test` boots without networking or a build bridge. It invokes
ordinary `snix system rebuild` with `systemSource`, builds actual guest-native
kernel/UEFI/initfs artifacts, checks generated PCI configuration and real
`/usr/lib/init.d` units, verifies generation/store/GC-root identities, and checks
that a missing-driver build fails before publishing a generation. A successful
run requires three cold firmware boots on the same writable disk:

1. **Seed:** compile and select the native system; persist the original generation,
   byte snapshots, and expected identities before requesting a restart.
2. **Native:** verify the executing guest-built bootloader, kernel, and initfs,
   plus the native generation/configuration; exercise rollback and select the
   exact original generation before requesting another restart.
3. **Rollback:** verify the original executing artifact identities, generation,
   kernel/initfs bytes, restored services/configuration, and retained native GC roots.

`BOOT_PROOF` markers originate in the executing bootloader/kernel and a service
inside the loaded initfs, not the rootfs proof script. The test-only
`/boot.bootProof` option is preserved in `configuration.boot.bootProof` through
Snix's typed manifest so native initfs rebuilding retains the marker service.
Expected native identities are frozen during the first boot, not inferred from
whatever happened to run after the restart.

The current proof asks the guest to install its selected EFI loader with
`snix system boot N --esp PATH`. The host stops and restarts the VMM on the
same disk without extracting files or writing the ESP. QEMU boots from the
disk and uses write-through caching for this test. This is not a sudden
power-loss durability claim. Historical receipts below used host-assisted
ESP installation; they do not verify the guest installer.

Focused QEMU check `redox-efi-write-proof.kdF62D8y`: a seeded FAT32 ESP
contained a deliberately different, bootable EFI payload. The root console
ran `snix system boot 1 --esp` on the actual virtio partition. After QEMU
exited, a read-only extraction matched the original seed EFI byte for byte.
This verifies a real guest write, not the native build and rollback cycle.

This graph reuses the seed compiler/toolchain, libraries, existing userspace
packages, and driver binaries. It is not an all-packages/toolchain rebuild, and
the package manager executing the graph is the seed Snix rather than the
separately self-built Snix.

Missing/duplicate/wrong runtime identities, guest failures, early completion, or
missing/out-of-order restarts fail the proof. Only the final rollback boot may
complete successfully; filtering output cannot bypass the protocol checks.

The 16 GiB mutable image and native build scratch need host disk space; use
`TMPDIR=/var/tmp` when `/tmp` is memory-backed or small. Capture metadata reports
the exact run verdict; test fixtures alone are not evidence of a successful run.

If an interrupted run left a stopped disk at the seed phase, resume with
the same seed inputs:

```sh
TMPDIR=/var/tmp nix run .#native-rebuild-test -- \
  --qemu --accel kvm --resume-disk /path/to/stopped/redox.img --timeout 14400 --verbose
```

The runner copies the disk and leaves the input untouched. Completed
guest store outputs can be reused, but the resumed run still has to observe
all three firmware boots and match every executing artifact identity. A disk
that had already selected the native or rollback phase is not a resume input.

Fresh-seed QEMU/KVM run `20261129T082018-native-rebuild-test` passed
**153/153** with zero failures or skips in 3868.818 seconds, on one vCPU. The
image staged no kernel or bootloader source tree, vendor directory or rust-src.
The guest fetched the pinned trees with `git` over HTTPS, applied the patches
with `git apply`, downloaded rust-src and every crate against its pinned hash,
and evaluated each recipe and the whole system with time limits. It then built
the bootloader, kernel, initfs and system, installed both EFI executables, and
passed all nine executing identity checks across seed, native and rollback
boots. Capture:
`/var/tmp/redox-self-hosting-captures/native-guest-sources-14-20261129/`.

With four vCPUs, Redox under QEMU/KVM used to freeze during full-system
evaluation (every vCPU busy, no console output or disk writes, at 8 and 12 GiB).
gdb on the frozen guest showed a four-CPU cycle. CPU1, in `mmap`, held address
space X's write lock and waited in `Flusher::flush` for TLB shootdown
acknowledgements. CPU2, in `direct_switch_to`, spun in `RwLock::write_arc` on a
scheme daemon's context lock. CPU3 held that context lock and waited to read
the daemon's address space Y. CPU0, in `capture_user`, held Y's write lock and
waited for X. Kernel code runs with interrupts off, and `write_arc` was the
only blocking lock that did not poll `maybe_handle_tlb_shootdown` while
spinning, so CPU2 never acknowledged CPU1.
`nix/pkgs/patches/patch-kernel-write-arc-tlb-shootdown.patch` makes it poll.
The same hunk is in the guest's `native-sources/kernel.patch`. With the patch,
fresh-seed QEMU/KVM run `20261129T132345-native-rebuild-test` on four vCPUs
and a 6 GiB guest passed `guest-eval-system` in under a minute. The whole
three-boot proof passed **153/153** with zero failures or skips in 6353.727
seconds. The proof runs on four vCPUs again; builds still use one Cargo job.
Capture: `/var/tmp/redox-self-hosting-captures/20261129T132345-native-rebuild-test/`.

The seed later froze when Snix spawned the base vendor builder (249 crates,
749 builder arguments): no builder output, then no console output or disk
writes for 3.5 hours with one vCPU busy. gdb on a reproduction showed that CPU
in `kfmap` of an address-space handle (`scheme/proc.rs`), via
`AddrSpace::mmap` with `MAP_FIXED`, `munmap_inner` and `Grant::unmap`, spinning
in `acquire_write` with interrupts off. Exec builds the new stack through such
a handle and maps each further stack page `MAP_FIXED` over the borrowed
previous one, which happens once argv, envp and auxv exceed one page. `kfmap`
already held the new address space's write lock, and unmapping a grant
borrowed from it took that lock again. The other vendor builders had at most
~310 arguments.
`nix/pkgs/patches/patch-kernel-fmap-fixed-borrow-deadlock.patch` passes the
held address space down instead; the same hunks are in the guest's
`native-sources/kernel.patch`. `exec-multipage-stack` in
`test-scripts/01-shell.ion` execs `cat` with 1000 arguments.

QEMU/KVM run `20261203T045829-native-rebuild-test` (commit `b711dda83e`)
passed **205/205** with zero failures or skips in 18820.028 seconds. The guest
built CPython 3.13.12 against guest-built relibc; the computation, module import,
pipe `select`, subprocess and script checks passed. Redox installed both EFI
executables, and all nine executing bootloader, kernel and initfs identities
matched across seed, native and rollback boots. This run did not include the
opt-in LLVM or install-media recipes. Capture:
`/var/tmp/redox-cpython-integration.GQY9OY/`.

QEMU/KVM run `20261202T203953-native-rebuild-test` (commit `d8faaca47d`)
passed **195/195** with zero failures or skips in 25782.378 seconds across
seed, native and rollback boots. The guest-built libc++ passed the static and
dynamic throw/catch tests; guest-built Ninja completed the three-step build
and reported no work on rerun. The VMM ran in `redoxvm.slice` with a requested
`MemoryLow=3G`; low resident-memory samples still occurred, so the pass does
not establish that the slice prevented reclaim. This run did not include
CPython. Capture:
`/var/tmp/redox-self-hosting-captures/native-ninja-d8faaca/`.

QEMU/KVM run `20261201T203416-native-rebuild-test` (commit `a44915b80b`)
passed **177/177** in 20543.088 seconds with all nine identity checks. Besides
rebuilding the system, the guest prepared relibc from its pin and built it with
the seed toolchain; a static C, a dynamic C and a Rust program linked against
that relibc ran with the expected output, the dynamic one through the
guest-built `ld64.so.1`. The rest of the system still links against the seed
sysroot. The VMM ran in a `MemoryLow=3G` user scope; its resident memory still
dipped to 56–110 MB at times under host load, but every bounded step finished.
Capture: `/var/tmp/redox-self-hosting-captures/native-relibc-a44915b/`.

Offline QEMU/KVM run `20261201T094516-native-rebuild-test` (commit `8a68607855`,
which adds the relibc DSO fault fix) passed **167/167** in 14829.932 seconds
against the same mirror (1205 requests), with all nine identity checks. An
earlier attempt at this commit timed out in `guest-source-ionVendor` because the
host, short of memory, swapped out the guest's RAM; on a quiet host each source
step took about as long as in run `20261201T041203`. Capture:
`/var/tmp/redox-self-hosting-captures/native-offline-8a68607-2/`.

Offline QEMU/KVM run `20261201T041203-native-rebuild-test` passed **167/167**
with zero failures or skips in 10207.248 seconds. It ran the `35b12bbd20` tree
plus the mirror fixes `4c6a71e59e` and `e5234bb28a`, with `--source-mirror`
pointing at a mirror filled by `nix run .#native-source-mirror` (32
repositories, 1169 files). QEMU ran with `restrict=on`, so the guest's only
route was the mirror at 10.0.2.100. The mirror served 1205 requests: crates,
dumb-HTTP git repositories and `rust-src`. All 348 of its 404s were git's
loose-object probes before pack reads. The guest prepared every source, built
the whole system and installed both EFI executables. The host matched all
nine executing identities across seed, native and rollback boots. Capture:
`/var/tmp/redox-self-hosting-captures/native-offline-35b12bb-3/`.

QEMU/KVM run `20261130T200141-native-rebuild-test` (commit `35b12bbd20`) passed
**166/166** with zero failures or skips in 16820.709 seconds. The guest prepared
every source from pinned upstream fetches and built the kernel, bootloader,
initfs tools and all initfs userspace (`base`, `bootstrap`, `ion`, `redoxfs`,
`netutils`, `userutils`) itself; the native system bundle carried no host-built
packages. The missing-driver case failed for the intended reason
(`unavailable driver definitely-missing-driver`) without network access, since
Snix reuses its fetchGit results by url and commit. The guest installed both EFI
executables and the host matched all nine executing identities across seed,
native and rollback boots. Capture:
`/var/tmp/redox-self-hosting-captures/native-userspace-35b12bb/`.

Fresh-seed Cloud Hypervisor run `20261126T144640-native-rebuild-test` passed
**140/140** with zero failures or skips in 5138.709 seconds, without
`--resume-disk`. Before rebuilding, the guest killed a builder after it wrote
a partial output. It verified that the output was unregistered, retried the
build, and confirmed a third build reused the completed, registered output. The guest then
built the bootloader, kernel, initfs and system, installed both EFI executables
itself, and passed all nine executing identity checks across seed, native and
rollback boots. Capture:
`/var/tmp/redox-self-hosting-captures/native-fresh-retry-6-20261126/`.

Cloud Hypervisor run `20261126T131954-native-rebuild-test` passed **135/135**
with zero failures or skips in 1709.815 seconds. It resumed from a copy of
the timed-out seed disk after an incomplete bootloader output directory was
moved aside on that copy. The guest rebuilt the bootloader, reused its
previously built kernel and initfs, and installed both the native and rollback
EFI executables itself. The host compared all nine executing identities with
the frozen manifest expectations. The original disk was not modified.

Capture: `/var/tmp/redox-self-hosting-captures/native-guest-esp-recovered-20261126/`.
It includes the three serial logs, `expected-identities.log`, `summary.json`,
and the read-only compiler log capture `guest-rebuild-live.err`.

Completed Cloud Hypervisor proof: `20261106-e2e-native-19975ccf` passes
**134/134**, with zero failures or skips, in 2531 seconds. All three cold firmware
boots use the same writable disk. The seed boot executes the original bootloader,
kernel, and initfs; the native boot executes the frozen guest-built identities
(bootloader `isrhbs9g…`, kernel `icgv3yid…`, initfs `j0l2iq43…`); the rollback
boot executes the original seed identities again and restores generation 1, the
original manifest/configuration, service units, and kernel/initfs bytes. The saved
native generation remains GC-rooted. The earlier `20261029T000233-native-rebuild-test`
135/135 result remains a valid historical receipt for its own commit.

Seed image assembly preserves complete boot package outputs, including
`boot-proof-id`, at the manifest's store paths. Before restart the guest flushes
the active `/etc` tree rather than requiring native-only leaf files: the seed
generation keeps its PCI configuration inside initfs, not under `/etc/pcid.d`.

Capture: `/var/tmp/redox-self-hosting-captures/20261106-e2e-native-19975ccf/`.
It includes `boot-0-seed`, `boot-1-native`, and `boot-2-rollback` serial/VMM logs,
`expected-identities.log`, and the standard summary/excerpt. `latest-success`
records this completed three-boot result for `native-rebuild-test`, replacing the
earlier single-boot 88/88 result.

QEMU disk-UEFI smoke: `20261028T213608-native-rebuild-test` booted the seed EFI
from the ESP and emitted all three executing-artifact identities. Its intentional
`--timeout 15` limit exited 1 with `host_protocol: three-boot proof timed out on
boot 0`; it did not turn a partial cycle into success or update the success index.
Capture: `/var/tmp/redox-self-hosting-captures/20261028T213608-native-rebuild-test/`.
This is a bounded QEMU boot/rejection check, not a completed QEMU three-boot proof.

## Recorded VM proof set

The latest full self-hosting and native system proofs were captured at `e0f0102`:

- `self-hosting-test` — `20261112T180932-self-hosting-test`, **86/86** in
  3774 seconds. Includes the bundled Snix self-build and version/evaluation smoke
  checks; source rebuild and hostname/inline-file rebuild checks use seed Snix.
- `native-rebuild-test` — `20261112T180932-native-rebuild-test`, **134/134** in
  3205 seconds across three cold firmware boots on one writable disk. The seed,
  native, and rollback boots all report the expected executing bootloader,
  kernel, and initfs identities.
- `snix-sandbox-test` — `20261112T001037-snix-sandbox-test`, **19/19** in
  705 seconds at `1ff012e`, including the sandboxed source rebuild probe. This
  older flow was not rerun alongside the two `e0f0102` proofs.

The native proof records `git_dirty: false`; the self-hosting proof records
`git_dirty: true` after the generated success index was updated during its run.
The sandbox receipt records `git_dirty: false` for its own revision. The generated
`latest-success.md` index is the canonical pointer to the capture directories;
historical receipts elsewhere on this page retain their original run IDs.

The 30-second evidence video `docs/assets/demo/nix-redox-self-build.mp4`
(asciicast: `nix-redox-self-build.cast`) is rendered by
`demo/render-self-build.py` from the historical native capture
`20261111T233134-native-rebuild-test`. It shows the seed build, native boot,
rollback boot, and the 134/134 result; it is a compressed replay, not a live run
or a rendering of the newer `e0f0102` capture.

## Direct rustc and environment checks

The self-hosting profile's `rustc-direct-link` and `environ-diag` checks compile
native Rust binaries through `/nix/system/profile/bin/cc`, which supplies CRT
startup objects and libc. Standalone rustc does not inherit Cargo's linker
configuration. Using bare `ld.lld` previously emitted binaries without `_start`;
those binaries crashed even though compilation returned success.

Both checks require a zero runtime exit status and exact expected stdout.
`environ-diag` compiles with `DIAG_TEST_VAR=hello_from_environ`, then runs the
same binary with `DIAG_TEST_VAR=hello_runtime`. Its output must contain the
compile-time `env!()` value and the distinct runtime `std::env::var()` value.
Compilation alone is not an environment-propagation PASS.

The earlier 84/84 full result predates these stricter assertions and includes
crashing diagnostic binaries. That historical count is not proof of successful
diagnostic execution.

Focused proof: `20261028T205624-runtime-environment-smoke` passes 5/5 with no
failures or skips. The two unchanged test names pass with exit 0 and expected
output. Three throwaway negative cases prove that direct-link and environment
probes reject exit 7 even when stdout matches, and that the environment probe
rejects an incorrect runtime value despite exit 0. The cases compile real Rust
binaries in the guest; they do not substitute mocked compiler output.

Capture: `/var/tmp/redox-self-hosting-captures/20261028T205624-runtime-environment-smoke/`.
It retains `probe.nix` (the focused image expression that extracts the current
profile probes), serial output, the runner log, and the standard summary.
`latest-success` records this as a separate flow, not a new full-suite result.

Strict full-suite proof: `20261106-e2e-self-hosting-19975ccf` passes **86/86**,
with zero failures or skips, in 2979 seconds at clean commit `19975ccf`. The
count now includes `signal-registers` runtime success and the native Cargo
path/vendored-dependency/proc-macro cases. Direct-link and environment checks
still require successful execution: the serial log records
`Direct link binary exit: 0`, `Output: direct link works!`,
`Runtime env binary exit: 0`, `COMPILE_TIME_DIAG_TEST_VAR=hello_from_environ`, and
`RUNTIME_DIAG_TEST_VAR=hello_runtime`. The same run passes native Snix self-build,
execution/evaluation of that binary, source rebuild, and the hostname/inline-file
rebuild cycle. The earlier `20261028T211136-self-hosting-test` 84/84 result and the
`20261106-e2e-self-hosting-04f6d6bb` 86/86 result remain historical receipts for
their own commits.

Capture: `/var/tmp/redox-self-hosting-captures/20261106-e2e-self-hosting-19975ccf/`.
`latest-success` records this strict run under `self-hosting-test`.

The companion kernel/UEFI rebuild proof `20261106-e2e-kernel-19975ccf` passes
**10/10** in 1788 seconds at the same commit.

## Native C signal-register check

`signal-registers` compiles and runs the C regression for interrupted register
preservation. Its noninteractive shell uses `/dev/null` as stdin: boot-time
`debug:` input returns `EOPNOTSUPP` for `fstat(0)`, which makes Clang's standard
descriptor check exit before compilation without emitting a diagnostic.

Focused capture `20261106-native-cc-stdin-n5inr` passes **3/3** with the unchanged
native Clang 21 toolchain: direct frontend compile/link/runtime, integrated-driver
compilation, and signal-register compile/link/runtime. The signal binary exits
zero and prints `signal registers preserved`. This focused result does not
replace a complete self-hosting suite result.

## Snix local builder stdin

A focused QEMU/KVM capture passed **2/2**. A foreground init service and a CLI
invocation with caller bytes on a pipe each ran a Snix derivation. Both builders
could duplicate stdin, read EOF instead of caller data, and run the seed Clang
21.1.2. The patched VM runner launched the pinned QEMU 10.2.2 despite the host's
library override. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/stdin-proof/isolation-capture/`.
This checks builder startup, not the full native relibc or LLVM build.

## Native LLVM configure

The first offline run with the stdin fix built the guest relibc, libc++, Ninja
and CPython prerequisites and reached LLVM configure. CMake's initial C link
contained `crt0.o` but no `libc.a`; LLD reported `undefined symbol: relibc_start_v1`.
Capture: `aspen3:/var/tmp/redox-llvm-proof-f4152/capture/`.
With the runtime libraries initialized in the toolchain file, a host CMake
fixture with the Redox archives linked both `try_compile` probes and both
final static executables. That fixture does not prove the full LLVM build.
The proof app and LLVM source mirror both evaluate from committed revision
`4b28b6d` without relying on any dirty-worktree changes.
The `native-llvm-proof` derivation also evaluates from the pushed commit
`afbd957`. This checks the entrypoint, not the compiler build.

The second offline run reached `FindThreads` after the runtime-link fix.
`FindPackageHandleStandardArgs` took the extended branch for a legacy call:
a focused Redox probe showed that `list(FIND)` returned `-1` but numeric
`EQUAL` rejected it. CMake used `sscanf("%lg")` for that comparison, and the
pinned relibc scanner did not accept a leading sign. Captures:
`aspen3:/var/tmp/redox-llvm-proof-f4152/capture-round2/` and
`/var/tmp/redox-standalone-proof.sTfnGy6i/cmake-numeric/compare-capture/`.

With `strtod` for numeric operands, the patched CMake 3.31.0 passed the
focused QEMU/KVM check: `-1` and signed exponent comparisons succeeded,
nonnumeric input did not compare equal to zero, and the same legacy
`FindPackageHandleStandardArgs` signature accepted a found package. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/round4/numeric-capture/`.
This verifies the parser fix, not the full LLVM build.

The next guest run found Threads successfully and reached LLVM host detection.
It stopped producing serial output after GNU `config.guess` could not find
`sed` or identify the system, and the runner timed out. Capture and stopped
guest disk: `aspen3:/var/tmp/redox-llvm-proof-f4152/capture-round3/`.
The native recipe now passes `LLVM_HOST_TRIPLE=x86_64-unknown-redox`. Its
pinned LLVM patch skips the inference script only when a host triple is
already supplied. A host CMake smoke of the patched module passed with an
explicit Redox triple and with ordinary Linux host detection.

## Native install-media registration

The clean creator built the guest relibc, Python and `redoxfs-ar`, and the
4 GiB root-partition builder exited successfully. Snix then hit an OOM in
guest kernel page allocation while registering the image. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/media-fixed/clean-env-console.log`.
Output registration now bounds reference-scan memory and hashes NAR bytes
without retaining the archive in memory.
The pinned offline Cargo fixture passed all 35 local-build tests, including
references crossing a read boundary, plus both CLI NAR compatibility tests.
The latter check exact SHA-256, SHA-512 and archive size against the upstream
writer, and reject unsupported filesystem nodes.
The Nix host check (`checks.x86_64-linux.snix-test`) also passed: 660 passed,
0 failed, 1 ignored. Its protobuf build scripts now declare `prost`, and the
sandboxed Git tests have both `git` and its `which` lookup helper.
Capture: `/var/tmp/redox-standalone-proof.sTfnGy6i/round2/host-gate-verified.ElnKO4/host-test.log`.

## Snix build result streams

With streaming registration, the resumed creator finished both the 4 GiB
root partition and the GPT image. Export did not start: `snix build` mixed
the root archiver's progress with the output path. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/media-fixed/resumed-artifacts/`.

Snix now sends both builder streams to stderr and reserves stdout for
output paths. The focused QEMU/KVM smoke passed **2/2**: the `--file` build
returned one usable store path with both diagnostic lines on stderr, and
the piped invocation still gave its builder EOF. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/round3/focus3-capture/`.

A separate cold creator run with the stream fix finished the guest relibc,
CPython and `redoxfs-ar` prerequisites but reached its four-hour timeout before
export. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/round3/media-capture/`.
It is not a successful cold-run receipt.

A resumed creator then built and registered a 4,506,779,648-byte GPT image.
The TCP transfer ended 481 bytes short and did not produce a serial digest
receipt. The runner rejected it before firmware boot. Capture:
`/var/tmp/redox-standalone-proof.sTfnGy6i/media-exec-recovery/capture/`.
The complete guest image remained in the stopped creator's RedoxFS.

## Native install-media firmware boot

The resumed QEMU/KVM proof passed **6/6**. The creator had built and registered
the 4,506,779,648-byte GPT image in its store. It reported the path, length,
and SHA-256 using guest-built CPython. The host stopped the creator and read
the file from its RedoxFS partition without mounting or modifying the disk.
The extractor rejected an incorrect declared length before creating a file.
The extracted image matched the guest's digest and prepared generation manifest.

A separate VM attached only a copy of that image, used fresh OVMF with no
`-kernel`, and reached the serial login. It confirmed generation 1 and the
expected bootloader, kernel, and initfs. Capture and retained `redox.img`:
`/var/tmp/redox-standalone-proof.sTfnGy6i/media-offline/capture/`.
SHA-256: `2cc627d7bbc1303caa321d8403c6a9ae6d802f8cce3f872a153f9fc835e98228`.
This uses the guest-built image on a resumed creator disk, not a passing
cold creator run from a clean revision.

## Standalone VM generation boots

The working-tree flake template passed a four-boot QEMU/KVM smoke. `switch`
selected generation 1, and `run` booted it with a nonexistent `--flake`
argument, demonstrating that boot did not evaluate the config again. `test`
booted the changed configuration without selecting it, creating generation 2,
or creating a persistent disk. A second `switch` selected generation 2;
`run --persist` booted it and created its writable disk. `rollback` reselected
generation 1, and another `run` booted it without the generation 2 marker.

Capture: `/var/tmp/redox-standalone-proof.sTfnGy6i/`, with `boot-1.log`,
`test-2.log`, `run-2.log`, `rollback-1.log`, and `generations.json`. This
checks the local template changes; it is not a receipt for the published flake.

## Public graphical and headless launch checks

The literal public runners are exercised, not custom VMM commands. Capture
`/var/tmp/redox-self-hosting-captures/20261108-e2e-public-entrypoints-eb4dca57/`
records the re-check at clean commit `eb4dca57`:

- `nix run .` — GTK window on a private Xvfb display, boot to the Orbital login
  screen, login as `user`, then `echo graphical-entrypoint-ok` in the Orbital
  terminal; the command prints the expected output. Monitor `quit` exits 0.
  `login.png`, `desktop.png`, and `terminal.png` are retained with `graphical.log`.
- `nix run .#headless` — boot to the serial login, login as `user`, then
  `echo HEADLESS-ENTRYPOINT-OK` prints the expected output. Ctrl+C exits 130 and
  the host terminal attributes are restored (`headless-control.json`).

The earlier `20261106-e2e-public-entrypoints-295c2479` capture covers the same
runners before the toolchain/proxy changes; it remains a historical receipt.

## Proxy symlink descriptors

The proxy preserves `O_STAT`/`O_NOFOLLOW` on metadata-only opens and refreshes
`fstat` against the same object selected by the handle. Link descriptors must
not acquire their target's file type or size. Existing-link write/truncate
reopens use `O_WRONLY|O_SYMLINK|O_STAT|O_NOFOLLOW`: the native root ABI rejects
the write with EISDIR without both path-only and no-follow flags.

`proxy_namespace_test` test 10 creates file and directory links, checks their
exact targets and link metadata, then checks followed metadata and contents.
The same checks run inside the proxy and from its real parent filesystem.
Capture `20261106-proxy-symlink-sdk-write-after` passes all **10/10** namespace
cases and a separate active-proxy Snix build. Its metadata repair note records
the original index-path EROFS error; successful guest execution was not rerun.

Capture `20261106-ln-symlink-write-after` passes **6/6** root, Rust, unsandboxed
and default-proxy controls. Both `ln -s` and Rust links retain nonempty targets
and readable contents, verified again outside the proxy after the builder exits.
These focused results do not replace the complete native three-boot proof.
