#!/usr/bin/env bash
# Threads iyi did not start, under the collector (SPEC.md III.4.11).
#
#     bash bench/foreign_thread_exercise.sh
#
# A C library's own thread that calls back into iyi was on no stop's list: its
# stack was no root, so what it held was swept while it used it, and the main
# thread's went the same way when such a thread collected. The program then
# read other objects' bytes without a word, or died.
#
# Proves, plain and --release, each case a process of its own:
#   * held: what such a thread holds outlives the main thread's collections.
#   * quiet: one string, whose chunk another took: the read is no fault, and
#     the program goes on with the wrong text.
#   * collects, first: what the main thread holds outlives a collection such a
#     thread runs, after it allocated or as the first thing it asks for.
#   * masked: a thread that keeps every signal blocked is still stopped (a
#     stop is a signal on Linux and darwin; Windows has no such case).
#   * many: 208 such threads leave nothing behind when they end - no line for
#     a later stop to name, no allocator cache, no handle.
#   * exit: C's `exit` on such a thread, with others allocating, ends the
#     program. Ten runs.
#   * Failure proofs: a copy of the runtime without each part of the
#     registration fails the case that part is there for.
#
# Exits non-zero if any check fails.
set -u

REPO="$(cd "$(dirname "$0")/.." && pwd)"
IYI="${IYI:-$REPO/bin/iyi}"
WORK="$(mktemp -d)"
PSEP=':'
EXE=''
CASES="held quiet collects first masked many"
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    REPO="$(cygpath -m "$REPO")"
    WORK="$(cygpath -m "$WORK")"
    PSEP=';'
    EXE='.exe'
    CASES="held quiet collects first many"
    ;;
esac
trap 'rm -rf "$WORK"' EXIT
status=0

# build NAME PATH [OPTION...]
build() {
  local name="$1" path="$2"
  shift 2
  IYI_PATH="$path" "$IYI" build "$@" -o "$WORK/$name$EXE" "$REPO/bench/foreign_thread_exercise.iyi" >"$WORK/$name.log" 2>&1 && return 0
  echo "  $name does not build:"
  tail -12 "$WORK/$name.log" | cut -c1-200 | sed 's/^/    /'
  status=1
  return 1
}

# run NAME CASE: 0 when the case held; what it said, or how it died, in $said
run() {
  local code
  FOREIGN="$2" timeout -k 2 20 "$WORK/$1$EXE" >"$WORK/$1.$2.out" 2>&1
  code=$?
  said="$(tr -d '\r' <"$WORK/$1.$2.out" | head -n 1 | cut -c1-190)"
  case "$code" in
    0) return 0 ;;
    124 | 137) said="still running after 20 s" ;;
    1) [ -n "$said" ] || said="exit 1, nothing said" ;;
    126 | 127)
      echo "  $1 did not start: $said"
      exit 1
      ;;
    *) said="died, exit $code: ${said:-nothing said}" ;;
  esac
  return 1
}

SOURCES="$REPO/src${PSEP}$REPO/samples/iyi"
for mode in plain release; do
  echo "== $mode build"
  build "$mode" "$SOURCES" $([ "$mode" = release ] && echo --release) || continue
  for case in $CASES; do
    if run "$mode" "$case"; then echo "  $said"; else
      echo "  $case FAILED: $said"
      status=1
    fi
  done
  ended=0
  for n in 1 2 3 4 5 6 7 8 9 10; do
    if run "$mode" exit; then ended=$((ended + 1)); else last="$said"; fi
  done
  echo "  exit: $ended of 10 runs ended"
  [ "$ended" -eq 10 ] || {
    echo "    $last"
    status=1
  }
done

# proof NAME CASE FILE SCRIPT WHAT: the runtime with one line of FILE changed
# by the sed SCRIPT, which has to change exactly one, fails CASE.
proof() {
  local name="$1" case="$2" file="$3" script="$4" what="$5"
  local copy="$WORK/$name-src"
  mkdir -p "$copy/iyi"
  cp "$REPO"/src/iyi/*.iyi "$copy/iyi/"
  sed "$script" "$REPO/src/iyi/$file" >"$copy/iyi/$file"
  if [ "$(diff "$REPO/src/iyi/$file" "$copy/iyi/$file" | grep -c '^<')" != 1 ]; then
    echo "  $what: the line this proof changes is not in $file once"
    status=1
    return
  fi
  build "$name" "$copy${PSEP}$SOURCES" || return
  if run "$name" "$case"; then
    echo "  $what: $case HELD, so it proves nothing: $said"
    status=1
  else
    echo "  $what: $case fails: $said"
  fi
}

echo "== without each part"
proof no-adopt held prelude.iyi 's/^            IyiThread\.adopt$/            nil/' "no registration at the first allocation"
proof no-main collects thread.iyi '/def self\.expect_foreign/,/^    end/s/^      register_current$/      nil/' "the main thread not registered"
proof no-leave many thread.iyi '/def self\.leave/,/^    end/s/^      unlink(line)$/      nil/' "no leaving at the thread's end"
case "$(uname -s)" in
  Linux)
    proof main-top held thread.iyi 's/^        @@adopts ? libc_stack_top : 0_u64$/        0_u64/' "the main thread's stack top for every thread"
    ;;
esac
case "$CASES" in
  *masked*)
    proof no-unmask masked thread.iyi 's/^        signals = 1_u64\.unsafe_shl.*/        signals = 0_u64/' "the stop's signal left blocked"
    ;;
esac

[ "$status" -eq 0 ] && echo "foreign threads: ALL CHECKS PASSED"
exit $status
