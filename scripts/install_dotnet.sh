#!/usr/bin/env bash
# Install a .NET runtime user-locally (no root required). Needed by DIA-NN
# to read Thermo .raw files.
#
# Usage:
#   bash install_dotnet.sh <install-dir> [channel] [archive]
#     channel : .NET release channel, e.g. 8.0 (default; a bare major such
#               as 8 is taken as 8.0)
#     archive : optional dotnet-runtime-<channel>.x-linux-x64.tar.gz that is
#               already on disk - no network is used (offline install)
#   DOTNET_VERSION=8.0.<x>   pin a version instead of the channel's latest
#
# Downloads go through the pipeline's own downloader (fetch_url.sh: two
# sources, resumable, rate-limited, stall watchdog). Microsoft's
# dotnet-install.sh is deliberately not used: it resolves "latest" through
# three endpoints and aborts with "Failed to resolve the exact version
# number" when none of them answers, which happens on networks with only
# partial access to Microsoft's hosts. Here the version lookup and the
# archive each have two independent hosts, with a baked-in version as the
# last resort.
#
# Cache-first: skips when <install-dir>/dotnet already SERVES the wanted
# channel. Channels install side by side into the same root
# (host/fxr/<major>.x, shared/Microsoft.NETCore.App/<major>.x).
set -euo pipefail

DEST="${1:?Usage: install_dotnet.sh <install-dir> [channel] [archive]}"
CHANNEL="${2:-8.0}"
# a bare major ("8") means its release channel ("8.0"): the version feed
# and the messages below are keyed by the channel
[[ "$CHANNEL" == *.* ]] || CHANNEL="$CHANNEL.0"
ARCHIVE="${3:-}"
CHANNEL_MAJOR="${CHANNEL%%.*}"
# DIA-NN 2.6.1 refuses .NET 8 runtimes older than 8.0.17: a root holding
# only, say, 8.0.11 does NOT count as serving channel 8 and must be
# upgraded (a newer 8.0.x is installed alongside it).
DOTNET8_FLOOR="8.0.17"
# used only when no version feed is reachable: a version that exists on both
# archive hosts and is above DIA-NN's floor (older than the latest patch)
DOTNET_FALLBACK_VERSION="8.0.34"
FEEDS=(
    "https://builds.dotnet.microsoft.com/dotnet"
    "https://dotnetcli.azureedge.net/dotnet"
)

FETCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fetch_url.sh"
[[ -f "$FETCH" ]] || { echo "FAIL  fetch_url.sh not found next to install_dotnet.sh"; exit 1; }

serving_ok() {  # serving_ok <install-dir> <channel-major>: binary exists
    local out v # and serves a version recent enough for DIA-NN
    [[ -x "$1/dotnet" ]] || return 1
    out="$("$1/dotnet" --list-runtimes 2>/dev/null || true)"
    printf '%s\n' "$out" | grep -q "Microsoft\.NETCore\.App ${2}\." || return 1
    if [[ "$2" == "8" ]]; then
        # --list-runtimes lists versions ascending: judge by the newest 8.x
        v="$(printf '%s\n' "$out" | awk '/Microsoft\.NETCore\.App 8\./{v=$2} END{print v}')"
        [[ -n "$v" ]] || return 1
        [[ "$(printf '%s\n%s\n' "$DOTNET8_FLOOR" "$v" | sort -V | head -n1)" == "$DOTNET8_FLOOR" ]]
    else
        return 0
    fi
}

if serving_ok "$DEST" "$CHANNEL_MAJOR"; then
    echo "SKIP  .NET $CHANNEL runtime already present and recent enough ($DEST)"
    exit 0
fi

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) RID=linux-x64 ;;
    Linux-aarch64) RID=linux-arm64 ;;
    *)
        echo "FAIL  unsupported platform '$(uname -s)-$(uname -m)': this installer handles Linux x64/arm64 only"
        echo "      install the .NET $CHANNEL runtime into $DEST by hand and rerun"
        exit 1 ;;
esac

# a usable archive is a complete gzip tar (never trust a leftover part file:
# resuming onto a truncated or foreign file would corrupt the install)
archive_ok() { gzip -t "$1" >/dev/null 2>&1 && tar -tzf "$1" >/dev/null 2>&1; }
# gzip_head <file>: non-empty and starting with the gzip magic bytes - what
# a genuine partial download of the runtime archive looks like
gzip_head() { [[ -s "$1" && "$(head -c 2 "$1" | od -An -tx1 | tr -d ' \n')" == "1f8b" ]]; }

