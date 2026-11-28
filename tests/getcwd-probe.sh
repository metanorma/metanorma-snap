#!/usr/bin/env bash
# getcwd-probe.sh — diagnostics for the amd64-only acceptance failure
#   Errno::ERANGE - getcwd
# at sassc-embedded embedded.rb:96 File.absolute_path('stdin') <- isodoc
# css.rb compile_scss, inside a Metanorma::Util::WorkersPool worker thread
# (metanorma-snap acceptance run 46161778399, tag v1.18.7; arm64 passes the
# identical leg; the feedstock dogfood passes outside snap on x86_64).
#
# Legs:
#   A0  host recon (arch, pagesize, libc, snapd, mountinfo, ptrace scope)
#   A1  tebako store discovery (runtime exe, env image, payload)
#   B0  handoff capture: how the launcher/shim execs the runtime exe
#       (argv + env via strace -v execve and a /proc poll)
#   C0  the failing acceptance compile under strace (sudo -u <runner>: the
#       tracer must be root to survive snap-confine's setuid exec)
#   D*  minimal ruby probes through the runtime exe inside confinement
#       (entry candidates, cwd variants, env-image-only, sassc one-liner,
#       VFS chdir, thread+mktmpdir shapes mirroring the failing stack, and
#       an unconfined control)
#   E*  C getcwd probe: glibc getcwd(4096), getcwd(NULL,0), raw syscall
#       with 4 KiB and 1 MiB buffers, /proc/self/cwd — confined and not,
#       with and without the preload shim, deleted-cwd control; core24
#       tool equivalents (/bin/pwd, realpath) cover the case where the
#       confinement denies executing foreign binaries
#   F   shim/exe symbol and string surface
#
# Every leg is failure-tolerant: log and continue. Output -> $PROBE_OUT.

set -uo pipefail

PROBE_OUT="${PROBE_OUT:-$PWD/probe-out}"
mkdir -p "$PROBE_OUT"
SUMMARY="$PROBE_OUT/summary.txt"
: > "$SUMMARY"

ACCEPT_DIR="$HOME/mn-acceptance"
WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
RUNNER_USER="$(id -un)"
SNAP_HOME_BASE="$HOME/snap/metanorma"

say()  { printf '\n=== %s ===\n' "$*"; printf '\n=== %s ===\n' "$*" >> "$SUMMARY"; }
note() { printf '[probe] %s\n' "$*"; printf '[probe] %s\n' "$*" >> "$SUMMARY"; }

# runleg <name> <timeout-s> <cmd...> — log to probe-out/<name>.log, never die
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
  echo "cpu: $(grep -m1 'model name' /proc/cpuinfo 2>/dev/null || echo n/a)"
  snap version 2>&1
  snap info metanorma 2>&1 | head -20
  echo "ptrace_scope: $(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null || echo n/a)"
  echo "gcc: $(command -v gcc || echo MISSING) $(gcc --version 2>/dev/null | head -1)"
  echo "strace: $(command -v strace || echo MISSING) $(strace -V 2>/dev/null | head -1)"
  echo "-- /proc/self/mountinfo (head) --"
  head -25 /proc/self/mountinfo
  echo "-- df $HOME --"
  df -h "$HOME" | tail -2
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
  EXE=$(find "$STORE/runtimes" -maxdepth 2 -type f -name 'tebako-runtime-*' ! -name '*.tfs' 2>/dev/null | sort -V | tail -1)
  ENV_IMG=$(find "$STORE/runtimes" -maxdepth 2 -type f -name '*.tfs' 2>/dev/null | sort -V | tail -1)
  PAYLOAD=$(find "$STORE/payloads" -maxdepth 3 -type f -name '*.tfs' 2>/dev/null | sort -V | tail -1)
else
  note "store not found under $SNAP_HOME_BASE (did 'metanorma version' run?)"
