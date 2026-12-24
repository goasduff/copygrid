#!/bin/bash
# Copy the files of a list between two grid storages, by third-party copy only:
# the data goes from storage to storage and never through this machine.
#
#   ./copyMan.sh [options] files.txt          (list made by list_files.sh)
#
#   -s URL  source base       (default: $SRC_BASE)
#   -d URL  destination base  (default: $DST_BASE)
#   -j N    parallel copies   (default: 4)
#   -r N    attempts per file (default: 3)
#   -t SEC  timeout per copy  (default: 7200)
#   -S      compare sizes, not ADLER32 (for storages without checksums)
#   -a      check all files again, even those recorded in files.txt.done
#   -n      dry run: print source and destination only
#   -c      only check which files are on tape, then stop (nothing is recalled)
#   -w H    give up when no file has come back from tape for H hours (default: 48)
#   -N      skip the tape step
#
# Files that are only on tape are all requested at the start (gfal-bringonline).
# Files on disk are copied meanwhile, the others as soon as they are on disk.
#
# The source is accessed with your VOMS proxy, the destination with the token of
# the oidc-agent account. Set SRC_AUTH=token to use the token for both.
#
# To resume or retry, run the same command again: files in files.txt.done are
# skipped. Files still to copy are written to files.txt.remaining.

SRC_BASE="${SRC_BASE:-davs://xfer-archive.cr.cnaf.infn.it:8443/agata}"
DST_BASE="${DST_BASE:-davs://xfer-archive.cr.cnaf.infn.it:8443/gamma}"
OIDC_ACCOUNT="${OIDC_ACCOUNT-alain}"   # set to "" to use your own token/proxy
RETRY_SLEEP="${RETRY_SLEEP:-10}"       # doubled after each failed attempt
SRC_AUTH="${SRC_AUTH:-proxy}"          # proxy or token
POLL="${POLL:-300}"                    # seconds between two tape checks
PIN="${PIN:-172800}"                   # seconds to keep recalled files on disk
JOBS=4 TRIES=3 TIMEOUT=7200 CHECK=adler32 RECHECK=0 DRYRUN=0
TAPE=1 TAPE_ONLY=0 TAPE_WAIT=48

if [[ -t 1 ]]; then
    GREEN=$'\033[0;32m' YELLOW=$'\033[0;33m' RED=$'\033[0;31m' NC=$'\033[0m'
else
    GREEN="" YELLOW="" RED="" NC=""
fi

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; }
die()   { echo "${RED}ERROR: $*${NC}" >&2; exit 2; }
say()   { printf '%s %s%s%s\n' "$(date +%H:%M:%S)" "$1" "$2" "$NC"; }

# Get a token that is valid for at least 10 minutes. If that fails, load the
# account in oidc-agent, starting the agent if needed, and try once more.
refresh_token() {
    [[ -n "$OIDC_ACCOUNT" ]] || return 0
    local token
    if ! token=$(oidc-token --time=600 "$OIDC_ACCOUNT" 2>/dev/null) || [[ -z "$token" ]]; then
        load_account
        token=$(oidc-token --time=600 "$OIDC_ACCOUNT") && [[ -n "$token" ]] || return 1
    fi
    TOKEN="$token"
}

# Works without a prompt only if the account has no encryption password
load_account() {
    oidc-add "$OIDC_ACCOUNT" </dev/null >/dev/null 2>&1 && return
    command -v oidc-agent-service >/dev/null || return
    eval "$(oidc-agent-service use 2>/dev/null)" >/dev/null
    oidc-add "$OIDC_ACCOUNT" </dev/null >/dev/null 2>&1
}

# Run a gfal command with the credentials of the source or of the destination
on_src() {
    if [[ "$SRC_AUTH" == token ]]; then BEARER_TOKEN="$TOKEN" "$@"; else "$@"; fi
}
on_dst() {
    if [[ -n "$TOKEN" ]]; then BEARER_TOKEN="$TOKEN" "$@"; else "$@"; fi
}

# Is the VOMS proxy still valid? voms-proxy-info gives the seconds left for the
# proxy and for its VO attributes, which often expire first.
proxy_ok() {
    [[ "$SRC_AUTH" == proxy ]] && command -v voms-proxy-info >/dev/null || return 0
    local left ac
    left=$(voms-proxy-info -timeleft 2>/dev/null | tail -n 1)
    ac=$(voms-proxy-info -actimeleft 2>/dev/null | tail -n 1)
    [[ "$left" =~ ^[0-9]+$ ]] || left=0
    [[ "$ac" =~ ^[0-9]+$ ]] && (( ac < left )) && left=$ac
    PROXY_LEFT=$left
    (( left > 60 ))
}

