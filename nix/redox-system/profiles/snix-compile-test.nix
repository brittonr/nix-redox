# Focused snix self-compile test profile
#
# Boots the self-hosting image and runs only the snix self-compile checks.
# This avoids burning the full self-hosting timeout budget on the 70 earlier
# smoke tests before we even reach the self-compile phase.

{ pkgs, lib }:

let
  opt = name: if pkgs ? ${name} then [ pkgs.${name} ] else [ ];

  selfHosting = import ./self-hosting.nix { inherit pkgs lib; };

  testScript = ''
                        let PATH = "/nix/system/profile/bin:/bin:/usr/bin"
                        export PATH

                        echo ""
                        echo "========================================"
                        echo "  RedoxOS snix Self-Compile Test"
                        echo "========================================"
                        echo ""
                        echo "FUNC_TESTS_START"
                        echo ""

                        if exists -f /usr/src/snix-redox/build.nix
                          echo "FUNC_TEST:snix-src-present:PASS"
                        else
                          echo "FUNC_TEST:snix-src-present:FAIL:/usr/src/snix-redox/build.nix missing"
                        end

                        if exists -f /usr/src/snix-redox/sources/default.nix
                          echo "FUNC_TEST:snix-sources-present:PASS"
                        else
                          echo "FUNC_TEST:snix-sources-present:FAIL:/usr/src/snix-redox/sources/default.nix missing"
                        end

                        # The build fetches the pinned Snix checkout and every
                        # crate; wait for a DHCP address first.
                        /nix/system/profile/bin/bash -c '
                          address=""
                          for ((attempt = 0; attempt < 120; attempt++)); do
                            if [ -f /scheme/netcfg/ifaces/eth0/addr/list ]; then
                              address=$(cat /scheme/netcfg/ifaces/eth0/addr/list)
                              case "$address" in
                              "" | 0.0.0.0* | "Not configured"*) address="" ;;
                              *) break ;;
                              esac
                            fi
                            sleep 1
                          done
                          if [ -n "$address" ]; then
                            echo "FUNC_TEST:guest-network-address:PASS"
                          else
                            echo "FUNC_TEST:guest-network-address:FAIL:no DHCP address on eth0"
                          fi
                        '

                        if exists -f /nix/system/profile/bin/ld.lld
                          echo "FUNC_TEST:lld-exists:PASS"
                        else
                          echo "FUNC_TEST:lld-exists:FAIL:ld.lld missing from profile"
                        end

                        echo "--- snix self-compile: snix build --file ---"
                        /nix/system/profile/bin/bash -c '
                          export PATH=/nix/system/profile/bin:/bin:/usr/bin
                          export LD_LIBRARY_PATH=/nix/system/profile/lib:/usr/lib/rustc:/lib
                          export CARGO_HOME=/root/.cargo
                          export CARGO_BUILD_JOBS=1
                          export CARGO_INCREMENTAL=0
                          export RAYON_NUM_THREADS=4
                          export RUST_BACKTRACE=1
                          export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
                          export GIT_SSL_CAINFO=$SSL_CERT_FILE
                          # --source-mirror: pristine sources at 10.0.2.100 only.
                          if curl -sf -o /dev/null http://10.0.2.100/redox-source-mirror; then
                            export REDOX_SOURCE_MIRROR=http://10.0.2.100
                            echo "FUNC_TEST:guest-source-mirror:PASS"
                          fi
                          rm -f /tmp/.cc-wrapper-raw-args /tmp/.cc-wrapper-stderr /tmp/.cc-wrapper-shared-cmd /tmp/.cc-wrapper-last-err /tmp/snix-compile-output /tmp/snix-compile-err /tmp/snix-rustc.log 2>/dev/null
                          : > /tmp/snix-compile-output
                          : > /tmp/snix-compile-err
                          : > /tmp/snix-rustc.log

                          latest_progress() {
                            local last=""
                            while IFS= read -r line; do
                              case "$line" in
                                *"Compiling "*|*"Finished "*|*"Running "*|*"warning:"*|*"error:"*|*"build complete"*|*"[build-snix] rustc-progress"*)
                                  last="$line"
                                  ;;
                              esac
                            done < /tmp/snix-compile-err
                            printf "%s" "$last"
                          }

                          latest_rustc() {
                            local last=""
                            if [ ! -f /tmp/snix-rustc.log ]; then
                              return 0
                            fi
                            while IFS= read -r line; do
                              last="$line"
                            done < /tmp/snix-rustc.log
                            printf "%s" "$last"
                          }

                          PREV_ERR_BYTES=-1
                          STALLED_HEARTBEATS=0
                          DUMPED_STALL_STDERR=0

                          /bin/snix build --file /usr/src/snix-redox/build.nix > /tmp/snix-compile-output 2> /tmp/snix-compile-err &
                          SNIX_PID=$!
                          echo "[snix-compile] started pid=$SNIX_PID heartbeat=60s"

                          while kill -0 "$SNIX_PID" 2>/dev/null; do
                            sleep 60
                            if ! kill -0 "$SNIX_PID" 2>/dev/null; then
                              break
                            fi
                            OUT_BYTES=$(wc -c < /tmp/snix-compile-output 2>/dev/null)
                            ERR_BYTES=$(wc -c < /tmp/snix-compile-err 2>/dev/null)
                            if [ "$ERR_BYTES" = "$PREV_ERR_BYTES" ]; then
                              STALLED_HEARTBEATS=$((STALLED_HEARTBEATS + 1))
                            else
                              STALLED_HEARTBEATS=0
                            fi
                            PREV_ERR_BYTES="$ERR_BYTES"
                            LAST=$(latest_progress 2>/dev/null)
                            LAST_RUSTC=$(latest_rustc 2>/dev/null)
                            if [ -n "$LAST" ] && [ -n "$LAST_RUSTC" ]; then
                              echo "[snix-compile] heartbeat elapsed=''${SECONDS}s stdout=''${OUT_BYTES}B stderr=''${ERR_BYTES}B last=$LAST rustc=$LAST_RUSTC"
                            elif [ -n "$LAST" ]; then
                              echo "[snix-compile] heartbeat elapsed=''${SECONDS}s stdout=''${OUT_BYTES}B stderr=''${ERR_BYTES}B last=$LAST"
                            elif [ -n "$LAST_RUSTC" ]; then
                              echo "[snix-compile] heartbeat elapsed=''${SECONDS}s stdout=''${OUT_BYTES}B stderr=''${ERR_BYTES}B stalled=$STALLED_HEARTBEATS rustc=$LAST_RUSTC"
                            else
                              echo "[snix-compile] heartbeat elapsed=''${SECONDS}s stdout=''${OUT_BYTES}B stderr=''${ERR_BYTES}B stalled=$STALLED_HEARTBEATS"
                            fi
                            if [ "$STALLED_HEARTBEATS" -gt 0 ] && [ $((STALLED_HEARTBEATS % 5)) -eq 0 ]; then
                              echo "[snix-compile] sys-context snapshot"
                              cat /scheme/sys/context 2>/dev/null || true
                              echo "[snix-compile] sys-block snapshot"
                              cat /scheme/sys/block 2>/dev/null || true
                              echo "[snix-compile] stderr progress snapshot"
                              latest_progress 2>/dev/null || true
                              echo
                              if [ "$DUMPED_STALL_STDERR" = "0" ]; then
                                DUMPED_STALL_STDERR=1
                                echo "[snix-compile] stalled stderr dump begin"
                                cat /tmp/snix-compile-err 2>/dev/null || true
                                echo "[snix-compile] stalled stderr dump end"
                              fi
                            fi
                          done

                          wait "$SNIX_PID"
                          EXIT=$?
                          OUTPUT=$(cat /tmp/snix-compile-output 2>/dev/null)
                          printf "%s\n" "$OUTPUT" > /tmp/snix-compile-output
                          echo "snix-compile-exit=$EXIT"
                          echo "snix-compile-output=$OUTPUT"
                        '

                        /nix/system/profile/bin/bash -c '
                          OUTPUT=$(cat /tmp/snix-compile-output 2>/dev/null)
                          if [ -n "$OUTPUT" ] && [ -x "$OUTPUT/bin/snix" ]; then
                            echo "FUNC_TEST:snix-compile:PASS"
                            case "$OUTPUT" in
                              /nix/store/*) echo "  output in store: $OUTPUT" ;;
                              *) echo "  WARNING: output not in /nix/store: $OUTPUT" ;;
                            esac
                          else
                            echo "FUNC_TEST:snix-compile:FAIL:exit or no binary at $OUTPUT/bin/snix"
                            echo "=== snix build stderr ==="
                            cat /tmp/snix-compile-err 2>/dev/null
                            echo "=== cc-wrapper-raw-args ==="
                            cat /tmp/.cc-wrapper-raw-args 2>/dev/null
                            echo "=== cc-wrapper-stderr (lld errors) ==="
                            cat /tmp/.cc-wrapper-stderr 2>/dev/null
                            echo "=== cc-wrapper-last-err ==="
                            cat /tmp/.cc-wrapper-last-err 2>/dev/null
                            echo "=== end stderr ==="
                          fi
                        '

                        /nix/system/profile/bin/bash -c '
                          OUTPUT=$(cat /tmp/snix-compile-output 2>/dev/null)
                          SNIX_BIN="$OUTPUT/bin/snix"

                          if [ -x "$SNIX_BIN" ]; then
                            echo "FUNC_TEST:snix-binary-exists:PASS"

                            "$SNIX_BIN" --version > /tmp/snix-selfbuilt-out 2>/tmp/snix-selfbuilt-err
                            if [ $? -eq 0 ]; then
                              echo "FUNC_TEST:snix-binary-runs:PASS"
                              cat /tmp/snix-selfbuilt-out
                            else
                              echo "FUNC_TEST:snix-binary-runs:FAIL:exit $?"
                              cat /tmp/snix-selfbuilt-err
                            fi

                            EVAL_RESULT=$("$SNIX_BIN" eval --expr "1 + 1" 2>/tmp/snix-selfbuilt-eval-err)
                            if [ $? -eq 0 ] && [ "$EVAL_RESULT" = "2" ]; then
                              echo "FUNC_TEST:snix-eval-works:PASS"
                            else
                              echo "FUNC_TEST:snix-eval-works:FAIL:expected 2, got $EVAL_RESULT"
                              cat /tmp/snix-selfbuilt-eval-err
                            fi
                          else
                            echo "FUNC_TEST:snix-binary-exists:FAIL:binary not produced"
                            echo "FUNC_TEST:snix-binary-runs:FAIL:no binary"
                            echo "FUNC_TEST:snix-eval-works:FAIL:no binary"
                          fi
                        '

                        echo "--- source-rebuild-after-compile ---"
                        /nix/system/profile/bin/bash -c '
                          rm -rf /tmp/snix-build-* 2>/dev/null || true
                          CFGDIR=/tmp/sr-after-compile
                          rm -rf "$CFGDIR"
                          mkdir -p "$CFGDIR/generations"
                          cat > "$CFGDIR/packages.nix" << '"'"'PKGNIX'"'"'
{
  hello-source = derivation {
    name = "hello-source";
    builder = "/nix/system/profile/bin/bash";
    args = ["-c" "/bin/mkdir -p $out/bin; echo hello-from-source > $out/bin/hello-source"];
    system = "x86_64-unknown-redox";
  };
}
PKGNIX
                          cat > "$CFGDIR/configuration.nix" << '"'"'CFGNIX'"'"'
{
  packageSources = "/tmp/sr-after-compile/packages.nix";
}
CFGNIX
                          cp /etc/redox-system/manifest.json "$CFGDIR/manifest.json"
                          /bin/snix system rebuild --source \
                            --config "$CFGDIR/configuration.nix" \
                            --manifest "$CFGDIR/manifest.json" \
                            --gen-dir "$CFGDIR/generations" &
                          PID=$!
                          N=0
                          while kill -0 $PID 2>/dev/null && [ $N -lt 30 ]; do sleep 10; N=$((N+1)); done
                          if kill -0 $PID 2>/dev/null; then
                            echo "FUNC_TEST:source-rebuild-after-compile:FAIL:hang"
                            echo "=== sys context ==="
                            cat /scheme/sys/context 2>/dev/null
                            kill -9 $PID 2>/dev/null
                          else
                            wait $PID
                            EXIT=$?
                            if [ $EXIT -eq 0 ]; then
                              echo "FUNC_TEST:source-rebuild-after-compile:PASS"
                            else
                              echo "FUNC_TEST:source-rebuild-after-compile:FAIL:exit=$EXIT"
                            fi
                          fi
                        '

                        echo ""
                        echo "FUNC_TESTS_COMPLETE"
                      '';
in
selfHosting
// {
  "/boot" = (selfHosting."/boot" or { }) // {
    diskSizeMB = 16384;
  };

  "/services" = (selfHosting."/services" or { }) // {
    startupScriptText = testScript;
  };

  "/environment" = selfHosting."/environment" // {
    systemPackages = builtins.filter (
      p: !(pkgs ? userutils && toString p == toString pkgs.userutils)
    ) (selfHosting."/environment".systemPackages or [ ])
    ++ opt "strace-redox";
  };

  "/filesystem" = (selfHosting."/filesystem" or { }) // {
    extraPaths =
      (
        if selfHosting ? "/filesystem" && selfHosting."/filesystem" ? extraPaths then
          selfHosting."/filesystem".extraPaths
        else
          [ ]
      )
      ++ (
        if pkgs ? snix-source-bundle then
          [
            {
              source = pkgs.snix-source-bundle;
              target = "usr/src/snix-redox";
            }
          ]
        else
          [ ]
      );
  };

  # The Snix recipes fetch pinned sources and crates over QEMU's user-mode network.
  "/networking" = (selfHosting."/networking" or { }) // {
    enable = true;
    mode = "auto";
    dns = [ "10.0.2.3" ];
    defaultRouter = "10.0.2.2";
  };
}