fi
{
  echo "STORE=$STORE"
  echo "EXE=$EXE"
  echo "ENV_IMG=$ENV_IMG"
  echo "PAYLOAD=$PAYLOAD"
} | tee -a "$SUMMARY" > "$PROBE_OUT/a1-discovery.log"

say "B0 handoff capture"
# B0a: strace -v execve of a cached `metanorma version` — definitive argv+envp
if command -v strace >/dev/null 2>&1; then
  runleg b0-strace-execve 240 sudo env HOME="$HOME" PATH="$PATH" USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" ${XDG_RUNTIME_DIR:+XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"} \
    strace -f -v -tt -s 4096 -u "$RUNNER_USER" \
    -o "$PROBE_OUT/st-execve.log" -e trace=execve \
    /snap/bin/metanorma version
  grep -c execve "$PROBE_OUT/st-execve.log" 2>/dev/null | sed 's/^/execve lines: /' >> "$SUMMARY" || true
else
  note "strace missing; skipping b0-strace-execve"
fi

# B0b: /proc poll while a cached `metanorma version` runs
: > "$PROBE_OUT/b0-version.log"
metanorma version >> "$PROBE_OUT/b0-version.log" 2>&1 &
v_pid=$!
deadline=$((SECONDS + 60))
rt_pid=""
while [ $SECONDS -lt $deadline ]; do
  for p in $(pgrep -f 'tebako-runtime' 2>/dev/null); do
    if [ -r "/proc/$p/environ" ] && tr '\0' '\n' < "/proc/$p/environ" > "$PROBE_OUT/runtime-environ.txt" 2>/dev/null && [ -s "$PROBE_OUT/runtime-environ.txt" ]; then
      cp "/proc/$p/cmdline" "$PROBE_OUT/runtime-cmdline.raw" 2>/dev/null || true
      cp "/proc/$p/mountinfo" "$PROBE_OUT/runtime-mountinfo.txt" 2>/dev/null || true
      rt_pid=$p
      break
    fi
  done
  [ -n "$rt_pid" ] && break
  # also catch any other tebako processes for context
  sleep 0.05
done
for p in $(pgrep -f 'tebako|shims/metanorma' 2>/dev/null | head -10); do
  [ -r "/proc/$p/environ" ] && tr '\0' '\n' < "/proc/$p/environ" > "$PROBE_OUT/proc-$p-environ.txt" 2>/dev/null || true
  [ -r "/proc/$p/cmdline" ] && tr '\0' '\n' < "/proc/$p/cmdline" > "$PROBE_OUT/proc-$p-cmdline.txt" 2>/dev/null || true
done
wait $v_pid 2>/dev/null || true
note "runtime pid captured: ${rt_pid:-NONE}"

