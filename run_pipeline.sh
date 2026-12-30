#!/usr/bin/env bash
# ============================================================
#  bsv-pipeline end-to-end splicing pipeline (standalone)
#
#  FASTQ/BAM -> rMATS -> BioSpliceView -> search DB -> DIA-NN -> summary
#
#  Usage:
#    bash run_pipeline.sh <pipeline.conf>
#
#  * All tunable parameters live in the config file
#    (Part 1 = the only paths to edit)
#  * Tools are resolved from the managed conda env (CONDA_ENV_NAME, created
#    by environment.yml) first, then PATH; explicit config paths always win
#    - a new machine runs seamlessly after `conda env create -f environment.yml`
#  * Heavy tools log to files; the terminal shows conclusions only
#  * Interrupted runs resume in place; NO_COLOR=1 disables colors
# ============================================================
set -euo pipefail

CONF="${1:?Usage: bash run_pipeline.sh <pipeline.conf>}"
CONF="$(realpath "$CONF")"
# shellcheck source=/dev/null
source "$CONF"

# ------------------------------------------------------------
# Terminal styles
# ------------------------------------------------------------
if [[ -z "${NO_COLOR:-}" ]]; then
    R='\033[0m'; B='\033[1m'; DIM='\033[2m'
    # status hues come in three brightness levels: bright (key message),
    # bold (tags), dim (secondary detail in the same hue)
    CYAN='\033[36m';  CB='\033[1;36m'; CD='\033[2;36m'
    GREEN='\033[32m'; GB='\033[1;32m'; GD='\033[2;32m'
    YELLOW='\033[33m'; YB='\033[1;33m'; YD='\033[2;33m'
    RED='\033[31m';   RB='\033[1;31m'; RD='\033[2;31m'
    WHITE='\033[97m'; WB='\033[1;97m'
    BLUE='\033[34m'; MAGENTA='\033[35m'
else
    R=''; B=''; DIM=''; BLUE=''; GREEN=''; YELLOW=''; RED=''; CYAN=''; MAGENTA=''; WHITE=''
    CB=''; CD=''; GB=''; GD=''; YB=''; YD=''; RB=''; RD=''; WB=''
fi

# ------------------------------------------------------------
# Output language: boxes, tags, notes
# ------------------------------------------------------------
# Glyph set: braille dot spinner everywhere; box-drawing rules and arrows
# everywhere (ASCII fallback via NO_UNICODE=1); block bar / middot only in
# Windows Terminal (WT_SESSION) or UNICODE_FANCY=1.
# Output standard (shared by the Python helpers via scripts/bsvterm.py):
#   <tag>  message     tags are exactly 4 chars + two spaces:
#                      OK / RUN / SKIP / HAVE / INFO / WARN / FAIL
#   note lines are 6-space indented (aligned with the message column)
UI_H='─'
UI_TL='┌'; UI_TR='┐'; UI_BL='└'; UI_BR='┘'; UI_VV='│'
UI_BAR_F='#'; UI_BAR_E='.'; UI_SEP='|'; UI_ARROW='→'
UI_SPIN=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)   # standard braille dot spinner, white, at line head
if [[ -n "${WT_SESSION:-}" || "${UNICODE_FANCY:-0}" == 1 ]]; then
    UI_BAR_F='█'; UI_BAR_E='░'; UI_SEP='·'
fi
if [[ "${NO_UNICODE:-0}" == 1 ]]; then
    UI_H='-'
    UI_TL='+'; UI_TR='+'; UI_BL='+'; UI_BR='+'; UI_VV='|'
    UI_BAR_F='#'; UI_BAR_E='.'; UI_SEP='-'
    UI_ARROW='->'
    UI_SPIN=( '-' '\' '|' '/' )   # pure-ASCII fallback
fi
# non-UTF-8 locale: braille spinner frames render as '?' on such terminals
# (font/encoding) - downgrade the spinner only; manual NO_UNICODE=1 still
# forces the full ASCII set
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]*) ;;
    *) UI_SPIN=( '-' '\' '|' '/' ) ;;
esac

BOXW=64   # inner width of boxes (adapts to the terminal, clamped to 60..100)
if _tc="$( { stty size < /dev/tty; } 2>/dev/null | cut -d' ' -f2)" \
   && [[ "$_tc" =~ ^[0-9]+$ && "$_tc" -ge 62 ]]; then
    BOXW=$(( _tc - 2 )); (( BOXW > 100 )) && BOXW=100
fi

# headline <content-with-colors>: full-width section rule, content
# embedded after a double dash, padded to the terminal width
headline() {  # headline <content>
    local content="$1" vis fill rule
    vis=$(vislen "$content")
    fill=$(( BOXW + 2 - 3 - vis - 1 )); (( fill < 3 )) && fill=3
    rule=$(printf -- "${UI_H}%.0s" $(seq 1 $fill))
    echo -e "${DIM}── ${R}${content} ${DIM}${rule}${R}"
}

# ui_box <content-with-colors>: single-line box, total width BOXW+2 so it
# aligns with headline() rules. Used for stage banners and the completion
# header; ASCII fallback via UI_TL/UI_TR/UI_BL/UI_BR/UI_VV.
ui_box() {  # ui_box <content>
    local content="$1" vis pad rule sp
    vis=$(vislen "$content")
    pad=$(( BOXW - 2 - vis )); (( pad < 1 )) && pad=1
    rule=$(printf -- "${UI_H}%.0s" $(seq 1 $BOXW))
    sp="$(printf -- ' %.0s' $(seq 1 $pad))"
    echo -e "${DIM}${UI_TL}${rule}${UI_TR}${R}"
    echo -e "${DIM}${UI_VV}${R} ${content}${sp} ${DIM}${UI_VV}${R}"
    echo -e "${DIM}${UI_BL}${rule}${UI_BR}${R}"
}

banner() {  # banner <n/total | label> <title> [subtitle] [timeline-label]
    local n="${1%%/*}" total="${1##*/}"
    local title="$2" sub="${3:-}" lbl="${4:-}" bar="" filled empty seg i head
    if [[ "$n" =~ ^[0-9]+$ && "$total" =~ ^[0-9]+$ ]]; then
        head="${B}${CYAN}STAGE ${n}/${total}${R} ${DIM}${UI_SEP}${R} ${B}${WHITE}${title}${R}"
        STAGE_NO=$n; STAGE_OF=$total   # globals: the status line's overall bar
        filled=$(( (n - 1) * 24 / total )); (( filled < 0 )) && filled=0
        empty=$(( 24 - filled )); seg=""
        for ((i = 0; i < filled; i++)); do seg+="$UI_BAR_F"; done
        bar="[${CYAN}${seg}${R}${DIM}$(printf -- "${UI_BAR_E}%.0s" $(seq 1 $empty))${R}]  progress ${B}${CYAN}${n}/${total}${R}"
    else
        head="${B}${WHITE}${title}${R}"
        STAGE_NO=""; STAGE_OF=""
    fi
    echo ""
    ui_box "$head"
    [[ -n "$sub" ]] && echo -e "  ${DIM}$sub${R}"
    [[ -n "$bar" ]] && echo -e "  $bar"
    STAGE_CUR="${lbl:-$1}"
}

# Tag functions paint the WHOLE line in the status hue, with brightness
# hierarchy inside it: bold tag, bright key message, dim secondary detail
# (paths in parentheses, log locations after "->", multi-line fix hints).
ok()   { local m lbl; m="$*"; lbl="OK  "; if [[ "$m" == *" -> "* ]]; then echo -e "${GB}${lbl}${R}  ${GREEN}${m%% -> *}${GD} -> ${m#* -> }${R}"; else echo -e "${GB}${lbl}${R}  ${GREEN}$m${R}"; fi; }
skip() { local m lbl; m="$*"; lbl="SKIP"; if [[ "$m" == *"("* ]]; then echo -e "${GB}${lbl}${R}  ${DIM}${m%%(*}${GD}(${m#*(}${R}"; else echo -e "${GB}${lbl}${R}  ${DIM}$m${R}"; fi; }
run_() { local m lbl; m="$*"; lbl="RUN "; if [[ "$m" == *"("* ]]; then echo -e "${CB}${lbl}${R}  ${CYAN}${m%%(*}${CD}(${m#*(}${R}"; else echo -e "${CB}${lbl}${R}  ${CYAN}$m${R}"; fi; }
have() { local m lbl; m="$*"; lbl="HAVE"; if [[ "$m" == *"("* ]]; then echo -e "${DIM}${lbl}${R}  ${DIM}${m%%(*}${DIM}(${m#*(}${R}"; else echo -e "${DIM}${lbl}${R}  ${DIM}$m${R}"; fi; }
warn() { echo -e "${YB}WARN${R}  ${YELLOW}$*${R}"; }
die()  { local m first rest; m="$*"; first="${m%%$'\n'*}"; rest="${m#*$'\n'}"; if [[ "$rest" != "$m" ]]; then echo -e "${RB}FAIL${R}  ${RED}$first${R}" >&2; echo -e "${DIM}${rest}${R}" >&2; else echo -e "${RB}FAIL${R}  ${RED}$m${R}" >&2; fi; exit 1; }
note() { echo -e "${DIM}      $*${R}"; }
kv() {  # kv <label> <value>: info line with a dim label, bright value
    local lbl
    printf -v lbl '%-8s' "$1"
    echo -e "  ${DIM}${lbl}${R} $2"
}
stage_begin() { STAGE_T0="${SECONDS:-0}"; }
stage_end() {
    local dt=$(( (${SECONDS:-0}) - STAGE_T0 ))
    STAGE_TIMELINE+=("${STAGE_CUR}|$dt")
    note "elapsed $(fmt_secs "$dt")"
}
fmt_secs() {  # seconds -> "1h 03m 12s" / "42s"
    local t="$1" h m s
    if (( t < 60 )); then echo "${t}s"; return; fi
    h=$(( t / 3600 )); m=$(( (t % 3600) / 60 )); s=$(( t % 60 ))
    if (( h > 0 )); then echo "${h}h $(printf '%02d' $m)m $(printf '%02d' $s)s"
    else echo "${m}m $(printf '%02d' $s)s"; fi
}
fmt_secs_c() {  # compact, for the status-line width budget: "1h03m" / "3m21s" / "42s"
    local t="$1" h m s
    if (( t < 60 )); then echo "${t}s"; return; fi
    h=$(( t / 3600 )); m=$(( (t % 3600) / 60 )); s=$(( t % 60 ))
    if (( h > 0 )); then echo "${h}h$(printf '%02d' $m)m"
    else echo "${m}m$(printf '%02d' $s)s"; fi
}
fmt_bytes() {  # bytes -> "813 B" / "12 kB" / "4.2 MB" / "1.8 GB"
    awk -v b="${1:-0}" 'BEGIN {
        if      (b < 1024)       printf "%d B",  b
        else if (b < 1048576)    printf "%d kB", b / 1024
        else if (b < 1073741824) printf "%.1f MB", b / 1048576
        else                     printf "%.1f GB", b / 1073741824
    }'
}
vislen() {  # vislen <text containing \033 escapes>: rendered char count
    printf '%b' "$1" 2>/dev/null | sed $'s/\x1b\\[[0-9;]*[mK]//g' | wc -m | tr -d ' '
}

# Run a heavy tool with its output captured to a log file; the terminal
# only sees our conclusion lines. On failure, print the log tail.
tail_fail() {  # tail_fail <log>
    echo -e "${RED}[FAIL]${R} last lines of $1:" >&2
    { printf '%b' "$DIM"; tail -n 15 "$1" 2>/dev/null | sed "s/^/        /"; printf '%b' "$R"; } >&2
}
run_logged() {  # run_logged <log-file> <cmd> [args...]
    local log="$1"; shift
    if "$@" >"$log" 2>&1; then return 0; fi
    tail_fail "$log"
    return 1
}

# Sum of %cpu over a pid AND all of its descendants (each value is that
# process's lifetime average). The direct child of run_streamed is often a
# wrapper (rmats.py, DIA-NN) that just waits on worker children (STAR), so
# sampling the child alone reads ~0% while the whole tree is fully busy.
tree_cpu() {  # tree_cpu <root-pid>
    ps -eo pid=,ppid=,pcpu= 2>/dev/null | awk -v root="$1" '
        { cpu[$1] = $3; par[$1] = $2 }
        END {
            sum = 0
            for (p in par) {
                q = p
                while (q in par) {
                    if (q == root) { sum += cpu[p]; break }
                    q = par[q]
                }
            }
            printf "%.0f\n", sum
        }'
}

# Live status line support: while a streamed tool runs, ONE line is redrawn
# in place on the terminal (via /dev/tty, so the run log stays clean: only
# durable lines go to stdout). STREAM_BAR=0 disables it; without a tty
# (CI, pipes) the heartbeat falls back to plain per-beat lines.
bar_tty() {  # prints the tty path usable for live redraws, or nothing
    [[ "${STREAM_BAR:-1}" == "1" ]] || return 0
    # probe by writing (a bare CR): stat-based -w can pass on broken ttys
    { printf '\r' > /dev/tty; } 2>/dev/null || return 0
    echo /dev/tty
}
tty_clear_line() {  # tty_clear_line <tty-dev>: erase a drawn status line
    [[ -n "${1:-}" ]] || return 0
    # appended: identical on a terminal device, and a file given as
    # STREAM_BAR_TTY keeps every frame instead of only the last one
    { printf '\r\033[K' >> "$1"; } 2>/dev/null || true
}

# ------------------------------------------------------------
# Progress trackers
# ------------------------------------------------------------
# A status line is only as good as its source, so every number shown is
# read from what the tool itself reports - never estimated. Two hooks run
# inside the status-line process and keep three variables up to date:
#   P_DONE / P_TOTAL   completed and total units, in any integer scale
#   P_LABEL            the step running right now, in the tool's own terms
#   STREAM_PARSER=<fn>  receives the log lines not read yet on stdin
#   STREAM_PROBE=<fn>   inspects the tool's working files (live counters)
# A tool that reports no denominator gets its name (STREAM_STEP), not a
# percentage. The log is consumed incrementally by BYTE offset, so the
# status-line process runs under LC_ALL=C. A last line that is still
# being written (no newline yet) is left for the next round - and only
# that one: a completed line must reach the screen on the very next
# refresh, never one line later.
p_feed() {  # p_feed <log>: new complete lines -> STREAM_PARSER
    local n
    [[ -n "${STREAM_PARSER:-}" && -f "$1" ]] || return 0
    n="$(wc -c < "$1" 2>/dev/null)" || return 0
    [[ "$n" =~ ^[0-9]+$ ]] || return 0
    (( n <= P_OFF )) && return 0
    if [[ -z "$(tail -c 1 "$1" 2>/dev/null)" ]]; then
        # the log ends with a newline: everything new is a complete line
        "$STREAM_PARSER" < <(tail -c "+$((P_OFF + 1))" "$1" 2>/dev/null)
    else
        "$STREAM_PARSER" < <(tail -c "+$((P_OFF + 1))" "$1" 2>/dev/null | head -n -1)
    fi
    return 0
}
p_refresh() {  # p_refresh <log>: new log lines, then the working files
    p_feed "$1"
    if [[ -n "${STREAM_PROBE:-}" ]]; then "$STREAM_PROBE"; fi
    return 0
}
sample_label() {  # sample_label <R1 path>: sample name for the status line
    local b="${1##*/}" o
    b="${b%.gz}"; b="${b%.bz2}"; b="${b%.xz}"
    b="${b%.fastq}"; b="${b%.fq}"
    o="$b"
    [[ "$b" == *"_R1_"* ]] && b="${b%%_R1_*}"   # "WT_R1_001" -> WT
    b="${b%_R1}"; b="${b%.R1}"; b="${b%_R1_}"
    # the Illumina-style mate suffix only when the name has no R1 marker:
    # "WT-1_R1" is sample WT-1 - a replicate number is never a mate marker
    if [[ "$b" == "$o" ]]; then b="${b%_1}"; b="${b%.1}"; fi
    printf '%s' "$b"
}

# ---- STAR genomeGenerate (Stage 0) ----
# STAR prints every phase change on the console, in this order: reading the
# genome, sorting the suffix array (by far the longest phase, in chunks: one
# SA_<n> file per finished chunk; their number is in Log.out, which is why
# build_star_index.sh sets --outFileNamePrefix; the files are deleted again
# while the array is packed, so they count only during the chunk phase),
# packing the array and building its index, the GTF and the junction
# insertion, and only then writing Genome / SA / SAindex to disk.
# Units of 100: genome | suffix array | packing + index | GTF + junctions |
# writing the index.
pp_staridx() {
    local l
    while IFS= read -r l; do
        P_OFF=$(( P_OFF + ${#l} + 1 ))
        case "$l" in
            *"starting to generate Genome files"*)   P_PH=1 ;;
            *"starting to sort Suffix Array"*)       P_PH=2 ;;
            *"sorting Suffix Array chunks"*)         P_CHUNKING=1 ;;
            *"loading chunks from disk"*)            P_PH=3; P_CHUNKING=0 ;;
            *"processing annotations GTF"*)          P_PH=4 ;;
            *"inserting junctions into the genome indices"* \
            |*"inserting extra sequences into genome indexes"*)  P_INS=1 ;;
            *"writing Genome to disk"*)              P_PH=5 ;;
            *"finished successfully"*|*"DONE: Genome generation"*)
                                                    (( P_PH >= 5 )) && P_FIN=1 ;;
        esac
    done
    return 0
}
pp_staridx_probe() {  # needs P_IDX (the index directory)
    local n c
    P_DONE=0; P_EXTRA=""
    (( P_PH > 1 )) && P_DONE=$(( (P_PH - 1) * 100 ))
    if (( P_FIN )); then P_DONE=500; P_LABEL="index ready"; return 0; fi
    case "${P_PH:-0}" in
        0) P_LABEL="starting STAR" ;;
        1) P_LABEL="reading genome 1/5" ;;
        2) P_LABEL="suffix array 2/5"
           if [[ "$P_CHUNKING" == "1" ]]; then
               n="$(awk '/^Number of chunks:/{gsub(/[^0-9]/, "", $4); print $4; exit}' "$P_IDX/Log.out" 2>/dev/null)"
               c="$(find "$P_IDX" -maxdepth 1 -name 'SA_[0-9]*' 2>/dev/null | wc -l)"
               if [[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]]; then
                   (( c > n )) && c="$n"
                   P_DONE=$(( 100 + c * 100 / n ))
                   P_EXTRA="chunk $c/$n"
               else
                   P_EXTRA="$c chunks sorted"
               fi
           fi ;;
        3) P_LABEL="packing + indexing 3/5" ;;
        4) if (( P_INS )); then P_LABEL="inserting junctions 4/5"
           else P_LABEL="reading GTF 4/5"; fi ;;
        5) P_LABEL="writing index 5/5" ;;
    esac
    return 0
}