# Checksum, or size with -S. $1 is on_src or on_dst. Prints nothing on failure.
fingerprint() {
    if [[ "$CHECK" == size ]]; then
        "$1" gfal-ls -l "$2" 2>/dev/null | awk 'NR == 1 { print $5 }'
    else
        "$1" gfal-sum -t "${SUM_TIMEOUT:-1800}" "$2" ADLER32 2>/dev/null |
            awk 'NF > 1 { s = tolower($NF); sub(/^0+/, "", s); print s "." }'
    fi
}

# One file. $1 is "source<TAB>destination".
copy_one() {
    local src="${1%%$'\t'*}" dst="${1#*$'\t'}"
    local rel="${dst#"$DST_BASE"/}" pause=$RETRY_SLEEP
    local try mode force src_id dst_id out src_token
    trap 'exit 130' INT TERM

    for (( try = 1; try <= TRIES; try++ )); do
        if (( try > 1 )); then
            sleep "$pause"
            pause=$((pause * 2))
        fi
        if ! proxy_ok; then
            say "$RED" "VOMS proxy expired: $rel"
            return 1
        fi
        if ! refresh_token; then
            say "$YELLOW" "no token from oidc-agent ($try/$TRIES): $rel"
            continue
        fi

        # Overwrite only a destination that was seen to differ from the source.
        # Checked at each attempt: a copy can finish although gfal reported an
        # error (timeout, token expired before the final check).
        force=""
        if on_dst gfal-ls "$dst" >/dev/null 2>&1; then
            src_id=$(fingerprint on_src "$src")
            if [[ -z "$src_id" ]]; then
                say "$YELLOW" "cannot check the source, destination left as is ($try/$TRIES): $rel"
                continue
            fi
            dst_id=$(fingerprint on_dst "$dst")
            if [[ "$src_id" == "$dst_id" ]]; then
                printf '%s\n' "$1" >> "$DONE"
                say "$GREEN" "already there: $rel"
                return 0
            fi
            force=1
        fi

        # Push first: the source is then contacted with the proxy, and gets the
        # token to write to the destination. Pull at every second attempt.
        if (( try % 2 )); then mode=push; else mode=pull; fi
        src_token=""
        [[ "$SRC_AUTH" == token ]] && src_token="$TOKEN"

        say "" "copying (${mode}${force:+, overwrite}, $try/$TRIES): $rel"
        if out=$(SRC_TOKEN="$src_token" DST_TOKEN="$TOKEN" FORCE="$force" \
                "$PYTHON" "$(dirname "$0")/gfal_tpc.py" "$mode" "$src" "$dst" 2>&1 </dev/null); then
            printf '%s\n' "$1" >> "$DONE"
            say "$GREEN" "copied: $rel"
            return 0
        fi
        say "$YELLOW" "failed ($mode, $try/$TRIES): $rel: $(tail -n 1 <<< "$out")"
    done

    say "$RED" "GIVING UP: $rel"
    return 1
}

# Where is one file? $1 is "source<TAB>destination".
# Prints "STATUS<TAB>source<TAB>destination<TAB>error", with STATUS one of
#   DISK     can be copied now
#   TAPE     only on tape
#   DONE     only on tape, but already at the destination: no recall needed
#   UNKNOWN  the storage did not say
tape_status() {
    local src="${1%%$'\t'*}" dst="${1#*$'\t'}" out="no token" status=UNKNOWN try id
    trap 'exit 130' INT TERM
    for (( try = 1; try <= 2; try++ )); do
        refresh_token || continue
        out=$(on_src gfal-xattr "$src" user.status 2>&1) || continue
        case "$out" in
            *ONLINE*)   status=DISK; out="" ;;
            *NEARLINE*) status=TAPE; out="" ;;
        esac
        break
    done
    if [[ $status == TAPE && -n "$SKIP_COPIED" ]] && on_dst gfal-ls "$dst" >/dev/null 2>&1; then
        SUM_TIMEOUT=300
        id=$(fingerprint on_src "$src")
        [[ -n "$id" && "$id" == "$(fingerprint on_dst "$dst")" ]] && status=DONE
    fi
    out=$(tail -n 1 <<< "$out" | tr '\t' ' ')
    printf '%s\t%s\t%s\n' "$status" "$1" "${out:0:300}"
}

# gfal2 would use BEARER_TOKEN for both sides: keep it for the destination only
[[ -z "$BEARER_TOKEN" ]] || TOKEN="$BEARER_TOKEN"
unset BEARER_TOKEN BEARER_TOKEN_FILE

# Internal: called by xargs below
case "$1" in
    --one)    copy_one "$2"; exit ;;
    --status) tape_status "$2"; exit ;;