# Parse the captured runtime cmdline into EXE_C / ENTRY / IMAGE args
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
{
  echo "captured exe: $EXE_C"
  echo "captured entry index: $ENTRY_IDX"
  echo "captured argv (nul->nl):"
  [ ${#ARGV[@]} -gt 0 ] && printf '  %s\n' "${ARGV[@]}" || echo "  (none)"
  echo "prefix args (before --tebako-entry):"
  [ ${#PREFIX[@]} -gt 0 ] && printf '  %s\n' "${PREFIX[@]}" || echo "  (none)"
} | tee -a "$SUMMARY" > "$PROBE_OUT/b0-parsed.log"

# handoff-env.sh — the runtime's own env, filtered to the handoff surface
HANDOFF_ENV="$PROBE_OUT/handoff-env.sh"
: > "$HANDOFF_ENV"
if [ -s "$PROBE_OUT/runtime-environ.txt" ]; then
  while IFS= read -r kv; do
    case "$kv" in
      TEBAKO_*=*|GEM_*=*|RUBY*|LD_PRELOAD=*|LANG=*|LC_*=*|PATH=*)
        k="${kv%%=*}"; v="${kv#*=}"
        printf 'export %s=%q\n' "$k" "$v" >> "$HANDOFF_ENV"
        ;;
    esac
  done < "$PROBE_OUT/runtime-environ.txt"
fi
if ! grep -q '^export TEBAKO_RUNTIME_IMAGE=' "$HANDOFF_ENV" && [ -n "$ENV_IMG" ]; then
  printf 'export TEBAKO_RUNTIME_IMAGE=%q\n' "$ENV_IMG" >> "$HANDOFF_ENV"
fi
note "handoff env vars: $(grep -c '^export ' "$HANDOFF_ENV")"
grep '^export LD_PRELOAD=' "$HANDOFF_ENV" >> "$SUMMARY" 2>/dev/null || echo "LD_PRELOAD: (absent in runtime environ)" >> "$SUMMARY"
grep '^export TEBAKO' "$HANDOFF_ENV" >> "$SUMMARY" 2>/dev/null || true

# SHIM_SO — the preload shim handed to children (if any). Source the
# generated env file (export lines only) rather than un-quoting by hand.
SHIM_SO=""
if grep -q '^export LD_PRELOAD=' "$HANDOFF_ENV" 2>/dev/null; then
  SHIM_SO=$( ( . "$HANDOFF_ENV" >/dev/null 2>&1; printf '%s' "${LD_PRELOAD:-}" ) )
  SHIM_SO="${SHIM_SO%% *}"
fi
if [ -z "${SHIM_SO:-}" ] || [ ! -e "$SHIM_SO" ]; then
  SHIM_SO=$(find "$STORE" -maxdepth 4 -type f \( -name '*preload*.so' -o -name '*shim*.so' -o -name 'libtebako*.so' \) 2>/dev/null | head -1 || true)
fi
echo "SHIM_SO=${SHIM_SO:-NONE}" | tee -a "$SUMMARY"

say "E-build C getcwd probe"
cat > "$PROBE_OUT/getcwd_probe.c" <<'CEOF'
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

static void report(const char *label, char *ptr, int err) {
  if (ptr) printf("%-30s OK   len=%zu \"%s\"\n", label, strlen(ptr), ptr);
  else     printf("%-30s FAIL errno=%d (%s)\n", label, err, strerror(err));
}

int main(void) {
  char buf[4096];
  static char big[1 << 20];
  printf("pagesize=%ld\n", sysconf(_SC_PAGESIZE));

  errno = 0; char *r = getcwd(buf, sizeof buf);
  report("getcwd(buf,4096)", r, errno);

  errno = 0; r = getcwd(NULL, 0);
  report("getcwd(NULL,0)", r, errno);
  free(r);

  errno = 0; long n = syscall(SYS_getcwd, buf, sizeof buf);
  if (n >= 0) printf("%-30s OK   len=%ld \"%s\"\n", "syscall(getcwd,4096)", n, buf);
  else        printf("%-30s FAIL errno=%d (%s)\n", "syscall(getcwd,4096)", errno, strerror(errno));

  errno = 0; n = syscall(SYS_getcwd, big, sizeof big);
  if (n >= 0) printf("%-30s OK   len=%ld \"%.512s%s\"\n", "syscall(getcwd,1MiB)", n, big, n > 512 ? "..." : "");
  else        printf("%-30s FAIL errno=%d (%s)\n", "syscall(getcwd,1MiB)", errno, strerror(errno));

  char t[4096];
  errno = 0; ssize_t m = readlink("/proc/self/cwd", t, sizeof t - 1);
  if (m >= 0) { t[m] = 0; printf("%-30s OK   \"%s\"\n", "readlink(/proc/self/cwd)", t); }
  else        printf("%-30s FAIL errno=%d (%s)\n", "readlink(/proc/self/cwd)", errno, strerror(errno));

  errno = 0; char *rp = realpath(".", NULL);
  report("realpath(.)", rp, errno);
  free(rp);
  return 0;
}
CEOF
if command -v gcc >/dev/null 2>&1; then
  runleg e-build-dyn 120 gcc -O2 -Wall -o "$PROBE_OUT/probe-dyn" "$PROBE_OUT/getcwd_probe.c"
  runleg e-build-static 120 gcc -O2 -static -o "$PROBE_OUT/probe-static" "$PROBE_OUT/getcwd_probe.c"
else
  note "gcc missing — C probe legs degrade to core24 tools only"
fi

say "E1 unconfined C probe @ acceptance cwd"
mkdir -p "$ACCEPT_DIR"
cp "$WORKSPACE/tests/iso.adoc" "$ACCEPT_DIR/" 2>/dev/null || true
( cd "$ACCEPT_DIR" && [ -x "$PROBE_OUT/probe-dyn" ] && "$PROBE_OUT/probe-dyn"; echo "dyn rc=$?"; \
  [ -x "$PROBE_OUT/probe-static" ] && "$PROBE_OUT/probe-static"; echo "static rc=$?" ) \
  > "$PROBE_OUT/e1-unconfined.log" 2>&1 || true
cat "$PROBE_OUT/e1-unconfined.log"

say "E5 unconfined C probe + LD_PRELOAD=shim"
if [ -n "${SHIM_SO:-}" ] && [ -e "$SHIM_SO" ] && [ -x "$PROBE_OUT/probe-dyn" ]; then
  ( cd "$ACCEPT_DIR" && LD_PRELOAD="$SHIM_SO" "$PROBE_OUT/probe-dyn"; echo "rc=$?" ) \
    > "$PROBE_OUT/e5-unconfined-preload.log" 2>&1 || true
  cat "$PROBE_OUT/e5-unconfined-preload.log"
else
  note "no shim .so or no dynamic probe — e5 skipped"
fi

say "E6 deleted-cwd control (expect ENOENT, not ERANGE)"
DEL="$HOME/gc-del"
rm -rf "$DEL"; mkdir -p "$DEL"
if [ -x "$PROBE_OUT/probe-static" ]; then
  ( cd "$DEL" && rmdir "$DEL" && exec "$PROBE_OUT/probe-static" ) > "$PROBE_OUT/e6-deleted.log" 2>&1 || true
else
  ( cd "$DEL" && rmdir "$DEL" && exec /bin/pwd ) > "$PROBE_OUT/e6-deleted.log" 2>&1 || true
fi
cat "$PROBE_OUT/e6-deleted.log"

# ---- inner-script generation for confined legs -----------------------------
STORE_REAL="$(readlink -f "$STORE" 2>/dev/null || echo "$STORE")"

# prelude: baked absolute paths; runtime expansions escaped
gen_prelude() { # $1 = target cwd
  {
    printf 'export TEBAKO_HOME=%q\n' "$STORE_REAL"
    printf '[ -f %q ] && . %q\n' "$HANDOFF_ENV" "$HANDOFF_ENV"
    printf 'cd %q || { echo "CD FAILED"; exit 97; }\n' "$1"
    cat <<'PRE'
echo "== inner =="
id
uname -a
echo "HOME=$HOME SNAP=$SNAP SNAP_USER_DATA=$SNAP_USER_DATA"
echo "TEBAKO_RUNTIME_IMAGE=${TEBAKO_RUNTIME_IMAGE:-UNSET}"
echo "TEBAKO_PRELOAD_SHIM=${TEBAKO_PRELOAD_SHIM:-UNSET}"
echo "LD_PRELOAD=${LD_PRELOAD:-UNSET}"
echo "GEM_HOME=${GEM_HOME:-UNSET} GEM_PATH=${GEM_PATH:-UNSET}"
echo "cwd(readlink): $(readlink /proc/self/cwd)"
/bin/pwd; echo "/bin/pwd rc=$?"
realpath . 2>&1; echo "realpath rc=$?"
echo "-- mountinfo head --"; head -20 /proc/self/mountinfo
PRE
    # EXE_INNER array: captured prefix (images etc.) verbatim, exe first
    printf 'EXE_INNER=( %q' "$EXE_C"
    if [ ${#PREFIX[@]} -gt 0 ]; then printf ' %q' "${PREFIX[@]}"; fi
    printf ' )\n'
  }
}

# in_snap <name> <timeout> <inner-script-file>
in_snap() {
  local name="$1" tmo="$2" inner="$3"
  note "+ [$name] snap run --shell metanorma < $inner"
  timeout "$tmo" snap run --shell metanorma < "$inner" > "$PROBE_OUT/$name.log" 2>&1
  local rc=$?
  note "  [$name] rc=$rc"
  sed 's/^/    /' "$PROBE_OUT/$name.log" | head -40
  return 0
}

say "D0 canary: does snap run --shell execute a stdin script?"
{
  gen_prelude "$ACCEPT_DIR"
  echo 'echo CANARY-MARKER'
} > "$PROBE_OUT/inner-d0.sh"
in_snap d0-canary 90 "$PROBE_OUT/inner-d0.sh"
CANARY_OK=0
grep -q 'CANARY-MARKER' "$PROBE_OUT/d0-canary.log" && CANARY_OK=1
echo "canary_ok=$CANARY_OK" >> "$SUMMARY"

# Ruby probe bodies
read -r -d '' RUBY_GETCWD <<'RB' || true
puts "ruby=#{RUBY_VERSION} platform=#{RUBY_PLATFORM}"
begin
  puts "Dir.pwd=#{Dir.pwd}"
rescue => e
  puts "Dir.pwd ERR #{e.class}: #{e.message}"
end
begin
  puts "proc.cwd=#{File.readlink('/proc/self/cwd')}"
rescue => e
  puts "readlink ERR #{e.class}: #{e.message}"
end
begin
  p File.absolute_path("stdin")
  puts "ABSPATH-OK"
rescue => e
  puts "abspath ERR #{e.class}: #{e.message}"
  exit 42
end
RB

read -r -d '' RUBY_SASSC <<'RB' || true
begin
  require "sassc-embedded"
  out = SassC::Engine.new("body { color: #333; }").render
  puts "SASSC-OK #{out.bytesize} bytes"
rescue Exception => e
  puts "SASSC ERR #{e.class}: #{e.message}"
  puts e.backtrace.first(6)
  exit 42
end
RB

read -r -d '' RUBY_VFSCHDIR <<'RB' || true
begin
  puts "cwd0=#{Dir.pwd}"
rescue => e
  puts "pwd0 ERR #{e.class}: #{e.message}"
end
begin
  Dir.chdir("/__tfs__")
  puts "chdir OK"
rescue => e
  puts "chdir ERR #{e.class}: #{e.message}"
end
begin
  puts "cwd1=#{Dir.pwd}"
rescue => e
  puts "pwd1 ERR #{e.class}: #{e.message}"
end
begin
  p File.absolute_path("stdin")
rescue => e
  puts "abspath ERR #{e.class}: #{e.message}"
end
RB

read -r -d '' RUBY_THREAD_ABSPATH <<'RB' || true
require "tmpdir"
t = Thread.new do
  Dir.mktmpdir do |d|
    begin
      p File.absolute_path("stdin")
      puts "THREAD-ABSPATH-OK"
    rescue => e
      puts "thread abspath ERR #{e.class}: #{e.message}"
    end
  end
end
t.join
RB

read -r -d '' RUBY_THREAD_SASSC <<'RB' || true
require "tmpdir"
begin
  require "sassc-embedded"
rescue Exception => e
  puts "require ERR #{e.class}: #{e.message}"
  exit 43
end
t = Thread.new do
  Dir.mktmpdir do |d|
    begin
      out = SassC::Engine.new("body { color: #333; }").render
      puts "THREAD-SASSC-OK #{out.bytesize} bytes"
    rescue Exception => e
      puts "THREAD SASSC ERR #{e.class}: #{e.message}"
      puts e.backtrace.first(6)
    end
  end
end
t.join
RB

# gen_ruby_leg <out-file> <cwd> <entry> <ruby-code> [extra-prelude]
gen_ruby_leg() {
  local out="$1" cwd="$2" entry="$3" code="$4" extra="${5:-}"
  {
    gen_prelude "$cwd"
    [ -n "$extra" ] && printf '%s\n' "$extra"
    printf '"${EXE_INNER[@]}" --tebako-entry %q -e %q\n' "$entry" "$code"
    echo 'echo "leg rc=$?"'
  } > "$out"
}

say "D1/D2/D3/D4/D5/D6/D7 ruby probes inside confinement"
if [ "$CANARY_OK" -eq 1 ] && [ -n "$EXE_C" ]; then
  gen_ruby_leg "$PROBE_OUT/inner-d1a.sh" "$ACCEPT_DIR" "/__tfs__/bin/ruby" "$RUBY_GETCWD"
  in_snap d1-getcwd-at-accept 150 "$PROBE_OUT/inner-d1a.sh"

  gen_ruby_leg "$PROBE_OUT/inner-d1b.sh" "$ACCEPT_DIR" "/bin/ruby" "$RUBY_GETCWD"
  in_snap d1b-getcwd-entry-bin-ruby 150 "$PROBE_OUT/inner-d1b.sh"

  gen_ruby_leg "$PROBE_OUT/inner-d2.sh" "/tmp" "/__tfs__/bin/ruby" "$RUBY_GETCWD"
  in_snap d2-getcwd-at-tmp 150 "$PROBE_OUT/inner-d2.sh"

  gen_ruby_leg "$PROBE_OUT/inner-d3.sh" "$ACCEPT_DIR" "/__tfs__/bin/ruby" "$RUBY_SASSC"
  in_snap d3-sassc-main 180 "$PROBE_OUT/inner-d3.sh"

  # D4: env image only — drop payload image args, keep only the exe
  {
    gen_prelude "$ACCEPT_DIR"
    echo 'EXE_INNER=( "${EXE_INNER[0]}" )'
    printf '"${EXE_INNER[@]}" --tebako-entry %q -e %q\n' "/__tfs__/bin/ruby" "$RUBY_GETCWD"
    echo 'echo "leg rc=$?"'
  } > "$PROBE_OUT/inner-d4.sh"
  in_snap d4-getcwd-env-only 150 "$PROBE_OUT/inner-d4.sh"

  gen_ruby_leg "$PROBE_OUT/inner-d5.sh" "$ACCEPT_DIR" "/__tfs__/bin/ruby" "$RUBY_VFSCHDIR"
  in_snap d5-vfs-chdir 150 "$PROBE_OUT/inner-d5.sh"

  gen_ruby_leg "$PROBE_OUT/inner-d6.sh" "$ACCEPT_DIR" "/__tfs__/bin/ruby" "$RUBY_THREAD_ABSPATH"
  in_snap d6-thread-mktmpdir-abspath 150 "$PROBE_OUT/inner-d6.sh"

  gen_ruby_leg "$PROBE_OUT/inner-d7.sh" "$ACCEPT_DIR" "/__tfs__/bin/ruby" "$RUBY_THREAD_SASSC"
  in_snap d7-thread-mktmpdir-sassc 180 "$PROBE_OUT/inner-d7.sh"
else
  note "D legs skipped (canary_ok=$CANARY_OK exe='${EXE_C:-}')"
fi

say "D1u unconfined control: same ruby getcwd probe outside confinement"
if [ -n "$EXE_C" ]; then
  (
    export TEBAKO_HOME="$STORE_REAL"
    # shellcheck disable=SC1090
    [ -f "$HANDOFF_ENV" ] && . "$HANDOFF_ENV"
    cd "$ACCEPT_DIR" || exit 97
    echo "cwd(readlink): $(readlink /proc/self/cwd)"
    "$EXE_C" "${PREFIX[@]}" --tebako-entry /__tfs__/bin/ruby -e "$RUBY_GETCWD"
    echo "leg rc=$?"
  ) > "$PROBE_OUT/d1u-unconfined.log" 2>&1 || true
  cat "$PROBE_OUT/d1u-unconfined.log"
fi

say "E2/E3/E4 confined C probe; E7/E8 confined core24 tools"
if [ "$CANARY_OK" -eq 1 ]; then
  # E2: confined @ accept-cwd, static + dynamic foreign binaries (may be exec-denied)
  {
    gen_prelude "$ACCEPT_DIR"
    printf '[ -x %q ] && %q; echo "dyn rc=$?"\n' "$PROBE_OUT/probe-dyn" "$PROBE_OUT/probe-dyn"
    printf '[ -x %q ] && %q; echo "static rc=$?"\n' "$PROBE_OUT/probe-static" "$PROBE_OUT/probe-static"
  } > "$PROBE_OUT/inner-e2.sh"
  in_snap e2-confined-cprobe 120 "$PROBE_OUT/inner-e2.sh"

  # E3: confined @ /tmp
  {
    gen_prelude "/tmp"
    printf '[ -x %q ] && %q; echo "static rc=$?"\n' "$PROBE_OUT/probe-static" "$PROBE_OUT/probe-static"
  } > "$PROBE_OUT/inner-e3.sh"
  in_snap e3-confined-tmp-cprobe 120 "$PROBE_OUT/inner-e3.sh"

  # E4: confined @ accept-cwd + LD_PRELOAD=shim (dynamic probe + core24 tools)
  if [ -n "${SHIM_SO:-}" ] && [ -e "$SHIM_SO" ]; then
    {
      gen_prelude "$ACCEPT_DIR"
      printf 'export LD_PRELOAD=%q\n' "$SHIM_SO"
      printf '[ -x %q ] && %q; echo "dyn rc=$?"\n' "$PROBE_OUT/probe-dyn" "$PROBE_OUT/probe-dyn"
      echo '/bin/pwd; echo "pwd rc=$?"'
      echo 'realpath .; echo "realpath rc=$?"'
    } > "$PROBE_OUT/inner-e4.sh"
    in_snap e4-confined-preload 120 "$PROBE_OUT/inner-e4.sh"
  else
    note "no shim .so — e4 skipped"
  fi

  # E7: confined core24 tools, NO preload (baseline)
  {
    gen_prelude "$ACCEPT_DIR"
    echo '/bin/pwd; echo "pwd rc=$?"'
    echo 'realpath .; echo "realpath rc=$?"'
    echo 'stat -c "inode=%i" . 2>&1'
  } > "$PROBE_OUT/inner-e7.sh"
  in_snap e7-confined-tools 90 "$PROBE_OUT/inner-e7.sh"
else
  note "E confined legs skipped (canary_ok=$CANARY_OK)"
fi

say "C0 the failing acceptance compile under strace"
if command -v strace >/dev/null 2>&1; then
  ( cd "$ACCEPT_DIR" && \
    timeout 1500 sudo env HOME="$HOME" PATH="$PATH" USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" ${XDG_RUNTIME_DIR:+XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR"} \
      strace -f -tt -s 512 -u "$RUNNER_USER" \
      -o "$PROBE_OUT/st-compile.log" \
      -e trace=execve,clone,fork,vfork,getcwd,chdir,fchdir,readlinkat \
      /snap/bin/metanorma compile -t iso -x xml,html,doc,pdf --agree-to-terms --continue-without-fonts iso.adoc \
  ) > "$PROBE_OUT/compile-probe.log" 2>&1
  rc=$?
  note "compile under strace rc=$rc (124=timeout)"
  echo "compile-under-strace rc=$rc" >> "$SUMMARY"
  {
    echo "strace lines: $(wc -l < "$PROBE_OUT/st-compile.log" 2>/dev/null)"
    echo "ERANGE lines: $(grep -c ERANGE "$PROBE_OUT/st-compile.log" 2>/dev/null)"
    echo "-- ERANGE excerpts --"
    grep -n 'ERANGE' "$PROBE_OUT/st-compile.log" 2>/dev/null | head -30
    echo "-- getcwd excerpts (head) --"
    grep -n 'getcwd' "$PROBE_OUT/st-compile.log" 2>/dev/null | head -40
    echo "-- getcwd excerpts (tail) --"
    grep -n 'getcwd' "$PROBE_OUT/st-compile.log" 2>/dev/null | tail -40
    echo "-- chdir/fchdir excerpts --"
    grep -n -E '(f?chdir)\(' "$PROBE_OUT/st-compile.log" 2>/dev/null | head -60
    echo "-- execve (successful only, head) --"
    grep -n 'execve(' "$PROBE_OUT/st-compile.log" 2>/dev/null | grep -v 'ENOENT\|EACCES' | head -30
    echo "-- ruby-side failure in compile output --"
    grep -n -B2 -A12 'ERANGE\|getcwd' "$PROBE_OUT/compile-probe.log" 2>/dev/null | head -60
  } | tee "$PROBE_OUT/c0-analysis.log" >> "$SUMMARY"
  sudo dmesg 2>/dev/null | grep -i 'apparmor="DENIED"' | tail -30 > "$PROBE_OUT/c0-apparmor-denials.log" || true
else
  note "strace missing — C0 skipped"
fi

say "F shim / exe surface"
{
  echo "uname -m: $(uname -m)"
  for f in "$EXE_C" "$ENV_IMG" "$PAYLOAD" "${SHIM_SO:-}"; do
    [ -n "$f" ] && [ -e "$f" ] || continue
    echo "-- $f"
    ls -la "$f"
    file "$f" 2>/dev/null || true
    sha256sum "$f" 2>/dev/null || true
  done
  echo "== exe readelf -h =="
  [ -n "$EXE_C" ] && readelf -h "$EXE_C" 2>/dev/null | head -22
  echo "== exe dynamic deps =="
  [ -n "$EXE_C" ] && { readelf -d "$EXE_C" 2>/dev/null | grep -i 'NEEDED\|RPATH\|RUNPATH' || true; }
  echo "== exe getcwd-ish dynamic symbols =="
  [ -n "$EXE_C" ] && { nm -D "$EXE_C" 2>/dev/null | grep -i 'getcwd\|chdir' || echo "(none)"; }
  echo "== exe preload/interpose string markers =="
  [ -n "$EXE_C" ] && strings -a "$EXE_C" 2>/dev/null | grep -i -m 15 'TEBAKO_PRELOAD_SHIM\|libtfs-preload\|preload' || true
  echo "== shim .so dynamic symbols (getcwd/chdir) =="
  if [ -n "${SHIM_SO:-}" ] && [ -e "$SHIM_SO" ]; then
    nm -D "$SHIM_SO" 2>/dev/null | grep -i 'getcwd\|chdir' || echo "(nm failed or no matches)"
    readelf -h "$SHIM_SO" 2>/dev/null | head -12
  else
    echo "(no shim .so found)"
  fi
  echo "== all .so under store =="
  [ -n "$STORE" ] && find "$STORE" -name '*.so*' 2>/dev/null | head -20
  echo "== snap bin =="
  ls -la /snap/metanorma/current/bin/ 2>/dev/null || true
  echo "== tebako cli help (probe for image-inspect verbs) =="
  /snap/metanorma/current/bin/tebako --help 2>&1 | head -40 || true
} > "$PROBE_OUT/f-surface.log" 2>&1
sed -n '1,40p' "$PROBE_OUT/f-surface.log"

say "S summary"
{
  echo "store: $STORE"
  echo "exe: $EXE_C"
  echo "env image: $ENV_IMG"
  echo "payload: $PAYLOAD"
  echo "shim .so: ${SHIM_SO:-NONE}"
  echo "captured entry idx: $ENTRY_IDX"
  echo "canary_ok=$CANARY_OK"
  echo "probe-out file list:"
  ls -la "$PROBE_OUT"
} >> "$SUMMARY"
cat "$SUMMARY"
note "done"