fetch_text() {  # fetch_text <url>: body of a small text resource, or failure
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 10 --max-time 40 --retry 1 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 40 -O - "$1" 2>/dev/null
    else
        local py
        py="$(command -v python3 || command -v python)" || return 1
        "$py" -c 'import sys, urllib.request; sys.stdout.write(urllib.request.urlopen(sys.argv[1], timeout=30).read().decode())' "$1" 2>/dev/null
    fi
}

PART=""
if [[ -n "$ARCHIVE" ]]; then
    [[ -s "$ARCHIVE" ]] || { echo "FAIL  .NET runtime archive not found: $ARCHIVE"; exit 1; }
    archive_ok "$ARCHIVE" || { echo "FAIL  not a readable .NET runtime archive (a complete gzip tar is expected): $ARCHIVE"; exit 1; }
    echo "RUN   Installing .NET $CHANNEL runtime from a local archive ($ARCHIVE) to $DEST"
else
    # 1) which version: explicit pin, then the release feeds (plain text,
    #    one line) on two independent hosts, then the known fallback
    VERSION="${DOTNET_VERSION:-}"
    VERSION="${VERSION#v}"
    if [[ -z "$VERSION" ]]; then
        echo "RUN   Resolving the latest .NET $CHANNEL runtime version"
        for feed in "${FEEDS[@]}"; do
            v="$(fetch_text "$feed/Runtime/$CHANNEL/latest.version" \
                | tr -d '\r' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
            if [[ "$v" == "$CHANNEL_MAJOR."* ]]; then VERSION="$v"; break; fi
        done
    fi
    if [[ -z "$VERSION" ]]; then
        VERSION="$DOTNET_FALLBACK_VERSION"
        echo "WARN  no version feed answered - falling back to the known version $VERSION"
    fi

    # 2) the archive: stable part file, so a later attempt resumes here
    ASSET="dotnet-runtime-$VERSION-$RID.tar.gz"
    PART="$DEST/.$ASSET.part"
    mkdir -p "$DEST"
    # a leftover is resumed onto ONLY when it is a genuine gzip prefix.
    # It must be vetted BEFORE the downloader runs: fetch_url.sh appends to
    # whatever is there, so an error page or a foreign file would turn the
    # first attempt into a corrupt archive.
    gzip_head "$PART" || rm -f "$PART"
    for attempt in 1 2; do
        archive_ok "$PART" && break          # complete from an earlier attempt
        echo "RUN   Downloading $ASSET (attempt $attempt; two sources, resumable)"
        FETCH_RESUME=1 bash "$FETCH" \
            "${FEEDS[0]}/Runtime/$VERSION/$ASSET" \
            "${FEEDS[1]}/Runtime/$VERSION/$ASSET" \
            "$PART" 2 2 || true
        archive_ok "$PART" && break
        # a partial that came down is kept and the next attempt resumes
        # onto it; anything else is dropped
        gzip_head "$PART" && continue
        rm -f "$PART"
        break
    done
    if ! archive_ok "$PART"; then
        echo "FAIL  could not download $ASSET from ${FEEDS[*]}"
        [[ -s "$PART" ]] && echo "      partial download kept at $PART for the next attempt; delete it to start from scratch"
        exit 1
    fi
    ARCHIVE="$PART"
fi

mkdir -p "$DEST"
echo "RUN   Extracting to $DEST ..."
tar -xzf "$ARCHIVE" -C "$DEST" || { echo "FAIL  extraction failed: $ARCHIVE"; exit 1; }
[[ -z "$PART" ]] || rm -f "$PART"

"$DEST/dotnet" --list-runtimes 2>/dev/null | grep -q "Microsoft\.NETCore\.App ${CHANNEL_MAJOR}\." \
    || { echo "FAIL  .NET $CHANNEL runtime not served after install ($DEST) - is the install directory on a noexec mount?"; exit 1; }
serving_ok "$DEST" "$CHANNEL_MAJOR" \
    || { echo "FAIL  .NET $CHANNEL runtime is too old for DIA-NN (needs $DOTNET8_FLOOR or later): $DEST"; exit 1; }
echo "OK    .NET $CHANNEL runtime installed: $DEST"
echo "      $("$DEST/dotnet" --list-runtimes 2>/dev/null | grep "Microsoft\.NETCore\.App ${CHANNEL_MAJOR}\." | tail -n1)"
