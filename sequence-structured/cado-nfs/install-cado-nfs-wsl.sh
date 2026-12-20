#!/usr/bin/env bash
set -euo pipefail

if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
else
    echo "Cannot identify the WSL Linux distribution." >&2
    exit 1
fi

if [[ "\${ID:-}" != "ubuntu" && "\${ID:-}" != "debian" ]]; then
    echo "This installer currently supports Ubuntu or Debian under WSL2; found \${ID:-unknown}." >&2
    exit 1
fi

CADO_HOME="\${CADO_NFS_HOME:-$HOME/src/cado-nfs}"
BUILD_JOBS="\${CADO_BUILD_JOBS:-8}"

if [[ -e "$CADO_HOME" && ! -d "$CADO_HOME/.git" ]]; then
    echo "Refusing to use $CADO_HOME because it exists and is not a Git checkout." >&2
    exit 1
fi

echo "[1/4] Installing CADO-NFS build dependencies..."
sudo apt-get update
sudo apt-get install -y \
    build-essential \
    cmake \
    git \
    gzip \
    libgmp-dev \
    libmpfr-dev \
    libhwloc-dev \
    pkg-config \
    python3 \
    python3-dev \
    python3-venv \
    python3-requests \
    python3-flask \
    rsync

gcc_major="$(gcc -dumpversion | cut -d. -f1)"
cmake_version="$(cmake --version | awk 'NR == 1 { print $3 }')"
python_version="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"

if (( gcc_major < 10 )); then
    echo "CADO-NFS 3.x requires GCC >= 10; found $(gcc --version | head -n 1)." >&2
    exit 1
fi
if [[ "$(printf '%s\n' 3.18 "$cmake_version" | sort -V | head -n 1)" != "3.18" ]]; then
    echo "CADO-NFS requires CMake >= 3.18; found $cmake_version." >&2
    exit 1
fi
if [[ "$(printf '%s\n' 3.8 "$python_version" | sort -V | head -n 1)" != "3.8" ]]; then
    echo "CADO-NFS requires Python >= 3.8; found $python_version." >&2
    exit 1
fi

echo "[2/4] Checking out the official CADO-NFS repository..."
mkdir -p "$(dirname "$CADO_HOME")"
if [[ ! -d "$CADO_HOME/.git" ]]; then
    git clone --recurse-submodules https://github.com/cado-nfs/cado-nfs.git "$CADO_HOME"
else
    echo "Existing CADO-NFS checkout found at $CADO_HOME; it will not be modified or pulled."
fi

echo "[3/4] Checking Python requirements..."
python3 - <<'PY'
import flask
import requests
print("Python requirements are available.")
PY

echo "[4/4] Building CADO-NFS with $BUILD_JOBS jobs..."
make -C "$CADO_HOME" -j"$BUILD_JOBS"

if [[ ! -f "$CADO_HOME/cado-nfs.py" ]]; then
    echo "Build finished, but cado-nfs.py is missing from $CADO_HOME." >&2
    exit 1
fi

echo
echo "CADO-NFS build completed."
echo "Source tree: $CADO_HOME"
echo "Use this path in WSL as CADO_NFS_HOME if you store CADO-NFS elsewhere."
