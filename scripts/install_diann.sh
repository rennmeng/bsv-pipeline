#!/usr/bin/env bash
# ============================================================
# Install DIA-NN (pinned version, default 2.6.1 = reference workflow)
#
# Usage:
#   bash scripts/install_diann.sh [install-dir]
#   Default install dir: /opt/diann (called automatically at docker build);
#   for conda/bare-metal:
#     bash scripts/install_diann.sh ~/diann-bin
#   Force reinstall: DIANN_FORCE=1 bash scripts/install_diann.sh
#
# Download sources (override via env, e.g. at docker build):
#   DIANN_URL_PRIMARY  default: official GitHub release
#   DIANN_URL_BACKUP   default: https://www.spliceview.cn/static/files/
#                      (upload the release zip there once for offline builds)
#
# Source: official DIA-NN GitHub release (Academia licence package).
# Confirm licence terms at dia-nn.com for commercial use.
# All downloads are silent, with a 15 s connect probe (fast-fail).
# ============================================================
set -euo pipefail

DIANN_VERSION="${DIANN_VERSION:-2.6.1}"
DEST="${1:-/opt/diann}"
BIN="$DEST/diann-linux"
URL_PRIMARY="${DIANN_URL_PRIMARY:-https://github.com/vdemichev/DiaNN/releases/download/2.0/DIA-NN-${DIANN_VERSION}-Academia-Linux.zip}"
URL_BACKUP="${DIANN_URL_BACKUP:-https://www.spliceview.cn/static/files/DIA-NN-${DIANN_VERSION}-Academia-Linux.zip}"

# Integrity check: SHA-256 of the official GitHub asset (release digest).
# Whichever source served the file is held to the same digest - a mirror
# that re-zips the package would fail here. DIANN_SHA256=<digest> admits a
# different (verified) build; DIANN_SHA256= (empty) skips the check.
DIANN_SHA256_KNOWN="f98e396af791f1903168b365a83fc2cc72208cc133281b9ce6ebe3a794b999ba"
DIANN_SHA256="${DIANN_SHA256-auto}"
if [[ "$DIANN_SHA256" == "auto" ]]; then
    if [[ "$DIANN_VERSION" == "2.6.1" ]]; then
        DIANN_SHA256="$DIANN_SHA256_KNOWN"
    else
        DIANN_SHA256=""
    fi
fi

# Idempotent: skip when present and not forced (same cache-first principle)
# complete = binary + models (DIA-NN 2.x needs ./models for the predictor);
# an incomplete install is treated as absent and repaired automatically
if [[ -x "$BIN" && -f "$DEST/models/dict.txt" && "${DIANN_FORCE:-0}" != "1" ]]; then
    echo "SKIP  DIA-NN already present ($BIN); set DIANN_FORCE=1 to reinstall"
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FETCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fetch_url.sh"
[[ -f "$FETCH" ]] || { echo "FAIL  fetch_url.sh not found next to install_diann.sh"; exit 1; }

# download to a STABLE part file so an interrupted attempt can resume
ZIP="$DEST/diann.zip.part"
echo "RUN   Downloading DIA-NN $DIANN_VERSION (~380 MB, resumable) ..."
if bash "$FETCH" "$URL_PRIMARY" "$URL_BACKUP" "$ZIP" 2 2; then
    :
else
    # tolerance: a resumed download may end non-zero when the file is already
    # complete (HTTP 416). Accept anything that looks like a zip.
    # the PK-magic tolerance only applies to the escalated RESUME path
    # (HTTP 416 = file already complete); a plain failed download leaves a
    # truncated file that merely starts with PK - rerun to resume it
    if [[ -n "${FETCH_RESUME:-}" && -s "$ZIP" && "$(head -c 2 "$ZIP" 2>/dev/null)" == "PK" ]]; then
        echo "WARN  download ended non-zero but the archive looks complete; continuing"
    else
        echo "FAIL  all download sources failed"
        exit 1
    fi
fi
[[ -s "$ZIP" ]] || { echo "FAIL  archive missing: $ZIP"; exit 1; }

if [[ -n "$DIANN_SHA256" ]]; then
    echo "RUN   Verifying SHA-256 ..."
    GOT="$(sha256sum "$ZIP" 2>/dev/null | awk '{print $1}' || true)"
    if [[ -z "$GOT" ]] && command -v shasum >/dev/null 2>&1; then
        GOT="$(shasum -a 256 "$ZIP" 2>/dev/null | awk '{print $1}' || true)"
    fi
    if [[ -z "$GOT" ]] && command -v python3 >/dev/null 2>&1; then
        GOT="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$ZIP" 2>/dev/null || true)"
    fi
    [[ -n "$GOT" ]] || { echo "FAIL  no sha256 tool available - set DIANN_SHA256= (empty) to skip verification"; exit 1; }
    if [[ "$GOT" != "$DIANN_SHA256" ]]; then
        echo "FAIL  SHA-256 mismatch"
        echo "      expected: $DIANN_SHA256"
        echo "      got     : $GOT"
        echo "      the archive is corrupt or not the official build;"
        echo "      admit a different verified build with DIANN_SHA256=<its-digest>, or skip with DIANN_SHA256="
        # the part file is resumable now: a corrupt or foreign file left in
        # place would be resumed onto at every rerun and never pass this
        # check - drop it so the next run fetches it again
        rm -f "$ZIP"
        echo "      the bad download was removed - rerun to fetch it again"
        exit 1
    fi
    echo "OK    SHA-256 verified"
fi

echo "RUN   Extracting ..."
mkdir -p "$TMP/unz" "$DEST"
if command -v unzip >/dev/null 2>&1; then
    unzip -q -o "$ZIP" -d "$TMP/unz"
elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$ZIP" "$TMP/unz"
elif command -v python >/dev/null 2>&1; then
    python -m zipfile -e "$ZIP" "$TMP/unz"
else
    echo "FAIL  need unzip or python to extract the archive"
    exit 1
fi

# locate the diann-linux binary (layout may vary between packages)
FOUND="$(find "$TMP/unz" -type f -name 'diann-linux' | head -1)"
[[ -n "$FOUND" ]] || { echo "FAIL  diann-linux not found after extraction"; exit 1; }
cp "$FOUND" "$BIN"
chmod +x "$BIN"

# ship the ENTIRE package directory (models/, configs, ...) - DIA-NN 2.x
# loads its neural-network models from ./models next to the binary
SRC_DIR="$(dirname "$FOUND")"
cp -r "$SRC_DIR"/. "$DEST/" 2>/dev/null || true
rm -f "$DEST/diann.zip.part" "$DEST/diann.zip.part.pid" 2>/dev/null || true

rm -f "$ZIP"
echo "OK    DIA-NN $DIANN_VERSION installed: $BIN"
"$BIN" --version 2>/dev/null || true
