# relibc patches, in application order. The host applies them to the pinned
# relibc in nix/pkgs/system/relibc.nix; native-kernel-rebuild-bundle.nix
# concatenates them into sources/relibc.patch for the guest's `git apply`.
[
  # Embedded relibc copies in DSOs need process, namespace, CWD and shared
  # userspace filetable state before constructors, including LOCAL symbols.
  ./patch-relibc-dso-runtime.patch
  ./patch-relibc-dso-environ.patch
  ./patch-relibc-environ-dso-init.patch
  # Pre-fault thread stack pages after mmap
  ./patch-relibc-prefault-stack.patch
  # Main thread gets 8MB mmap'd stack (kernel only gives ~8KB)
  ./patch-relibc-grow-main-stack.patch
  # abort() uses _exit(134) instead of ud2 instruction
  ./patch-relibc-abort-dso.patch
  # Add execvpe() for PATH search with explicit envp
  ./patch-relibc-execvpe.patch
  # ld_so argv UTF-8: to_string_lossy() instead of _exit(1)
  ./patch-relibc-ld-so-argv-utf8.patch
  # Replace futex-based CLONE_LOCK with AtomicI32 + sched_yield()
  ./patch-relibc-fork-lock.patch
  # child_hook reads fork_inner's stack-resident scratchpad after calling
  # close(), whose return address overwrites new_filetable_fd; snapshot first
  ./patch-relibc-fork-scratchpad.patch
  # Preserve the interrupted copy loop's RCX across signal selection.
  ./patch-relibc-signal-rcx.patch
  # Bootstrap local data GOT slots even without a libc.so dependency.
  ./patch-relibc-ld-so-self-got.patch
  # Embedded DSO constructors must not reset an existing worker's stack.
  ./patch-relibc-pthread-init-once.patch
  # strrchr/wcsrchr(s, 0) must return the terminator, not NULL (GNU patch's
  # safe.c computes strrchr(path, 0) - 1 and segfaulted on NULL).
  ./patch-relibc-strrchr-nul.patch
  # Embedded copies (librustc_driver.so) never initialized their signal
  # action table, so a fatal fault on their threads re-executed forever.
  ./patch-relibc-dso-signal-defaults.patch
  # Embedded copies grow the shared file table and environ; give every
  # copy ld.so's heap so one dlmalloc never frees another's chunks.
  ./patch-relibc-dso-shared-allocator.patch
  # A static program has no ld.so, so dl_iterate_phdr reported nothing and
  # libunwind found no PT_GNU_EH_FRAME: every C++ throw aborted. Report the
  # executable from AT_PHDR/AT_PHNUM, as musl does.
  ./patch-relibc-static-dl-iterate-phdr.patch
  # POSIX_SPAWN_* were 1..7 rather than distinct bits, so SETSIGMASK|SETPGROUP
  # read as SETSCHEDULER and posix_spawn hit its todo!() (ninja spawns every
  # command this way). SETPGROUP also ignored a zero pgroup and passed the
  # child's proc fd where procmgr's setpgid takes its pid.
  ./patch-relibc-spawn-flags.patch
  # ioctl() took a non-variadic `void *`, so C callers passing an integer
  # argument (CPython's fcntl.ioctl) failed to compile. Variadic, as glibc
  # and musl declare it.
  ./patch-relibc-ioctl-variadic.patch
  # sys/times.h declared times() but its module was never compiled, so every
  # caller (CPython's os.times) failed to link. It now fails with ENOSYS.
  ./patch-relibc-times.patch
]