esac

while getopts "s:d:j:r:t:w:SancNh" opt; do
    case $opt in
        s) SRC_BASE="$OPTARG" ;;
        d) DST_BASE="$OPTARG" ;;
        j) JOBS="$OPTARG" ;;
        r) TRIES="$OPTARG" ;;
        t) TIMEOUT="$OPTARG" ;;
        S) CHECK=size ;;
        a) RECHECK=1 ;;
        n) DRYRUN=1 ;;
        c) TAPE_ONLY=1 ;;
        w) TAPE_WAIT="$OPTARG" ;;
        N) TAPE=0 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
(( $# == 1 )) || { usage >&2; exit 2; }
LIST="$1"
[[ -r "$LIST" ]] || die "cannot read $LIST"
for n in "$JOBS" "$TRIES" "$TIMEOUT" "$TAPE_WAIT"; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || die "-j, -r, -t and -w need a positive number, not '$n'"
done
SRC_BASE="${SRC_BASE%/}" DST_BASE="${DST_BASE%/}"
[[ "$SRC_BASE" != "$DST_BASE" ]] || die "source and destination are the same"

# "source<TAB>destination" for each distinct file of the list
pairs=$(SRC="$SRC_BASE/" DST="$DST_BASE/" awk '
    BEGIN { src = ENVIRON["SRC"]; dst = ENVIRON["DST"] }
    { sub(/\r$/, "") }
    /^$/ || /^#/ { next }
    index($0, src) != 1 { print "not below " src ": " $0 > "/dev/stderr"; bad = 1; next }
    {
        rel = substr($0, length(src) + 1)
        gsub(/\/\/+/, "/", rel); sub(/^\//, "", rel)
        if (!seen[rel]++) print src rel "\t" dst rel
    }
    END { exit bad }' "$LIST") || die "the list does not match the source base (-s)"
[[ -n "$pairs" ]] || die "$LIST is empty"

if (( DRYRUN )); then
    awk -F '\t' '{ print $1 "\n  -> " $2 }' <<< "$pairs"
    exit 0
fi

(( TAPE || TAPE_ONLY )) && tape_cmds="gfal-xattr gfal-bringonline"
for cmd in gfal-ls gfal-sum $tape_cmds ${OIDC_ACCOUNT:+oidc-token}; do
    command -v "$cmd" >/dev/null || die "$cmd not found"
done
[[ "$SRC_AUTH" == proxy || "$SRC_AUTH" == token ]] || die "SRC_AUTH must be proxy or token"

# the Python that gfal-ls uses is the one that has the gfal2 module
for PYTHON in $(head -n 1 "$(command -v gfal-ls)" | sed -n 's/^#!//p') python3 ""; do
    [[ "$PYTHON" == *python* ]] && "$PYTHON" -c 'import gfal2' 2>/dev/null && break
done
[[ -n "$PYTHON" ]] || die "no Python with the gfal2 module (python3-gfal2)"

proxy_ok || die "no valid VOMS proxy: run voms-proxy-init first"
[[ -z "$PROXY_LEFT" ]] || echo "VOMS proxy valid for $((PROXY_LEFT / 3600)) h $((PROXY_LEFT % 3600 / 60)) min"
refresh_token || die "no token from oidc-agent for account '$OIDC_ACCOUNT', try: oidc-add $OIDC_ACCOUNT"

DONE="$LIST.done"
REMAINING="$LIST.remaining"
(( RECHECK )) && : > "$DONE"
touch "$DONE" || die "cannot write $DONE"

todo() { awk 'NR == FNR { ok[$0] = 1; next } !($0 in ok)' <(echo; cat "$DONE") - <<< "$pairs"; }
count() { awk 'NF { n++ } END { print n + 0 }'; }

# Run this script with option $1 on each line of stdin, $JOBS at a time
each() { tr '\n' '\0' | xargs -0 -n 1 -P "$JOBS" "$BASH" "$0" "$1"; }

# Lines of a tape_status output ($2) that have status $1, without status and error
with_status() { awk -F '\t' -v s="$1" '$1 == s { print $2 "\t" $3 }' "$2"; }

# Ask for all files of $1 to be brought back to disk. The files that the
# storage accepted are written to $2.
request_recall() {
    local part out accepted=0 failed
    : > "$2"
    rm -f "$WORK"/part.*
    split -l 500 "$1" "$WORK/part."
    for part in "$WORK"/part.*; do
        cut -f 1 "$part" > "$WORK/surls"
        if ! refresh_token || ! out=$(on_src gfal-bringonline --pin-lifetime "$PIN" \
                --desired-request-time $((TAPE_WAIT * 3600)) --from-file "$WORK/surls" 2>&1); then
            say "$RED" "recall request refused: $(tail -n 1 <<< "$out")"
            continue
        fi
        grep '^Bringonline token' <<< "$out"
        grep ' FAILED: ' <<< "$out" | sed "s/^/${RED}recall refused: /; s/\$/$NC/"
        # keep the files that have no "<url> FAILED: ..." line
        awk 'NR == FNR { if (i = index($0, " FAILED: ")) bad[substr($0, 1, i - 1)] = 1; next }
             { split($0, f, "\t") } !(f[1] in bad)' <(echo; echo "$out") "$part" >> "$2"
    done
    say "" "$(count < "$2") of $(count < "$1") files requested from tape"
}

# Copy the files of $1 as they come back from tape
copy_recalled() {
    local waiting="$1" last=$SECONDS
    while [[ -s "$waiting" ]]; do
        each --status < "$waiting" > "$WORK/poll"
        with_status DISK "$WORK/poll" > "$WORK/online"
        if [[ -s "$WORK/online" ]]; then
            awk 'NR == FNR { on[$0] = 1; next } !($0 in on)' "$WORK/online" "$waiting" > "$WORK/still"
            mv "$WORK/still" "$waiting"
            say "" "$(count < "$WORK/online") files back from tape, $(count < "$waiting") still waiting"
            each --one < "$WORK/online"
            last=$SECONDS
        elif (( SECONDS - last > TAPE_WAIT * 3600 )); then
            say "$RED" "no file back from tape for $TAPE_WAIT h, giving up on $(count < "$waiting") files"
            return
        else
            say "" "waiting for $(count < "$waiting") files from tape, next check in ${POLL}s"
            sleep "$POLL"
        fi
    done
}

finish() {
    trap - EXIT
    trap '' INT TERM
    rm -rf "$WORK"
    todo | cut -f 1 > "$REMAINING"
    local left
    left=$(count < "$REMAINING")
    echo
    if (( left )); then
        echo "${RED}$left of $total files still to copy${NC}, listed in $REMAINING. Run again to retry."
        exit 1
    fi
    echo "${GREEN}All $total files are at the destination.${NC}"
    exit 0
}

total=$(count <<< "$pairs")
echo "$SRC_BASE -> $DST_BASE"
echo "$total files in the list, $(todo | count) to process, $JOBS at a time"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/copyMan.XXXXXX") || die "cannot create a temporary directory"
if (( TAPE_ONLY )); then trap 'rm -rf "$WORK"' EXIT; else trap finish EXIT; fi
trap 'exit 130' INT TERM

export SRC_BASE DST_BASE OIDC_ACCOUNT RETRY_SLEEP TRIES TIMEOUT CHECK DONE \
    SRC_AUTH TOKEN PYTHON

todo > "$WORK/todo"
if (( ! TAPE && ! TAPE_ONLY )); then
    each --one < "$WORK/todo"
    exit
fi
[[ -s "$WORK/todo" ]] || exit

# Try a few files first: without tape API, do not ask for each file of the list
echo "Checking which files are on tape..."
head -n 3 "$WORK/todo" | each --status > "$WORK/status"
if [[ -z "$(awk -F '\t' '$1 != "UNKNOWN"' "$WORK/status")" ]]; then
    echo "${RED}The storage does not tell whether files are on tape:${NC} $(head -n 1 "$WORK/status" | cut -f 4)"
    (( TAPE_ONLY )) && exit 1
    echo "${YELLOW}Copying without recall: copies of files on tape may time out.${NC}"
    each --one < "$WORK/todo"
    exit
fi
SKIP_COPIED=1 each --status < "$WORK/todo" > "$WORK/status"
for s in DISK TAPE DONE UNKNOWN; do with_status $s "$WORK/status" > "$WORK/$s"; done
echo "  on disk:                    $(count < "$WORK/DISK")"
echo "  only on tape:               $(count < "$WORK/TAPE")"
echo "  on tape, already copied:    $(count < "$WORK/DONE")"
echo "  unknown (copied as is):     $(count < "$WORK/UNKNOWN")"

if (( TAPE_ONLY )); then
    cut -f 1 "$WORK/TAPE" > "$LIST.tape"
    echo "Files only on tape are listed in $LIST.tape"
    exit 0
fi

cat "$WORK/DONE" >> "$DONE"
[[ -s "$WORK/TAPE" ]] && request_recall "$WORK/TAPE" "$WORK/waiting"
cat "$WORK/DISK" "$WORK/UNKNOWN" > "$WORK/now"
[[ -s "$WORK/now" ]] && each --one < "$WORK/now"
[[ -s "$WORK/waiting" ]] && copy_recalled "$WORK/waiting"
exit
