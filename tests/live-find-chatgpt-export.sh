#!/usr/bin/env bash
set -euo pipefail

phase=start
trap 'status=$?; printf "FAIL: ChatGPT export discovery phase=%s line=%s status=%s\n" "$phase" "$LINENO" "$status" >&2; exit "$status"' ERR

: "${DRIVE_CURL_CONFIG:?set DRIVE_CURL_CONFIG to a private curl config}"

umask 077
project_root="$(dirname -- "$(dirname -- "$(realpath -- "$0")")")"
temporary_root=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
work="$(mktemp -d "$temporary_root/chatgpt-export-discovery.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT

zip_helper="$work/zip-central-directory"
phase=build-parser
cc -std=c99 -Wall -Wextra -Werror -O2 \
  "$project_root/commands/zip-central-directory.c" \
  -o "$zip_helper"

fetch_range() {
  local file_id=$1
  local file_size=$2
  local start=$3
  local end=$4
  local length=$5
  local output=$6
  local headers="$output.headers"
  local status

  status="$(
    curl \
      --config "$DRIVE_CURL_CONFIG" \
      --silent \
      --show-error \
      --request GET \
      --header "Range: bytes=$start-$end" \
      --dump-header "$headers" \
      --max-filesize "$length" \
      --output "$output" \
      --write-out '%{http_code}' \
      "https://www.googleapis.com/drive/v3/files/$file_id?alt=media&supportsAllDrives=true"
  )" || return 1

  test "$status" = 206 || return 1
  tr -d '\r' < "$headers" |
    grep -Fxi "Content-Range: bytes $start-$end/$file_size" >/dev/null || return 1
  test "$(wc -c < "$output" | tr -d '[:space:]')" = "$length"
}

inventory_zip() {
  local file_id=$1
  local file_size=$2
  local directory=$3
  local tab tail_spec tail_start tail_end tail_length eocd kind a b c d e
  local central_start central_end central_size member_count
  local zip64_start zip64_end zip64_length locator_offset values unused

  mkdir -p "$directory"
  tab="$(printf '\t')"

  tail_spec="$("$zip_helper" tail "$file_size" 2>"$directory/parser.err")" || return 1
  IFS="$tab" read -r tail_start tail_end tail_length <<EOF
$tail_spec
EOF
  fetch_range "$file_id" "$file_size" "$tail_start" "$tail_end" "$tail_length" "$directory/tail.bin" ||
    return 1

  eocd="$("$zip_helper" eocd "$file_size" "$tail_start" "$directory/tail.bin" 2>>"$directory/parser.err")" ||
    return 1
  IFS="$tab" read -r kind a b c d e <<EOF
$eocd
EOF

  case "$kind" in
    classic)
      central_start=$a
      central_end=$b
      central_size=$c
      member_count=$d
      ;;
    zip64)
      zip64_start=$a
      zip64_end=$b
      zip64_length=$c
      locator_offset=$d
      fetch_range "$file_id" "$file_size" "$zip64_start" "$zip64_end" "$zip64_length" "$directory/zip64-eocd.bin" ||
        return 1
      values="$("$zip_helper" zip64-eocd "$file_size" "$zip64_start" "$locator_offset" "$directory/zip64-eocd.bin" 2>>"$directory/parser.err")" ||
        return 1
      IFS="$tab" read -r central_start central_end central_size member_count unused <<EOF
$values
EOF
      ;;
    *)
      return 1
      ;;
  esac

  if test "$central_size" -eq 0; then
    : > "$directory/central.bin"
  else
    fetch_range "$file_id" "$file_size" "$central_start" "$central_end" "$central_size" "$directory/central.bin" ||
      return 1
  fi

  "$zip_helper" list "$central_start" "$central_size" "$member_count" "$directory/central.bin" \
    > "$directory/members.ndjson" 2>>"$directory/parser.err" ||
    return 1

  printf 'kind=%s\nmember_count=%s\ncentral_size=%s\n' \
    "$kind" "$member_count" "$central_size" > "$directory/inventory.meta"
}

phase=list-drive-candidates
stored_file="$work/stored-files.ndjson"
candidate_file="$work/zip-candidates.ndjson"
: > "$stored_file"
: > "$candidate_file"

