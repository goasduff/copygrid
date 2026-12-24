#!/bin/bash

max_retries=3
sleep_time=10

# Colors
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
RED="\033[0;31m"
NC="\033[0m"

INPUT_LIST="$1"
TMP_LIST="${INPUT_LIST}.tmp"

cp "$INPUT_LIST" "$TMP_LIST"

copy_with_retry() {
    local src="$1"
    local dst="$2"

    local attempt=1
    local local_sleep=$sleep_time

    while (( attempt <= max_retries )); do
	export BEARER_TOKEN=$(oidc-token alain)
	echo -e "${YELLOW}Attempt $attempt: copying $src${NC}"

	if gfal-copy -f -t 7200 "$src" "$dst"; then
	    echo -e "${GREEN}✔ Copy succeeded: $src${NC}"
	    return 0
	else
	    echo -e "${YELLOW}Copy failed (attempt $attempt)${NC}"
	fi

	((attempt++))
	if (( attempt <= max_retries )); then
	    echo -e "${YELLOW}Retrying in ${local_sleep}s...${NC}"
	    sleep $local_sleep
	    local_sleep=$((local_sleep * 2))   # exponential backoff
	fi
    done

    echo -e "${RED}✘ ERROR: copy failed after $max_retries attempts: $src${NC}"
    return 1
}

while read -r run; do
    export BEARER_TOKEN=$(oidc-token alain)

    result="${run#*/agata/}"
    dest="davs://xfer-archive.cr.cnaf.infn.it:8443/gamma/$result"

    echo "----------------------------------------"
    echo "Processing: $result"

    success=0

    if gfal-ls "$dest" >/dev/null 2>&1; then
	echo "Destination exists: $dest"

	src_sum=$(gfal-sum "$run" ADLER32 2>/dev/null | awk '{print $2}')
	dst_sum=$(gfal-sum "$dest" ADLER32 2>/dev/null | awk '{print $2}')

	if [[ -z "$src_sum" || -z "$dst_sum" ]]; then
	    echo "Checksum not available → forcing copy"
	    copy_with_retry "$run" "$dest" && success=1
	elif [[ "$src_sum" == "$dst_sum" ]]; then
	    echo -e "${GREEN}✔ Checksums match → skipping${NC}"
	    success=1
	else
	    echo "Checksums differ → overwriting"
	    copy_with_retry "$run" "$dest" && success=1
	fi
    else
	echo "Destination missing → copying"
	copy_with_retry "$run" "$dest" && success=1
    fi

    # Remove successfully processed files from list
    if (( success == 1 )); then
	grep -Fxv "$run" "$TMP_LIST" > "${TMP_LIST}.new" && mv "${TMP_LIST}.new" "$TMP_LIST"
    else
	echo -e "${RED}File kept in list (failed): $run${NC}"
    fi

done < "$INPUT_LIST"

echo
echo "Remaining files (failed ones): $TMP_LIST"
