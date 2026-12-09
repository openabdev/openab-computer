#!/usr/bin/env bash
# Builds the Linux hands node release binary inside a Debian 12 build-baseline container, so it links
# against glibc 2.36 and runs on Ubuntu 22.04/24.04, Debian 13, Raspberry Pi OS (trixie) and newer.
# A binary built on an Ubuntu 24.04 runner can need a newer glibc (the arm64 one needed 2.39 in 0.13.0).
#
#   scripts/build-linux-debian12.sh
#
# Run from anywhere; it builds poc/reverse-attach-linux of this checkout and leaves the result in
# poc/reverse-attach-linux/target/release/oab-computer, the same path a host `cargo build --release`
# uses. The container runs on the host architecture, so amd64 and arm64 runners each build their own.
# OAB_RELEASE_VERSION is passed through when set. Needs docker and network (apt, rustup, crates.io).
set -euo pipefail

# debian:12-slim, the multi-architecture index digest, resolved 2026-11-17. Pinned by digest, not by
# tag. Keep it equal to DEBIAN12_IMAGE in .github/workflows/linux-release-smoke.yml
# (scripts/test-check-glibc-floor.sh checks that).
: "${DEBIAN12_IMAGE:=debian@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc}"

root=$(cd "$(dirname "$0")/.." && pwd)
uid=$(id -u)
gid=$(id -g)

docker run --rm \
  -v "$root:/src" \
  -e OAB_RELEASE_VERSION="${OAB_RELEASE_VERSION:-}" \
  -e HOST_UID="$uid" -e HOST_GID="$gid" \
  "$DEBIAN12_IMAGE" \
  bash -euo pipefail -c '
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends build-essential ca-certificates curl >/dev/null
    export CARGO_HOME=/tmp/cargo RUSTUP_HOME=/tmp/rustup PATH=/tmp/cargo/bin:$PATH
    curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable >/dev/null
    cd /src/poc/reverse-attach-linux
    if [ -z "$OAB_RELEASE_VERSION" ]; then unset OAB_RELEASE_VERSION; fi
    cargo build --release
    chown -R "$HOST_UID:$HOST_GID" target
    # sed reads to EOF, so ldd never gets SIGPIPE under pipefail (head -n 1 exited early, #197).
    ldd --version | sed -n 1p
  '