page_token=
while :; do
  response="$work/list-all-$RANDOM.json"
  set -- \
    --config "$DRIVE_CURL_CONFIG" \
    --silent \
    --show-error \
    --get \
    --data-urlencode 'pageSize=1000' \
    --data-urlencode 'spaces=drive' \
    --data-urlencode 'corpora=user' \
    --data-urlencode 'supportsAllDrives=true' \
    --data-urlencode 'includeItemsFromAllDrives=true' \
    --data-urlencode 'fields=incompleteSearch,nextPageToken,files(id,size,capabilities(canDownload))' \
    --output "$response" \
    --write-out '%{http_code}'
  if test -n "$page_token"; then
    set -- "$@" --data-urlencode "pageToken=$page_token"
  fi

  status="$(curl "$@" 'https://www.googleapis.com/drive/v3/files')"
  test "$status" = 200
  if ! jq -e '.incompleteSearch != true and (.files | type) == "array"' "$response" >/dev/null; then
    printf '%s\n' 'INCOMPLETE: Drive did not return a complete candidate listing.' >&2
    exit 6
  fi

  jq -c '
    .files[]
    | select(.capabilities.canDownload == true)
    | select(.size != null)
    | select((.size | tonumber) >= 4)
    | {id,size}
  ' "$response" >> "$stored_file"

  page_token="$(jq -r '.nextPageToken // ""' "$response")"
  test -n "$page_token" || break
done

stored_count="$(wc -l < "$stored_file" | tr -d '[:space:]')"
printf 'drive_stored_file_count=%s\n' "$stored_count"

phase=probe-zip-magic
probed=0
prefix_unavailable=0
while IFS= read -r candidate; do
  probed=$((probed + 1))
  file_id="$(printf '%s' "$candidate" | jq -r '.id')"
  file_size="$(printf '%s' "$candidate" | jq -r '.size')"
  prefix="$work/prefix-$probed.bin"
  if ! fetch_range "$file_id" "$file_size" 0 3 4 "$prefix"; then
    prefix_unavailable=$((prefix_unavailable + 1))
    continue
  fi

  magic="$(od -An -tx1 -v "$prefix" | tr -d '[:space:]')"
  case "$magic" in
    504b0304|504b0506|504b0708)
      printf '%s\n' "$candidate" >> "$candidate_file"
      ;;
  esac
done < "$stored_file"

candidate_count="$(wc -l < "$candidate_file" | tr -d '[:space:]')"
printf 'drive_files_magic_probed=%s\n' "$probed"
printf 'drive_zip_magic_candidate_count=%s\n' "$candidate_count"
printf 'drive_file_prefix_unavailable=%s\n' "$prefix_unavailable"

phase=scan-zip-central-directories
match_file="$work/matches.ndjson"
: > "$match_file"
scanned=0
valid_zip_count=0
unread_zip_count=0
match_count=0

while IFS= read -r candidate; do
  scanned=$((scanned + 1))
  file_id="$(printf '%s' "$candidate" | jq -r '.id')"
  file_size="$(printf '%s' "$candidate" | jq -r '.size')"
  candidate_dir="$work/candidate-$scanned"

  if ! inventory_zip "$file_id" "$file_size" "$candidate_dir"; then
    unread_zip_count=$((unread_zip_count + 1))
    continue
  fi
  valid_zip_count=$((valid_zip_count + 1))

  jq -c -f "$project_root/commands/chatgpt-conversation-members.jq" \
    "$candidate_dir/members.ndjson" > "$candidate_dir/conversation-members.ndjson"

  if test -s "$candidate_dir/conversation-members.ndjson"; then
    match_count=$((match_count + 1))
    jq -cn \
      --arg id "$file_id" \
      --arg size "$file_size" \
      --arg directory "$candidate_dir" \
      '{id:$id,size:$size,directory:$directory}' \
      >> "$match_file"
  fi
done < "$candidate_file"

printf 'drive_zip_candidates_scanned=%s\n' "$scanned"
printf 'valid_zip_inventories=%s\n' "$valid_zip_count"
printf 'drive_zip_inventory_unavailable=%s\n' "$unread_zip_count"
printf 'drive_chatgpt_candidate_count=%s\n' "$match_count"

if test "$match_count" -eq 0; then
  if test "$prefix_unavailable" -ne 0 || test "$unread_zip_count" -ne 0; then
    printf '%s\n' 'INCOMPLETE: Drive discovery could not read every candidate.' >&2
    exit 6
  fi
  printf '%s\n' 'No conversation-member ZIP candidate in the completed Drive scan.' >&2
  exit 4
fi

if test "$match_count" -ne 1; then
  printf '%s\n' 'AMBIGUOUS: multiple Drive ZIPs contain supported conversation member names.' >&2
  exit 5
fi

match="$(sed -n '1p' "$match_file")"
target_id="$(printf '%s' "$match" | jq -r '.id')"
target_size="$(printf '%s' "$match" | jq -r '.size')"
target_dir="$(printf '%s' "$match" | jq -r '.directory')"
printf 'conversation_member_count=%s\n' "$(wc -l < "$target_dir/conversation-members.ndjson")"

