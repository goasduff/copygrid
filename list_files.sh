#!/bin/bash
# Recursively list every file below one or more grid directories, at any depth.
#
#   ./list_files.sh [-b BASE_URL] [-x REGEX] PATH... > files.txt
#
# PATH is relative to BASE_URL, or a full URL. Use "." for all of BASE_URL.
#   -b  base URL         (default: $SRC_BASE)
#   -x  skip files and directories whose URL matches this extended regex
#
# URLs go to stdout, messages to stderr. The exit code is 1 if any directory
# could not be read: the list is then incomplete.

SRC_BASE="${SRC_BASE:-davs://xfer-archive.cr.cnaf.infn.it:8443/agata}"
OIDC_ACCOUNT="${OIDC_ACCOUNT-alain}"   # set to "" to use your own token/proxy
TRIES=3
RETRY_SLEEP="${RETRY_SLEEP:-10}"
EXCLUDE=""

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; }

while getopts "b:x:h" opt; do
    case $opt in
        b) SRC_BASE="$OPTARG" ;;
        x) EXCLUDE="$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
(( $# )) || { usage >&2; exit 2; }
SRC_BASE="${SRC_BASE%/}"

nfiles=0 ndirs=0 nerrors=0

# Get a token that is valid for at least 10 minutes. If that fails, load the
# account in oidc-agent, starting the agent if needed, and try once more.
refresh_token() {
    [[ -n "$OIDC_ACCOUNT" ]] || return 0
    local token
    if ! token=$(oidc-token --time=600 "$OIDC_ACCOUNT" 2>/dev/null) || [[ -z "$token" ]]; then
        load_account
        token=$(oidc-token --time=600 "$OIDC_ACCOUNT") && [[ -n "$token" ]] || return 1
    fi
    export BEARER_TOKEN="$token"
}

# Works without a prompt only if the account has no encryption password
load_account() {
    oidc-add "$OIDC_ACCOUNT" </dev/null >/dev/null 2>&1 && return
    command -v oidc-agent-service >/dev/null || return
    eval "$(oidc-agent-service use 2>/dev/null)" >/dev/null
    oidc-add "$OIDC_ACCOUNT" </dev/null >/dev/null 2>&1
}

# Long listing of $1 into $listing, with retries
list_dir() {
    local try
    for (( try = 1; try <= TRIES; try++ )); do
        (( try > 1 )) && sleep "$RETRY_SLEEP"
        refresh_token || continue
        listing=$(gfal-ls -l --time-style long-iso "$1" </dev/null) && return 0
    done
    return 1
}

emit() { printf '%s\n' "$1"; nfiles=$((nfiles + 1)); }

# mode, links, uid, gid, size, date, time, name (gfal-ls may add a trailing tab)
readonly LINE_RE='^([^[:space:]]+)[[:space:]]+[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[0-9]+[[:space:]]+[0-9-]+[[:space:]]+[0-9:]+[[:space:]]+(.*)$'

walk() {
    local dir="$1" listing line mode name url
    if ! list_dir "$dir"; then
        echo "ERROR: cannot list $dir" >&2
        nerrors=$((nerrors + 1))
        return
    fi
    ndirs=$((ndirs + 1))
    echo "[$ndirs dirs, $nfiles files] $dir" >&2

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if ! [[ "$line" =~ $LINE_RE ]]; then
            echo "ERROR: unexpected gfal-ls output in $dir: $line" >&2
            nerrors=$((nerrors + 1))
            continue
        fi
        mode="${BASH_REMATCH[1]}"
        name="${BASH_REMATCH[2]%$'\t'}"
        case "$name" in
            .|..)  continue ;;
            *://*) url="$name" ;;          # PATH was a file, not a directory
            *)     url="$dir/$name" ;;
        esac
        [[ -n "$EXCLUDE" && "$url" =~ $EXCLUDE ]] && continue
        if [[ "$mode" == d* ]]; then walk "$url"; else emit "$url"; fi
    done <<< "$listing"
}

for path in "$@"; do
    while [[ "$path" == */ ]]; do path="${path%/}"; done
    case "$path" in
        *://*) walk "$path" ;;
        .|"")  walk "$SRC_BASE" ;;
        *)     walk "$SRC_BASE/${path#/}" ;;
    esac
done

echo "Found $nfiles files in $ndirs directories, $nerrors errors" >&2
if (( nerrors )); then
    echo "WARNING: the list is INCOMPLETE" >&2
    exit 1
fi
