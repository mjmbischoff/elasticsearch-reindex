#!/usr/bin/env bash

set -euo pipefail

SOURCE_ES="${SOURCE_ES:-http://source-host:9200}"
DEST_ES="${DEST_ES:-http://destination-host:9200}"
PATTERN="${PATTERN:-.ds-logs-*}"
INDEX_FILE="${INDEX_FILE:-indices.txt}"
ERROR_FILE="${ERROR_FILE:-indices.errors.txt}"
SOURCE_API_KEY="${SOURCE_API_KEY:-}"
DEST_API_KEY="${DEST_API_KEY:-}"
SOURCE_AUTH_HEADER="${SOURCE_API_KEY:+Authorization: ApiKey ${SOURCE_API_KEY}}"
DEST_AUTH_HEADER="${DEST_API_KEY:+Authorization: ApiKey ${DEST_API_KEY}}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-10}"
MAX_PARALLEL="${MAX_PARALLEL:-8}"
OUTPUT_ROOT="${OUTPUT_ROOT:-./output}"
DASHBOARD_INTERVAL_SECONDS="${DASHBOARD_INTERVAL_SECONDS:-2}"
AUTO_CONFIRM="${AUTO_CONFIRM:-false}"
REINDEX_ON_COUNT_MISMATCH="${REINDEX_ON_COUNT_MISMATCH:-true}"

curl_source() {
  if [[ -n "$SOURCE_AUTH_HEADER" ]]; then
   curl -k -sS -H "$SOURCE_AUTH_HEADER" "$@"
  else
   curl -k -sS "$@"
  fi
}

curl_dest() {
  if [[ -n "$DEST_AUTH_HEADER" ]]; then
   curl -k -sS -H "$DEST_AUTH_HEADER" "$@"
  else
   curl -k -sS "$@"
  fi
}

escape_index_name() {
  local index="$1"
  jq -nr --arg value "$index" '$value|@uri'
}

get_count() {
  local cluster="$1"
  local index="$2"
  local escaped_index
  local count

  escaped_index=$(escape_index_name "$index")

  if [[ "$cluster" == "source" ]]; then
    count=$(curl_source "${SOURCE_ES}/${escaped_index}/_count" | jq -r '.count')
  else
    count=$(curl_dest "${DEST_ES}/${escaped_index}/_count" | jq -r '.count')
  fi

  if ! [[ "$count" =~ ^[0-9]+$ ]]; then
    echo "ERROR: non-numeric count returned for ${cluster} index ${index}: ${count}" >&2
    return 1
  fi

  printf '%s\n' "$count"
}

get_source_indices() {
  curl_source "${SOURCE_ES}/_cat/indices/${PATTERN}?h=index&expand_wildcards=all&format=json" \
   | jq -r '.[].index' \
   | sort -u
}

get_source_mapping() {
  local index="$1"
  local escaped_index

  escaped_index=$(escape_index_name "$index")
  curl_source "${SOURCE_ES}/${escaped_index}/_mapping"
}

index_exists_on_dest() {
  local index="$1"
  local escaped_index
  local http_code

  escaped_index=$(escape_index_name "$index")

  if [[ -n "$DEST_AUTH_HEADER" ]]; then
   http_code=$(curl -k -sS -o /dev/null -w "%{http_code}" -H "$DEST_AUTH_HEADER" \
     "${DEST_ES}/${escaped_index}")
  else
   http_code=$(curl -k -sS -o /dev/null -w "%{http_code}" \
     "${DEST_ES}/${escaped_index}")
  fi
  [[ "$http_code" == "200" ]]
}

