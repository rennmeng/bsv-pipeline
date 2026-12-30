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
# pandas/openpyxl/pyfaidx/biopython via requirements.txt - the deliberate
# superset of BioSpliceView's declared dependencies; letting pip resolve
# dependencies here could drag in a numpy 2.x and break rmats=4.3.0).
# The environment also ships setuptools>=61 + wheel (environment.yml), so
# the sdist builds with --no-build-isolation and no PyPI access; the
# bootstrap below is only a safety net for older envs. The build falls
# back to pip's build isolation (which fetches build deps from the
# configured index). Every pip failure keeps its log and shows the tail -
# the server run of 2026-12-30 failed here silently under -q.
# ============================================================
set -uo pipefail
PY="${1:?Usage: install_bsv.sh <target-python> [version]}"
VERSION="${2:-1.1.1}"

URL_PRIMARY="${BSV_URL_PRIMARY:-https://github.com/rennmeng/BioSpliceView/archive/refs/tags/v${VERSION}.tar.gz}"
URL_BACKUP="${BSV_URL_BACKUP:-https://www.spliceview.cn/static/files/main.tar.gz}"
LOCAL="${BSV_LOCAL:-}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/bsv-install.XXXXXX")"
PIP_LOG="$TMP/pip-install.log"
trap '[ "$?" -eq 0 ] && rm -rf "$TMP"' EXIT   # on failure the pip log survives

FETCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fetch_url.sh"
[[ -f "$FETCH" ]] || { echo "FAIL  fetch_url.sh not found next to install_bsv.sh"; exit 1; }

installed_version() { "$PY" -m pip show BioSpliceView 2>/dev/null | awk '/^Version/{print $2}'; }
ok_installed() {
    "$PY" -m pip show BioSpliceView 2>/dev/null | grep -q '^Version' || return 1
    local got; got="$(installed_version)"
    echo "OK    BioSpliceView $got installed ($(command -v "$PY" 2>/dev/null || echo "$PY"))"
    [[ "$got" == "$VERSION" ]] \
        || echo "WARN  installed version $got differs from the pinned $VERSION (the unpinned mirror snapshot was used)"
    # BSV was installed --no-deps: verify the environment actually covers
    # its declared dependencies (requirements.txt is their superset; this
    # catches the lists drifting apart)
    if ! "$PY" -m pip check >/dev/null 2>&1; then
        echo "WARN  pip check reports unmet dependency requirements - run '$PY -m pip check' for the list"
        echo "WARN  requirements.txt should stay a superset of BioSpliceView's declared dependencies"
    fi
    return 0
}
pip_ok() { "$PY" -m pip --version >/dev/null 2>&1; }
setuptools_ok() {
    local v
    v="$("$PY" -c 'import setuptools; print(setuptools.__version__)' 2>/dev/null)" || return 1
    [[ -n "$v" ]] && [[ "$(printf '%s\n%s\n' "61" "$v" | sort -V | head -n1)" == "61" ]]
}
ensure_build_deps() {
    if setuptools_ok; then return 0; fi
    echo "NOTE  the environment's setuptools is missing or older than 61 - fetching setuptools + wheel first"
    "$PY" -m pip install -q --retries 3 --timeout 60 "setuptools>=61" wheel >>"$PIP_LOG" 2>&1 \
        || { echo "NOTE  setuptools/wheel could not be fetched (offline index?) - trying the build anyway"; return 1; }
    return 0
}
show_pip_fail() {
    echo "FAIL  pip could not build/install BioSpliceView - last lines of the pip log:"
    tail -n 15 "$PIP_LOG" 2>/dev/null | sed 's/^/        /'
    echo "      the full pip log is kept at: $PIP_LOG"
}
install_tar() {  # install_tar <tarball>: --no-deps, two build strategies
    local tarball="$1"
    : > "$PIP_LOG"
    if ! pip_ok; then
        echo "FAIL  $PY has no usable pip - the target environment needs the pip package"
        return 1
    fi
    echo "NOTE  building from the sdist with the environment's setuptools"
    if ensure_build_deps \
       && "$PY" -m pip install -q --no-cache-dir --no-deps --no-build-isolation \
            --retries 3 --timeout 60 "$tarball" >>"$PIP_LOG" 2>&1; then
        return 0
    fi
    echo "NOTE  that did not work - retrying with pip's build isolation (fetches setuptools/wheel from the configured index)"
    if "$PY" -m pip install -q --no-cache-dir --no-deps \
            --retries 3 --timeout 60 "$tarball" >>"$PIP_LOG" 2>&1; then
        return 0
    fi
    show_pip_fail
    return 1
}

# 1) offline drop-in
if [[ -n "$LOCAL" && -s "$LOCAL" ]]; then
    echo "RUN   Installing BioSpliceView from the offline drop-in ($LOCAL)"
    if install_tar "$LOCAL" && ok_installed; then exit 0; fi
    echo "WARN  the drop-in tarball could not be installed - falling back to the network sources"
fi

# 2)+3) GitHub primary, spliceview.cn mirror backup
echo "RUN   Downloading BioSpliceView (primary: GitHub tag v$VERSION, backup: spliceview.cn mirror)"
if bash "$FETCH" "$URL_PRIMARY" "$URL_BACKUP" "$TMP/bsv.tar.gz" 2 3 \
   && install_tar "$TMP/bsv.tar.gz" && ok_installed; then
    exit 0
fi

echo "FAIL  BioSpliceView could not be installed (all sources exhausted)"
echo "      the pip build log is kept at: $PIP_LOG"
echo "      fixes (any):"
echo "        1) check this machine's access to github.com / www.spliceview.cn and the configured pip index, then rerun"
echo "        2) offline: on any machine with internet, download"
echo "             $URL_PRIMARY"
echo "           and copy it to <work_dir>/ref/biospliceview.tar.gz, then rerun"
echo "           (finished stages are reused)"
echo "        3) point the sources elsewhere: BSV_URL_PRIMARY / BSV_URL_BACKUP"
exit 1
