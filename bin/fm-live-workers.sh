#!/usr/bin/env bash
# fm-live-workers.sh - count this home's live workers per quota provider, so a
# quota-ranked dispatch also weighs the work already running on each provider.
#
# Usage:
#   fm-live-workers.sh
#
# It reads this home's state/*.meta (FM_STATE_OVERRIDE, else $FM_HOME/state)
# and asks the recovery-grade liveness helper (fm_backend_agent_state in
# bin/fm-backend.sh) about each recorded endpoint. It never spawns, locks, or
# changes anything.
#
# A task record counts as one live worker when:
#   - it is not a secondmate, which is a persistent home rather than a task
#     worker (its own home counts its own workers),
#   - it records a launched endpoint (a target in its meta; a teardown removes
#     the record), and
#   - the liveness helper reports that endpoint `alive`.
# A `dead` or `missing` endpoint is a stopped worker and is left out. Any other
# liveness answer besides `alive` is listed as not counted.
# An unreadable task record is also listed as not counted.
#
# Provider attribution, only where the launch proves it:
#   - a single-provider harness maps to its one quota provider through
#     fm_quota_single_provider_for_harness (bin/fm-quota-axi-lib.sh), so every
#     grok worker counts against grok and every claude worker against claude;
#   - any other harness counts only when its launch named a provider, which
#     the task record carries as account_provider= (Pi's --provider), counted
#     under that exact name.
# A live worker with no proven provider is listed as not counted and adds
# nothing. There is no account-level matching: every worker of a provider
# counts against that provider as a whole.
#
# Penalty: PENALTY_PER_WORKER below is the one fixed amount a quota-ranked
# dispatch subtracts from a provider's spendPriority for each live worker
# counted against it. The quota-array-dispatch skill owns how it is applied.
#
# JSON output: {"penalty_per_worker", "counts": {<provider>: N},
#   "not_counted": [{"task", "reason"}]}.
# Exit 0 after printing the aggregate. Usage errors exit 2.
# A JSON generation failure returns jq's status.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

PENALTY_PER_WORKER=0.25

if [ $# -gt 0 ]; then
  case "$1" in
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown argument $1" >&2; exit 2 ;;
  esac
fi

rows=''
add_row() {  # <kind> <task> <value>
  rows="$rows$1"$'\t'"$2"$'\t'"$3"$'\n'
}

for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] && [ ! -L "$meta" ] || continue
  id=$(basename "$meta" .meta)
  if [ ! -r "$meta" ]; then
    add_row skip "$id" 'task record unreadable'
    continue
  fi
  [ "$(fm_meta_get "$meta" kind)" != secondmate ] || continue
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || continue
  state=$(fm_backend_agent_state "$(fm_backend_of_meta "$meta")" "$target" 2>/dev/null) || state=unreadable
  case "$state" in
    alive) ;;
    dead|missing) continue ;;
    *) add_row skip "$id" "liveness ${state:-unreadable}"; continue ;;
  esac
  harness=$(fm_meta_get "$meta" harness)
  provider=$(fm_quota_single_provider_for_harness "$harness" 2>/dev/null) || provider=$(fm_meta_get "$meta" account_provider)
  if [ -n "$provider" ]; then
    add_row count '' "$provider"
  else
    add_row skip "$id" "${harness:-unknown harness} launch names no provider"
  fi
done

printf '%s' "$rows" | jq -cRn --argjson penalty "$PENALTY_PER_WORKER" '
  [inputs | select(length > 0) | split("\t") | {kind: .[0], task: .[1], value: .[2]}] as $rows |
  {
    penalty_per_worker: $penalty,
    counts: ($rows | map(select(.kind == "count") | .value)
      | group_by(.) | map({key: .[0], value: length}) | from_entries),
    not_counted: [$rows[] | select(.kind == "skip") | {task, reason: .value}]
  }'
