#!/usr/bin/env bash
# KickArr v1 — upload_one.sh
# Picks a downloaded/uploading VOD, chunks it (1900 MiB slices via dd),
# uploads each chunk via the C MTProto binary (streams the chunk from stdin),
# records message_id in manifest.
# States: downloading -> uploading -> uploaded (then done.log + rm raw).
set -euo pipefail

source "$(dirname "$0")/../config.sh"

LOCK="$LOCKS_DIR/upload.lock"
exec 7>"$LOCK"
flock 7

now_ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# --- helper: rewrite manifest url entry to a new state (atomic temp+mv) -----
set_manifest_state() {
  local m_url="$1" new_state="$2" ts="$3"
  local tmp_manifest found=0
  tmp_manifest="$(mktemp "${MANIFEST}.XXXXXX")"
  if [[ -s "$MANIFEST" ]]; then
    while IFS= read -r line; do
      if printf '%s' "$line" | grep -qF "\"url\":\"$m_url\""; then
        printf '%s' "$line" | \
          sed "s/\"state\":\"[^\"]*\"/\"state\":\"$new_state\"/; s/\"updated_at\":\"[^\"]*\"/\"updated_at\":\"$ts\"/" \
          >> "$tmp_manifest"
        found=1
      else
        printf '%s\n' "$line" >> "$tmp_manifest"
      fi
    done < "$MANIFEST"
  fi
  if [[ $found -eq 0 ]]; then
    printf '{"id":"%s","url":"%s","state":"%s","created_at":"%s","updated_at":"%s"}\n' \
      "$vod_id" "$m_url" "$new_state" "$ts" "$ts" >> "$tmp_manifest"
  fi
  mv "$tmp_manifest" "$MANIFEST"
}

# Find first VOD in state downloaded or uploading (skip downloading).
target_line=""
target_url=""
target_id=""
vod_id=""
while IFS= read -r line; do
  state="$(printf '%s' "$line" | sed -n 's/.*"state":"\([^"]*\)".*/\1/p')"
  [[ "$state" == "downloading" ]] && continue
  if [[ "$state" == "downloaded" || "$state" == "uploading" ]]; then
    target_line="$line"
    target_url="$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')"
    target_id="$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')"
    vod_id="$target_id"
    break
  fi
done < <(grep -h '"url"' "$MANIFEST" 2>/dev/null || true)

if [[ -z "$target_line" ]]; then
  echo "[$(now_ts)] nothing to upload"
  exit 0
fi

# Locate the staged raw file (yt-dlp appends extension).
shopt -s nullglob
candidates=("$STORAGE_DIR"/vod_"$target_id".*)
raw_file="${candidates[0]:-}"
if [[ -z "$raw_file" || ! -f "$raw_file" ]]; then
  echo "[$(now_ts)] missing raw file for vod=$target_id, marking failed" >> "$FAIL_LOG"
  set_manifest_state "$target_url" "failed" "$(now_ts)"
  exit 1
fi

file_size=$(stat -c%s "$raw_file")
chunk_size=$(( CHUNK_SIZE_MIB * 1024 * 1024 ))
total_chunks=$(( (file_size + chunk_size - 1) / chunk_size ))

set_manifest_state "$target_url" "uploading" "$(now_ts)"

uploaded_all=1
for (( n=0; n<total_chunks; n++ )); do
  part_num=$(( n + 1 ))
  part_file="$CHUNKS_DIR/vod_${target_id}.part_$(printf '%03d' "$part_num")"

  # Skip chunks already confirmed uploaded (resume after interruption).
  if grep -q "\"vod_id\":\"$target_id\".*\"part\":$part_num.*\"message_id\":" "$MANIFEST" 2>/dev/null; then
    echo "[$(now_ts)] chunk $part_num already uploaded, skipping"
    continue
  fi

  # Extract one 1900 MiB slice (bs=1M skip/count) — no disk doubling.
  skip_mib=$(( n * CHUNK_SIZE_MIB ))
  if ! dd if="$raw_file" of="$part_file" bs=1M skip="$skip_mib" count="$CHUNK_SIZE_MIB" status=none; then
    echo "[$(now_ts)] dd failed chunk $part_num vod=$target_id" >> "$FAIL_LOG"
    uploaded_all=0
    break
  fi

  chunk_size_bytes=$(stat -c%s "$part_file")
  chunk_sha=$(sha256sum "$part_file" | awk '{print $1}')

  # Upload via C MTProto binary, streaming the chunk from stdin.
  if ! msg_id="$(cat "$part_file" | "$TG_UPLOAD" -c "$TG_CHAT_ID" \
        --caption "KickArr vod=$target_id part $part_num/$total_chunks")"; then
    echo "[$(now_ts)] upload failed chunk $part_num vod=$target_id (check FLOOD_WAIT)" >> "$FAIL_LOG"
    uploaded_all=0
    break
  fi

  # Record chunk in manifest (append new JSONL line, atomic).
  chunk_record=$(printf '{"vod_id":"%s","url":"%s","part":%d,"chunk_file":"%s","byte_size":%d,"sha256":"%s","message_id":%s,"uploaded_at":"%s"}\n' \
    "$target_id" "$target_url" "$part_num" "$part_file" "$chunk_size_bytes" "$chunk_sha" "$msg_id" "$(now_ts)")
  tmp_manifest="$(mktemp "${MANIFEST}.XXXXXX")"
  [[ -s "$MANIFEST" ]] && cat "$MANIFEST" > "$tmp_manifest"
  printf '%s' "$chunk_record" >> "$tmp_manifest"
  mv "$tmp_manifest" "$MANIFEST"

  # Delete chunk immediately to save space.
  rm -f "$part_file"

  echo "[$(now_ts)] uploaded chunk $part_num/$total_chunks vod=$target_id msg_id=$msg_id"
done

if [[ $uploaded_all -eq 1 ]]; then
  # All chunks confirmed: mark uploaded, append to done.log, delete raw file.
  set_manifest_state "$target_url" "uploaded" "$(now_ts)"
  printf '%s\n' "$target_url" >> "$DONE_LOG"
  rm -f "$raw_file"
  echo "[$(now_ts)] uploaded vod=$target_id done"
else
  echo "[$(now_ts)] upload incomplete vod=$target_id (chunks left for retry)"
fi