# ---- rMATS (Stage 1) ----
# rMATS-turbo captures each sample's STAR output and prints it only once
# the sample is finished ("mapping sample_i, ... is done with status 0"),
# so a sample counts as mapped when its final Log.final.out exists: at
# the top level of its temp folder (STAR's two-pass mode also leaves one
# in <folder>/_STARpass1/ - half way through the sample - which must not
# count). While a sample maps, its live progress is STAR's own
# Log.progress.out. After the last sample rMATS prints "<step>: <seconds>"
# when each of six steps ends, then runs the statistics for five event
# types. Units: one per sample + six steps + five event types.
pp_rmats() {
    local l
    while IFS= read -r l; do
        P_OFF=$(( P_OFF + ${#l} + 1 ))
        case "$l" in
            "statistic:"*)                      P_POST=1 ;;
            "novel:"*)                          P_POST=2 ;;
            "save:"*)                           P_POST=3 ;;
            "loadsg:"*)                         P_POST=4 ;;
            "ase:"*)                            P_POST=5 ;;
            "count:"*)                          P_POST=6 ;;
            "Processing count files."*)         P_STAT=1 ;;
            "Done processing count files."*)    P_FIN=1 ;;
        esac
    done
    return 0
}
pp_rmats_probe() {  # needs P_RMATS_TMP, P_RMATS_DIR, P_RMATS_N, P_RMATS_NAMES
    local n k ev pf nm="" names=() pass=1 reads=""
    P_EXTRA=""
    n="$(find "$P_RMATS_TMP" -mindepth 2 -maxdepth 2 -name Log.final.out 2>/dev/null | wc -l)"
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    (( n > P_RMATS_N )) && n="$P_RMATS_N"
    k=0
    for ev in SE MXE A3SS A5SS RI; do
        [[ -s "$P_RMATS_DIR/$ev.MATS.JC.txt" ]] && k=$(( k + 1 ))
    done
    P_DONE=$(( n + P_POST + k ))
    if (( P_POST == 0 )); then
        if (( n >= P_RMATS_N )); then P_LABEL="indexing GTF"; return 0; fi
        read -ra names <<< "$P_RMATS_NAMES"
        nm="${names[n]:-}"
        P_LABEL="mapping $(( n + 1 ))/$P_RMATS_N"
        [[ -n "$nm" ]] && P_LABEL+=": $nm"
        # the sample being mapped: a progress file whose folder has no
        # final log yet
        for pf in "$P_RMATS_TMP"/*/Log.progress.out; do
            [[ -e "$pf" ]] || continue
            [[ -e "${pf%/*}/Log.final.out" ]] && continue
            break
        done
        if [[ -e "$pf" && "${pf##*/}" == "Log.progress.out" ]]; then
            grep -q 'Finished 1st pass mapping' "$pf" && pass=2
            # STAR writes the rows space-padded ("Dec 19 11:32:00  98.3
            # 12000000 150 91.00% ...", one every 60 s) and tabs only in
            # "Started/Finished 1st pass mapping": the last real row wins
            reads="$(awk '$3 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ && $5 ~ /^[0-9]+$/ { r = $5 }
                          END { if (r != "") printf "%.1fM", r / 1000000 }' "$pf" 2>/dev/null)"
            [[ -n "$reads" ]] && P_EXTRA="$reads reads, pass $pass/2"
        fi
        return 0
    fi
    if (( P_FIN )) || (( k >= 5 )); then P_LABEL="finishing rMATS"; return 0; fi
    case "$P_POST" in
        1) P_LABEL="novel junctions" ;;
        2) P_LABEL="saving junctions" ;;
        3) P_LABEL="loading splicing graph" ;;
        4) P_LABEL="detecting splice events" ;;
        5) P_LABEL="counting reads" ;;
        *) local evs=(SE MXE A3SS A5SS RI)
           P_LABEL="statistics ${evs[k]:-} $(( k + 1 ))/5" ;;
    esac
    return 0
}

# ---- BioSpliceView (Stage 2) ----
# BioSpliceView logs its own progress: "k/n annotated" every 100 events of
# the type being annotated and a section rule per type. A type is done when
# its "Annotated ... events in" line or the next section rule arrives; one
# it skips ("[skip] ...", no section at all) counts as passed at once; and
# when the summary starts all five count as done. The Excel workbook is
# then written without any logging until "Analysis complete".
# Units of 100: GTF index | five event types | writing the Excel workbook.
pp_bsv_close() {  # the event type being annotated counts as done
    if [[ -n "${P_CUR:-}" ]]; then P_TYPES=$(( P_TYPES + 1 )); fi
    P_CUR=""; P_CD=0; P_CT=0
}
pp_bsv() {
    local l t x
    while IFS= read -r l; do
        P_OFF=$(( P_OFF + ${#l} + 1 ))
        # the logger prefixes "HH:MM:SS LEVEL     " - match on the message
        case "$l" in
            *"GTF index ready"*)  P_REF=1 ;;
            *"── "*)              # section rule: "<etype> · <file>", "Summary", or
                t="${l#*── }"; t="${t%% *}"   # a non-event section (Job, Reference data)
                case "$t" in
                    SE|RI|A3SS|A5SS|MXE)  pp_bsv_close; P_CUR="$t" ;;
                    Summary)               pp_bsv_close; P_TYPES=5; P_SKIP=0; P_SUM=1 ;;
                esac ;;
            *"[skip] "*)          # a type with no file or no events is passed
                P_SKIP=$(( ${P_SKIP:-0} + 1 )) ;;
            *"After filters : "*|*"Annotating "*" events"*)
                # "After filters : 8,453/120,000" / "Annotating 8,453 events"
                x="${l#*After filters : }"
                [[ "$x" == "$l" ]] && x="${l#*Annotating }"
                x="${x%% *}"                    # first number (before a space)
                x="${x%%/*}"; x="${x//,/}"
                [[ "$x" =~ ^[0-9]+$ ]] && P_CT="$x" ;;
            *"No events passed the filters"*) pp_bsv_close ;;
            *" · "*" annotated ("*)            # "  · 1,200/8,453 annotated (34.2s, 35 events/s)"
                x="${l#*· }"; x="${x%% annotated*}"
                t="${x%%/*}"; P_CT="${x#*/}"
                P_CD="${t//,/}"; P_CT="${P_CT//,/}"
                x="${l##*, }"; P_RATE="${x%% *}" ;;
            *" Annotated "*" events in"*)  pp_bsv_close ;;
            *"Analysis complete"*)         P_FIN=1 ;;
        esac
    done
    return 0
}
pp_bsv_probe() {
    local i
    P_EXTRA=""
    P_DONE=$(( P_REF * 100 + P_TYPES * 100 + ${P_SKIP:-0} * 100 ))
    if [[ -n "${P_CUR:-}" ]]; then
        (( P_CT > 0 )) && P_DONE=$(( P_DONE + P_CD * 100 / P_CT ))
        case "$P_CUR" in SE) i=1 ;; RI) i=2 ;; A3SS) i=3 ;; A5SS) i=4 ;; *) i=5 ;; esac
        P_LABEL="$P_CUR $i/5"
        if (( P_CT > 0 )); then
            P_EXTRA="$P_CD/$P_CT events"
            [[ -n "${P_RATE:-}" ]] && P_EXTRA+=" - $P_RATE e/s"
        else
            P_LABEL+=" - filtering"
        fi
    elif (( P_FIN )); then
        P_DONE=700; P_LABEL="Excel ready"
    elif (( P_SUM )); then
        P_LABEL="writing Excel 7/7"
    elif (( P_REF )); then
        P_LABEL="reading rMATS events"
    else
        P_LABEL="genome + GTF index 1/7"
    fi
    return 0
}

# ---- download (fetch_url.sh) ----
# fetch_url.sh reports "<pct>%  (<got>/<total> MB)" for the running transfer
pp_fetch() {
    local l x
    while IFS= read -r l; do
        P_OFF=$(( P_OFF + ${#l} + 1 ))
        case "$l" in
            *"%"*"("*" MB)"*)
                l="${l#*] }"; l="${l/\%  (/% (}"     # "45% (171/380 MB)"
                x="${l%%%*}"
                [[ "$x" =~ ^[0-9]+$ ]] && { P_DONE="$x"; P_TOTAL=100; P_LABEL="$l"; } ;;
        esac
    done
    return 0
}

# ---- DIA-NN search (Stage 4b) ----
# DIA-NN 2.x reports its own progress (real-log order, HMGB1 Free run):
# "File #k/N" when file k STARTS, then "Loading run <file>", one line per
# sub-step applied to it (Pre-processing... / Main search /
# Quantification), and "Quantification information saved to
# <file>.quant" when the file COMPLETES. After the last file come the
# cross-run analysis and the reports. Units: one per COMPLETED file,
# plus the cross-run step (counted only when the whole run finishes).
# NB: "Pre-processing..." and "Analysing ..." are per-file SUB-steps,
# not markers - counting them runs ahead of the real progress.
pp_diann_search() {
    local l x b
    while IFS= read -r l; do
        P_OFF=$(( P_OFF + ${#l} + 1 ))
        case "$l" in
            *" files will be processed")
                x="${l%% files will be processed*}"; x="${x##* }"
                [[ "$x" =~ ^[0-9]+$ ]] && P_MS_N="$x" ;;
            *"Quantification information saved to"*)   # file k COMPLETES
                P_MS_D=$(( ${P_MS_D:-0} + 1 )); P_CUR=""; P_SUB="" ;;
            *"File #"*[0-9]*)            # "File #k/N" (optionally ": name"): file k STARTS
                x="${l#*File #}"; P_MS_K="${x%%[!0-9]*}"
                x="${x#"$P_MS_K"}"
                if [[ "$x" == /[0-9]* ]]; then x="${x#/}"; x="${x%%[!0-9]*}"
                                              [[ "$x" =~ ^[0-9]+$ ]] && P_MS_N="$x"; fi
                P_CUR=""; P_SUB="" ;;
            *"Loading run "*)   b="${l##*Loading run }"; P_CUR="${b##*/}"; P_SUB="pre-processing"; P_X="" ;;
            *"cannot load the file, skipping"*) P_CUR=""; P_SUB="" ;;
            *"Analysing as"*)                   P_SUB="analysing" ;;
            *"Pre-processing..."*)             P_SUB="pre-processing" ;;
            *"Calibrating with mass accuracies"*|*"RT window set to"*|*"IM window set to"* \
            |*"mass accuracy"*)
                                                P_SUB="calibrating" ;;
            *"Main search"*)                   P_SUB="main search" ;;
            *"Removing low confidence"*)       P_SUB="filtering identifications" ;;
            *"Removing interfering precursors"*) P_SUB="removing interfering precursors" ;;
            *"Training neural networks"*)      P_SUB="training neural networks" ;;
            *"Number of IDs at"*)              P_SUB="scoring" ;;
            *"Calculating protein q-values"*)  P_SUB="protein q-values" ;;
            *"Quantification"*)                P_SUB="quantification" ;;
            # the cross-run step: only once a file has been completed. The
            # header may announce "Cross-run analysis" before any file runs
            *"Cross-run analysis"*)
                if [[ -n "${P_MS_K:-}" ]]; then P_X=1; P_XSUB="cross-run analysis"; fi ;;
            *"Reading quantification information"*) P_XSUB="reading quantification" ;;
            *"Calculating global q-values"*|*"protein and gene group"*) P_XSUB="global q-values" ;;
            *"matrix"*|*"Matrix"*)             [[ -n "${P_X:-}" ]] && P_XSUB="saving matrices" ;;
            *"Stats report saved"*|*"Manifest saved"*) P_XSUB="writing report" ;;
            "Finished"|*"] Finished"|*"Log saved to "*) P_FIN=1 ;;
        esac
    done
    return 0
}
pp_diann_search_probe() {  # needs P_MS_N0 (the number of configured MS files)
    local k="${P_MS_K:-0}" n="${P_MS_N:-${P_MS_N0:-0}}" d="${P_MS_D:-0}"
    [[ "$k" =~ ^[0-9]+$ ]] || k=0
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    [[ "$d" =~ ^[0-9]+$ ]] || d=0
    P_TOTAL=$(( n + 1 ))
    P_DONE="$d"; P_EXTRA=""
    if (( P_FIN )); then P_DONE="$P_TOTAL"; P_LABEL="finished"; return 0; fi
    if [[ "${P_X:-}" == "1" ]]; then
        P_LABEL="cross-run step"
        P_EXTRA="${P_XSUB:-cross-run analysis}"
        return 0
    fi
    if [[ -n "${P_CUR:-}" ]]; then
        P_LABEL="file $(( k == 0 ? 1 : k ))/$n: $P_CUR"
        P_EXTRA="${P_SUB:-}"
    elif (( d == 0 && k == 0 )); then
        P_LABEL="loading library and raw data"
    elif (( k < n )); then
        P_LABEL="file $(( k + 1 ))/$n"
    else
        P_LABEL="cross-run step"
    fi
    return 0
}

# ---- DIA-NN library (Stage 4a) ----
# Library generation reports no denominator, so the status line names the
# step DIA-NN last announced and shows no percentage.
pp_diann_lib() {
    local l b
    while IFS= read -r l; do
        P_OFF=$(( P_OFF + ${#l} + 1 ))
        case "$l" in
            *"Loading FASTA"*|*"Loading protein annotations"*)    P_LABEL="loading FASTA" ;;
            *"Annotating library"*|*"Reannotating library"*)      P_LABEL="annotating library" ;;
            *"First pass:"*)                                      P_LABEL="first pass on the runs" ;;
            *"Second pass:"*)                                     P_LABEL="second pass (MBR)" ;;
            *"Loading run "*)  b="${l##*Loading run }"; P_LABEL="calibrating on ${b##*/}" ;;
            *"File #"*[0-9]"/"[0-9]*)                             P_LABEL="between runs" ;;
            *"Generating spectral library"*)                      P_LABEL="generating spectral library" ;;
            *"digesting sequences"*)                              P_LABEL="in silico digest" ;;
            *"ids at 50% FDR"*)                                   P_LABEL="in silico search" ;;
            *"Predicting spectra"*)                               P_LABEL="predicting spectra and IMs" ;;
            *"Predicting RTs"*)                                   P_LABEL="predicting RTs" ;;
            *"Predicting"*)                                       P_LABEL="predicting" ;;
            *"Decoding"*)                                         P_LABEL="decoding predictions" ;;
            *"Empirical library"*|*"Pre-search library"*)         P_LABEL="building empirical library" ;;
            *"Spectral library saved"*|*"Saving in silico predictions"*) P_LABEL="library saved" ;;
        esac
    done
    return 0
}

