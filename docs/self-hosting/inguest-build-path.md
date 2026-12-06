# In-guest build path

This records the decision for [#43](https://github.com/brittonr/nix-redox/issues/43):
nix-redox keeps one guest-native build graph and feeds it from pinned sources.
The host produces the seed image; later builds run in the guest.

## Rebuild and reboot on Redox

Start with the x86_64 UEFI `redox-native-seed` disk image. An already-built
image can be written to boot media without NixOS; to produce the initial
image from this checkout, run `nix build .#redox-native-seed` on a Linux Nix
builder. The seed includes Snix, the toolchain, the native source bundle,
and a `systemSource` in `/etc/redox-system/configuration.nix`.

On Redox, edit `/etc/redox-system/configuration.nix` and run as root:

```sh
snix system rebuild --dry-run
snix system rebuild
snix system generations
snix system boot NEW_GENERATION --esp /scheme/disk.DEVICE/0p0
```

Replace `NEW_GENERATION` with the active generation ID and the ESP example
with the **verified, unmounted FAT32 EFI partition** on your boot disk, not
the whole disk. The command checks the staged kernel and initfs before
installing the active generation's EFI executable. Reboot only after it
succeeds. To roll back on the same disk, run
`snix system switch-generation OLD_GENERATION`, then
`snix system boot OLD_GENERATION --esp /scheme/disk.DEVICE/0p0` and reboot.

ESP installation replaces the existing `EFI/BOOT/BOOTX64.EFI` fallback
entry. It does not change firmware boot entries or support other EFI paths.
The installer stages and reads back the replacement before publishing it;
power-loss durability depends on the disk backend. Keep recovery media.
If EFI installation fails, restore the previous generation before rebooting.

## Decision

Option 1: grow the native graph in `nix/pkgs/infrastructure/native-system-build.nix`.
The native graph already builds the kernel, bootloader, initfs tools, `base`
(every driver and daemon), `bootstrap`, `ion`, `redoxfs`, `netutils`,
`userutils`, initfs, `/etc` and the generation with the seed compiler, and it
shares the init-script, PCI and initfs renderers with the host module system.

- Option 2, a Redox package set in the flake, needs a Redox stdenv equivalent and
  a port of every package before it can produce a bootable image.
- Option 3, shared package data, is the long-term deduplication path, but it is a
  large refactor of `nix/pkgs` and does not unblock a guest build sooner.
- The native graph is exercised by `native-rebuild-test`, `kernel-rebuild-test`
  and `self-hosting-test`; extending it keeps one tested path.

The kernel, bootloader, initfs tools, `base`, `bootstrap`, `relibc`, libc++,
ninja, CPython, `ion`, `redoxfs`, `netutils`, `userutils` and Snix sources are
prepared in the guest. The images carry only recipes, unified patches, the
repository's lock files and `pins.json`, which
takes the Git revisions and NAR hashes from `flake.lock` and the pin files
beside it (`nix/pkgs/infrastructure/native-sources/`). During a rebuild Snix:

- fetches the pinned trees with `git` over HTTPS and applies the patches with
  `git apply` (seeds before relibc's `strrchr` fix crash GNU `patch`);
- downloads the nightly toolchain's unmodified `rust-src` component;
- downloads the LLVM 21.1.2 release tarballs of libc++, libc++abi and
  libunwind and the LLVM libc headers libc++ includes (`llvm-pin.nix`), and
  the ninja and CPython release tarballs nixpkgs builds (`ninja-pin.nix`,
  `cpython-pin.nix`);
- downloads every crates.io dependency from the `Cargo.lock` files, verifying
  each against its lock checksum, and fetches git dependencies at their locked
  commits;
- builds `snix-protos`, a pure-Rust (protox) replacement for `protoc`, and
  writes Snix's protobuf descriptor sets with it.

The guest therefore needs network access and CA roots during a rebuild.
The native initfs uses only guest-built packages: `base`, `bootstrap` (with
`-Z build-std` from that `rust-src`), `ion`, `redoxfs`, `netutils` and
`userutils`; the system source bundle carries no host-built packages. The
generation's package profile still lists the seed's own packages, whose
sources are prepared when producing the seed. Moving those into Redox is the
rest of #33.

The native graph also builds relibc from its pinned source, submodules and the
host's patch series, with the seed's rustc (`-Z build-std`), clang, make and
cbindgen. It links a static and a dynamic C hello and a Rust hello (the seed's
std) against that relibc, runs them while building and again after the
rebuild, and links the proof into the generation as `native-relibc-proof`.
Everything else still links against the seed's sysroot.

It builds libc++, libc++abi and libunwind against that relibc with the seed's
clang. The seed has cmake but not the Python LLVM's runtimes build requires,
so the recipe writes out the steps that build runs for the host recipe
(`nix/pkgs/userspace/libcxx-redox.nix`): its compile commands, archive order,
configured headers and install layout. Run on the host with the host's clang
and the host build's directory path, the recipe's output is byte-identical to
the host's libc++. A C++
hello (iostream, `std::string`, an exception) links statically and
dynamically against the guest libc++ and relibc, runs while building and after
the rebuild, and is linked into the generation as `native-libcxx-proof`.
Catching that exception in the static program needs relibc's
`patch-relibc-static-dl-iterate-phdr.patch`: without ld.so, relibc's
`dl_iterate_phdr` reported no objects, so libunwind found no
`PT_GNU_EH_FRAME` and every throw aborted.

It builds ninja 1.13.2 (nixpkgs' release, with nixpkgs' patch that runs
commands with `sh` from `PATH`, plus `ninja-redox.patch`: relibc has no
`getloadavg`) with the seed's clang against the guest libc++ and relibc. The
seed has no Python for `configure.py`, so the recipe writes out its build for
a POSIX platform: its release cflags, source list (no `browse`) and link. The
proof, linked into the generation as `native-ninja-proof`, checks
`ninja --version` and builds a three-step `build.ninja` (compile, link and
run a C program against the guest relibc), then reruns it with nothing to do,
while building and after the rebuild. Ninja spawns every command with
`posix_spawn`; relibc's `patch-relibc-spawn-flags.patch` gives its
`POSIX_SPAWN_*` flags distinct bits (`SETSIGMASK|SETPGROUP` read as
`SETSCHEDULER`, an unimplemented path) and makes `SETPGROUP` set the child's
group, a new one for a zero `pgroup`. It waits on the commands' pipes with
`pselect`, which relibc implements with the kernel's `event` scheme, so Snix's
build sandbox now includes `event` (it only creates the caller's own queue,
over descriptors in the caller's own file table); without it every `poll`,
`select` and `epoll` in a build failed with `ENODEV`. Ninja dates each command
by rewriting its empty `.ninja_lock` and records that time for the outputs;
redoxfs left the mtime of a file reopened with `O_TRUNC` unchanged when its
size did not change (`redoxfs-truncate-mtime.patch`), so every edge after the
first looked older than its inputs and reran. The build sandbox's file proxy
also reported times without nanoseconds; it now passes them through.

It builds CPython 3.13.12 (nixpkgs' python3 release with nixpkgs' patches and
`cpython-redox.patch`) with the seed's clang against the guest relibc, linked
statically with every module configure enables for Redox built in. The seed
has no sed, awk or Python for `configure` and the Makefile, so
`native-sources/cpython/` carries what a host run of configure for
`x86_64-unknown-redox` writes against the host's relibc (the guest relibc's
sources and patches): `pyconfig.h`, the built-in module table
`Modules/config.c`, and `steps`, the Makefile's compile, archive, link and
freeze commands for `Programs/_freeze_module` and `python`, which the recipe
runs in order. The frozen modules come from the C freezer it has just linked
rather than from a build Python (the code objects are equal). Run on the host
with the host's clang, the recipe's interpreter is byte-identical, apart from
debug information, to the host Makefile's build linked in the same order.
`zlib`, `_bz2`, `_lzma`, `_ssl`, `_hashlib`, `_ctypes`, `_sqlite3`, `readline`,
`_curses`, `_dbm`, `_gdbm`, `_uuid`, `_tkinter` and `_multiprocessing` are
missing (no library or relibc support); the standard library is installed
without its tests and without `_sysconfigdata`. The proof, linked into the
generation as `native-cpython-proof`, runs `python3 -c` printing a computed
value, imports `math`, `_struct` and `select` (a `select` over a pipe), runs
python3 as a `subprocess` child and runs a script over `re`, `collections`,
`json` and `hashlib`, while building and after the rebuild. relibc's
`patch-relibc-ioctl-variadic.patch` declares `ioctl` variadic, as glibc and
musl do (`fcntl.ioctl` passes an integer), and `patch-relibc-times.patch`
compiles `times()`, which `sys/times.h` declared but nothing defined; it fails
with `ENOSYS`, as Redox accounts no per-process CPU time. `cpython-redox.patch`
adds the Redox host to configure, includes `<sys/select.h>` in the select
module (relibc's `<sys/types.h>` does not) and names relibc's
`RLIMIT_NLIMITS` as `RLIM_NLIMITS`.

The opt-in `llvm.nix` recipe stages the pinned Redox LLVM fork, uses guest-built
Ninja and CPython, and retains `llvm-config`, headers and static libraries for
Rust bootstrap. Its preflight exercises CMake file operations and subprocess
execution. The seed's CMake 3.31.0 now uses libuv's POSIX poll backend rather
than process and filesystem stubs. A focused Redox VM probe verified file
write, copy, hard and symbolic links, and captured a child process's exit
status, stdout and stderr. LLVM itself is not part of the default native rebuild.
The generated CMake toolchain file initializes the C and C++ runtime libraries
for the main build and its isolated `try_compile` projects. LLVM configures as
a native build, so TableGen runs inside the same guest build tree.

Run the focused LLVM proof with a pinned source mirror. It builds the compiler,
linker and `llvm-config` in the guest and uses them to compile, link and run C
and C++ programs. The LLVM mirror adds the host pin's sparse source archive;
the guest checks its unpacked NAR hash without fetching the fork's Git history.

```sh
nix run .#native-llvm-source-mirror -- /var/tmp/redox-llvm-mirror
nix run .#native-llvm-proof -- --source-mirror /var/tmp/redox-llvm-mirror --verbose
```

The opt-in `/usr/src/nix-redox/create-install-media.nix` recipe accepts a
prepared root tree, partition sizes, and the selected bootloader, kernel and
initfs. It formats and populates a FAT32 ESP, archives the root tree with
`redoxfs-ar`, and assembles a new GPT image without opening the booted disk.
The caller supplies the complete system closure, generation manifest and
matching `/usr/lib/boot` copies in the root tree. The host prepares that
generation fixture; Redox creates the ESP, archives the root, and writes the
GPT image. The proof extracts the completed file from the stopped creator
and checks its declared length and SHA-256 before booting a copy under fresh
OVMF without `-kernel`. The resumed proof reached the serial login with
the expected generation and boot components. See the
[firmware boot receipt](proof-artifacts.md#native-install-media-firmware-boot).

## Scope

Built in the guest:

- kernel and UEFI bootloader;
- initfs tools, `base`, `bootstrap`, `ion`, `redoxfs`, `netutils` and
  `userutils` for the initfs, initfs archive, `/etc`,
  init scripts, PCI configuration;
- relibc (headers, CRT objects, `libc.a`, `libc.so` and `ld64.so.1`),
  libc++ (`libc++.a`, `libc++abi.a`, `libunwind.a`, headers and modules),
  ninja and CPython (`python3` and its standard library), not yet used by the
  rest of the graph;
- the system generation and its package profile;
- Snix from a nix-redox checkout, plus source packages selected by
  `snix system rebuild --source`;
- the fallback EFI executable can be installed by the guest, and the opt-in
  media recipe can assemble a fresh GPT disk for a prepared generation.

Host-only outputs remain the QEMU and Cloud Hypervisor runners, browser assets
and WASM engines, binary-cache publishing, and the initial seed image.

## Representative output: Snix

1. The image stages the checkout at `/usr/src/snix-redox`, including the
   vendored crates and `build.nix`.
2. The seed `/bin/snix` builds it:

   ```sh
   /bin/snix build --file /usr/src/snix-redox/build.nix
   ```

   The output is `/nix/store/<hash>-snix-self-compiled/bin/snix`.
3. A guest source package copies that binary into a package:

   ```nix
   {
     snix = derivation {
       name = "snix";
       builder = "/nix/system/profile/bin/bash";
       args = [ "-c" "/bin/mkdir -p $out/bin; /bin/cp /nix/store/<hash>-snix-self-compiled/bin/snix $out/bin/snix; /bin/chmod +x $out/bin/snix" ];
       system = "x86_64-unknown-redox";
     };
   }
   ```

   The package file must contain a literal `$out` and pass `$out` in `args`;
   expanding it in the host-generated file makes the builder exit 0 without
   producing an output.
4. `snix system rebuild --source` evaluates the package, switches a generation,
   and the test replaces `/bin/snix` with the installed binary.
5. The installed binary runs the next source rebuild. The opt-in
   `snix-second-build-test` also has it build Snix again.

Evidence: `self-hosting-test` 90/90 and `snix-second-build-test` (one additional
proof test). `snix-install-test` covers the source-package name and `args`
contract directly.

## Source and patch agreement

`nix/pkgs/infrastructure/snix-combined-src.nix` is the single Snix source tree
for the host cross-build, host unit tests, and the guest bundle. The upstream
patches live in `snix-upstream-source.nix`, so both paths consume the same
patched crates.

`nix build .#checks.x86_64-linux.snix-source-agreement` fails if the guest
bundle's combined tree differs from the host tree. `relibc-source-agreement`
fails if `git apply` of the host's relibc patch series gives a different tree
from the host's, or if relibc's Makefile or build scripts change under the
guest recipe that writes their steps out. `libcxx-source-agreement` fails if
the LLVM release trees and libc headers with `llvm-runtimes.patch` differ
from the host's fork after its recipe's source edits, or if the runtimes
build files or the host recipe's phases change. `ninja-source-agreement` fails
if nixpkgs' ninja leaves `ninja-pin.nix`'s release, if its `configure.py`
changes under the guest recipe, or if the guest's patched tree without
`ninja-redox.patch` differs from nixpkgs' patched source.
`cpython-source-agreement` fails if nixpkgs' python3 leaves `cpython-pin.nix`'s
release, if the guest's patched tree without `cpython-redox.patch` differs
from nixpkgs' patched source, or if configure for `x86_64-unknown-redox`, run
against the host's relibc, writes a different `pyconfig.h`,
`Modules/config.c` or build `steps` from `native-sources/cpython/` (its
`generated` attribute holds the files to review and copy). The kernel builder
assembles trampolines with the seed's native NASM. The native graph does not
yet rebuild every stage0 tool or userspace package.
