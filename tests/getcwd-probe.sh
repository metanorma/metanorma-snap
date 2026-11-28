#!/usr/bin/env bash
# getcwd-probe.sh — round 2 diagnostics for the acceptance failure
#   Errno::ERANGE - getcwd
# at sassc-embedded embedded.rb:96 File.absolute_path('stdin') <- isodoc
# css.rb compile_scss, in a Metanorma::Util::WorkersPool worker thread.
#
# Round 1 (commit 64d83be) established:
#   * the failing getcwd NEVER reaches the kernel — strace shows every
#     getcwd syscall succeeding (= 27, "/home/runner/mn-acceptance") and
#     zero ERANGE lines, on BOTH arches, while the raise happens
#   * the failure is race-sensitive: unstraced only amd64 failed
#     (run 46161778399); under root strace BOTH arches reproduce it
#   * there is no LD_PRELOAD shim in play: the interpose family is
#     whole-archived INTO the runtime exe (it exports getcwd/chdir and
#     the tfs_preload route symbols); the embedded unit is the v2.8.85
#     link unit, whose getcwd arm answers the RECORDED VIRTUAL cwd
#     (thread-local, set only by the interposed chdir into a VFS dir)
#     with no syscall and returns ERANGE when size < len+1
# => round 2 observes the virtual cwd directly.
#
# Legs:
#   A0/A1 recon + store discovery
#   B0    handoff capture (strace -v execve + /proc poll)
#   E     C getcwd probe build + unconfined baseline + deleted-cwd control
#   R-Q   quick RUBYOPT battery via `metanorma version`: exercises the
#         virtual-cwd arm on purpose (VFS chdir -> getwd -> back) in main
#         and fresh threads, plus a sassc render, then exit!s
#   C0    the failing compile under light root strace (round-1 anchor)
#   R-A   the same compile with RUBYOPT-injected monkeypatches logging
#         every Dir.chdir and dumping thread/proc/libc state on ERANGE
#         (under the same light strace)
#   R-B   the compile with gdb attached to the ruby exe, breaking on the
#         exe's tfs_preload::route::vfs_chdir_target / set_virtual_cwd
#         symbols — the native provenance of the recorded virtual cwd
#   F     exe symbol surface (nm addresses for the gdb symbols)
#
# Failure-tolerant throughout. Output -> $PROBE_OUT (default ./probe-out).

set -uo pipefail

PROBE_OUT="${PROBE_OUT:-$PWD/probe-out}"
mkdir -p "$PROBE_OUT"
SUMMARY="$PROBE_OUT/summary.txt"
: > "$SUMMARY"

ACCEPT_DIR="$HOME/mn-acceptance"
WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
RUNNER_USER="$(id -un)"
SNAP_HOME_BASE="$HOME/snap/metanorma"
ARCH="$(uname -m)"

say()  { printf '\n=== %s ===\n' "$*"; printf '\n=== %s ===\n' "$*" >> "$SUMMARY"; }
note() { printf '[probe] %s\n' "$*"; printf '[probe] %s\n' "$*" >> "$SUMMARY"; }

runleg() {
  local name="$1" tmo="$2"; shift 2
  note "+ [$name] $*"
  timeout "$tmo" "$@" > "$PROBE_OUT/$name.log" 2>&1
  local rc=$?
  note "  [$name] rc=$rc"
  return 0
}

say "A0 host recon"
{
  echo "date: $(date -u +%FT%TZ)"
  uname -a
  echo "pagesize: $(getconf PAGESIZE)"
  echo "libc: $(getconf GNU_LIBC_VERSION 2>/dev/null)"
  snap version 2>&1
  echo "ptrace_scope: $(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || echo n/a)"
  echo "gdb: $(command -v gdb || echo MISSING)"
  echo "strace: $(command -v strace || echo MISSING)"
  echo "gcc: $(command -v gcc || echo MISSING)"
} > "$PROBE_OUT/a0-recon.log" 2>&1
head -8 "$PROBE_OUT/a0-recon.log" >> "$SUMMARY"

say "A1 store discovery"
STORE=""
for cand in "$SNAP_HOME_BASE/current/tebako" "$SNAP_HOME_BASE"/x*/tebako "$SNAP_HOME_BASE"/[0-9]*/tebako; do
  if [ -d "$cand" ]; then STORE="$(readlink -f "$cand")"; break; fi