# Streamed run: full output to <log>, milestone lines matching
# STREAM_FILTER print live, plus one in-place status line on the tty.
# Call-site env: STREAM_HEARTBEAT=<s> (beat interval, default 45),
# STREAM_WATCH_DIR=<dir> (size shown), STREAM_STEP=<text> (name of the
# sub-step, shown as is when the tool reports nothing countable),
# STREAM_PARSER / STREAM_PROBE / P_TOTAL (see "Progress trackers").
# The tool's exit code is preserved; on failure the log tail is printed.
run_streamed() {  # run_streamed <log-file> <cmd> [args...]
    local log="$1"; shift
    local filter="${STREAM_FILTER:-.}"
    local hb="${STREAM_HEARTBEAT:-45}"   # liveness heartbeat interval in s; 0 = off
    mkdir -p "$(dirname "$log")"
    : > "$log"
    "$@" >"$log" 2>&1 &
    local pid=$!
    local tty_dev="${STREAM_BAR_TTY:-$(bar_tty)}"   # probe once, shared below
    STREAM_TTY_DEV="$tty_dev"   # for the INT/TERM trap's line clear
    # the animator's orphan guard needs the MAIN script's pid: inside a ()
    # subshell both $$ and PPID keep the OUTER shell's values, so capture
    # it here ($$ is the main script even when run_streamed runs in the
    # per-stage subshell) and hand it down explicitly
    local main_pid
    main_pid="$$"
    # live milestone stream: tail the log through the stage filter
    ( tail -f -n +1 --pid="$pid" "$log" 2>/dev/null \
        | grep --line-buffered -iE "$filter" \
        | while IFS= read -r l; do
              [[ -n "$l" ]] || continue
              tty_clear_line "$tty_dev"   # keep the milestone clear of the bar
              note "$l"
          done ) &
    local mon=$!
    # liveness heartbeat -> ONE in-place status line on the terminal:
    # ⠸ [████░░░░] 1/5 rMATS · [██████████░░░░░░] 50% mapping 3/6: KO-1 - 12.4M reads, pass 1/2 · total 1h03m · stage 4m12s · CPU 6.4/32 · 12G
    # TWO color-coded bars: CYAN = the whole run (completed stages plus the
    # current stage's own progress), GREEN = the current sub-step, labelled
    # with what the tool is doing right now. The spinner animates
    # continuously (~10 fps) while both clocks tick; the stats refresh at
    # least every 5 s (STREAM_HEARTBEAT for longer beats). Without a tty
    # the heartbeat falls back to one plain line per beat.
    if (( hb > 0 )); then
        ( TTY="$tty_dev"
          MAIN_PID="$main_pid"
          export LC_ALL=C    # the log offset counts BYTES, not characters
          set +eu            # a display process must never die on a probe
                             # or on a counter the tracker has not set yet
          NCPU="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)"
          SPIN=("${UI_SPIN[@]}"); SI=0
          SPIN_DELAY=0.1
          sleep "$SPIN_DELAY" 2>/dev/null || SPIN_DELAY=1   # busybox fallback
          # stats refresh at least every 5s even while animating (a 45s
          # beat otherwise freezes progress/elapsed/CPU between beats)
          anim_secs=$hb
          (( anim_secs > 5 )) && anim_secs=5
          P_OFF=0; P_DONE=0; P_TOTAL="${P_TOTAL:-0}"; P_LABEL=""; P_EXTRA=""
          # mk_line <total-txt> <stage-txt>: one status line at drop level
          # DROP. Narrow terminals drop, in order: watched dir (1), CPU
          # (2), the stage name (3: the whole-run bar keeps its count; the
          # banner above already names it), the stage clock (4), the live
          # detail P_EXTRA (5: while one sample maps, the bar stands still
          # and only the detail moves). The two bars, the step label and the
          # total clock stay.
          mk_line() {
              local sep=" ${DIM}${UI_SEP}${R} " tbar=""
              LINE=""
              tbar="$TBAR"; (( DROP >= 3 )) && tbar="$TBAR0"
              [[ -n "$tbar" ]] && LINE+="$tbar"
              if [[ -n "$PROG" ]]; then
                  [[ -n "$LINE" ]] && LINE+="$sep"
                  LINE+="$PROG"
              fi
              if (( DROP < 5 )) && [[ -n "$P_EXTRA" ]]; then
                  [[ -n "$LINE" ]] && LINE+="$sep"
                  LINE+="$P_EXTRA"
              fi
              [[ -n "$LINE" ]] && LINE+="$sep"
              LINE+="total ${B}$1${R}"
              if (( DROP < 4 )); then LINE+="$sep"; LINE+="stage ${B}$2${R}"; fi
              if (( DROP < 2 )); then LINE+="$sep"; LINE+="$CPU_TXT"; fi
              if (( DROP < 1 )) && [[ -n "$OSZ" ]]; then LINE+="$sep"; LINE+="$OSZ"; fi
              return 0
          }
          # mk_prog: the sub-step part of the line - the bar with the step
          # label, or the step name alone when the tool reports no
          # denominator. It works on LABEL (a per-cycle copy of P_LABEL)
          # and CELLS (14, less on a narrow terminal) because the width
          # plan below may change both for this cycle only. With PLAN=1 the
          # counter is rendered at its widest ("100%"), so the layout of a
          # cycle does not move when the percentage grows a digit
          mk_prog() {
              PROG=""
              if [[ "$P_TOTAL" =~ ^[0-9]+$ ]] && (( P_TOTAL > 0 )); then
                  (( d > P_TOTAL )) && d="$P_TOTAL"
                  (( d < 0 )) && d=0
                  cells="${CELLS:-14}"; f=$(( d * cells / P_TOTAL ))
                  seg=""; for ((i = 0; i < f; i++)); do seg+="$UI_BAR_F"; done
                  for ((i = f; i < cells; i++)); do seg+="$UI_BAR_E"; done
                  # the counter reaches its ceiling while the tool is still
                  # writing its last output - say so instead of letting a
                  # full bar look finished (NOWRAP: the width plan below
                  # gave that notice up for the sake of the step label)
                  wrap=""; HASWRAP=0
                  if (( d >= P_TOTAL )) && (( ! NOWRAP )); then
                      wrap=" ${DIM}(wrapping up)${R}"; HASWRAP=1
                  fi
                  pct="$(( d * 100 / P_TOTAL ))%"
                  (( PLAN )) && pct="100%"
                  PROG="[${GREEN}${seg}${R}] ${B}${WHITE}${pct}${R}${STREAM_STEP:+ $STREAM_STEP}${LABEL:+ $LABEL}${wrap}"
              elif [[ -n "${STREAM_STEP:-}${LABEL:-}" ]]; then
                  PROG="${GREEN}${STREAM_STEP:+$STREAM_STEP}${LABEL:+ $LABEL}${R}"
              fi
              return 0
          }
          # last-resort guarantee against terminal wrap (a wrapped status
          # line cannot be redrawn in place - every refresh would leave a
          # residue line): cut the RENDERED line at maxline VISIBLE
          # characters, skipping ANSI escape sequences untouched
          vis_cut() {  # vis_cut <ansi-string> <max-visible>
              local s="$1" max="$2" out="" i=0 len=${#1} v=0 esc=0 c
              while (( i < len )); do
                  c="${s:i:1}"
                  if (( esc )); then
                      out+="$c"; [[ "$c" == "m" ]] && esc=0
                  elif [[ "$c" == $'\033' ]]; then
                      out+="$c"; esc=1
                  else
                      (( v >= max )) && break
                      out+="$c"; v=$(( v + 1 ))
                  fi
                  i=$(( i + 1 ))
              done
              printf '%s' "$out"
          }
          while kill -0 "$pid" 2>/dev/null; do
              cpu=0
              command -v ps >/dev/null 2>&1 && cpu="$(tree_cpu "$pid" 2>/dev/null)"
              CPU_TXT="CPU ${cpu}%"
              if [[ "$NCPU" =~ ^[0-9]+$ && "$NCPU" -gt 0 ]]; then
                  CPU_TXT="CPU $(awk -v c="${cpu:-0}" -v n="$NCPU" 'BEGIN{printf "%.1f/%d", c/100, n}') cores"
              fi
              OSZ=""
              [[ -n "${STREAM_WATCH_DIR:-}" ]] && OSZ="$(du -sh "$STREAM_WATCH_DIR" 2>/dev/null | cut -f1)"
              # the tool's progress is read LAST, right before the line is
              # drawn: collecting CPU and directory sizes above can take a
              # while on a slow mount, and the step shown must be the one
              # running at the moment the line appears
              p_refresh "$log"
              # sub-step bar: exactly what the tool reports, never a guess
              # (mk_prog builds it from the unit count d and the label)
              d="${P_DONE:-0}"
              [[ "$d" =~ ^[0-9]+$ ]] || d=0
              LABEL="${P_LABEL:-}"
              # width plan, terminal only (a log line has no width limit).
              # WORST-CASE clocks ("59m59s" = 6 cols each, the real ones are
              # re-rendered every frame) keep the layout stable; drop in
              # turn: watched dir, CPU, stage name, stage clock, live detail
              DROP=0; CELLS=14; NOWRAP=0
              PLAN=1; mk_prog      # at its widest, for the width plan below
              # whole-run bar: CYAN, same hue as the banner's stage bar.
              # Position = completed stages PLUS the current stage's own
              # progress: it agrees with the banner (which counts completed
              # stages) and reaches full exactly when the run ends
              TBAR=""; TBAR0=""
              if [[ "${STAGE_NO:-}" =~ ^[0-9]+$ && "${STAGE_OF:-}" =~ ^[0-9]+$ ]] && (( STAGE_OF > 0 )); then
                  of=$(( (STAGE_NO - 1) * 1000 / STAGE_OF ))
                  [[ "$P_TOTAL" =~ ^[0-9]+$ ]] && (( P_TOTAL > 0 )) && of=$(( of + d * 1000 / P_TOTAL / STAGE_OF ))
                  (( of < 0 )) && of=0
                  (( of > 1000 )) && of=1000
                  tc=8; tf=$(( of * tc / 1000 ))
                  tseg=""; te_seg=""
                  for ((ti = 0; ti < tf; ti++)); do tseg+="$UI_BAR_F"; done
                  for ((ti = tf; ti < tc; ti++)); do te_seg+="$UI_BAR_E"; done
                  TBAR0="[${CYAN}${tseg}${R}${DIM}${te_seg}${R}] ${B}${CYAN}${STAGE_NO}/${STAGE_OF}${R}"
                  TBAR="${TBAR0}${STAGE_CUR:+ $STAGE_CUR}"
              fi
              # clamp the line to a width KNOWN to render on this terminal:
              # the box width (+2 borders) fits by construction, while the
              # pty-reported width can LIE (some SSH clients report more
              # columns than they render) and a wrapped status line cannot
              # be redrawn in place - every refresh scrolls instead.
              # STATUS_COLS=<n> (env or config) forces a smaller ceiling.
              maxline=$(( BOXW + 2 ))
              live="$( { stty size < /dev/tty; } 2>/dev/null | cut -d ' ' -f2 )"
              if [[ "$live" =~ ^[0-9]+$ && "$live" -ge 20 ]] && (( live < maxline )); then
                  maxline=$live
              fi
              sc="${STATUS_COLS:-${status_cols:-}}"
              if [[ "$sc" =~ ^[0-9]+$ ]] && (( sc < maxline )); then
                  maxline=$sc
              fi
              if [[ -n "$TTY" ]]; then
                  while :; do
                      mk_line "59m59s" "59m59s"
                      vis=$(( 2 + $(vislen "$LINE") ))   # +2 = leading space + spinner
                      if (( vis <= maxline || DROP >= 5 )); then break; fi
                      DROP=$(( DROP + 1 ))
                  done
                  # still too wide (80 columns are tight): a shorter sub-step
                  # bar comes before the label gives up any of its text
                  while (( vis > maxline )) && (( CELLS > 6 )); do
                      CELLS=$(( CELLS - 4 ))
                      mk_prog; mk_line "59m59s" "59m59s"
                      vis=$(( 2 + $(vislen "$LINE") ))
                  done
                  # a tiny screen: "(wrapping up)" goes before the step
                  # label loses a word
                  if (( vis > maxline )) && (( HASWRAP )); then
                      NOWRAP=1; mk_prog; mk_line "59m59s" "59m59s"
                      vis=$(( 2 + $(vislen "$LINE") ))
                  fi
                  # last: shorten the label to what is left (both bars and
                  # the total clock stay)
                  if (( vis > maxline )) && (( ${#LABEL} > 8 )); then
                      keep=$(( ${#LABEL} - (vis - maxline) ))
                      (( keep < 8 )) && keep=8
                      LABEL="${LABEL:0:keep}"
                      # a step name cut in the middle of a word reads wrong:
                      # keep whole words when that leaves enough to read
                      if [[ "$LABEL" == *" "* ]]; then
                          s="${LABEL% *}"; (( ${#s} >= 8 )) && LABEL="$s"
                      fi
                      mk_prog
                  fi
              fi
              PLAN=0; mk_prog          # this cycle's real counter
              if [[ -n "$TTY" ]]; then
                  # animate the spinner AND both clocks between stats
                  # refreshes (bars/cpu stay per-beat); NB: the spinner goes
                  # through %s (a '\' frame through %b would fuse with the
                  # next code and print "033[0m"), the rest rides through %b
                  steps=$anim_secs
                  [[ "$SPIN_DELAY" == 0.1 ]] && steps=$(( anim_secs * 10 ))
                  for ((t = 0; t < steps; t++)); do
                      kill -0 "$pid" 2>/dev/null || break 2
                      # orphan guard: if the main script died for any
                      # reason, stop drawing within one frame ($$ and PPID
                      # are useless in a subshell - see MAIN_PID above)
                      kill -0 "$MAIN_PID" 2>/dev/null || exit
                      mk_line "$(fmt_secs_c $(( ${SECONDS:-0} - T0 )))" "$(fmt_secs_c $(( ${SECONDS:-0} - STAGE_T0 )))"
                      LINE="$(vis_cut "$LINE" $(( maxline - 2 )))"   # -2 = leading space + spinner
                      printf '\r\033[K%b%s%b' "${WB}" "${SPIN[SI]}" " ${LINE}${R}" >> "$TTY" 2>/dev/null
                      SI=$(( (SI + 1) % ${#SPIN[@]} ))
                      sleep "$SPIN_DELAY"
                  done
              else
                  mk_line "$(fmt_secs_c $(( ${SECONDS:-0} - T0 )))" "$(fmt_secs_c $(( ${SECONDS:-0} - STAGE_T0 )))"
                  local sz=0; [[ -f "$log" ]] && sz=$(wc -c < "$log" 2>/dev/null)
                  echo -e "${WB}${SPIN[SI]}${R} still working ${LINE} ${DIM}${UI_SEP} log $(fmt_bytes "$sz")${R} ${CYAN}${SPIN[SI]}${R}"
                  SI=$(( (SI + 1) % ${#SPIN[@]} ))
                  sleep "$hb"
              fi
          done ) &
        local hb_out=$!
    fi
    wait "$pid"; local rc=$?
    [[ -n "${hb_out:-}" ]] && kill "$hb_out" 2>/dev/null || true
    [[ -n "${mon:-}" ]] && kill "$mon" 2>/dev/null || true
    tty_clear_line "$tty_dev"
    sleep 1   # let the tail drain
    if [[ $rc -ne 0 ]]; then tail_fail "$log"; return "$rc"; fi
    return 0
}

# ------------------------------------------------------------
# Tool resolution: current environment first, then the environment.yml
# install location; explicit paths (star_bin / rmats_py) always win
# ------------------------------------------------------------
child_pids() {  # child_pids <pid>: direct children, one pid per line
    local pids stat
    pids="$(pgrep -P "$1" 2>/dev/null)" && { [[ -n "$pids" ]] && echo "$pids"; return 0; }
    if [[ -d /proc ]]; then
        for stat in /proc/[0-9]*/stat; do
            [[ -r "$stat" ]] || continue
            read -r _p _comm _state ppid _rest < "$stat" 2>/dev/null || continue
            [[ "$ppid" == "$1" ]] && echo "$_p"
        done
    fi
    return 0
}

kill_tree() {  # kill_tree <pid> [signal]: kill a process and all its
    local pid="$1" kid   # descendants (deep, not just direct children)
    local sig="${2:-TERM}"
    for kid in $(child_pids "$pid"); do kill_tree "$kid" "$sig"; done
    kill -"$sig" "$pid" 2>/dev/null || true
}

all_descendants() {  # all_descendants <pid>: every descendant, any depth
    local pid="$1" kid
    for kid in $(child_pids "$pid"); do
        echo "$kid"
        all_descendants "$kid"
    done
}

# Watchdog: if this script dies in a way the signal trap cannot cover
# (SIGKILL from the OOM killer or `kill -9`), its tool tree (rMATS ->
# STAR -> gzip, ~30 GB each) would keep running as orphans. The watchdog
# terminates the whole tree as soon as the main script disappears:
# when the main script LEADS its own process group (the normal terminal
# case) it kills the entire group - no snapshot, no race, processes
# spawned a millisecond before the death are caught too; nested-script
# callers (not group leaders) fall back to a per-second tree snapshot,
# which may miss children born in the last second. Ctrl-C needs no
# watchdog (the signal trap deep-kills everything); this covers the
# untrappable cases. The watchdog ignores TERM/HUP/INT so the group
# sweep cannot kill it mid-work; it exits after the sweep. Spawned
# before the flock so it never holds the ref/ lock descriptor.
start_watchdog() {  # start_watchdog <main-pid>
    (
        trap '' INT TERM HUP QUIT
        local main_pid="$1" pgid prev="" alive p
        # dual-channel liveness: kill -0 plus /proc existence. kill -0 has
        # proven flaky across deeply nested background subshells on some
        # platforms; /proc/<pid> is the independent second opinion. The
        # process counts as dead only when BOTH fail.
        pid_alive() { kill -0 "$1" 2>/dev/null || [[ -e "/proc/$1" ]]; }
        pgid="$(awk '{print $5}' "/proc/$main_pid/stat" 2>/dev/null)" || pgid=""
        while pid_alive "$main_pid"; do
            [[ "$pgid" != "$main_pid" ]] && prev="$(all_descendants "$main_pid")"
            sleep 1
        done
        if [[ "$pgid" == "$main_pid" ]]; then
            kill -TERM -- "-$main_pid" 2>/dev/null || true
            sleep 2
            kill -KILL -- "-$main_pid" 2>/dev/null || true
            exit 0
        fi
        alive=""
        for p in $prev; do
            pid_alive "$p" && alive+="$p "
        done
        [[ -n "$alive" ]] || exit 0   # normal exit: tree already gone
        echo "[watchdog] main script died - terminating leftover tool tree: $alive" >&2
        kill -TERM $alive 2>/dev/null || true
        sleep 2
        for p in $alive; do kill -KILL "$p" 2>/dev/null || true; done
    ) >/dev/null 2>&1 &
    WATCHDOG_PID=$!
    disown "$WATCHDOG_PID" 2>/dev/null || true
}
start_watchdog "$$"

# Ctrl-C / kill must take down the whole tree: background children of a
# non-interactive shell inherit SIGINT ignored (POSIX), so without help
# the tool, the log monitor and the status-line animator would survive as
# orphans and keep drawing to the terminal ("cannot terminate").
on_signal() {
    trap '' INT TERM HUP   # mash-proof: further Ctrl-C cannot abort the teardown
    tty_clear_line "${STREAM_TTY_DEV:-}" 2>/dev/null || true
    echo "" >&2
    echo -e "${RED}[FAIL]${R} interrupted - rerun the same command to resume (completed stages are reused)" >&2
    # TERM the whole tree DEEPLY first: the tool processes are async children
    # of a non-interactive shell, which leaves SIGINT/SIGQUIT ignored on
    # them (rmats.py, and STAR inherits it) - Ctrl-C alone never reaches
    # them, TERM is not on their ignore list.
    local kid
    for kid in $(child_pids "$$"); do kill_tree "$kid" TERM; done
    # group-wide sweep when we LEAD our own process group (field 5 of
    # /proc/self/stat; interactive shells give each job its own). Nested
    # script callers share the parent's group - there the deep per-tree
    # sweeps are the only safe option, a group kill would also hit the
    # caller. The KILL pass must also be DEEP: by this time the direct
    # child (per-stage subshell) may already have died from its own
    # SIGINT, and the re-parented grandchildren (STAR) are invisible to a
    # flat child_pids scan.
    local pgid
    pgid="$(awk '{print $5}' /proc/$$/stat 2>/dev/null)" || pgid=""
    if [[ "$pgid" == "$$" ]]; then
        kill -TERM -- "-$$" 2>/dev/null || true
        sleep 0.3          # grace for TERM, then KILL whatever is left
        kill -KILL -- "-$$" 2>/dev/null || true
    else
        sleep 0.3
        for kid in $(child_pids "$$"); do kill_tree "$kid" KILL; done
    fi
    exit 130
}
trap on_signal INT TERM HUP   # HUP: terminal window closed / SSH dropped

conda_env_bin() {
    local base="" env_name="${CONDA_ENV_NAME:-bsv-pipeline}"
    if [[ -n "${CONDA_BASE:-}" ]]; then base="$CONDA_BASE"
    elif command -v conda >/dev/null 2>&1; then base="$(conda info --base 2>/dev/null || true)"
    elif [[ -n "${MAMBA_ROOT_PREFIX:-}" ]]; then base="$MAMBA_ROOT_PREFIX"
    fi
    [[ -n "$base" && -d "$base/envs/$env_name/bin" ]] || return 1
    echo "$base/envs/$env_name/bin"
}

# Automatic tool resolution order: the MANAGED ENV first (CONDA_ENV_NAME,
# created by environment.yml - version-pinned and complete), then PATH,
# then the active conda env. This is what makes a new machine run
# seamlessly: after `conda env create -f environment.yml` the pipeline
# finds everything from any shell, without activating anything. Explicit
# config paths (star_bin / rmats_py / bsv_repo / python_bin) always win.
find_tool() {  # find_tool <binary-name>: prints the path, or returns 1
    local name="$1" env_bin=""
    if env_bin="$(conda_env_bin)" && [[ -x "$env_bin/$name" ]]; then
        echo "$env_bin/$name"
        return 0
    fi
    if command -v "$name" >/dev/null 2>&1; then
        command -v "$name"
        return 0
    fi
    if [[ -n "${CONDA_PREFIX:-}" && -x "$CONDA_PREFIX/bin/$name" ]]; then
        echo "$CONDA_PREFIX/bin/$name"
        return 0
    fi
    return 1
}

# provision_dotnet: resolve, install and expose the .NET runtime
# (DIA-NN reads Thermo .raw files through it). Resolution: already on
# PATH / in the conda env -> install into the env (same home as the
# other tools) -> fall back to the per-work cache. Idempotent.
dotnet_serves() {  # dotnet_serves <dotnet-path> <major>: true when the
    local rts v    # binary serves that major runtime (e.g. 8)
    [[ -x "$1" && -n "${2:-}" ]] || return 1
    # capture first, then grep: under pipefail, `cmd | grep -q` can see a
    # SIGPIPE (141) from the producer even when the wanted line was matched
    rts="$("$1" --list-runtimes 2>/dev/null || true)"
    printf '%s' "$rts" | grep -qE "Microsoft\.NETCore\.App ${2}\." || return 1
    # DIA-NN 2.6.1 refuses to read .raw without .NET Runtime 8 >= 8.0.17
    # ("please download and install .NET Runtime 8: 8.0.17 or later").
    # --list-runtimes lists versions ascending: take the LAST 8.x match,
    # so a side-by-side upgrade (old 8.0.11 + new 8.0.2x) is judged by the
    # newest one, not the oldest.
    if [[ "$2" == "8" ]]; then
        v="$(printf '%s\n' "$rts" | awk '/Microsoft\.NETCore\.App 8\./{v=$2} END{print v}')"
        [[ -n "$v" ]] || return 1
        [[ "$(printf '%s\n%s\n' "8.0.17" "$v" | sort -V | head -n1)" == "8.0.17" ]]
    else
        return 0
    fi
}

dotnet_root_of() {  # dotnet_root_of <dotnet-binary>: print the DIRECTORY
    local rp root   # hosting its runtime (host/fxr under it); else failure.
                    # DOTNET_ROOT must point there, never at the binary
                    # itself - DIA-NN dlopens hostfxr from it and a file
                    # path (or an unset variable, leaving DIA-NN to whatever
                    # system hostfxr it finds) yields "hostfxr init failed:
                    # 0x80008096".
    rp="$(readlink -f "$1" 2>/dev/null || realpath "$1" 2>/dev/null || echo "$1")"
    root="$(dirname "$rp")"
    [[ -d "$root/host/fxr" ]] && { echo "$root"; return 0; }
    if [[ -d "$root/lib/dotnet/host/fxr" ]]; then   # conda-forge layout
        echo "$root/lib/dotnet"; return 0
    fi
    return 1
}

dotnet_wanted_major() {  # dotnet_wanted_major <diann-bin>: the major .NET
    local cfg="" maj=""  # version DIA-NN's RawWrapper asks for; 8 when unknown
    if [[ -n "${1:-}" ]]; then cfg="$(dirname "$1")/RawWrapper.runtimeconfig.json"; fi
    if [[ -n "$cfg" && -f "$cfg" ]]; then
        maj="$(grep -o '"version"[[:space:]]*:[[:space:]]*"[0-9]\+' "$cfg" 2>/dev/null \
            | head -n1 | grep -o '[0-9]\+$')"
        if [[ -z "$maj" ]]; then
            maj="$(grep -o '"tfm"[[:space:]]*:[[:space:]]*"net[0-9]\+' "$cfg" 2>/dev/null \
                | head -n1 | grep -o '[0-9]\+$')"
        fi
    fi
    echo "${maj:-8}"
}

# dotnet_runtimes <dotnet-path>: its runtime list on one line, for the
# "not usable here" diagnostic (what the binary serves vs what DIA-NN needs)
dotnet_runtimes() {
    local out
    out="$("$1" --list-runtimes 2>&1 | awk '{print $1" "$2}' | paste -sd'|' -)"
    printf '%s' "${out:-no output}"
}

dotnet_install_failed() {  # dotnet_install_failed <major> <soft-flag>
    local msg
    msg=".NET $1 runtime could not be installed automatically (DIA-NN needs it to read Thermo .raw files).
       fixes (any):
         1) check this machine's network or proxy access to Microsoft's download hosts, then rerun
         2) offline: fetch the runtime archive on any machine with internet access
              https://aka.ms/dotnet/$1.0/dotnet-runtime-linux-x64.tar.gz
            copy it to $REF_DIR/dotnet-runtime.tar.gz and rerun (finished stages are reused)
         3) system-wide, where the distribution packages it: sudo apt install dotnet-runtime-$1.0   (recent Debian/Ubuntu)"
    if [[ "$2" == "1" ]]; then warn "$msg"; else die "$msg"; fi
}

# provision_dotnet [force] [soft]: guarantee the .NET runtime DIA-NN needs
# to read Thermo .raw files. Every success path exports DOTNET_ROOT as the
# DIRECTORY that hosts the runtime AND puts that directory on PATH: DIA-NN
# also EXECUTES the dotnet binary for its RawWrapper, so a runtime that is
# only findable beside the conda env (no bin symlink, not on PATH) does
# not reach it. A dotnet on PATH/env lacking the wanted major (e.g. an old
# distro build) is NOT accepted - a fresh runtime is installed instead.
#   force : skip every acceptance check and install a clean runtime into
#           <work_dir>/ref/dotnet (the Stage-4 retry path after DIA-NN
#           reports the current one unusable)
#   soft  : report an install failure (return 1) instead of aborting the
#           run - Stage 0 uses it so a download problem is visible at
#           minute 0 without costing the RNA-seq stages; Stage 4 retries
#           and stops there if it is still missing
provision_dotnet() {
    local force=0 soft=0 a dest="" env_root="" want pt="" need
    for a in "$@"; do
        case "$a" in force) force=1 ;; soft) soft=1 ;; esac
    done
    want="$(dotnet_wanted_major "${diann_bin:-}")"
    need="Microsoft.NETCore.App $want"
    [[ "$want" == "8" ]] && need="Microsoft.NETCore.App 8 (8.0.17 or later)"
    if (( ! force )); then
        # managed env first (bin symlink -> env root), then PATH / active env
        pt="$(find_tool dotnet || true)"
        if [[ -z "$pt" ]] && ENV_BIN="$(conda_env_bin)" && [[ -x "${ENV_BIN%/bin}/dotnet" ]]; then
            pt="${ENV_BIN%/bin}/dotnet"
        fi
        if [[ -n "$pt" ]] && dotnet_serves "$pt" "$want"; then
            dest="$(dotnet_root_of "$pt" || true)"
            [[ -n "$dest" ]] || note "dotnet at $pt has no host/fxr beside it - unusable as DOTNET_ROOT, installing a clean copy"
        elif [[ -n "$pt" ]]; then
            note "existing dotnet is not usable here ($pt): serves [$(dotnet_runtimes "$pt")], DIA-NN needs $need"
        fi
        if [[ -z "$dest" ]] && [[ -x "$work_dir/ref/dotnet/dotnet" ]] \
            && dotnet_serves "$work_dir/ref/dotnet/dotnet" "$want"; then
            dest="$(dotnet_root_of "$work_dir/ref/dotnet/dotnet" || true)"
            [[ -n "$dest" ]] || dest="$work_dir/ref/dotnet"
        fi
    fi
    if [[ -z "$dest" ]]; then
        if (( force )); then
            run_ "Installing a clean .NET $want runtime (DIA-NN reported the current one unusable)"
        else
            run_ ".NET $want runtime not available - provisioning it now (DIA-NN needs it to read Thermo .raw files)"
        fi
        dest="$work_dir/ref/dotnet"
        if (( ! force )) && ENV_BIN="$(conda_env_bin)"; then
            env_root="${ENV_BIN%/bin}"
            if { mkdir -p "$env_root" 2>/dev/null && touch "$env_root/.w" 2>/dev/null && rm -f "$env_root/.w"; } 2>/dev/null; then
                dest="$env_root"
            fi
        fi
        mkdir -p "$dest"
        # offline route: an archive dropped into ref/ is installed as-is.
        # NB: the installer takes a CHANNEL (8.0), not the bare major (8) -
        # its version feed is <feed>/Runtime/<channel>/latest.version
        local idn_args=("$dest" "$want.0")
        [[ -f "$REF_DIR/dotnet-runtime.tar.gz" ]] && idn_args+=("$REF_DIR/dotnet-runtime.tar.gz")
        if ! bash "$SCRIPT_DIR/scripts/install_dotnet.sh" "${idn_args[@]}"; then
            dotnet_install_failed "$want" "$soft"
            return 1
        fi
    fi
    export DOTNET_ROOT="$dest"   # DIA-NN resolves hostfxr from this directory
    # ... and DIA-NN also EXECUTES the dotnet binary to run its RawWrapper
    # (.raw reader): with only DOTNET_ROOT set it dies with "cannot read
    # .raw files, please download and install .NET Runtime 8" when no
    # `dotnet` is resolvable - the runtime-found-at-the-env-root case
    # (server, 2026-12-19). Two routes, both idempotent: the runtime
    # directory onto PATH for this run, and <env>/bin/dotnet for every
    # later shell (manual `diann-linux` runs included).
    if [[ -x "$dest/dotnet" ]]; then
        case ":$PATH:" in *":$dest:"*) ;; *) export PATH="$dest:$PATH" ;; esac
        if ENV_BIN="$(conda_env_bin)" && [[ -d "$ENV_BIN" ]]; then
            ln -sf "$dest/dotnet" "$ENV_BIN/dotnet" 2>/dev/null || true
        fi
    fi
    # Bake it into the managed env so MANUAL `conda run -n <env> diann-linux`
    # invocations resolve the runtime too. Without this, a hand-launched
    # DIA-NN has no DOTNET_ROOT, falls back to system default locations and
    # dies with "cannot read .raw files, please download and install .NET
    # Runtime 8". Takes effect on the NEXT activation; the pipeline run
    # itself already carries the exported value above. Best-effort: skipped
    # for micromamba/no-conda setups.
    if command -v conda >/dev/null 2>&1; then
        conda env config vars set -n "${CONDA_ENV_NAME:-bsv-pipeline}" \
            "DOTNET_ROOT=$dest" >/dev/null 2>&1 \
            && note "DOTNET_ROOT baked into the '${CONDA_ENV_NAME:-bsv-pipeline}' env (manual DIA-NN runs now work after the next activation)" \
            || true
    fi
    have ".NET $want runtime ready ($dest)"
}
resolve_group() {  # resolve_group <group-name> <current-list>; result stdout, progress stderr
    local name="$1" val="$2"
    if [[ -n "$val" ]]; then
        have "$name samples: using explicit list" >&2
        echo "$val"
        return 0
    fi
    [[ -n "${fastq_dir:-}" ]] || die "Group $name has no samples: set group1_samples / group2_samples explicitly in the config, or fastq_dir for prefix auto-discovery" >&2
    [[ -d "$fastq_dir" ]]     || die "fastq_dir not found: $fastq_dir" >&2
    local r1 r2 cand f pair list="" n=0
    for r1 in "$fastq_dir"/"$name"-* "$fastq_dir"/"$name"_*; do
        [[ -f "$r1" ]] || continue
        case "$r1" in
            *_R1.*|*.R1.*|*_R1_*|*_1.*|*.1.fq*|*.1.fastq*) ;;
            *) continue ;;
        esac
        if [[ "$read_type" == "paired" ]]; then
            r2=""
            for cand in "${r1/_R1./_R2.}" "${r1/.R1./.R2.}" "${r1/_R1_/_R2_}" "${r1/_1./_2.}" "${r1/.1./.2.}"; do
                [[ "$cand" != "$r1" && -f "$cand" ]] && { r2="$cand"; break; }
            done
            [[ -n "$r2" ]] || die "No R2 mate found for: $r1 (check naming, or use explicit sample lists)" >&2
            pair="$r1:$r2"
        else
            pair="$r1"
        fi
        list="${list:+$list,}$pair"
        n=$((n + 1))
    done
    if [[ $n -eq 0 && "$read_type" == "single" ]]; then
        for f in "$fastq_dir"/"$name"-* "$fastq_dir"/"$name"_*; do
            [[ -f "$f" ]] || continue
            case "$f" in *.fq|*.fq.gz|*.fastq|*.fastq.gz)
                list="${list:+$list,}$f"; n=$((n + 1)) ;;
            esac
        done
    fi
    [[ $n -gt 0 ]] || die "No '$name'-prefixed samples found in $fastq_dir" >&2
    list="$(echo "$list" | tr ',' '\n' | sort -t: -k1,1V | paste -sd, -)"
    run_ "Group $name: auto-discovered $n samples" >&2
    local p r1p r2p
    for p in ${list//,/ }; do
        r1p="${p%%:*}"; r2p="${p#*:}"
        if [[ "$p" == *:* && "$r1p" != "$r2p" ]]; then
            note "$(basename "$r1p")  +  $(basename "$r2p")" >&2
        else
            note "$(basename "$p")" >&2
        fi
    done
    echo "$list"
}

diann_complete() {  # diann_complete <bin>: binary + its models/dict.txt
    [[ -x "$1" && -f "$(dirname "$1")/models/dict.txt" ]]
}

start_diann_background() {
    DIANN_BG_PID=""
    diann_bin="${diann_bin:-}"                 # may be unset in the config: set -u guard
    diann_version="${diann_version:-2.6.1}"
    export DIANN_VERSION="$diann_version"      # consumed by scripts/install_diann.sh
    if [[ -n "$diann_bin" && ! -x "$diann_bin" ]]; then
        warn "Configured diann_bin not found: $diann_bin - switching to the automatic DIA-NN installation"
        diann_bin=""
    fi
    if [[ -n "$diann_bin" ]] && ! diann_complete "$diann_bin"; then
        warn "Configured diann_bin lacks ./models/dict.txt - switching to the automatic DIA-NN installation"
        diann_bin=""
    fi
    if [[ -n "$diann_bin" ]]; then
        have "DIA-NN ready ($diann_bin)"
        return 0
    fi
    if [[ -z "$diann_bin" ]]; then
        diann_bin="$(find_tool diann-linux || true)"
        if [[ -n "$diann_bin" ]] && diann_complete "$diann_bin"; then
            have "DIA-NN ready ($diann_bin, from the conda environment)"
            return 0
        fi
        diann_bin=""
    fi
    if [[ -x /opt/diann/diann-linux ]] && diann_complete /opt/diann/diann-linux; then
        diann_bin="/opt/diann/diann-linux"   # bundled at docker build time
        have "DIA-NN ready ($diann_bin, bundled)"
        return 0
    fi
    if diann_complete "$REF_DIR/diann/diann-linux"; then
        diann_bin="$REF_DIR/diann/diann-linux"
        have "DIA-NN ready ($diann_bin)"
        return 0
    fi
    if [[ -x "$REF_DIR/diann/diann-linux" ]]; then
        warn "DIA-NN installation incomplete (models/dict.txt absent) - reinstalling automatically before use"
        rm -rf "$REF_DIR/diann/models"
        rm -f "$REF_DIR/diann/diann-linux"
    fi
    # install destination: the conda environment (same home as STAR/rMATS),
    # falling back to ref/diann when the env is missing or read-only
    DIANN_DEST=""
    if ENV_BIN="$(conda_env_bin)"; then
        if mkdir -p "$ENV_BIN" 2>/dev/null && { touch "$ENV_BIN/.w" 2>/dev/null && rm -f "$ENV_BIN/.w"; }; then
            DIANN_DEST="$ENV_BIN"
        fi
    fi
    [[ -z "$DIANN_DEST" ]] && DIANN_DEST="$REF_DIR/diann"
    diann_bin="$DIANN_DEST/diann-linux"
    # a concurrent job may already be downloading into the same destination
    # (fetch_url.sh records the live curl PID next to the part file) -
    # never start a second download onto the same part file
    if [[ -f "$DIANN_DEST/diann.zip.part.pid" ]] \
        && kill -0 "$(cat "$DIANN_DEST/diann.zip.part.pid" 2>/dev/null)" 2>/dev/null; then
        note "DIA-NN download already in progress by another run - reusing it"
        return 0
    fi
    run_ "DIA-NN not installed yet - downloading 2.6.1 in the background now; it will be ready before Stage 4 (runs alongside the STAR index build and rMATS)"
    note "install destination: $DIANN_DEST"
    mkdir -p "$DIANN_DEST"
    ( bash "$SCRIPT_DIR/scripts/install_diann.sh" "$DIANN_DEST" \
        >"$DIANN_DEST/install.log" 2>&1 ) &
    DIANN_BG_PID=$!
    note "download log: $DIANN_DEST/install.log"
    # .NET is NOT provisioned here: this function returns early whenever
    # DIA-NN is already installed. The .NET check is its own Stage-0 step
    # ("0f"), run once the MS inputs are known.
}

wait_diann() {
    [[ -n "$diann_bin" ]] || diann_bin="$(find_tool diann-linux || true)"
    [[ -n "$diann_bin" ]] || diann_bin="$REF_DIR/diann/diann-linux"
    if diann_complete "$diann_bin"; then
        have "DIA-NN ready ($diann_bin)"
        return 0
    fi
    [[ -x "$diann_bin" ]] && warn "DIA-NN installation incomplete (models/dict.txt absent) - reinstalling before the search"
    if [[ -n "$DIANN_BG_PID" ]] && kill -0 "$DIANN_BG_PID" 2>/dev/null; then
        # limited background download still running + user blocked here:
        # stop it and resume the remainder at full speed
        warn "Still downloading at limited speed - escalating to full speed (you are waiting)"
        local pid_file="$REF_DIR/diann/diann.zip.part.pid"
        [[ -f "$pid_file" ]] && {
            kill "$(cat "$pid_file")" 2>/dev/null || true
            rm -f "$pid_file"
        }
        kill_tree "$DIANN_BG_PID"
        sleep 1
    fi
    rm -rf "$REF_DIR/diann/models"          # drop any partial models dir
    [[ -x "$diann_bin" ]] && rm -f "$diann_bin"
    run_ "Installing DIA-NN v$diann_version (log: $REF_DIR/diann/install.log)"
    # progress = fetch_url.sh's own transfer percentage (pp_fetch)
    STREAM_PARSER=pp_fetch STREAM_STEP="installing DIA-NN" \
    STREAM_FILTER="^RUN|^OK|^WARN|^FAIL" \
    FETCH_RESUME=1 DL_RATE_LIMIT="" \
        run_streamed "$REF_DIR/diann/install.log" \
        bash "$SCRIPT_DIR/scripts/install_diann.sh" "$REF_DIR/diann" \
        || die "DIA-NN install failed - see $REF_DIR/diann/install.log"
    # the escalated install always lands in ref/diann: point diann_bin at
    # it even when the background attempt had chosen the conda env
    diann_bin="$REF_DIR/diann/diann-linux"
    diann_complete "$diann_bin" \
        || die "DIA-NN installed but models/dict.txt is still missing - the mirror package may be incomplete"
    ok "DIA-NN ready ($diann_bin)"
}
# -----------------------------------------------------------
# Startup
# ------------------------------------------------------------
: "${work_dir:?set work_dir in the config}"
: "${job_id:?set job_id in the config}"
[[ "$job_id" =~ ^[A-Za-z0-9._-]+$ && "$job_id" != *..* ]] \
    || die "job_id '$job_id' contains unsupported characters - use letters, digits, dot, dash, underscore only (it becomes a path prefix: jobs/<job_id>/, <job_id>_report.parquet, ...)"
mkdir -p "$work_dir" 2>/dev/null \
    || die "Cannot create work directory: $work_dir — permission denied or invalid path. Set work_dir to a writable absolute path"

LOG_DIR="$work_dir/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/${job_id}_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee >(sed -u 's/\x1B\[[0-9;]*m//g' >> "$LOG_FILE")) 2>&1

T0="${SECONDS:-0}"
STAGE_TIMELINE=()

# Run mode: full (Stages 1-5) | splicing (Stages 1-2)
PIPELINE_MODE="${PIPELINE_MODE:-${mode:-splicing}}"
PIPELINE_MODE="${PIPELINE_MODE,,}"
[[ "$PIPELINE_MODE" =~ ^(full|splicing)$ ]] \
    || die "mode must be 'full' or 'splicing' (config mode= / env PIPELINE_MODE; got: $PIPELINE_MODE)"
IS_FULL=1; [[ "$PIPELINE_MODE" == "splicing" ]] && IS_FULL=0
STAGE_TOTAL=5; [[ "$PIPELINE_MODE" == "splicing" ]] && STAGE_TOTAL=2

echo ""
headline "${B}${CYAN}bsv-pipeline${R} ${DIM}─${R} ${B}${WHITE}end-to-end splicing pipeline${R}"
echo -e "  ${DIM}FASTQ ${UI_ARROW} rMATS ${UI_ARROW} BioSpliceView ${UI_ARROW} search DB ${UI_ARROW} DIA-NN ${UI_ARROW} summary${R}"
kv "job:" "${B}${WHITE}$job_id${R}   ${DIM}mode: $PIPELINE_MODE (stages 1-$STAGE_TOTAL)${R}"
kv "workdir:" "$work_dir ${DIM}(ref/ = shared cache, jobs/$job_id/ = this job)${R}"
kv "config:" "$CONF"
kv "log:" "$LOG_FILE"

# ---- defaults (reference configuration) ----
threads="${threads:-16}"
[[ "$threads" =~ ^[0-9]+$ ]] || die "threads must be an integer (got: $threads)"
min_aa="${min_aa:-10}"
p_cutoff="${p_cutoff:-0.05}"
read_type="${read_type:-paired}"; read_length="${read_length:-auto}"
[[ "$read_type" == "paired" || "$read_type" == "single" ]] \
    || die "read_type must be 'paired' or 'single' (got: $read_type)"
[[ "$read_length" == "auto" || "$read_length" =~ ^[0-9]+$ ]] \
    || die "read_length must be 'auto' or an integer (got: $read_length)"
fdr="${fdr:-0.05}"; psi="${psi:-0.05}"; minjc="${minjc:-10}"
# per-transfer download rate cap consumed by the fetch scripts
# (config: dl_rate_limit; unset -> 2 MB/s like curl --limit-rate 2m,
# empty -> unlimited)
DL_RATE_LIMIT="${dl_rate_limit-2m}"
export DL_RATE_LIMIT
# DIA-NN: one tuning string, verbatim to both Stage-4 commands
diann_params="${diann_params:-}"
if [[ -z "$diann_params" ]]; then
    diann_params="--threads $threads --verbose 1 --qvalue 0.01 --semi --rt-profiling --direct-quant --ids-to-names --min-pep-len 7 --max-pep-len 30 --min-pr-mz 300 --max-pr-mz 1800 --min-pr-charge 1 --max-pr-charge 4 --min-fr-mz 200 --max-fr-mz 1800 --cut K*,R* --missed-cleavages 1 --unimod4 --met-excision"
fi
# Optional: explicit flags for the library pass (4a). Unset = auto-derived
# from diann_params (search-only flags dropped). The pipeline still appends
# the file arguments and the core library flags itself.
diann_lib_params="${diann_lib_params:-}"

: "${gtf:?set gtf}" "${genome_fa:?set genome_fa}" \
  "${group1:?set group1}" "${group2:?set group2}"
[[ -f "$gtf" ]]       || die "gtf not found: $gtf"
[[ -f "$genome_fa" ]] || die "Genome FASTA not found: $genome_fa"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---- Workspace layout ----
REF_DIR="$work_dir/ref"
JOB_DIR="$work_dir/jobs/$job_id"
mkdir -p "$REF_DIR" "$JOB_DIR"

# Serialize ref/ provisioning (proteome, STAR index, DIA-NN) across jobs
# sharing this work_dir. flock releases automatically when the holder
# exits or crashes; without flock (e.g. macOS) we proceed unlocked.
# NB: exec redirections PERSIST for the whole shell - never attach a
# throwaway 2>/dev/null to an exec (it would silence stderr permanently);
# writability is checked separately instead.
REF_LOCKED=0
if command -v flock >/dev/null 2>&1; then
    if [[ -w "$REF_DIR" ]] && exec 9>>"$REF_DIR/.ref.lock" && flock -w 600 9; then
        REF_LOCKED=1
    else
        warn "Could not lock $REF_DIR within 10 min - continuing unlocked (avoid two jobs on the same work_dir at once)"
    fi
fi

banner "0/$STAGE_TOTAL" "Resource preparation & preflight" "cache-first: ref/ and explicit paths" "preflight"
# ============================================================
stage_begin

# ---- 0-pre: DIA-NN background download + .NET runtime (full mode) ----
# non-blocking: the DIA-NN download starts after the proteome fetch (no
# mirror bandwidth overlap), overlapping the STAR index build and rMATS.
if [[ "$IS_FULL" == "1" ]]; then
    start_diann_background
fi

# --- 0a Background proteome ---
if [[ "$IS_FULL" == "1" ]]; then
uniprot_fasta="${uniprot_fasta:-}"
if [[ -z "$uniprot_fasta" ]]; then
    [[ -n "${species:-}" ]] || die "Background proteome: set uniprot_fasta or species"
    uniprot_fasta="$REF_DIR/uniprot_${species,,}.fasta"
fi
if [[ -f "$uniprot_fasta" ]]; then
    have "Background proteome ready ($uniprot_fasta)"
else
    [[ -n "${species:-}" ]] || die "uniprot_fasta not found: $uniprot_fasta"
    run_ "Downloading background proteome (species=$species, log: $REF_DIR/uniprot_download.log)"
    # a small file fetched by plain curl: no percentage to report, so the
    # line names the step and shows the download growing in $REF_DIR
    STREAM_STEP="downloading proteome" \
    STREAM_FILTER="uniprot|entries|saved|download|error" STREAM_HEARTBEAT=15 \
    STREAM_WATCH_DIR="$REF_DIR" \
    run_streamed "$REF_DIR/uniprot_download.log" \
        bash "$SCRIPT_DIR/scripts/fetch_background_fasta.sh" "$species" "$uniprot_fasta" \
    || die "Background proteome download failed - see $REF_DIR/uniprot_download.log"
fi
else
    have "Background proteome not required (PIPELINE_MODE=splicing)"
fi

# --- 0b rMATS sample resolution (explicit lists win; else prefix discovery),
#     then read-length auto-detection - both must precede the STAR index,
#     whose sjdbOverhang derives from the read length ---
group1_samples="$(resolve_group "$group1" "${group1_samples:-}")"
group2_samples="$(resolve_group "$group2" "${group2_samples:-}")"

fastq_len_stats() {  # fastq_len_stats <fastq>: "<mode> <max> <ad> <n>" over
    local f="$1"     # the first 10k records; mode/max = read lengths,
                     # ad/n = reads carrying adapter or polyA/polyG tails
                     # (TruSeq / Nextera seeds, trailing A>=15 or G>=20)
    [[ -s "$f" ]] || { echo ""; return 0; }
    case "$f" in
        *.gz|*.GZ)  gzip -dc -- "$f" 2>/dev/null ;;
        *.bz2|*.BZ2) bzip2 -dc -- "$f" 2>/dev/null ;;
        *.xz|*.XZ)  xz -dc -- "$f" 2>/dev/null ;;
        *)          cat -- "$f" 2>/dev/null ;;
    esac | awk '
        NR % 4 == 2 {
            n++; s = $0; L[length(s)]++
            if (index(s, "AGATCGGAAGAGC") > 0 ||          # TruSeq
                index(s, "CTGTCTCTTATACACATCT") > 0) ad++ # Nextera
            t = s; gsub(/A+$/, "", t); if (length(s) - length(t) >= 15) ad++
            t = s; gsub(/G+$/, "", t); if (length(s) - length(t) >= 20) ad++
            if (n >= 10000) exit
        }
        END {
            mx = 0; md = 0; mc = 0
            for (l in L) { if (L[l] > mc) { mc = L[l]; md = l + 0 }; if (l + 0 > mx) mx = l + 0 }
            if (mc > 0) print md, mx, ad + 0, n + 0
        }' || true
}
first_fastq() {  # first_fastq <sample-list>: first R1 of the first replicate
    local p="${1%%,*}"
    echo "${p%%:*}"
}
if [[ "$read_length" == "auto" ]]; then
    g1_r1="$(first_fastq "$group1_samples")"; g2_r1="$(first_fastq "$group2_samples")"
    [[ -s "$g1_r1" ]] || die "Cannot auto-detect read_length - FASTQ not found: $g1_r1 (set read_length explicitly in the config)"
    [[ -s "$g2_r1" ]] || die "Cannot auto-detect read_length - FASTQ not found: $g2_r1 (set read_length explicitly in the config)"
    run_ "Auto-detecting read length from the FASTQ files"
    g1_stats="$(fastq_len_stats "$g1_r1")"; g2_stats="$(fastq_len_stats "$g2_r1")"
    read -r g1_mode g1_max g1_ad g1_n <<< "$g1_stats"
    read -r g2_mode g2_max g2_ad g2_n <<< "$g2_stats"
    [[ "$g1_mode" =~ ^[0-9]+$ && "$g2_mode" =~ ^[0-9]+$ ]] \
        || die "Could not determine read length from $g1_r1 / $g2_r1 (empty, corrupt, or wrapped FASTQ?) - set read_length explicitly in the config"
    if (( g1_mode != g2_mode )); then
        die "Groups have different read lengths ($group1: ${g1_mode}bp, $group2: ${g2_mode}bp) - rMATS takes a single readLength; trim/filter the data or set read_length explicitly"
    fi
    read_length="$g1_mode"
    read_max=$(( g1_max > g2_max ? g1_max : g2_max ))
    if (( read_max > read_length )); then
        # variable-length reads (e.g. post-trimming): overhang follows the
        # longest read so junction anchors are not clipped
        star_want_overhang=$(( read_max - 1 ))
        warn "Variable read lengths detected (mode ${read_length}bp, max ${read_max}bp) - sjdbOverhang set to $star_want_overhang, rMATS uses readLength=$read_length"
    else
        star_want_overhang=$(( read_length - 1 ))
    fi
    have "read_length auto-detected: ${read_length}bp (sjdbOverhang=$star_want_overhang, from $(basename "$g1_r1") + $(basename "$g2_r1"))"
    if (( g1_n > 0 && g2_n > 0 )); then
        ad_rate=$(( (g1_ad + g2_ad) * 100 / (g1_n + g2_n) ))
        if (( ad_rate >= 20 )); then
            warn "adapter/polyA contamination in sampled reads: ${ad_rate}% - strongly consider pre-trimming (fastp/cutadapt); untrimmed reads reduce junction sensitivity for rMATS"
        elif (( ad_rate >= 5 )); then
            warn "adapter/polyA contamination in sampled reads: ${ad_rate}% - consider pre-trimming (fastp/cutadapt); trimmed FASTQs are picked up automatically on the next run"
        fi
    fi
else
    star_want_overhang=$(( read_length - 1 ))
    # explicit value: still cross-check against the data (cheap, catches
    # copy-paste config errors that would silently degrade the index)
    stats="$(fastq_len_stats "$(first_fastq "$group1_samples")")"
    read -r m mx ad n <<< "$stats"
    if [[ "$m" =~ ^[0-9]+$ ]] && (( m != read_length )); then
        warn "config read_length=$read_length but $(first_fastq "$group1_samples") reads are ${m}bp - check the setting (index overhang stays $star_want_overhang)"
    fi
    if [[ "${ad:-0}" =~ ^[0-9]+$ && "${n:-0}" -gt 0 ]]; then
        ad_rate=$(( ad * 100 / n ))
        if (( ad_rate >= 5 )); then
            warn "adapter/polyA contamination in sampled reads: ${ad_rate}% - consider pre-trimming (fastp/cutadapt)"
        fi
    fi
fi

# --- 0c STAR: locate, then verify the pinned version ---
star_version="${star_version:-2.7.10b}"   # pinned version; empty skips the check
star_bin="${star_bin:-}"
if [[ -z "$star_bin" && -n "${rmats_py:-}" ]]; then
    [[ -x "$(dirname "$rmats_py")/STAR" ]] && star_bin="$(dirname "$rmats_py")/STAR"
fi
if [[ -z "$star_bin" ]]; then
    star_bin="$(find_tool STAR || true)"
fi
if [[ -n "$star_bin" ]]; then
    STAR_V="$("$star_bin" --version 2>/dev/null | head -n1 | awk '{print $1}')"
    if [[ -n "$star_version" && "$STAR_V" != "$star_version" ]]; then
        die "STAR version mismatch:
       found : $star_bin (v$STAR_V)
       needed: v$star_version (pinned reference version)
       fix   : conda install -n ${CONDA_ENV_NAME:-bsv-pipeline} -c bioconda star=$star_version"
    fi
    star_note=""
    [[ -n "$STAR_V" ]] && star_note=", v$STAR_V"
    [[ -n "$star_version" ]] && star_note="${star_note}, matches the pinned version"
    have "STAR ready ($star_bin$star_note)"
else
    BASE_HINT="$(conda info --base 2>/dev/null || echo '<conda-base>')"
    die "STAR not found (looked in: managed env '${CONDA_ENV_NAME:-bsv-pipeline}', PATH, active env).
       environment.yml installs STAR at: $BASE_HINT/envs/${CONDA_ENV_NAME:-bsv-pipeline}/bin/STAR
       fixes (any):
         1) conda env create -f environment.yml && conda activate ${CONDA_ENV_NAME:-bsv-pipeline}
         2) conda install -c bioconda star=$star_version
         3) set star_bin in the config"