create_dest_index_logsdb() {
  local index="$1"
  local source_mapping="$2"
  local escaped_index
  local payload
  local create_response

  escaped_index=$(escape_index_name "$index")

  # TODO copy a list of whitelisted index settings along? or rely on index template?
  # added tier preference to include warm
  payload=$(echo "$source_mapping" | jq -c --arg index "$index" '
    {
      settings: {
        index: {
          mode: "logsdb",
          refresh_interval: "-1",
          routing: {
            allocation: {
              include: {
                _tier_preference: "data_warm,data_hot"
              }
            }
          }
        }
      },
      mappings: .[$index].mappings
    }')

  #log_message "$payload"

  create_response=$(curl_dest \
    -X PUT "${DEST_ES}/${escaped_index}" \
    -H "Content-Type: application/json" \
    -d "$payload")

  if [[ "$(echo "$create_response" | jq -r '.acknowledged // false')" != "true" ]]; then
    echo "ERROR: failed to create destination index $index"
    echo "$create_response" | jq '.'
    return 1
  fi
}

refresh_dest_index() {
  local index="$1"

  curl_dest \
   -X POST "${DEST_ES}/${index}/_refresh" \
   -H "Content-Type: application/json" >/dev/null
}

log_message() {
  printf '%s\n' "$*" >&3
}

cancel_reindex_task() {
  local task_id="$1"

  [[ -z "$task_id" ]] && return 0

  curl_dest \
   -X POST "${DEST_ES}/_tasks/${task_id}/_cancel" \
   -H "Content-Type: application/json" >/dev/null || true
}

start_remote_reindex() {
  local index="$1"
  local payload

  if [[ -n "$SOURCE_API_KEY" ]]; then
    payload=$(jq -n \
     --arg source_host "$SOURCE_ES" \
     --arg source_api_key "$SOURCE_API_KEY" \
     --arg source_index "$index" \
     --arg dest_index "$index" \
     '{
       conflicts: "proceed",
       source: {
         remote: {
           host: $source_host,
           api_key: $source_api_key
         },
         index: $source_index,
         size: 10000
       },
       dest: {
         index: $dest_index,
         op_type: "create"
       }
     }')
  else
    payload=$(jq -n \
     --arg source_host "$SOURCE_ES" \
     --arg source_index "$index" \
     --arg dest_index "$index" \
     '{
       conflicts: "proceed",
       source: {
         remote: {
           host: $source_host
         },
         index: $source_index,
         size: 10000
       },
       dest: {
         index: $dest_index,
         op_type: "create"
       }
     }')
  fi

  #log_message "$payload"

  curl_dest \
   -X POST "${DEST_ES}/_reindex?wait_for_completion=false&pretty" \
   -H "Content-Type: application/json" \
   -d "$payload"
}

write_progress_file() {
  local index_dir="$1"
  local index="$2"
  local state="$3"
  local percent="$4"
  local completed="$5"
  local total="$6"

  local tmp_file="${index_dir}/progress.json.tmp"
  jq -n \
    --arg index "$index" \
    --arg state "$state" \
    --arg percent "$percent" \
    --arg completed "$completed" \
    --arg total "$total" \
    '{
      index: $index,
      state: $state,
      percent: $percent,
      completed: $completed,
      total: $total
    }' > "$tmp_file"
  mv "$tmp_file" "${index_dir}/progress.json"
}

