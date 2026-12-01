# dso-fault-test: fatal faults and heap sharing across embedded relibc copies
#
# librustc_driver.so statically links relibc, so a dynamically linked rustc
# process runs three relibc copies: ld.so (also libc.so), the executable's and
# the shared object's. This fixture reproduces that layout with a tiny
# executable and a shared object that embeds libc.a behind a `local: *`
# version script, exactly like the toolchain's Rust dylibs.
#
# Regressions covered:
#   - A fatal fault on a thread created by the embedded copy must terminate the
#     process. Its signal action table used to stay zeroed, which reads as a
#     handled signal with a null handler, so the fault re-executed forever.
#   - All copies must allocate from one heap. The copies share the userspace
#     file table and environ; with one dlmalloc per copy, growing the shared
#     file table from another copy corrupted the owning heap.
#
# The runner re-executes itself once per case, waits with a timeout, and
# prints FUNC_TEST lines. The package ships its own ld.so so it also runs on
# images without the self-hosting sysroot.

{
  pkgs,
  lib,
  redoxTarget,
  relibc,
  stubLibs,
}:

let
  relibcDir = "${relibc}/${redoxTarget}";
  clangBin = "${pkgs.llvmPackages.clang-unwrapped}/bin/clang";

  probeSrc = pkgs.writeText "dso-fault-probe.c" ''
    #include <fcntl.h>
    #include <pthread.h>
    #include <stdint.h>
    #include <stdlib.h>
    #include <unistd.h>

    static void *touch(void *address) {
        *(volatile uint64_t *)address = 1;
        return NULL;
    }

    /* Fault on a thread created by this object's own relibc copy. */
    int dso_probe_thread_fault(uintptr_t address) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, touch, (void *)address) != 0) {
            return -1;
        }
        pthread_join(thread, NULL);
        return 0;
    }

    void *dso_probe_malloc(size_t size) {
        return malloc(size);
    }

    void dso_probe_free(void *pointer) {
        free(pointer);
    }

    /* Hold `count` descriptors at once so this copy grows the shared file table. */
    int dso_probe_cycle_fds(int count) {
        int fds[256];
        if (count > 256) {
            count = 256;
        }
        int opened = 0;
        for (; opened < count; opened++) {
            fds[opened] = open("/scheme/null", O_RDONLY);
            if (fds[opened] < 0) {
                break;
            }
        }
        for (int i = 0; i < opened; i++) {
            close(fds[i]);
        }
        return opened;
    }
  '';

  mainSrc = pkgs.writeText "dso-fault-test.c" ''
    #include <fcntl.h>
    #include <signal.h>
    #include <stdint.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/wait.h>
    #include <time.h>
    #include <unistd.h>

    int dso_probe_thread_fault(uintptr_t address);
    void *dso_probe_malloc(size_t size);
    void dso_probe_free(void *pointer);
    int dso_probe_cycle_fds(int count);

    /* Non-canonical: the store raises #GP, as in the observed rustc fault. */
    #define NONCANONICAL ((uintptr_t)0x0001000000000000ULL)
    /* Unmapped page zero: the store raises #PF. */
    #define UNMAPPED ((uintptr_t)0x10)
    #define FAULT_SURVIVED 42
    #define TIMEOUT_TICKS 100 /* 100 ms each */

    static int cycle_fds(int count) {
        int fds[256];
        int opened = 0;
        for (; opened < count && opened < 256; opened++) {
            fds[opened] = open("/scheme/null", O_RDONLY);
            if (fds[opened] < 0) {
                break;
            }
        }
        for (int i = 0; i < opened; i++) {
            close(fds[i]);
        }
        return opened;
    }

    /* Allocate from both copies, write patterns, verify, free. */
    static int churn(unsigned seed) {
        enum { N = 128 };
        unsigned char *blocks[N];
        size_t sizes[N];
        for (int i = 0; i < N; i++) {
            seed = seed * 1103515245u + 12345u;
            sizes[i] = 16 + (seed >> 8) % 6000;
            blocks[i] = (i & 1) ? dso_probe_malloc(sizes[i]) : malloc(sizes[i]);
            if (blocks[i] == NULL) {
                return 0;
            }
            memset(blocks[i], i & 0xff, sizes[i]);
        }
        int ok = 1;
        for (int i = 0; i < N; i++) {
            for (size_t j = 0; j < sizes[i]; j++) {
                if (blocks[i][j] != (unsigned char)(i & 0xff)) {
                    ok = 0;
                    break;
                }
            }
            if (i & 1) {
                dso_probe_free(blocks[i]);
            } else {
                free(blocks[i]);
            }
        }
        return ok;
    }

    static int run_case(const char *mode) {
        if (strcmp(mode, "dso-thread-gp") == 0) {
            dso_probe_thread_fault(NONCANONICAL);
            return FAULT_SURVIVED;
        }
        if (strcmp(mode, "dso-thread-segv") == 0) {
            dso_probe_thread_fault(UNMAPPED);
            return FAULT_SURVIVED;
        }
        if (strcmp(mode, "main-gp") == 0) {
            *(volatile uint64_t *)NONCANONICAL = 1;
            return FAULT_SURVIVED;
        }
        if (strcmp(mode, "shared-heap") == 0) {
            /* Pin both neighbours so the freed chunk cannot coalesce. */
            void *before = malloc(200);
            void *freed = malloc(200);
            void *after = malloc(200);
            free(freed);
            void *reused = dso_probe_malloc(200);
            int same = reused == freed;
            if (!same) {
                fprintf(stderr, "exe freed %p, shared object got %p\n", freed, reused);
            }
            dso_probe_free(reused);
            free(before);
            free(after);
            return same ? 0 : 1;
        }
        if (strcmp(mode, "fd-table-heap") == 0) {
            for (unsigned round = 0; round < 20; round++) {
                if (dso_probe_cycle_fds(200) != 200 || cycle_fds(200) != 200) {
                    fprintf(stderr, "could not hold 200 descriptors\n");
                    return 2;
                }
                if (!churn(round + 1)) {
                    fprintf(stderr, "heap pattern mismatch in round %u\n", round);
                    return 1;
                }
            }
            return 0;
        }
        fprintf(stderr, "unknown case %s\n", mode);
        return 2;
    }

    /* Returns 1 if the child finished, filling *status; 0 if it was killed on timeout. */
    static int wait_with_timeout(pid_t pid, int *status) {
        for (int tick = 0; tick < TIMEOUT_TICKS; tick++) {
            if (waitpid(pid, status, WNOHANG) == pid) {
                return 1;
            }
            nanosleep(&(struct timespec){ .tv_sec = 0, .tv_nsec = 100000000 }, NULL);
        }
        kill(pid, SIGKILL);
        waitpid(pid, status, 0);
        return 0;
    }

    static int check(const char *self, const char *mode, int expect_fault) {
        pid_t pid = fork();
        if (pid < 0) {
            printf("FUNC_TEST:dso-fault-%s:FAIL:fork\n", mode);
            return 0;
        }
        if (pid == 0) {
            execl(self, self, mode, (char *)NULL);
            _exit(127);
        }
        int status = 0;
        if (!wait_with_timeout(pid, &status)) {
            printf("FUNC_TEST:dso-fault-%s:FAIL:still running after %d s, killed\n",
                   mode, TIMEOUT_TICKS / 10);
            return 0;
        }
        int exited = WIFEXITED(status);
        int code = exited ? WEXITSTATUS(status) : -1;
        int pass = expect_fault ? !(exited && (code == 0 || code == FAULT_SURVIVED))
                                : (exited && code == 0);
        if (pass) {
            printf("FUNC_TEST:dso-fault-%s:PASS\n", mode);
        } else {
            printf("FUNC_TEST:dso-fault-%s:FAIL:status=%#x\n", mode, status);
        }
        printf("  %s: status=%#x exited=%d code=%d signaled=%d signal=%d\n", mode, status,
               exited, code, WIFSIGNALED(status), WIFSIGNALED(status) ? WTERMSIG(status) : 0);
        fflush(stdout);
        return pass;
    }

    int main(int argc, char **argv) {
        if (argc == 2) {
            return run_case(argv[1]);
        }
        int ok = 1;
        ok &= check(argv[0], "main-gp", 1);
        ok &= check(argv[0], "dso-thread-gp", 1);
        ok &= check(argv[0], "dso-thread-segv", 1);
        ok &= check(argv[0], "shared-heap", 0);
        ok &= check(argv[0], "fd-table-heap", 0);
        return ok ? 0 : 1;
    }
  '';

  cc = lib.escapeShellArgs [
    clangBin
    "--target=${redoxTarget}"
    "-D__redox__"
    "-nostdlibinc"
    "-isystem"
    "${relibcDir}/include"
    "-O1"
  ];
  lld = "${pkgs.llvmPackages.lld}/bin/ld.lld";

  # Same libraries and order the toolchain's dynamic link wrapper uses.
  libs = lib.escapeShellArgs [
    "-L${relibcDir}/lib"
    "-L${stubLibs}/lib"
    "-l:libc.a"
    "-l:libpthread.a"
    "-lgcc"
    "${relibcDir}/lib/crtn.o"
  ];
in
pkgs.runCommand "dso-fault-test" { }
  ''
    mkdir -p $out/bin $out/lib
    cp ${relibcDir}/lib/ld64.so.1 $out/lib/ld64.so.1

    ${cc} -fPIC -c ${probeSrc} -o probe.o
    ${cc} -c ${mainSrc} -o main.o

    cat > probe.map <<'EOF'
    {
      global: dso_probe_*;
      local: *;
    };
    EOF

    ${lld} -shared \
      ${relibcDir}/lib/crti.o probe.o ${libs} \
      --version-script=probe.map -soname libdsoprobe.so \
      -o $out/lib/libdsoprobe.so

    ${lld} \
      ${relibcDir}/lib/crt0.o ${relibcDir}/lib/crti.o main.o \
      -L$out/lib -ldsoprobe ${libs} \
      --dynamic-linker=$out/lib/ld64.so.1 \
      --export-dynamic \
      -rpath $out/lib \
      -o $out/bin/dso-fault-test
  ''