fi

star_index="${star_index:-$REF_DIR/star_index}"
star_index_ok() {  # the files STAR needs before it can even load a genome
    [[ -s "$1/genomeParameters.txt" && -s "$1/Genome" && -s "$1/SA" ]]
}
# identity of the inputs an index was built from: file size + mtime of the
# genome FASTA and GTF, plus the sjdbOverhang the library read length
# demands. Recorded in <index>/.bsv_params at build time; a cached index is
# only reused when the CURRENT inputs still match - a stale index built
# with another read length / another genome must never silently serve a
# new job. star_want_overhang was computed by the read-length detection step.
star_input_fp() {  # star_input_fp: prints the current-inputs fingerprint
    local a b
    a="$(stat -c '%s,%Y' "$genome_fa" 2>/dev/null || echo unknown)"
    b="$(stat -c '%s,%Y' "$gtf" 2>/dev/null || echo unknown)"
    echo "fa=$a gtf=$b"
}
star_index_mismatch() {  # star_index_mismatch <index>: prints a reason or nothing
    local dir="$1" idx_oh fp saved
    idx_oh="$(awk -F'\t' '/^sjdbOverhang[ \t]/{print $2; exit}' "$dir/genomeParameters.txt" 2>/dev/null | tr -d '[:space:]')"
    if [[ ! "$idx_oh" =~ ^[0-9]+$ ]]; then
        echo "sjdbOverhang not recorded in genomeParameters.txt (cannot verify read length)"
        return 0
    fi
    if (( idx_oh != star_want_overhang )); then
        echo "index was built with sjdbOverhang=$idx_oh (read length $((idx_oh + 1))), but the config sets read_length=$read_length (needs $star_want_overhang)"
        return 0
    fi
    fp="$(star_input_fp)"
    if [[ "$fp" == *unknown* ]]; then
        return 1   # inputs cannot be stat'd - skip the fingerprint check
    fi
    if [[ -s "$dir/.bsv_params" ]]; then
        saved="$(cat "$dir/.bsv_params" 2>/dev/null || true)"
        if [[ "$saved" != *"$fp"* ]]; then
            echo "genome FASTA / GTF changed since the index was built (size+mtime fingerprint differs)"
            return 0
        fi
    else
        echo "no .bsv_params fingerprint (index was not built by this pipeline, or an older run)"
    fi
    return 1
}
index_reuse_issue=""
if [[ -d "$star_index" ]] && star_index_ok "$star_index"; then
    index_reuse_issue="$(star_index_mismatch "$star_index" || true)"
    if [[ -z "$index_reuse_issue" ]]; then
        have "STAR index ready, skipping build ($star_index)"
    else
        warn "Cached STAR index does NOT match the current configuration - rebuilding: $index_reuse_issue"
    fi