done
EXE="" ENV_IMG="" PAYLOAD=""
if [ -n "$STORE" ]; then
  find "$STORE" -maxdepth 3 | sort > "$PROBE_OUT/a1-store-tree.log" 2>&1
  EXE=$(find "$STORE/runtimes" -maxdepth 2 -type f -name 'tebako-runtime-*' -perm -u=x 2>/dev/null | sort -V | tail -1)
  ENV_IMG=$(find "$STORE/runtimes" -maxdepth 2 -type f -name '*.tfs' 2>/dev/null | sort -V | tail -1)
  PAYLOAD=$(find "$STORE/payloads/metanorma" -maxdepth 2 -type f -name '*.tfs' 2>/dev/null | sort -V | tail -1)
  cp "$STORE/runtimes"/*/manifest.json "$PROBE_OUT/runtime-manifest.json" 2>/dev/null || true
else
  note "store not found under $SNAP_HOME_BASE"
fi
{
  echo "STORE=$STORE"
  echo "EXE=$EXE"
  echo "ENV_IMG=$ENV_IMG"
  echo "PAYLOAD=$PAYLOAD"
} | tee -a "$SUMMARY" > "$PROBE_OUT/a1-discovery.log"

say "B0 handoff capture"
if command -v strace >/dev/null 2>&1; then
  runleg b0-strace-execve 240 sudo env HOME="$HOME" PATH="$PATH" USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" ${XDG_RUNTIME_DIR:+XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"} \
    strace -f -v -tt -s 4096 -u "$RUNNER_USER" \
    -o "$PROBE_OUT/st-execve.log" -e trace=execve \
    /snap/bin/metanorma version
fi

metanorma version > "$PROBE_OUT/b0-version.log" 2>&1 &
v_pid=$!
deadline=$((SECONDS + 60))
rt_pid=""
while [ $SECONDS -lt $deadline ]; do
  for p in $(pgrep -f 'tebako-runtime' 2>/dev/null); do
    if [ -r "/proc/$p/environ" ] && tr '\0' '\n' < "/proc/$p/environ" > "$PROBE_OUT/runtime-environ.txt" 2>/dev/null && [ -s "$PROBE_OUT/runtime-environ.txt" ]; then
      cp "/proc/$p/cmdline" "$PROBE_OUT/runtime-cmdline.raw" 2>/dev/null || true
      cp "/proc/$p/maps" "$PROBE_OUT/runtime-maps.txt" 2>/dev/null || true
      rt_pid=$p
      break
    fi
  done
  [ -n "$rt_pid" ] && break
  sleep 0.05
done
wait $v_pid 2>/dev/null || true
note "runtime pid captured: ${rt_pid:-NONE}"

EXE_C=""
ENTRY_IDX=-1
declare -a ARGV=() PREFIX=()
if [ -s "$PROBE_OUT/runtime-cmdline.raw" ]; then
  while IFS= read -r -d '' a; do ARGV+=("$a"); done < "$PROBE_OUT/runtime-cmdline.raw"
  EXE_C="${ARGV[0]:-}"
  for i in "${!ARGV[@]}"; do
    if [ "${ARGV[$i]}" = "--tebako-entry" ]; then ENTRY_IDX=$i; break; fi
  done
  if [ "$ENTRY_IDX" -gt 0 ]; then PREFIX=("${ARGV[@]:1:$((ENTRY_IDX - 1))}"); fi
fi
if [ -z "$EXE_C" ] || [ ! -x "$EXE_C" ]; then EXE_C="$EXE"; fi
ENTRY_C="/bin/metanorma"
[ "$ENTRY_IDX" -gt 0 ] && [ -n "${ARGV[$((ENTRY_IDX + 1))]:-}" ] && ENTRY_C="${ARGV[$((ENTRY_IDX + 1))]}"
{
  echo "captured exe: $EXE_C"
  echo "captured entry: $ENTRY_C (idx $ENTRY_IDX)"
  echo "prefix args:"
  [ ${#PREFIX[@]} -gt 0 ] && printf '  %s\n' "${PREFIX[@]}" || echo "  (none)"
} | tee -a "$SUMMARY" > "$PROBE_OUT/b0-parsed.log"

say "E C probe build + baselines"
cat > "$PROBE_OUT/getcwd_probe.c" <<'CEOF'
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
int main(void) {
  char buf[4096];
  static char big[1 << 20];
  printf("pagesize=%ld\n", sysconf(_SC_PAGESIZE));
  errno = 0; char *r = getcwd(buf, sizeof buf);
  if (r) printf("getcwd(buf,4096)         OK   len=%zu \"%s\"\n", strlen(r), r);
  else   printf("getcwd(buf,4096)         FAIL errno=%d (%s)\n", errno, strerror(errno));
  errno = 0; r = getcwd(NULL, 0);
  if (r) { printf("getcwd(NULL,0)           OK   len=%zu \"%s\"\n", strlen(r), r); free(r); }
  else   printf("getcwd(NULL,0)           FAIL errno=%d (%s)\n", errno, strerror(errno));
  errno = 0; long n = syscall(SYS_getcwd, big, sizeof big);
  if (n >= 0) printf("syscall(getcwd,1MiB)     OK   len=%ld \"%.256s%s\"\n", n, big, n > 256 ? "..." : "");
  else   printf("syscall(getcwd,1MiB)     FAIL errno=%d (%s)\n", errno, strerror(errno));
  char t[4096];
  errno = 0; ssize_t m = readlink("/proc/self/cwd", t, sizeof t - 1);
  if (m >= 0) { t[m] = 0; printf("readlink(/proc/self/cwd) OK   \"%s\"\n", t); }
  else   printf("readlink(/proc/self/cwd) FAIL errno=%d (%s)\n", errno, strerror(errno));
  return 0;
}
CEOF
if command -v gcc >/dev/null 2>&1; then
  runleg e-build-static 120 gcc -O2 -static -o "$PROBE_OUT/probe-static" "$PROBE_OUT/getcwd_probe.c"
fi
mkdir -p "$ACCEPT_DIR"
cp "$WORKSPACE/tests/iso.adoc" "$ACCEPT_DIR/" 2>/dev/null || true
cp "$WORKSPACE/tests/probe_boot.rb" "$WORKSPACE/tests/probe_quick.rb" "$ACCEPT_DIR/" 2>/dev/null || true
( cd "$ACCEPT_DIR" && [ -x "$PROBE_OUT/probe-static" ] && "$PROBE_OUT/probe-static"; echo "rc=$?" ) \
  > "$PROBE_OUT/e1-unconfined.log" 2>&1 || true
cat "$PROBE_OUT/e1-unconfined.log"
DEL="$HOME/gc-del"
rm -rf "$DEL"; mkdir -p "$DEL"
if [ -x "$PROBE_OUT/probe-static" ]; then
  ( cd "$DEL" && rmdir "$DEL" && exec "$PROBE_OUT/probe-static" ) > "$PROBE_OUT/e6-deleted.log" 2>&1 || true
  note "deleted-cwd control:"
  cat "$PROBE_OUT/e6-deleted.log"
fi

say "R-Q quick RUBYOPT battery via metanorma version"
rm -f "$ACCEPT_DIR/probe-quick.log"
runleg rq-quick 240 env RUBYOPT="-r$ACCEPT_DIR/probe_quick.rb ${RUBYOPT:-}" \
  /snap/bin/metanorma version
note "probe-quick.log:"
cat "$ACCEPT_DIR/probe-quick.log" 2>/dev/null || note "(no probe-quick.log — RUBYOPT did not reach ruby?)"
cp "$ACCEPT_DIR/probe-quick.log" "$PROBE_OUT/rq-probe-quick.log" 2>/dev/null || true

say "C0 the failing acceptance compile under strace (round-1 anchor)"
if command -v strace >/dev/null 2>&1; then
  ( cd "$ACCEPT_DIR" && \
    timeout 1500 sudo env HOME="$HOME" PATH="$PATH" USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" ${XDG_RUNTIME_DIR:+XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"} \
      strace -f -tt -s 512 -u "$RUNNER_USER" \
      -o "$PROBE_OUT/st-compile.log" \
      -e trace=execve,clone,fork,vfork,getcwd,chdir,fchdir,readlinkat \
      /snap/bin/metanorma compile -t iso -x xml,html,doc,pdf --agree-to-terms --continue-without-fonts iso.adoc \
  ) > "$PROBE_OUT/compile-probe.log" 2>&1
  rc=$?
  echo "compile-under-strace rc=$rc" >> "$SUMMARY"
  {
    echo "strace lines: $(wc -l < "$PROBE_OUT/st-compile.log" 2>/dev/null)"
    echo "ERANGE lines: $(grep -c ERANGE "$PROBE_OUT/st-compile.log" 2>/dev/null)"
    echo "-- failing getcwd? --"
    grep -n 'getcwd' "$PROBE_OUT/st-compile.log" 2>/dev/null | grep -v '= 27' | head -20
    echo "-- ruby-side failure --"
    grep -n -m2 'ERANGE' "$PROBE_OUT/compile-probe.log" 2>/dev/null
  } | tee "$PROBE_OUT/c0-analysis.log" >> "$SUMMARY"
fi

say "R-A RUBYOPT-instrumented compile under strace"
rm -f "$ACCEPT_DIR/probe-ruby.log"
if command -v strace >/dev/null 2>&1; then
  ( cd "$ACCEPT_DIR" && \
    timeout 1500 sudo env HOME="$HOME" PATH="$PATH" USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" ${XDG_RUNTIME_DIR:+XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"} \
      RUBYOPT="-r$ACCEPT_DIR/probe_boot.rb" \
      strace -f -tt -s 512 -u "$RUNNER_USER" \
      -o "$PROBE_OUT/st-compile-ra.log" \
      -e trace=execve,clone,fork,vfork,getcwd,chdir,fchdir,readlinkat \
      /snap/bin/metanorma compile -t iso -x xml,html,doc,pdf --agree-to-terms --continue-without-fonts iso.adoc \
  ) > "$PROBE_OUT/ra-compile.log" 2>&1
  rc=$?
  echo "ra-compile rc=$rc" >> "$SUMMARY"
  note "ra compile rc=$rc"
else
  ( cd "$ACCEPT_DIR" && \
    timeout 1500 env RUBYOPT="-r$ACCEPT_DIR/probe_boot.rb" \
      /snap/bin/metanorma compile -t iso -x xml,html,doc,pdf --agree-to-terms --continue-without-fonts iso.adoc \
  ) > "$PROBE_OUT/ra-compile.log" 2>&1 || true
fi
cp "$ACCEPT_DIR/probe-ruby.log" "$PROBE_OUT/ra-probe-ruby.log" 2>/dev/null || true
{
  echo "probe-ruby.log lines: $(wc -l < "$PROBE_OUT/ra-probe-ruby.log" 2>/dev/null || echo 0)"
  echo "-- ERANGE dumps --"
  grep -n 'ERANGE DUMP\|LONG GETWD\|getcwd(65536)\|Dir.getwd\|task cwds\|/proc/self/cwd' "$PROBE_OUT/ra-probe-ruby.log" 2>/dev/null | head -60
  echo "-- chdir lines (count: $(grep -c '^.*chdir(' "$PROBE_OUT/ra-probe-ruby.log" 2>/dev/null)) --"
  grep -n 'chdir(' "$PROBE_OUT/ra-probe-ruby.log" 2>/dev/null | head -80
} | tee "$PROBE_OUT/ra-analysis.log" >> "$SUMMARY"

say "R-B gdb-instrumented compile"
GDB_OK=0
if ! command -v gdb >/dev/null 2>&1; then
  note "gdb missing; attempting install"
  sudo apt-get install -y gdb > "$PROBE_OUT/rb-gdb-install.log" 2>&1 || true
fi
if command -v gdb >/dev/null 2>&1; then
  GDB_OK=1
  CHDIR_SYM=$(nm "$EXE_C" 2>/dev/null | awk '$3 ~ /vfs_chdir_target/ {print $3; exit}')
  SETV_SYM=$(nm "$EXE_C" 2>/dev/null | awk '$3 ~ /set_virtual_cwd/ {print $3; exit}')
  GETCWD_ADDR=$(nm "$EXE_C" 2>/dev/null | awk '$3 == "getcwd" {print $1; exit}')
  {
    echo "CHDIR_SYM=$CHDIR_SYM"
    echo "SETV_SYM=$SETV_SYM"
    echo "GETCWD_ADDR=$GETCWD_ADDR"
  } | tee -a "$SUMMARY" > "$PROBE_OUT/rb-symbols.log"
  case "$ARCH" in
    x86_64)  PREG='$rdi'; LREG='$rsi' ;;
    aarch64) PREG='$x0'; LREG='$x1' ;;
    *)       PREG='$rdi'; LREG='$rsi' ;;
  esac
  {
    echo "set pagination off"
    echo "set confirm off"
    echo "set print elements 0"
    echo "handle SIGSEGV nostop noprint pass"
    echo "handle SIGPIPE nostop noprint pass"
    echo "handle SIGCHLD nostop noprint pass"
    echo "handle SIGVTALRM nostop noprint pass"
    echo "handle SIGPROF nostop noprint pass"
    echo "handle SIGALRM nostop noprint pass"
    echo "handle SIGUSR1 nostop noprint pass"
    echo "handle SIGUSR2 nostop noprint pass"
    if [ -n "$CHDIR_SYM" ]; then
      echo "break $CHDIR_SYM"
      echo "commands"
      echo "  silent"
      echo "  printf \"VCT thread=%d regs $PREG=%p $LREG=%p len=%d path=\\n\", \$_thread, $PREG, $LREG, (int)$LREG"
      echo "  x/s (char*)$PREG"
      echo "  bt 6"
      echo "  continue"
      echo "end"
    fi
    if [ -n "$SETV_SYM" ]; then
      echo "break $SETV_SYM"
      echo "commands"
      echo "  silent"
      echo "  printf \"SETVCWD thread=%d len=%d value=\\n\", \$_thread, (int)$LREG"
      echo "  x/s (char*)$PREG"
      echo "  bt 8"
      echo "  continue"
      echo "end"
    fi
    echo "continue"
  } > "$PROBE_OUT/gdb-cmds.txt"
  rm -f "$ACCEPT_DIR/probe-ruby.log"
  ( cd "$ACCEPT_DIR" && timeout 600 /snap/bin/metanorma compile -t iso -x xml,html,doc,pdf --agree-to-terms --continue-without-fonts iso.adoc ) \
    > "$PROBE_OUT/rb-compile.log" 2>&1 &
  c_pid=$!
  ruby_pid=""
  for _ in $(seq 1 240); do
    ruby_pid=$(pgrep -f 'runtimes/ruby.*--tebako-entry' 2>/dev/null | head -1)
    [ -n "$ruby_pid" ] && break
    sleep 0.5
  done
  note "R-B ruby pid: ${ruby_pid:-NONE}"
  if [ -n "$ruby_pid" ]; then
    timeout 480 sudo gdb -p "$ruby_pid" --batch -x "$PROBE_OUT/gdb-cmds.txt" > "$PROBE_OUT/rb-gdb.log" 2>&1
    note "gdb rc=$? lines=$(wc -l < "$PROBE_OUT/rb-gdb.log" 2>/dev/null)"
  fi
  wait $c_pid 2>/dev/null || true
  {
    echo "gdb output lines: $(wc -l < "$PROBE_OUT/rb-gdb.log" 2>/dev/null || echo 0)"
    echo "-- VCT hits: $(grep -c '^VCT' "$PROBE_OUT/rb-gdb.log" 2>/dev/null) --"
    grep -n '^VCT\|^SETVCWD' "$PROBE_OUT/rb-gdb.log" 2>/dev/null | head -40
  } >> "$SUMMARY"
else
  note "gdb unavailable — R-B skipped"
fi

say "F exe symbol surface"
{
  echo "uname -m: $ARCH"
  [ -n "$EXE_C" ] && file "$EXE_C" 2>/dev/null
  echo "== nm: cwd/route symbols =="
  [ -n "$EXE_C" ] && nm "$EXE_C" 2>/dev/null | grep -i 'getcwd\|chdir\|virtual_cwd\|normalize' | head -20
  echo "== nm: getcwd-ish DYNAMIC symbols =="
  [ -n "$EXE_C" ] && nm -D "$EXE_C" 2>/dev/null | grep -i 'getcwd\|chdir' || true
} > "$PROBE_OUT/f-surface.log" 2>&1
cat "$PROBE_OUT/f-surface.log" >> "$SUMMARY"

say "S summary"
{
  echo "store: $STORE"
  echo "exe: $EXE_C"
  echo "entry: $ENTRY_C"
  echo "gdb used: $GDB_OK"
  ls -la "$PROBE_OUT"
} >> "$SUMMARY"
cat "$SUMMARY"
note "done"