render_progress_dashboard() {
  local work_dir="$1"
  local total=0
  local queued=0
  local running=0
  local success=0
  local failed=0
  local skipped=0

  local -a rows=()

  while IFS= read -r progress_file; do
    [[ -z "$progress_file" ]] && continue
    total=$((total + 1))

    local row
    row=$(jq -r '
      .state as $state |
      .percent as $percent |
      .completed as $completed |
      .total as $total |
      .index as $index |
      if $state == "running" then
        (if ($percent | tostring) == "" then "--" else $percent end) + "\t" + $index + "\t" + $state + "\t" + $completed + "/" + $total
      elif $state == "queued" or $state == "starting" then
        "--\t" + $index + "\t" + $state + "\t"
      else
        "100\t" + $index + "\t" +
        (if $state == "skipped" then "success" else $state end) + "\t" +
        (if $state == "skipped" then
            "(skipped)"
          elif ($completed | tostring) != "" and ($total | tostring) != "" and $total != "0" then
            $completed + "/" + $total
          else
            ""
        end)
      end
    ' "$progress_file")

    local state
    state=$(jq -r '.state' "$progress_file")

    case "$state" in
      queued|starting) queued=$((queued + 1)) ;;
      running) running=$((running + 1)) ;;
      success) success=$((success + 1)) ;;
      failed) failed=$((failed + 1)) ;;
      skipped)
        skipped=$((skipped + 1))
        success=$((success + 1))
        ;;
    esac

    rows+=("$row")
  done < <(find "$work_dir" -mindepth 2 -maxdepth 2 -type f -name 'progress.json' | sort)

  if [[ -t 1 ]]; then
    printf '\033[H\033[J'
  fi

  echo "Reindex progress | total=$total queued=$queued running=$running success=$success ($skipped skipped) failed=$failed"
  echo

  if [[ "${#rows[@]}" -eq 0 ]]; then
    echo "No worker progress available yet."
    return 0
  fi

  printf '%4s %-50s %-8s %s\n' "%" "index" "state" "docs"
  printf '%4s %-50s %-8s %s\n' "----" "--------------------------------------------------" "-------" "--------------"

  local row
  for row in "${rows[@]}"; do
    local percent index state docs
    IFS=$'\t' read -r percent index state docs <<< "$row"
    printf '%4s %-50s %-8s %s\n' "${percent}%" "$index" "$state" "$docs"
  done
}

has_active_work() {
  local work_dir="$1"

  while IFS= read -r progress_file; do
    [[ -z "$progress_file" ]] && continue

    local state
    state=$(jq -r '.state' "$progress_file")

    case "$state" in
      queued|starting|running)
        return 0
        ;;
    esac
  done < <(find "$work_dir" -mindepth 2 -maxdepth 2 -type f -name 'progress.json' | sort)

  return 1
}

monitor_progress() {
  local work_dir="$1"

  while true; do
    render_progress_dashboard "$work_dir"

    if [[ -f "${work_dir}/queueing.done" ]] && ! has_active_work "$work_dir"; then
      break
    fi

    sleep "$DASHBOARD_INTERVAL_SECONDS"
  done

  render_progress_dashboard "$work_dir"
}

enqueue_indices() {
  local work_dir="$1"
  local running_jobs=0

  cleanup_enqueue_indices() {
    local rc=$?
    if [[ "$rc" -ne 0 ]]; then
      touch "${work_dir}/queueing.failed"
    fi
    touch "${work_dir}/queueing.done"
    exit "$rc"
  }
  trap cleanup_enqueue_indices EXIT

  while IFS= read -r index; do
    [[ -z "$index" ]] && continue

    while (( running_jobs >= MAX_PARALLEL )); do
      wait -n || true
      ((running_jobs--))
    done

    local escaped_index
    escaped_index=$(escape_index_name "$index")

    local index_dir="${work_dir}/${escaped_index}"
    mkdir -p "$index_dir"
    printf '%s\n' "$index" > "${index_dir}/index_name.txt"
    write_progress_file "$index_dir" "$index" "queued" "" "" ""

    (
      trap '
        rc=$?
        if [[ "$rc" -ne 0 && ! -f "'"${index_dir}"'/status" ]]; then
          write_progress_file "'"${index_dir}"'" "'"${index}"'" "failed" "100" "" ""
          printf "%s\n" "failed" > "'"${index_dir}"'/status"
        fi
        exit "$rc"
      ' EXIT

      exec 3>>"${index_dir}/process.log"
      process_index "$index" "$index_dir" >> "${index_dir}/process.log" 2>&1
    ) &

    ((running_jobs++))
    echo "Queued index: $index" >> "${work_dir}/scheduler.log"
  done < "$INDEX_FILE"

  trap - EXIT
  cleanup_enqueue_indices
}