elif [[ -d "$star_index" ]]; then
    warn "Existing STAR index is incomplete (likely an interrupted build) - rebuilding it now; the finished index will be cached"
    index_reuse_issue="incomplete index"
fi
if [[ ! -d "$star_index" || -n "$index_reuse_issue" ]]; then
    # never genomeGenerate over a directory that still holds files: move the
    # stale index aside first (instant rename), delete it after a verified
    # rebuild; on failure it survives for manual recovery
    if [[ -d "$star_index" ]]; then
        mv "$star_index" "${star_index}.stale.$$"
    fi
    run_ "Building STAR index (first run: 10-30 min; reused afterwards)"
    # progress follows STAR's own phase messages; the suffix array, the
    # longest phase, reports its finished chunks (see pp_staridx)
    STREAM_PARSER=pp_staridx STREAM_PROBE=pp_staridx_probe P_TOTAL=500 P_IDX="$star_index" \
    STREAM_FILTER="^[A-Z][a-z]{2} [ 0-9][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} \.\.\.|EXITING|FATAL" \
    STREAM_WATCH_DIR="$star_index" \
    run_streamed "$REF_DIR/star_index_build.log" \
        env STAR_BIN="$star_bin" READ_LENGTH_OVERRIDE="$star_want_overhang" \
        bash "$SCRIPT_DIR/scripts/build_star_index.sh" \
            "$genome_fa" "$gtf" "$star_index" "$threads" \
    || die "STAR index build failed — see $REF_DIR/star_index_build.log (the previous index was moved to ${star_index}.stale.$$)"
    star_index_ok "$star_index" \
        || die "STAR index build reported success but validation fails on $star_index - check permissions (ls -la) and $REF_DIR/star_index_build.log"
    printf 'overhang=%s %s\n' "$star_want_overhang" "$(star_input_fp)" > "$star_index/.bsv_params"
    if [[ -d "${star_index}.stale.$$" ]]; then
        rm -rf "${star_index}.stale.$$"
    fi
    ok "STAR index built ($star_index, overhang=$star_want_overhang)"
