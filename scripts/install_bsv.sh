#!/usr/bin/env bash
# ============================================================
# Install BioSpliceView (pinned tag) into a python environment -
# DIRECT file copy: no pip, no setuptools, no build step at all.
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
# What "install" means here: BioSpliceView is pure Python - a `scripts/`
# package folder plus an entry function. The folder is copied into the
# environment's site-packages and the `biospliceview` console script is
# written into the environment's bin (shebang = the target python, so it
# runs under the right interpreter with or without activation). Its
# runtime dependencies (pandas/openpyxl/pyfaidx/biopython) come with the
# bsv-pipeline environment itself (requirements.txt). Re-running replaces
# the previous copy.
# ============================================================
set -uo pipefail
PY="${1:?Usage: install_bsv.sh <target-python> [version]}"
VERSION="${2:-1.1.1}"

URL_PRIMARY="${BSV_URL_PRIMARY:-https://github.com/rennmeng/BioSpliceView/archive/refs/tags/v${VERSION}.tar.gz}"
URL_BACKUP="${BSV_URL_BACKUP:-https://www.spliceview.cn/static/files/main.tar.gz}"
LOCAL="${BSV_LOCAL:-}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/bsv-install.XXXXXX")"
trap '[ "$?" -eq 0 ] && rm -rf "$TMP"' EXIT   # on failure the sources survive

FETCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fetch_url.sh"
[[ -f "$FETCH" ]] || { echo "FAIL  fetch_url.sh not found next to install_bsv.sh"; exit 1; }

SITE="$("$PY" -c 'import sysconfig; print(sysconfig.get_paths()["purelib"])')" \
    || { echo "FAIL  could not locate the site-packages directory of $PY"; exit 1; }
BIN="$("$PY" -c 'import sysconfig; print(sysconfig.get_paths()["scripts"])')"

fail_guidance() {
    echo "FAIL  BioSpliceView could not be installed"
    echo "      fixes (any):"
    echo "        1) check this machine's access to github.com / www.spliceview.cn, then rerun"
    echo "        2) offline: on any machine with internet, download"
    echo "             $URL_PRIMARY"
    echo "           and copy it to <work_dir>/ref/biospliceview.tar.gz, then rerun"
    echo "           (finished stages are reused)"
    echo "        3) point the sources elsewhere: BSV_URL_PRIMARY / BSV_URL_BACKUP"
}

install_from() {  # install_from <tarball>: extract + direct copy; rc 0/1
    local tarball="$1" src got dir
    dir="$TMP/src.$$"; mkdir -p "$dir"
    tar -xzf "$tarball" -C "$dir" || { echo "FAIL  the tarball could not be extracted"; return 1; }
    src="$(find "$dir" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
    if [[ -z "$src" || ! -d "$src/scripts" ]]; then
        echo "FAIL  the tarball does not contain the BioSpliceView scripts package"
        return 1
    fi
    got="$(grep -m1 -E '^version *= *"' "$src/pyproject.toml" 2>/dev/null | sed 's/.*"\([^"]*\)".*/\1/')"
    [[ -n "$got" ]] || got="unknown"
    if [[ "$got" != "$VERSION" ]]; then
        echo "WARN  the source is version $got, not the pinned $VERSION (the unpinned mirror snapshot was used)"
    fi
    rm -rf "$SITE/scripts"                       # the env is dedicated to the pipeline
    cp -r "$src/scripts" "$SITE/scripts"
    mkdir -p "$BIN"
    {
        echo "#!$PY"
        echo "import sys"
        echo "from scripts.cli import main"
        echo 'if __name__ == "__main__":'
        echo "    sys.exit(main())"
    } > "$BIN/biospliceview"
    chmod +x "$BIN/biospliceview"
    # the copy is verified by its files - a full import would also pull the
    # runtime dependencies (pandas & co), which belong to the environment,
    # not to this installer
    if [[ ! -f "$SITE/scripts/cli.py" || ! -f "$BIN/biospliceview" ]]; then
        echo "FAIL  the copy did not land (scripts/cli.py or the console script is missing)"
        return 1
    fi
    echo "OK    BioSpliceView $got installed (direct copy into $SITE/scripts, entry $BIN/biospliceview)"
    [[ "$got" == "$VERSION" ]] || echo "WARN  installed version differs from the pinned $VERSION"
    return 0
}

# 1) offline drop-in
if [[ -n "$LOCAL" && -s "$LOCAL" ]]; then
    echo "RUN   Installing BioSpliceView from the offline drop-in ($LOCAL)"
    if install_from "$LOCAL"; then exit 0; fi
    echo "WARN  the drop-in tarball could not be installed - falling back to the network sources"
    rm -rf "$TMP"; mkdir -p "$TMP"
fi

# 2)+3) GitHub primary, spliceview.cn mirror backup
echo "RUN   Downloading BioSpliceView (primary: GitHub tag v$VERSION, backup: spliceview.cn mirror)"
if ! bash "$FETCH" "$URL_PRIMARY" "$URL_BACKUP" "$TMP/bsv.tar.gz" 2 3; then
    fail_guidance
    exit 1
fi
if install_from "$TMP/bsv.tar.gz"; then
    exit 0
fi
fail_guidance
exit 1