phase=select-conversations
# Demonstrate one bounded-range read. The offline importer verifies every
# supported conversation member when the complete original is restored.
conversations_member="$work/conversations-member.json"
sed -n '1p' "$target_dir/conversation-members.ndjson" > "$conversations_member"

offset="$(jq -r '.local_header_offset' "$conversations_member")"
compressed_size="$(jq -r '.compressed_size' "$conversations_member")"
expected_uncompressed="$(jq -r '.uncompressed_size' "$conversations_member")"
expected_method="$(jq -r '.compression_method' "$conversations_member")"
expected_flags="$(jq -r '.general_purpose_flags' "$conversations_member")"
expected_crc="$(jq -r '.crc32' "$conversations_member")"
expected_path="$(jq -r '.path' "$conversations_member")"

phase=read-local-header
fixed_end=$((offset + 29))
fetch_range "$target_id" "$target_size" "$offset" "$fixed_end" 30 "$work/local-fixed.bin"

header_info="$(
  python3 - "$work/local-fixed.bin" <<'PY'
import struct
import sys

data = open(sys.argv[1], 'rb').read()
if len(data) != 30:
    raise SystemExit('local fixed header must be 30 bytes')
signature, version, flags, method, mtime, mdate, crc, compressed, uncompressed, name_length, extra_length = struct.unpack('<IHHHHHIIIHH', data)
if signature != 0x04034B50:
    raise SystemExit('local file header signature mismatch')
print(flags, method, name_length, extra_length)
PY
)"
read -r local_flags local_method name_length extra_length <<EOF
$header_info
EOF

test "$local_method" = "$expected_method"
test "$local_flags" = "$expected_flags"

header_length=$((30 + name_length + extra_length))
header_end=$((offset + header_length - 1))
fetch_range "$target_id" "$target_size" "$offset" "$header_end" "$header_length" "$work/local-header.bin"

actual_path="$(
  python3 - "$work/local-header.bin" "$name_length" <<'PY'
import sys

data = open(sys.argv[1], 'rb').read()
name_length = int(sys.argv[2])
sys.stdout.write(data[30:30 + name_length].decode('utf-8'))
PY
)"
test "$actual_path" = "$expected_path"

phase=read-conversations-payload
data_start=$((offset + header_length))
data_end=$((data_start + compressed_size - 1))
fetch_range "$target_id" "$target_size" "$data_start" "$data_end" "$compressed_size" "$work/conversations.compressed"

phase=decompress-conversations
python3 - \
  "$work/conversations.compressed" \
  "$work/conversations.json" \
  "$expected_method" \
  "$expected_crc" \
  "$expected_uncompressed" <<'PY'
import binascii
import sys
import zlib

source, destination, method_text, expected_crc, expected_size_text = sys.argv[1:]
method = int(method_text)
expected_size = int(expected_size_text)
crc = 0
written = 0

with open(source, 'rb') as source_file, open(destination, 'wb') as destination_file:
    if method == 0:
        while True:
            chunk = source_file.read(1024 * 1024)
            if not chunk:
                break
            destination_file.write(chunk)
            crc = binascii.crc32(chunk, crc)
            written += len(chunk)
    elif method == 8:
        decompressor = zlib.decompressobj(-zlib.MAX_WBITS)
        while True:
            chunk = source_file.read(1024 * 1024)
            if not chunk:
                break
            plain = decompressor.decompress(chunk)
            if plain:
                destination_file.write(plain)
                crc = binascii.crc32(plain, crc)
                written += len(plain)
        plain = decompressor.flush()
        if plain:
            destination_file.write(plain)
            crc = binascii.crc32(plain, crc)
            written += len(plain)
    else:
        raise SystemExit('unsupported compression method')

actual_crc = f'{crc & 0xffffffff:08x}'
if written != expected_size:
    raise SystemExit(f'uncompressed size mismatch: {written} != {expected_size}')
if actual_crc.lower() != expected_crc.lower():
    raise SystemExit(f'CRC mismatch: {actual_crc} != {expected_crc}')

print(f'verified_member_bytes={written}')
PY

phase=verify-conversations-json
if ! conversation_count="$(jq -er '
  if type == "array" then length
  elif type == "object" and (.conversations | type) == "array" then .conversations | length
  elif type == "object" and (.mapping | type) == "object" then 1
  else error("unsupported conversation member shape")
  end
' "$work/conversations.json" 2>/dev/null)"; then
  printf '%s\n' 'FAIL: selected member does not have a supported conversation JSON shape.' >&2
  exit 1
fi

printf 'sample_member_conversation_count=%s\n' "$conversation_count"
printf '%s\n' 'PASS: one conversation member selectively restored by Drive ranges and checked for size, CRC32, and JSON shape.'