poll_reindex_task() {
  local task_id="$1"
  local index="$2"
  local index_dir="$3"

  while true; do
    local task_response
    task_response=$(curl_dest "${DEST_ES}/_tasks/${task_id}")

    if ! printf '%s\n' "$task_response" | jq '.' > "${index_dir}/task-response.json"; then
      write_progress_file "$index_dir" "$index" "failed" "100" "" ""
      echo "ERROR: invalid task response for $index"
      printf '%s\n' "$task_response"
      return 1
    fi

    local completed
    completed=$(echo "$task_response" | jq -r '.completed // false')

    if [[ "$completed" == "true" ]]; then
      local error_value failures_value
      error_value=$(echo "$task_response" | jq '.error // null')
      failures_value=$(echo "$task_response" | jq '.response.failures // []')

      if [[ "$error_value" != "null" ]]; then
        write_progress_file "$index_dir" "$index" "failed" "100" "" ""
        echo "ERROR: reindex task failed for $index"
        echo "$task_response" | jq '.'
        return 1
      fi

      if [[ "$failures_value" != "[]" ]]; then
        write_progress_file "$index_dir" "$index" "failed" "100" "" ""
        echo "ERROR: reindex completed with failures for $index"
        echo "$task_response" | jq '.'
        return 1
      fi

      local total created updated version_conflicts processed percent
      total=$(echo "$task_response" | jq -r '.response.total // 0')
      created=$(echo "$task_response" | jq -r '.response.created // 0')
      updated=$(echo "$task_response" | jq -r '.response.updated // 0')
      version_conflicts=$(echo "$task_response" | jq -r '.response.version_conflicts // 0')
      processed=$((created + updated + version_conflicts))

      if [[ "$total" -gt 0 ]]; then
        percent=$((processed * 100 / total))
        (( percent > 100 )) && percent=100
      else
        percent=100
      fi

      write_progress_file "$index_dir" "$index" "running" "$percent" "$processed" "$total"
      echo "Reindex complete for $index (total=$total, created=$created, updated=$updated, version_conflicts=$version_conflicts)"
      return 0
    fi

    local status_total status_created status_updated status_version_conflicts processed percent
    status_total=$(echo "$task_response" | jq -r '.task.status.total // 0')
    status_created=$(echo "$task_response" | jq -r '.task.status.created // 0')
    status_updated=$(echo "$task_response" | jq -r '.task.status.updated // 0')
    status_version_conflicts=$(echo "$task_response" | jq -r '.task.status.version_conflicts // 0')
    processed=$((status_created + status_updated + status_version_conflicts))

    if [[ "$status_total" -gt 0 ]]; then
      percent=$((processed * 100 / status_total))
      (( percent > 100 )) && percent=100
    else
      percent=0
    fi

    write_progress_file "$index_dir" "$index" "running" "$percent" "$processed" "$status_total"
    echo "Reindex in progress for $index (created=$status_created, updated=$status_updated, version_conflicts=$status_version_conflicts, total=$status_total, task=$task_id)"
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

write_index_file() {
  if [[ -s "$INDEX_FILE" ]]; then
    echo "Using existing index file: $INDEX_FILE"
    return 0
  fi

  echo "No existing populated index file found. Querying source indices into: $INDEX_FILE"
  get_source_indices > "$INDEX_FILE"
}

confirm_or_exit() {
  echo
  echo "Using index file: $INDEX_FILE"
  echo "----- Begin index list -----"
  cat "$INDEX_FILE"
  echo "----- End index list -----"
  echo

  if [[ "$AUTO_CONFIRM" == "true" ]]; then
    echo "AUTO_CONFIRM=true, proceeding without prompt."
    return 0
  fi

  read -r -p "Proceed with reindex of these indices? Type 'yes' to continue: " answer
  if [[ "$answer" != "yes" ]]; then
    echo "Aborted by user."
    exit 0
  fi
}

process_index() {
  local index="$1"
  local index_dir="$2"
  local task_id=""


  write_progress_file "$index_dir" "$index" "starting" "" "" ""

  echo
  echo "Processing index: $index"

  local source_count
  if ! source_count=$(get_count "source" "$index"); then
    echo "ERROR: failed to get valid source count for $index"
    write_progress_file "$index_dir" "$index" "failed" "100" "" ""
    printf '%s\n' "failed" > "${index_dir}/status"
    return 1
  fi
  write_progress_file "$index_dir" "$index" "starting" "0" "0" "$source_count"
  echo "Source count for $index: $source_count"

  if index_exists_on_dest "$index"; then
    local dest_count
    if ! dest_count=$(get_count "destination" "$index"); then
      echo "ERROR: failed to get valid destination count for $index"
      write_progress_file "$index_dir" "$index" "failed" "100" "" "$source_count"
      printf '%s\n' "failed" > "${index_dir}/status"
      return 1
    fi
    echo "Destination index already exists. Destination count: $dest_count"

    if [[ "$dest_count" == "$source_count" ]]; then
      echo "SKIP: destination index already exists with matching count."
      write_progress_file "$index_dir" "$index" "skipped" "100" "$dest_count" "$source_count"
      printf '%s\n' "skipped" > "${index_dir}/status"
      return 0
    elif [[ "$REINDEX_ON_COUNT_MISMATCH" != "true" ]]; then
      echo "ERROR: destination index exists but count differs for $index (source=$source_count, destination=$dest_count)"
      write_progress_file "$index_dir" "$index" "failed" "100" "$dest_count" "$source_count"
      printf '%s\n' "failed" > "${index_dir}/status"
      return 1
    else
      echo "WARN: destination index exists with different count; proceeding with reindex because REINDEX_ON_COUNT_MISMATCH=true"
    fi
  else
    echo "Fetching source mapping for $index ..."
    local source_mapping
    source_mapping=$(get_source_mapping "$index")

    if [[ "$(echo "$source_mapping" | jq -r --arg index "$index" 'has($index) and .[$index].mappings != null')" != "true" ]]; then
      echo "ERROR: could not fetch mapping for $index"
      echo "$source_mapping" | jq '.'
      write_progress_file "$index_dir" "$index" "failed" "100" "0" "$source_count"
      printf '%s\n' "failed" > "${index_dir}/status"
      return 1
    fi

    echo "Creating destination index $index with index.mode=logsdb and source mapping ..."
    if ! create_dest_index_logsdb "$index" "$source_mapping"; then
      write_progress_file "$index_dir" "$index" "failed" "100" "0" "$source_count"
      printf '%s\n' "failed" > "${index_dir}/status"
      return 1
    fi
  fi

  echo "Starting remote reindex for $index ..."
  local reindex_response
  reindex_response=$(start_remote_reindex "$index")

  local task_id
  task_id=$(echo "$reindex_response" | jq -r '.task // empty')

  if [[ -z "$task_id" ]]; then
    echo "ERROR: no task id returned for $index"
    echo "$reindex_response" | jq '.'
    write_progress_file "$index_dir" "$index" "failed" "100" "0" "$source_count"
    printf '%s\n' "failed" > "${index_dir}/status"
    return 1
  fi

  trap '
    rc=$?
    if [[ "$rc" -ne 0 ]]; then
      echo "Cancelling reindex task for '"$index"': '"$task_id"'"
      cancel_reindex_task "'"$task_id"'"
    fi
    exit "$rc"
  ' EXIT

  echo "Started reindex task for $index: $task_id"

  if ! poll_reindex_task "$task_id" "$index" "$index_dir"; then
    printf '%s\n' "failed" > "${index_dir}/status"
    return 1
  fi

  trap - EXIT

  refresh_dest_index "$index"
  local dest_count_after
  if ! dest_count_after=$(get_count "destination" "$index"); then
    echo "ERROR: failed to get valid destination count after reindex for $index"
    write_progress_file "$index_dir" "$index" "failed" "100" "" "$source_count"
    printf '%s\n' "failed" > "${index_dir}/status"
    return 1
  fi
  echo "Destination count after reindex for $index: $dest_count_after"

  if [[ "$dest_count_after" != "$source_count" ]]; then
    echo "ERROR: count mismatch after reindex for $index (source=$source_count, destination=$dest_count_after)"
    write_progress_file "$index_dir" "$index" "failed" "100" "$dest_count_after" "$source_count"
    printf '%s\n' "failed" > "${index_dir}/status"
    return 1
  fi

  echo "SUCCESS: $index reindexed with matching counts."
  write_progress_file "$index_dir" "$index" "success" "100" "$dest_count_after" "$source_count"
  printf '%s\n' "success" > "${index_dir}/status"
}

run_indices_in_parallel() {
  local work_dir
  mkdir -p "$OUTPUT_ROOT"
  work_dir=$(mktemp -d "${OUTPUT_ROOT}/reindex.XXX")

  echo "Run output directory: $work_dir"

  enqueue_indices "$work_dir" &
  local scheduler_pid=$!

  monitor_progress "$work_dir"

  local scheduler_result_code=0
  wait "$scheduler_pid" || scheduler_result_code=$?

  local failed=0
  if [[ "$scheduler_result_code" -ne 0 ]] || [[ -f "${work_dir}/queueing.failed" ]]; then
    echo "ERROR: scheduler failed before finishing queue submission."
    failed=1
  fi

  : > "$ERROR_FILE"
  while IFS= read -r status_file; do
    local index_dir
    local status
    index_dir=$(dirname "$status_file")
    status=$(<"$status_file")

    if [[ "$status" == "failed" ]]; then
      cat "${index_dir}/index_name.txt" >> "$ERROR_FILE"
      failed=1
    fi
  done < <(find "$work_dir" -type f -name 'status' | sort)

  if [[ -f "${work_dir}/queueing.failed" ]]; then
    echo "ERROR: scheduler failed before finishing queue submission."
    failed=1
  fi

  if [[ -s "$ERROR_FILE" ]]; then
    sort -u -o "$ERROR_FILE" "$ERROR_FILE"
  fi

  echo
  echo "Per-index logs written under: $work_dir"

  return "$failed"
}

main() {
  command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is required"; exit 1; }
  command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required"; exit 1; }

  trap '
    echo
    echo "Interrupted."
    trap - INT TERM
    kill 0 2>/dev/null || true
    wait
    exit 130
  ' INT TERM

  if [[ "$ERROR_FILE" == "$INDEX_FILE" ]]; then
    echo "ERROR: ERROR_FILE must be different from INDEX_FILE"
    exit 1
  fi

  if ! [[ "$MAX_PARALLEL" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: MAX_PARALLEL must be a positive integer"
    exit 1
  fi

  if ! [[ "$POLL_INTERVAL_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: POLL_INTERVAL_SECONDS must be a positive integer"
    exit 1
  fi

  if ! [[ "$DASHBOARD_INTERVAL_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: DASHBOARD_INTERVAL_SECONDS must be a positive integer"
    exit 1
  fi

  : > "$ERROR_FILE"

  write_index_file

  if [[ ! -s "$INDEX_FILE" ]]; then
    echo "No indices matched pattern: $PATTERN"
    exit 0
  fi

  confirm_or_exit

  local failed=0

  if ! run_indices_in_parallel; then
    failed=1
  fi

  echo
  echo "Done."

  if [[ -s "$ERROR_FILE" ]]; then
    echo "There were errors; Failed indices written to: $ERROR_FILE"
    echo "To retry only failures, replace $INDEX_FILE with $ERROR_FILE and rerun."
    echo "Retry command: cp \"$ERROR_FILE\" \"$INDEX_FILE\" && ./reindex-parallel.sh"
  else
    echo "No failed indices."
  fi

  if [[ "$failed" -ne 0 ]]; then
    exit 1
  fi
}

main "$@"