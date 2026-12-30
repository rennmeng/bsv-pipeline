#!/usr/bin/env bash
# ============================================================
# Install BioSpliceView (pinned tag) into a python environment.
#
# Usage:
#   bash install_bsv.sh <target-python> [version]      (default version: 1.1.1)
#
# The pipeline calls this with the managed env's python and
#   BSV_LOCAL=<work_dir>/ref/biospliceview.tar.gz
#
# Sources, in order:
#   1. $BSV_LOCAL          offline drop-in tarball, no download at all
#   2. GitHub tag v<version>  (primary, 2 tries)
#   3. https://www.spliceview.cn/static/files/main.tar.gz
#                          (backup, 3 tries; branch snapshot - the
#                           installed version may differ from <version>,
#                           which only WARNS)
#
# Env overrides (same conventions as install_diann.sh):
#   BSV_LOCAL  BSV_URL_PRIMARY  BSV_URL_BACKUP
#
# pip flags: --no-deps (the bsv-pipeline env already carries
# pandas/openpyxl/pyfaidx/biopython via requirements.txt; letting pip
# resolve dependencies here could drag in a numpy 2.x and break
# rmats=4.3.0). Build falls back from --no-build-isolation (env
# setuptools) to build isolation (fetches setuptools from PyPI).
# ============================================================
set -uo pipefail
PY="${1:?Usage: install_bsv.sh <target-python> [version]}"
VERSION="${2:-1.1.1}"

URL_PRIMARY="${BSV_URL_PRIMARY:-https://github.com/rennmeng/BioSpliceView/archive/refs/tags/v${VERSION}.tar.gz}"
URL_BACKUP="${BSV_URL_BACKUP:-https://www.spliceview.cn/static/files/main.tar.gz}"
LOCAL="${BSV_LOCAL:-}"

FETCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fetch_url.sh"
[[ -f "$FETCH" ]] || { echo "FAIL  fetch_url.sh not found next to install_bsv.sh"; exit 1; }

installed_version() { "$PY" -m pip show BioSpliceView 2>/dev/null | awk '/^Version/{print $2}'; }
ok_installed() {
    "$PY" -m pip show BioSpliceView 2>/dev/null | grep -q '^Version' || return 1
    local got; got="$(installed_version)"
    echo "OK    BioSpliceView $got installed ($(command -v "$PY" 2>/dev/null || echo "$PY"))"
    [[ "$got" == "$VERSION" ]] \
        || echo "WARN  installed version $got differs from the pinned $VERSION (the unpinned mirror snapshot was used)"
    return 0
}
install_tar() {
    "$PY" -m pip install -q --no-cache-dir --no-deps --no-build-isolation \
        --retries 3 --timeout 60 "$1" \
    || "$PY" -m pip install -q --no-cache-dir --no-deps \
        --retries 3 --timeout 60 "$1"   # isolation fallback: fetches build deps from PyPI
}

# 1) offline drop-in
if [[ -n "$LOCAL" && -s "$LOCAL" ]]; then
    echo "RUN   Installing BioSpliceView from the offline drop-in ($LOCAL)"
    if install_tar "$LOCAL" && ok_installed; then exit 0; fi
    echo "WARN  the drop-in tarball could not be installed - falling back to the network sources"
fi

# 2)+3) GitHub primary, spliceview.cn mirror backup
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "RUN   Downloading BioSpliceView (primary: GitHub tag v$VERSION, backup: spliceview.cn mirror)"
if bash "$FETCH" "$URL_PRIMARY" "$URL_BACKUP" "$TMP/bsv.tar.gz" 2 3 \
   && install_tar "$TMP/bsv.tar.gz" && ok_installed; then
    exit 0
fi

echo "FAIL  BioSpliceView could not be installed (all sources exhausted)"
echo "      fixes (any):"
echo "        1) check this machine's access to github.com / www.spliceview.cn, then rerun"
echo "        2) offline: on any machine with internet, download"
echo "             $URL_PRIMARY"
echo "           and copy it to <work_dir>/ref/biospliceview.tar.gz, then rerun"
echo "           (finished stages are reused)"
echo "        3) point the sources elsewhere: BSV_URL_PRIMARY / BSV_URL_BACKUP"
exit 1
