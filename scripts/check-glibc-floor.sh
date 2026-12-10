#!/usr/bin/env bash
# Fails when a Linux binary needs a glibc newer than the build baseline floor (default 2.36, kept from
# the Debian 12 container baseline so Ubuntu 22.04/24.04, Debian 13, and Raspberry Pi OS stay compatible).
# The highest GLIBC_x.y symbol version in the dynamic symbol table is the
# oldest glibc the binary runs on.
#
#   check-glibc-floor.sh BINARY [MAX]
#
# OBJDUMP overrides the objdump binary (the unit test uses a stub).
set -u

bin=${1:-}
max=${2:-2.36}
[ -n "$bin" ] || { echo "usage: check-glibc-floor.sh BINARY [MAX]" >&2; exit 64; }
case $max in [0-9]*.[0-9]*) ;; *) echo "MAX must look like 2.36" >&2; exit 64 ;; esac

dump=$("${OBJDUMP:-objdump}" -T "$bin" 2>&1) || { echo "GATE glibc fail objdump -T failed on $bin: $dump" >&2; exit 2; }

# Compare as (major, minor) integers: 2.4 is older than 2.36, which a string or float compare gets wrong.
highest=$(printf '%s\n' "$dump" | grep -o 'GLIBC_[0-9][0-9]*\.[0-9][0-9]*\(\.[0-9][0-9]*\)\?' | sed 's/^GLIBC_//' \
  | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
if [ -z "$highest" ]; then
  echo "GATE glibc pass $bin has no versioned GLIBC symbols (max $max)"
  exit 0
fi

older_or_equal() { # a b: is version a <= version b
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" = "$2" ]
}
if older_or_equal "$highest" "$max"; then
  echo "GATE glibc pass $bin needs GLIBC_$highest at most (max $max)"
else
  echo "GATE glibc fail $bin needs GLIBC_$highest, above the floor $max" >&2
  printf '%s\n' "$dump" | grep "GLIBC_$highest" | sed 's/^/  /' >&2
  exit 1
fi