fi

# --- 0d Environment preflight (fail fast) ---
# python for the helper scripts (merge_db.py / summarize_splice_peptides.py):
# they import pandas, so candidates are validated by CAPABILITY - the first
# interpreter that can actually import pandas wins. Automatic order: the
# managed env (environment.yml includes pandas) first, then PATH, then the
# active conda env; a PATH python without pandas (a random active env) is
# skipped. Explicit python_bin is validated strictly.
PYTHON_BIN="${python_bin:-}"
if [[ -n "${python_bin:-}" ]]; then
    if "$python_bin" -c 'import pandas' >/dev/null 2>&1; then   # quoted: the path may contain spaces
        PYTHON_BIN="$python_bin"
    else
        die "python_bin in the config ($python_bin) cannot import pandas - the helper scripts need it."
    fi
fi
if [[ -z "$PYTHON_BIN" ]]; then
    py_cands=()
    if ENV_BIN="$(conda_env_bin)"; then
        [[ -x "$ENV_BIN/python" ]] && py_cands+=("$ENV_BIN/python")
    fi
    command -v python  >/dev/null 2>&1 && py_cands+=("$(command -v python)")
    command -v python3 >/dev/null 2>&1 && py_cands+=("$(command -v python3)")
    [[ -n "${CONDA_PREFIX:-}" && -x "$CONDA_PREFIX/bin/python" ]] && py_cands+=("$CONDA_PREFIX/bin/python")
    for pc in ${py_cands[@]+"${py_cands[@]}"}; do
        if "$pc" -c 'import pandas' >/dev/null 2>&1; then PYTHON_BIN=$pc; break; fi
    done
    if [[ -z "$PYTHON_BIN" ]]; then
        BASE_HINT=$(conda info --base 2>/dev/null || echo 'no conda')
        die "no python with pandas found for the helper scripts (tried: ${py_cands[*]:-none})."
    fi
fi
have "python ready ($PYTHON_BIN, pandas ok)"

# rMATS: explicit rmats_py wins; otherwise managed env -> PATH -> active env
rmats_py="${rmats_py:-}"
if [[ -n "$rmats_py" && ! -f "$rmats_py" ]]; then
    warn "Configured rmats_py not found: $rmats_py (ignored)"
    rmats_py=""
fi
[[ -z "$rmats_py" ]] && rmats_py="$(find_tool rmats.py || true)"
if [[ -z "$rmats_py" ]]; then
    BASE_HINT=$(conda info --base 2>/dev/null || echo 'no conda')
    die "rmats.py not found (looked in: managed env '${CONDA_ENV_NAME:-bsv-pipeline}', PATH, active env)."
fi
RMATS_ENV_PY="$(dirname "$rmats_py")/python"
RMATS_PY_NOTE="its own env python"
if [[ ! -x "$RMATS_ENV_PY" ]]; then
    RMATS_ENV_PY="$PYTHON_BIN"
    RMATS_PY_NOTE="pandas python: $PYTHON_BIN"
fi
have "rMATS ready ($rmats_py, $RMATS_PY_NOTE)"

if [[ -n "${bsv_repo:-}" ]]; then
    [[ -f "$bsv_repo/scripts/spliceproduce.py" ]] || die "Invalid bsv_repo: $bsv_repo"
    have "BioSpliceView ready (local repo $bsv_repo)"
else
    bsv_version="${bsv_version:-1.1.1}"
    BSV_BIN="$(find_tool biospliceview || true)"
    if [[ -z "$BSV_BIN" ]]; then
        # not in the env yet: a fresh `conda env create` no longer installs
        # it, because that step must not depend on github.com reachability
        # (offline / firewalled machines). Provision now: GitHub tag
        # primary, spliceview.cn mirror backup, offline drop-in first.
        bsv_python="$PYTHON_BIN"
        if ENV_BIN="$(conda_env_bin)" && [[ -x "$ENV_BIN/python" ]]; then
            bsv_python="$ENV_BIN/python"   # the console script lands in the env bin find_tool searches first
        fi
        run_ "Installing BioSpliceView v$bsv_version (primary: GitHub tag, backup: spliceview.cn mirror)"
        BSV_LOCAL="$REF_DIR/biospliceview.tar.gz" \
            bash "$SCRIPT_DIR/scripts/install_bsv.sh" "$bsv_python" "$bsv_version" \
            || die "BioSpliceView could not be installed automatically.
       fixes (any):
         1) offline: download https://github.com/rennmeng/BioSpliceView/archive/refs/tags/v$bsv_version.tar.gz
            on any machine with internet, copy it to $REF_DIR/biospliceview.tar.gz and rerun
            (finished stages are reused)
         2) check this machine's access to github.com / www.spliceview.cn"
        BSV_BIN="$(find_tool biospliceview || true)"
        [[ -n "$BSV_BIN" ]] \
            || die "BioSpliceView was installed but the biospliceview command is still not on the search path (managed env '${CONDA_ENV_NAME:-bsv-pipeline}', PATH, active env)."
    fi
    have "BioSpliceView ready ($BSV_BIN, v$bsv_version pinned)"
fi

# --- 0e MS raw files ---
# Grouping, by precedence: explicit group1_ms_files / group2_ms_files;
# ms_group1_key / ms_group2_key (a token each group's filenames carry as
# an underscore-separated segment, e.g. ..._Ctrl_B1_Poly.raw vs
# ..._HMGB1_B2_Poly2.raw); the group names as filename prefixes; sorted
# order (first N1 to group1 - WARNED, must be verified; N1/N2 = each
# group's FASTQ replicate count). Every assignment is printed per file.
count_list() { local IFS=,; read -ra _a <<< "$1"; echo ${#_a[@]}; }
join_lists() {  # join_lists <list...>: comma-join non-empty lists
    local out="" l
    for l in "$@"; do
        if [[ -n "$l" ]]; then out="${out:+$out,}$l"; fi
    done
    printf '%s' "$out"
}
list_ms_dir() {  # all .d/.raw under a directory, natural order
    local dir="$1" f out=()
    for f in "$dir"/*; do
        [[ -e "$f" ]] || continue
        case "$f" in *.d|*.D|*.raw|*.RAW) out+=("$f") ;; esac
    done
    ((${#out[@]})) && printf '%s
' "${out[@]}" | sort -V
    return 0
}
ms_file_group() {  # ms_file_group <file> <key1> <key2>: prints 1 / 2 / ""
    local base seg segs   # "" - which key the basename carries as an
                          # underscore-separated segment of the name
                          # without its extension ("..._Ctrl_B1_Poly.raw"
                          # -> 1 for key Ctrl). Exact segment,
                          # case-insensitive, so a token like CtrlKD never
                          # swallows Ctrl; the first matching segment decides
    base="$(basename "$1")"; base="${base%.*}"
    IFS='_' read -ra segs <<< "$base"
    for seg in "${segs[@]}"; do
        case "${seg,,}" in
            "${2,,}") printf '%s' 1; return 0 ;;
            "${3,,}") printf '%s' 2; return 0 ;;
        esac
    done
    return 0
}
ms_inputs_need_dotnet() {  # true when a Thermo .raw file is among the MS inputs
    local IFS=', ' f
    for f in ${group1_ms_files:-} ${group2_ms_files:-} \
             ${group1_dia_ms_files:-} ${group2_dia_ms_files:-}; do
        [[ "${f,,}" == *.raw ]] && return 0
    done
    return 1
}
if [[ "$IS_FULL" == "1" ]]; then
group1_ms_files="${group1_ms_files:-}"
group2_ms_files="${group2_ms_files:-}"
# DDA-aided workflow: DIA acquisitions for --f-dia (quantification only).
# Explicit lists only - never auto-discovered from ms_dir; any file listed
# here is excluded from the DDA set below.
group1_dia_ms_files="${group1_dia_ms_files:-}"
group2_dia_ms_files="${group2_dia_ms_files:-}"
if [[ -n "$group1_dia_ms_files" || -n "$group2_dia_ms_files" ]] \
   && [[ "$diann_params" != *"--dda"* ]]; then
    die "group1_dia_ms_files / group2_dia_ms_files need the DDA-aided workflow: add --dda to diann_params (--f carries the DDA runs, --f-dia the DIA runs)"
fi
if [[ -z "$group1_ms_files" || -z "$group2_ms_files" ]]; then
    [[ -n "${ms_dir:-}" ]] || die "MS files: set ms_dir, or explicit group1_ms_files / group2_ms_files in the config"
    [[ -d "$ms_dir" ]]     || die "ms_dir not found: $ms_dir"
    MS_ALL="$(list_ms_dir "$ms_dir")"
    [[ -n "$MS_ALL" ]] || die "No .d/.raw files found in $ms_dir"
    mapfile -t _ms_all <<< "$MS_ALL"
    # configured DIA files must not leak into the DDA set (they would be
    # searched twice and would poison the positional split)
    if [[ -n "$group1_dia_ms_files" || -n "$group2_dia_ms_files" ]]; then
        _ddas=()
        for f in "${_ms_all[@]}"; do
            _skip=0
            for d in ${group1_dia_ms_files//,/ } ${group2_dia_ms_files//,/ }; do
                if [[ "$f" == "$d" || "$(basename "$f")" == "$(basename "$d")" ]]; then
                    note "excluding $(basename "$f") from the DDA set (configured as DIA input)"
                    _skip=1
                    break
                fi
            done
            (( _skip )) || _ddas+=("$f")
        done
        _ms_all=("${_ddas[@]+"${_ddas[@]}"}")
    fi
    (( ${#_ms_all[@]} > 0 )) || die "No DDA files left in $ms_dir after excluding the configured DIA files"
    N1="$(count_list "$group1_samples")"; N2="$(count_list "$group2_samples")"
    ms_group1_key="${ms_group1_key:-}"; ms_group2_key="${ms_group2_key:-}"
    g1=(); g2=()
    matched=0
    if [[ -n "$ms_group1_key" || -n "$ms_group2_key" ]]; then
        # strategy 0: an explicit token per group inside the filenames
        # (ms_group1_key / ms_group2_key). Deterministic and verified: a
        # file carrying neither token stops the run instead of being
        # silently misassigned - a wrong split here would corrupt the
        # Stage-5 group comparison.
        [[ -n "$ms_group1_key" && -n "$ms_group2_key" && "$ms_group1_key" != "$ms_group2_key" ]] \
            || die "ms_group1_key / ms_group2_key go together and must differ: the token each group's MS filenames carry (underscore-separated, e.g. Ctrl / HMGB1 for ..._Ctrl_B1_Poly.raw / ..._HMGB1_B2_Poly.raw)"
        run_ "MS files: ${#_ms_all[@]} found in ms_dir - grouping by filename keys ('$ms_group1_key' -> $group1, '$ms_group2_key' -> $group2)"
        _bad=()
        for f in "${_ms_all[@]}"; do
            case "$(ms_file_group "$f" "$ms_group1_key" "$ms_group2_key")" in
                1) g1+=("$f") ;;
                2) g2+=("$f") ;;
                *) _bad+=("$f") ;;
            esac
        done
        if (( ${#_bad[@]} > 0 )); then
            for f in "${_bad[@]}"; do note "carries neither key: $(basename "$f")"; done
            die "${#_bad[@]} of ${#_ms_all[@]} MS files match neither '$ms_group1_key' nor '$ms_group2_key' (keys match whole underscore-separated parts of the name) - fix the keys, or set explicit group1_ms_files / group2_ms_files"
        fi
        (( ${#g1[@]} > 0 && ${#g2[@]} > 0 )) \
            || die "the filename keys matched only one group (${#g1[@]} x '$ms_group1_key', ${#g2[@]} x '$ms_group2_key') - fix the keys, or set explicit group1_ms_files / group2_ms_files"
        note "assigned by filename keys: ${#g1[@]} x $group1, ${#g2[@]} x $group2"
        matched=1
    fi
    if (( ! matched )); then
        run_ "MS files: ${#_ms_all[@]} found in ms_dir - used as-is"
        # strategy 1: when filenames happen to carry the group prefixes,
        # use them (biologically safe assignment for prefix-named data)
        for f in "${_ms_all[@]}"; do
            case "$(basename "$f")" in "$group1"-*|"$group1".*|"$group1"_*) g1+=("$f") ;; esac
        done
        for f in "${_ms_all[@]}"; do
            case "$(basename "$f")" in "$group2"-*|"$group2".*|"$group2"_*) g2+=("$f") ;; esac
        done
        if (( ${#g1[@]} > 0 && ${#g2[@]} > 0 && ${#g1[@]} + ${#g2[@]} == ${#_ms_all[@]} )); then
            matched=1
            note "assigned by filename prefixes: ${#g1[@]} x $group1, ${#g2[@]} x $group2"
        else
            # strategy 2: filenames carry no group info - positional split
            g1=(); g2=()
            for idx in "${!_ms_all[@]}"; do
                if (( idx < N1 )); then g1+=("${_ms_all[idx]}")
                else g2+=("${_ms_all[idx]}"); fi
            done
            warn "filenames carry no group prefixes - assigning by sorted order: first $N1 to $group1, next ${#g2[@]} to $group2"
            warn "verify the mapping below, or set ms_group1_key / ms_group2_key, or set explicit group1_ms_files / group2_ms_files"
        fi
    fi
    printf -v group1_ms_files '%s' "$(IFS=,; echo "${g1[*]}")"
    printf -v group2_ms_files '%s' "$(IFS=,; echo "${g2[*]}")"
    for f in "${g1[@]}"; do note "$(basename "$f")  ${UI_ARROW}  $group1"; done
    for f in "${g2[@]}"; do note "$(basename "$f")  ${UI_ARROW}  $group2"; done
fi
# DIA files: existence check + per-file mapping print
if [[ -n "$group1_dia_ms_files" || -n "$group2_dia_ms_files" ]]; then
    for f in ${group1_dia_ms_files//,/ } ${group2_dia_ms_files//,/ }; do
        [[ -e "$f" ]] || die "DIA file not found: $f"
    done
    note "DIA files (--f-dia): $(count_list "$group1_dia_ms_files") x $group1, $(count_list "$group2_dia_ms_files") x $group2"
    for f in ${group1_dia_ms_files//,/ } ${group2_dia_ms_files//,/ }; do
        note "$(basename "$f")"
    done
fi
else
    note "MS raw files not required (PIPELINE_MODE=splicing)"
fi

# --- 0f .NET runtime for Thermo .raw inputs (DIA-NN reads them through
# .NET). Provisioned here so a download problem shows up at minute 0; it
# is not fatal until Stage 4, which retries before the search. Bruker-only
# workflows never touch .NET. ---
if [[ "$IS_FULL" == "1" ]] && ms_inputs_need_dotnet; then
    provision_dotnet soft \
        || note "the RNA-seq stages do not need .NET - Stage 4 retries and stops there if it is still missing"
fi

run_ "Input file preflight"
for pair in ${group1_samples//,/ } ${group2_samples//,/ }; do
    for fq in ${pair//:/ }; do
        [[ -e "$fq" ]] || die "FASTQ not found: $fq"
    done
done
if [[ "$IS_FULL" == "1" ]]; then
for f in ${group1_ms_files//,/ } ${group2_ms_files//,/ }; do
    [[ -e "$f" ]] || die "MS file not found: $f"
done
    ok "All FASTQ and MS files present"
else
    ok "All FASTQ files present (proteomics stages skipped)"
fi

ok "Resources and environment ready"
stage_end

if (( REF_LOCKED )); then
    exec 9>&-   # ref/ provisioning done - release the lock (fd 9 is open here)
fi

# ------------------------------------------------------------
# Per-job output layout
# ------------------------------------------------------------
RMATS_DIR="$JOB_DIR/01_rmats"
BSV_DIR="$JOB_DIR/02_biospliceview"
DB_DIR="$JOB_DIR/03_search_db"
DIANN_DIR="$JOB_DIR/04_diann"
SUM_DIR="$JOB_DIR/05_summary"
FINAL_DIR="$JOB_DIR/final"
mkdir -p "$RMATS_DIR" "$BSV_DIR" "$DB_DIR" "$DIANN_DIR" "$SUM_DIR" "$FINAL_DIR"

BSV_XLSX="$BSV_DIR/Job_${job_id}/Job_${job_id}_results.xlsx"
COMBINED_FA="$DB_DIR/${job_id}_combined_search_db.fasta"
ANNOT_TSV="$DB_DIR/${job_id}_event_annotation.tsv"
SPECLIB="$DIANN_DIR/${job_id}_predicted_library.predicted.speclib"
DIANN_OUT="$DIANN_DIR/${job_id}_report.parquet"
PR_MATRIX="$DIANN_DIR/${job_id}_report.pr_matrix.tsv"
SUMMARY_XLSX="$SUM_DIR/${job_id}_peptide_summary.xlsx"

echo ""
headline "${B}${WHITE}Configuration${R}"
# one canonical comparison statement, shared verbatim by the panel AND the
# Stage-1 banner - both displays always state the identical mapping
rMATS_CMP="batch 1 (s1): $group1, $(count_list "$group1_samples") samples | batch 2 (s2): $group2, $(count_list "$group2_samples") samples"
echo -e "  ${DIM}rMATS${R}   $rMATS_CMP"
echo -e "        ${DIM}$read_type, RL=$read_length, threads=$threads${R}"
echo -e "  ${DIM}BSV${R}     FDR<=$fdr, |dPSI|>$psi, minJC>=$minjc"
if [[ "$IS_FULL" == "1" ]]; then
    DIANN_STATE=""
    if [[ -n "$DIANN_BG_PID" ]]; then
        if diann_complete "$REF_DIR/diann/diann-linux"; then DIANN_STATE=" ${DIM}(background download complete)${R}"
        else DIANN_STATE=" ${DIM}(downloading in background)${R}"; fi
    fi
    echo -e "  ${DIM}DB${R}      minAA=$min_aa, background=$(basename "$uniprot_fasta")"
    echo -e "  ${DIM}DIA-NN${R}  v$diann_version$DIANN_STATE"
    echo -e "  ${DIM}params${R}  $diann_params"
    if [[ -n "$diann_lib_params" ]]; then
        echo -e "  ${DIM}lib-params${R}  $diann_lib_params ${DIM}(4a verbatim)${R}"
    else
        echo -e "  ${DIM}lib-params${R} auto-derived from params (search-only flags dropped)"
    fi
    echo -e "  ${DIM}summary${R} nominal p < $p_cutoff (exploratory)"
fi

# DIA-NN argument assembly (shared by both passes)
# DIA-NN tuning flags from the config (one string, verbatim), parsed once
DIANN_PARAMS_ARR=()
read -ra DIANN_PARAMS_ARR <<< "$diann_params"


# ============================================================
banner "1/$STAGE_TOTAL" "rMATS differential splicing" "$rMATS_CMP" "rMATS"
# ============================================================
stage_begin
RMATS_DONE=1
for _ev in SE A5SS A3SS MXE RI; do
    [[ -s "$RMATS_DIR/${_ev}.MATS.JC.txt" ]] || { RMATS_DONE=0; break; }
done
rmats_fp_text="gtf=$gtf fa=$genome_fa idx=$star_index t=$read_type rl=$read_length s1=$group1_samples s2=$group2_samples"
if (( RMATS_DONE )) \
   && [[ -f "$RMATS_DIR/.params" && "$(cat "$RMATS_DIR/.params" 2>/dev/null)" == "$rmats_fp_text" ]] \
   && ! [[ "$star_index/Genome" -nt "$RMATS_DIR/SE.MATS.JC.txt" ]]; then
    skip "rMATS outputs already exist ($RMATS_DIR)"
else
    if (( RMATS_DONE )); then
        warn "rMATS parameters or inputs changed since the last run - rerunning Stage 1"
    elif compgen -G "$RMATS_DIR/*.MATS.JC.txt" > /dev/null; then
        warn "rMATS outputs incomplete (interrupted run) - rerunning Stage 1"
    fi
    printf '%s\n' "$group1_samples" > "$RMATS_DIR/s1.txt"
    printf '%s\n' "$group2_samples" > "$RMATS_DIR/s2.txt"
    RMATS_ARGS=(
        --s1 "$RMATS_DIR/s1.txt" --s2 "$RMATS_DIR/s2.txt"
        --bi "$star_index" --gtf "$gtf"
        -t "$read_type" --readLength "$read_length"
        --nthread "$threads" --od "$RMATS_DIR" --tmp "$RMATS_DIR/tmp"
    )
    run_ "rMATS alignment + event quantification (log: $RMATS_DIR/rmats_run.log)"
    # the tmp dir is wiped so no leftover of a previous run can count as
    # finished work (a sample is done when its final Log.final.out exists)
    rm -rf "$RMATS_DIR/tmp"
    N_SAMP=$(( $(count_list "$group1_samples") + $(count_list "$group2_samples") ))
    # sample names for the status line, in rMATS' own mapping order
    rmats_names=()
    for pair in ${group1_samples//,/ } ${group2_samples//,/ }; do
        rmats_names+=("$(sample_label "${pair%%:*}")")
    done
    # rMATS shells out to `STAR` by name via /bin/sh - put the resolved STAR's
    # directory (and the rMATS env's bin) on PATH for this run only.
    # PYTHONUNBUFFERED: rmats.py block-buffers stdout when redirected, hiding
    # every milestone until ~8 kB accumulate; force live output instead.
    # progress: one unit per sample, six post-mapping steps and five event
    # types (see pp_rmats); milestones = rMATS' own completion lines only -
    # the STAR output it echoes arrives after the fact and would read as
    # live mapping progress
    ( export PATH="$(dirname "$star_bin"):$(dirname "$rmats_py"):$PATH"
      export PYTHONUNBUFFERED=1
      STREAM_PARSER=pp_rmats STREAM_PROBE=pp_rmats_probe P_TOTAL=$(( N_SAMP + 11 )) \
      P_RMATS_TMP="$RMATS_DIR/tmp" P_RMATS_DIR="$RMATS_DIR" P_RMATS_N="$N_SAMP" \
      P_RMATS_NAMES="${rmats_names[*]}" \
      STREAM_FILTER="is done with status|Processing count files" \
      STREAM_WATCH_DIR="$RMATS_DIR" \
      run_streamed "$RMATS_DIR/rmats_run.log" "$RMATS_ENV_PY" "$rmats_py" "${RMATS_ARGS[@]}"
    ) || die "rMATS failed - see $RMATS_DIR/rmats_run.log"
    ok "rMATS done -> $RMATS_DIR"
    printf '%s\n' "$rmats_fp_text" > "$RMATS_DIR/.params"
fi
stage_end

# ============================================================
banner "2/$STAGE_TOTAL" "BioSpliceView event annotation" "CDS reconstruction / NMD / GenBank" "BioSpliceView"
# ============================================================
stage_begin
bsv_fp_text="fdr=$fdr psi=$psi minjc=$minjc bsv=${bsv_repo:-pip} | $rmats_fp_text"
bsv_valid=0
if [[ -f "$BSV_XLSX" && -f "$BSV_DIR/.params" ]] \
   && [[ "$(cat "$BSV_DIR/.params" 2>/dev/null)" == "$bsv_fp_text" ]]; then
    bsv_valid=1
    for _ev in SE A5SS A3SS MXE RI; do
        [[ "$RMATS_DIR/${_ev}.MATS.JC.txt" -nt "$BSV_XLSX" ]] && bsv_valid=0
    done
fi
if (( bsv_valid )); then
    skip "$BSV_XLSX"
else
    [[ -f "$BSV_XLSX" ]] && warn "BioSpliceView parameters or rMATS inputs changed - rerunning Stage 2"
    if [[ -n "${bsv_repo:-}" ]]; then
        run_ "Running from local repo ($bsv_repo)"
        # a local repo may log in any format: name the step, no bar
        STREAM_STEP="BioSpliceView" STREAM_WATCH_DIR="$BSV_DIR" \
        STREAM_FILTER="Annotated|After filters|Analysis complete|WARNING|Error|Traceback" \
        run_streamed "$BSV_DIR/bsv_run.log" bash -c \
            "cd '$bsv_repo' && '$PYTHON_BIN' scripts/spliceproduce.py \
            -r '$RMATS_DIR' -g '$genome_fa' -t '$gtf' \
            -o '$BSV_DIR' --job-id '$job_id' \
            --fdr '$fdr' --psi '$psi' --minjc '$minjc'" \
            || die "BioSpliceView failed — see $BSV_DIR/bsv_run.log"
    else
        run_ "Running biospliceview CLI (log: $BSV_DIR/bsv_run.log)"
        # progress from BioSpliceView's own "k/n annotated" lines (pp_bsv);
        # milestones = its section rules and per-type conclusions
        STREAM_PARSER=pp_bsv STREAM_PROBE=pp_bsv_probe P_TOTAL=700 \
        STREAM_FILTER="──|WARNING|Annotated .* events in|After filters|Analysis complete" \
        STREAM_WATCH_DIR="$BSV_DIR" \
        run_streamed "$BSV_DIR/bsv_run.log" "$BSV_BIN" \
            -r "$RMATS_DIR" -g "$genome_fa" -t "$gtf" \
            -o "$BSV_DIR" --job-id "$job_id" \
            --fdr "$fdr" --psi "$psi" --minjc "$minjc" \
            || die "BioSpliceView failed — see $BSV_DIR/bsv_run.log"
    fi
    [[ -f "$BSV_XLSX" ]] || die "BioSpliceView finished but $BSV_XLSX is missing"
    ok "Done -> $BSV_XLSX"
    printf '%s\n' "$bsv_fp_text" > "$BSV_DIR/.params"
fi
stage_end

# ============================================================
if [[ "$IS_FULL" == "1" ]]; then
banner "3/$STAGE_TOTAL" "Search database" "UniProt background + splice-derived proteins" "search DB"
# ============================================================
stage_begin
bsv_sheet="${bsv_sheet:-All_Significant}"
DB_FP="$DB_DIR/.params"
db_fp_text="fdr=$fdr psi=$psi minjc=$minjc min_aa=$min_aa sheet=$bsv_sheet prot=$uniprot_fasta|$(stat -c '%s,%Y' "$uniprot_fasta" 2>/dev/null || echo na)"
if [[ -f "$COMBINED_FA" && -f "$ANNOT_TSV" ]]; then
    if [[ -f "$DB_FP" && "$(cat "$DB_FP" 2>/dev/null)" == "$db_fp_text" ]] \
       && ! [[ "$BSV_XLSX" -nt "$COMBINED_FA" ]]; then
        skip "$COMBINED_FA"
    else
        warn "Stage 3 parameters or BioSpliceView results changed - rebuilding the search database"
        rm -f "$COMBINED_FA" "$ANNOT_TSV"
    fi
fi
if [[ ! -f "$COMBINED_FA" || ! -f "$ANNOT_TSV" ]]; then
    run_ "Merging background proteome with splice-derived sequences"
    "$PYTHON_BIN" "$SCRIPT_DIR/scripts/merge_db.py" \
        --results-xlsx "$BSV_XLSX" --uniprot-fasta "$uniprot_fasta" \
        --out-fasta "$COMBINED_FA" --out-annotation "$ANNOT_TSV" \
        --sheet "$bsv_sheet" --min-aa "$min_aa"
    printf '%s\n' "$db_fp_text" > "$DB_FP"
    ok "Search DB done -> $COMBINED_FA"
fi
stage_end

# ============================================================
# subtitle reflects the search mode actually configured
diann_mode_txt="pure DIA search"
[[ "$diann_params" == *"--dda"* ]] && diann_mode_txt="DDA-aided search (spectral library + DDA files)"
banner "4/$STAGE_TOTAL" "DIA-NN search" "$diann_mode_txt + DIA quantification" "DIA-NN"
# ============================================================
stage_begin
LIB_FP="$DIANN_DIR/.lib_params"
# raw files that crashed DIA-NN in an earlier run of THIS job stay
# excluded: the 4b recovery records them in .skipped_ms (one path per
# line) and every later run skips them with a warning, so a resume does
# not crash on the same file again
DIANN_SKIP_FILE="$DIANN_DIR/.skipped_ms"
if [[ -s "$DIANN_SKIP_FILE" ]]; then
    _g1=""; _g2=""
    for _f in ${group1_ms_files//,/ }; do
        if grep -Fxq "$_f" "$DIANN_SKIP_FILE" 2>/dev/null; then
            warn "skipping $(basename "$_f"): DIA-NN crashed on this file in an earlier run (delete $DIANN_SKIP_FILE to retry it)"
        else
            _g1="${_g1:+$_g1,}$_f"
        fi
    done
    for _f in ${group2_ms_files//,/ }; do
        if grep -Fxq "$_f" "$DIANN_SKIP_FILE" 2>/dev/null; then
            warn "skipping $(basename "$_f"): DIA-NN crashed on this file in an earlier run (delete $DIANN_SKIP_FILE to retry it)"
        else
            _g2="${_g2:+$_g2,}$_f"
        fi
    done
    group1_ms_files="$_g1"; group2_ms_files="$_g2"
    [[ -n "$group1_ms_files" && -n "$group2_ms_files" ]] \
        || die "every MS file of one group is excluded via $DIANN_SKIP_FILE - repair the corrupt .raw file(s), delete that file, and rerun"
fi
SEARCH_FP="$DIANN_DIR/.search_params"
lib_fp_text="db:$db_fp_text | v$diann_version bin=$diann_bin | $diann_params | lib=${diann_lib_params:-}"
search_fp_text="$lib_fp_text | ms1=$group1_ms_files ms2=$group2_ms_files | dia1=${group1_dia_ms_files:-} dia2=${group2_dia_ms_files:-}"
if [[ -f "$PR_MATRIX" ]]; then
    if [[ -f "$SEARCH_FP" && "$(cat "$SEARCH_FP" 2>/dev/null)" == "$search_fp_text" ]] \
       && ! [[ "$SPECLIB" -nt "$PR_MATRIX" || "$COMBINED_FA" -nt "$PR_MATRIX" ]]; then
        skip "$PR_MATRIX"
    else
        warn "DIA-NN parameters, MS inputs or upstream outputs changed - rerunning the search"
        rm -f "$PR_MATRIX"
    fi
fi
if [[ ! -f "$PR_MATRIX" ]]; then
    wait_diann   # collect the background download (started before Stage 1)

    # --- 4b-pre: .NET runtime for Thermo .raw inputs. Provisioned at Stage
    # 0 (step 0f); this is the hard gate - DIA-NN cannot read .raw files
    # without it. Bruker-only workflows never touch .NET.
    HAS_RAW=0
    ms_inputs_need_dotnet && HAS_RAW=1
    if [[ "$HAS_RAW" == "1" ]]; then provision_dotnet; fi

    # 4a resume gate: the library is reused only when it exists AND its
    # recorded fingerprint matches AND it is not older than the search
    # database it was predicted from (a Stage-3 rebuild must cascade here)
    lib_valid=0
    if [[ -s "$SPECLIB" && -f "$LIB_FP" && "$(cat "$LIB_FP" 2>/dev/null)" == "$lib_fp_text" ]] \
       && ! [[ "$COMBINED_FA" -nt "$SPECLIB" ]]; then
        lib_valid=1
    fi
    if (( lib_valid )); then
        skip "Spectral library exists ($SPECLIB)"
    else
        [[ -s "$SPECLIB" ]] && warn "Search database or library parameters changed - regenerating the spectral library"
        run_ "4a Predicted spectral library (log: $DIANN_DIR/diann_lib.log)"
        # 4a flags: an explicit diann_lib_params is used verbatim (the file
        # arguments below are appended either way); otherwise derive from
        # diann_params - search-only flags (--reanalyse/--semi/
        # --rt-profiling/--direct-quant/--ids-to-names/--qvalue/
        # --min-fr-mz/--max-fr-mz/--dda and the mass accuracies) are
        # meaningless in library generation and some of them slow it down
        # hours, so they are dropped together with their values (state
        # machine: after a value-taking flag, the next token is its value).
        lib_args=(--fasta "$COMBINED_FA" --fasta-search --gen-spec-lib --predictor)
        if [[ -n "${diann_lib_params:-}" ]]; then
            case " ${diann_lib_params} " in
                *" --semi "*|*" --semi="*)
                    warn "diann_lib_params contains --semi - the in-silico digest balloons and 4a can stretch from minutes to hours (README); kept verbatim as configured" ;;
            esac
            read -ra _lib_user <<< "$diann_lib_params"
            lib_args+=("${_lib_user[@]+"${_lib_user[@]}"}")
        else
            pa= skip_next=0
            for pa in "${DIANN_PARAMS_ARR[@]}"; do
                if (( skip_next )); then skip_next=0; continue; fi
                case "$pa" in
                    --mass-acc|--mass-acc-ms1|--qvalue|--min-fr-mz|--max-fr-mz) skip_next=1 ;;   # value-taking, search-only
                    --reanalyse|--semi|--rt-profiling|--direct-quant|--ids-to-names|--dda) ;;    # boolean, search-only
                    --reanalyse=*|--semi=*|--rt-profiling=*|--direct-quant=*|--ids-to-names=*|--dda=*|--mass-acc=*|--mass-acc-ms1=*|--qvalue=*|--min-fr-mz=*|--max-fr-mz=*) ;;
                    *) lib_args+=("$pa") ;;
                esac
            done
        fi
        lib_args+=(--out-lib "$DIANN_DIR/${job_id}_predicted_library.tsv")
        printf -v lib_cmd "%s " "$diann_bin" "${lib_args[@]}"; lib_cmd="${lib_cmd% }"
        note "cmd: $lib_cmd"
        # library generation reports no denominator: the status line names
        # the step DIA-NN last announced (pp_diann_lib), no percentage
        STREAM_PARSER=pp_diann_lib STREAM_STEP="4a spectral library" \
        STREAM_FILTER="(Loading|Annotating|Reannotating) (FASTA|library)|First pass|Second pass|Searching FASTA|Predicting|Decoding|library saved|saved to|WARNING|ERROR" \
        STREAM_HEARTBEAT=60 STREAM_WATCH_DIR="$DIANN_DIR" \
        run_streamed "$DIANN_DIR/diann_lib.log" "$diann_bin" "${lib_args[@]}" \
            || die "DIA-NN library generation failed - see $DIANN_DIR/diann_lib.log"
        [[ -s "$SPECLIB" ]] || die "DIA-NN library generation finished but $SPECLIB is missing"
        printf '%s\n' "$lib_fp_text" > "$LIB_FP"
    fi
    if [[ "$diann_params" == *"--dda"* ]]; then
        run_ "4b DDA-aided search (log: $DIANN_DIR/diann_search.log)"
    else
        run_ "4b pure DIA search (log: $DIANN_DIR/diann_search.log)"
    fi
    diann_build_search_args() {  # (re)build the 4b command from the group lists
        local f
        search_args=()
        for f in ${group1_ms_files//,/ } ${group2_ms_files//,/ }; do
            search_args+=(--f "$f")
        done
        # DDA-aided workflow: DIA acquisitions ride in via --f-dia (quantified
        # against the DDA-aided library; never pre-processed as DDA)
        if [[ "$diann_params" == *"--dda"* ]]; then
            for f in ${group1_dia_ms_files//,/ } ${group2_dia_ms_files//,/ }; do
                search_args+=(--f-dia "$f")
            done
        fi
        search_args+=("--lib" "$SPECLIB" "--fasta" "$COMBINED_FA" \
            --out "$DIANN_OUT" \
            "${DIANN_PARAMS_ARR[@]}")
        case " ${DIANN_PARAMS_ARR[*]} " in
            *" --matrices "*) ;;
            *) search_args+=(--matrices) ;;
        esac
        printf -v search_cmd "%s " "$diann_bin" "${search_args[@]}"; search_cmd="${search_cmd% }"
        note "cmd: $search_cmd"
        N_MS=$(( $(count_list "$group1_ms_files") + $(count_list "$group2_ms_files")
                 + $(count_list "${group1_dia_ms_files:-}") + $(count_list "${group2_dia_ms_files:-}") ))
    }
    diann_build_search_args
    diann_run_search() {  # one streamed 4b attempt (env may change between attempts)
        # progress from DIA-NN's own markers (pp_diann_search): "File #k/N"
        # STARTS file k, the saved .quant line COMPLETES it; one unit per
        # completed file plus the cross-run step, so the bar never sits at
        # 100% while DIA-NN is still normalising and writing the reports
        STREAM_PARSER=pp_diann_search STREAM_PROBE=pp_diann_search_probe \
        P_MS_N0="$N_MS" STREAM_STEP="4b search" \
        STREAM_FILTER="Loading run|File #|Main search|Cross-run analysis|Reading quantification|Saving .*matrix|matrix saved|report saved|Manifest saved|Finished|WARNING|ERROR" \
        STREAM_HEARTBEAT=60 STREAM_WATCH_DIR="$DIANN_DIR" \
        run_streamed "$DIANN_DIR/diann_search.log" "$diann_bin" "${search_args[@]}"
    }
    diann_search_done() { [[ -f "$PR_MATRIX" ]]; }   # stage 5 consumes this
    # DIA-NN 2.6.1 exits 0 (and even prints "Finished") when it could not
    # read the Thermo .raw files through .NET, so the exit code alone does
    # not tell success: the .raw reader's own error line counts as a
    # failure too (server, 2026-12-19)
    diann_dotnet_broken() {
        [[ "${HAS_RAW:-0}" == "1" ]] \
            && grep -qi "cannot read .raw files\|hostfxr" "$DIANN_DIR/diann_search.log" 2>/dev/null
    }
    ms_list_without() {  # ms_list_without <comma-list> <path>: the list without that path
        local f keep=""
        for f in ${1//,/ }; do [[ "$f" == "$2" ]] || keep="${keep:+$keep,}$f"; done
        printf '%s' "$keep"
    }
    diann_culprit_file() {  # the file DIA-NN was loading when it died
        sed -n 's/^.*Loading run //p' "$DIANN_DIR/diann_search.log" 2>/dev/null | tail -n 1
    }
    # 4b with recovery. (a) A broken .NET runtime: install a clean pinned
    # one into ref/dotnet and retry. (b) A raw file that CRASHES DIA-NN
    # mid-run (HMGB1 Free dataset, 2026-12-20: impossible m/z values in
    # corrupt scans, then SIGABRT): exclude that file with a loud warning,
    # remember it in .skipped_ms so later runs skip it too, and retry
    # without it - the remaining files keep the comparison alive.
    diann_search_with_recovery() {
        local rc=0 culprit culprit_ok=0 dotnet_retried=0 guard=0
        while :; do
            guard=$(( guard + 1 ))
            if (( guard > 10 )); then
                die "DIA-NN search kept failing - see $DIANN_DIR/diann_search.log"
            fi
            rc=0; diann_run_search || rc=$?
            if (( rc == 0 )) && diann_search_done; then
                [[ -s "$DIANN_SKIP_FILE" ]] \
                    && note "this search excluded $(wc -l < "$DIANN_SKIP_FILE" | tr -d ' ') file(s) - see $DIANN_SKIP_FILE"
                return 0
            fi
            if diann_dotnet_broken; then
                if (( dotnet_retried )); then break; fi
                dotnet_retried=1
                warn "DIA-NN could not read the Thermo .raw files through .NET - installing a clean pinned .NET runtime into ref/dotnet and retrying once"
                # soft: a runtime is already in use (the 4b-pre gate saw to
                # that), so a failed reinstall (e.g. no network at this
                # moment) must not abort the retry itself and must not mask
                # the DIA-NN error that led here
                provision_dotnet force soft \
                    || note "the clean runtime could not be installed - retrying with the runtime already in use ($DOTNET_ROOT)"
                continue
            fi
            # crashed mid-run: the file being loaded (its completion line
            # never appeared) is the culprit - skip it and retry
            culprit="$(diann_culprit_file)"
            culprit_ok=0
            if (( rc != 0 )) && [[ -n "$culprit" ]] \
               && ! grep -qF "/${culprit##*/}.quant" "$DIANN_DIR/diann_search.log" 2>/dev/null; then
                case ",$group1_ms_files,$group2_ms_files," in
                    *",${culprit},"*) culprit_ok=1 ;;
                esac
            fi
            if (( culprit_ok )); then
                group1_ms_files="$(ms_list_without "$group1_ms_files" "$culprit")"
                group2_ms_files="$(ms_list_without "$group2_ms_files" "$culprit")"
                if [[ -z "$group1_ms_files" || -z "$group2_ms_files" ]]; then
                    die "excluding '$culprit' (the file DIA-NN crashed on) leaves one MS group without any file - repair or remove that .raw and rerun"
                fi
                printf '%s\n' "$culprit" >> "$DIANN_SKIP_FILE"
                search_fp_text="$lib_fp_text | ms1=$group1_ms_files ms2=$group2_ms_files | dia1=${group1_dia_ms_files:-} dia2=${group2_dia_ms_files:-}"
                warn "DIA-NN crashed while loading '$culprit' - this raw file is likely corrupt or incomplete (truncated copy / failed export)"
                warn "excluding it and retrying: $(count_list "$group1_ms_files") x $group1 + $(count_list "$group2_ms_files") x $group2 remain; recorded in $DIANN_SKIP_FILE (delete that file to retry it)"
                diann_build_search_args
                continue
            fi
            break
        done
        if (( rc != 0 )); then
            die "DIA-NN search failed - see $DIANN_DIR/diann_search.log"
        fi
        die "DIA-NN finished but $PR_MATRIX is missing - see the errors in $DIANN_DIR/diann_search.log"
    }
    diann_search_with_recovery
    printf '%s\n' "$search_fp_text" > "$SEARCH_FP"
    ok "DIA-NN done -> $PR_MATRIX"
fi
stage_end

# ============================================================
banner "5/$STAGE_TOTAL" "Splice-peptide summary" \
    "exploratory comparison; protein log2FC = $group2/$group1 (positive = higher in $group2)" "summary"
# ============================================================
stage_begin
MS1_NAMES="$(join_lists "$group1_ms_files" "${group1_dia_ms_files:-}" | tr ',' '\n' | sed 's|.*/||' | paste -sd, -)"
MS2_NAMES="$(join_lists "$group2_ms_files" "${group2_dia_ms_files:-}" | tr ',' '\n' | sed 's|.*/||' | paste -sd, -)"
SUM_FP="$SUM_DIR/.params"
sum_fp_text="p=$p_cutoff | g1=$group1:$MS1_NAMES | g2=$group2:$MS2_NAMES"
if [[ -f "$SUMMARY_XLSX" && -f "$SUM_FP" && "$(cat "$SUM_FP" 2>/dev/null)" == "$sum_fp_text" ]] \
   && ! [[ "$PR_MATRIX" -nt "$SUMMARY_XLSX" ]]; then
    skip "$SUMMARY_XLSX"
else
    [[ -f "$SUMMARY_XLSX" ]] && warn "Summary parameters or upstream outputs changed - regenerating"
    run_ "Mapping splice peptides back to events"
    "$PYTHON_BIN" "$SCRIPT_DIR/scripts/summarize_splice_peptides.py" \
        --pr-matrix "$PR_MATRIX" \
        --annotation "$ANNOT_TSV" \
        --group1-name "$group1" --group1-files "$MS1_NAMES" \
        --group2-name "$group2" --group2-files "$MS2_NAMES" \
        --p-cutoff "$p_cutoff" \
        --out "$SUMMARY_XLSX"
    ok "Summary done -> $SUMMARY_XLSX"
    printf '%s\n' "$sum_fp_text" > "$SUM_FP"
fi
stage_end

# ============================================================
else
    note "PIPELINE_MODE=splicing - proteomics stages (3-5) skipped"
fi
banner "Collect" "Final deliverables" "$FINAL_DIR"
# ============================================================
cp -f "$BSV_XLSX"     "$DB_DIR/${job_id}_BioSpliceView_results.xlsx"
if [[ "$IS_FULL" == "1" ]]; then cp -f "$PR_MATRIX"    "$FINAL_DIR/${job_id}_pr_matrix.tsv"; fi
if [[ "$IS_FULL" == "1" ]]; then cp -f "$SUMMARY_XLSX" "$FINAL_DIR/${job_id}_peptide_summary.xlsx"; fi
rm -rf "$FINAL_DIR/${job_id}_GenBank"
if [[ -d "$BSV_DIR/Job_${job_id}/GB_Files" ]]; then
    cp -r "$BSV_DIR/Job_${job_id}/GB_Files" "$FINAL_DIR/${job_id}_GenBank"
fi

# ============================================================
# Final summary
# ============================================================
echo ""
ui_box "${B}${GREEN}Pipeline complete${R} ${DIM}${UI_SEP}${R} ${DIM}job: $job_id${R}"
echo -e "  ${B}${WHITE}total${R} $(fmt_secs $(( (${SECONDS:-0}) - T0 )))"
echo ""
headline "${B}${WHITE}Final deliverables${R} ${DIM}─${R} ${DIM}$FINAL_DIR${R}"
if [[ "$IS_FULL" == "1" ]]; then echo -e "  ${GREEN}${UI_ARROW}${R} ${job_id}_combined_search_db.fasta      ${DIM}merged search database${R}"; fi
if [[ "$IS_FULL" == "1" ]]; then echo -e "  ${GREEN}${UI_ARROW}${R} ${job_id}_event_annotation.tsv          ${DIM}peptide-to-event traceability${R}"; fi
echo -e "  ${GREEN}${UI_ARROW}${R} ${job_id}_BioSpliceView_results.xlsx    ${DIM}CDS/NMD annotation (all events)${R}"
echo -e "  ${GREEN}${UI_ARROW}${R} ${job_id}_GenBank/                      ${DIM}dual GenBank views per event${R}"
if [[ "$IS_FULL" == "1" ]]; then echo -e "  ${GREEN}${UI_ARROW}${R} ${job_id}_pr_matrix.tsv                 ${DIM}DIA-NN quantities (1% FDR)${R}"; fi
if [[ "$IS_FULL" == "1" ]]; then echo -e "  ${GREEN}${UI_ARROW}${R} ${job_id}_peptide_summary.xlsx          ${DIM}event-mapped splice-peptide evidence${R}"; fi
echo ""
headline "${B}${WHITE}Stage timings${R}"
local_total=$(( (${SECONDS:-0}) - T0 ))
for entry in "${STAGE_TIMELINE[@]}"; do
    lbl="${entry%%|*}"; secs="${entry##*|}"
    echo -e "  $(printf '%-22s %8s' "$lbl" "$(fmt_secs "$secs")")"
done
echo -e "  ${DIM}$(printf -- "${UI_H}%.0s" $(seq 1 32))${R}"
echo -e "  ${B}${WHITE}$(printf '%-22s %8s' "total" "$(fmt_secs "$local_total")")${R}"
echo -e "  ${DIM}Heavy-tool logs: rmats_run.log / bsv_run.log / diann_*.log / star_index_build.log${R}"
echo -e "  ${DIM}Shared cache (ref/, reused by future jobs): $REF_DIR${R}"
echo -e "  ${DIM}Job outputs: $JOB_DIR   Log: $LOG_FILE${R}"
echo ""
echo ""
