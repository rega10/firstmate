#!/usr/bin/env bash
# The approved handoff requires a repository work block without stopping unrelated work.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-project-work-block)
fm_git_identity fmtest fmtest@example.invalid
HOME_DIR="$TMP_ROOT/home"
fm_test_spawn_home "$HOME_DIR" codex
FAKEBIN=$(fm_test_make_spawn_fakebin "$TMP_ROOT" gh gh-axi no-mistakes)
export FM_BACKEND=tmux
fm_git_init_commit "$HOME_DIR/projects/first-project"
fm_git_init_commit "$HOME_DIR/projects/other-project"
fm_git_add_origin "$HOME_DIR/projects/first-project" "$TMP_ROOT/first-project.git"
fm_git_add_origin "$HOME_DIR/projects/other-project" "$TMP_ROOT/other-project.git"
git -C "$HOME_DIR/projects/first-project" remote add upstream git@github.com:example/first-project.git
printf '%s\n' github.com/example/first-project > "$HOME_DIR/config/project-work-block"

brief() {
  fm_test_spawn_brief "$HOME_DIR" "$1" 'Start work on the selected project.'
  printf '\n# Definition of done\nDelivery contract: mode=no-mistakes\n' >> "$HOME_DIR/data/$1/brief.md"
}

spawn() {
  local id=$1 project=$2 pane=$3
  brief "$id"
  fm_test_run_spawn "$HOME_DIR" "$pane" "$FAKEBIN" "$id" "$project" --mode no-mistakes --yolo off
}

test_starts_and_unaffected_project() {
  local out rc=0 wt blocked_wt="$TMP_ROOT/blocked-start-worker"
  git -C "$HOME_DIR/projects/first-project" worktree add -q -b fm/blocked "$blocked_wt"
  out=$(spawn blocked projects/first-project "$blocked_wt") || rc=$?
  [ "$rc" -ne 0 ] || fail 'blocked named project started'
  assert_contains "$out" 'has a project work block' 'named start did not reach the work block'
  [ ! -e "$HOME_DIR/state/blocked.meta" ] || fail 'blocked start created a task'
  rc=0
  out=$(spawn blocked-path "$HOME_DIR/projects/first-project" "$blocked_wt") || rc=$?
  [ "$rc" -ne 0 ] || fail 'blocked explicit project path started'
  assert_contains "$out" 'has a project work block' 'explicit path did not reach the work block'
  wt="$TMP_ROOT/unrelated-worker"
  git -C "$HOME_DIR/projects/other-project" worktree add -q -b fm/allowed "$wt"
  rc=0
  out=$(spawn allowed "$HOME_DIR/projects/other-project" "$wt") || rc=$?
  [ "$rc" -eq 0 ] || fail "unrelated project did not start: $out"
  [ -f "$HOME_DIR/state/allowed.meta" ] || fail 'unrelated start did not create a task'
  pass 'named and explicit blocked starts refuse while another project starts'
}

test_push_destination_alias() {
  local project="$TMP_ROOT/push-alias" wt="$TMP_ROOT/push-alias-worker" out rc=0
  fm_git_init_commit "$project"
  fm_git_add_origin "$project" "$TMP_ROOT/push-alias.git"
  git -C "$project" remote set-url --push origin git@github.com:example/first-project.git
  git -C "$project" worktree add -q -b fm/push-alias "$wt"
  out=$(spawn push-alias "$project" "$wt") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a blocked push destination was accepted'
  assert_contains "$out" 'has a project work block' 'the push destination did not reach the work block'
  [ ! -e "$HOME_DIR/state/push-alias.meta" ] || fail 'the blocked push destination created a task'
  pass 'a blocked push destination is refused even when fetch targets another repository'
}

test_configured_identity_survives_url_rewrite() {
  local project="$TMP_ROOT/rewritten" out rc=0
  local forge_url=https://github.com/example/first-project.git
  local local_url="$TMP_ROOT/other-project.git"
  fm_git_init_commit "$project"
  git -C "$project" remote add origin "$forge_url"
  git -C "$project" config "url.$local_url.insteadOf" "$forge_url"
  [ "$(git -C "$project" remote get-url origin)" = "$local_url" ] || fail 'fixture did not rewrite the URL'
  out=$(spawn rewritten "$project" "$TMP_ROOT/no-pane") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a rewritten blocked URL was accepted'
  assert_contains "$out" 'repository github.com/example/first-project has a project work block' \
    'a rewrite to a local repository hid the configured forge identity'
  [ ! -e "$HOME_DIR/state/rewritten.meta" ] || fail 'a rewritten URL created a task'
  pass 'the block checks the configured forge identity even when Git rewrites the destination'
}

test_selected_checkout_is_checked() {
  local wt="$TMP_ROOT/blocked-worker" head out rc=0
  git -C "$HOME_DIR/projects/first-project" worktree add -q -b fm/wrong-checkout "$wt"
  head=$(git -C "$wt" rev-parse HEAD)
  out=$(spawn wrong-checkout "$HOME_DIR/projects/other-project" "$wt") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a blocked worker checkout was accepted for another project'
  assert_contains "$out" 'has a project work block' 'the selected checkout did not reach the work block'
  [ "$(git -C "$wt" rev-parse HEAD)" = "$head" ] || fail 'the blocked checkout was refreshed'
  [ ! -e "$HOME_DIR/state/wrong-checkout.meta" ] || fail 'a worker with the blocked checkout was recorded'
  pass 'a blocked selected checkout is refused before it is refreshed'
}

test_aliases_and_queued_start() {
  local out rc=0 copy="$TMP_ROOT/renamed-clone" wt="$TMP_ROOT/renamed-worker"
  git clone -q "$TMP_ROOT/first-project.git" "$copy"
  git -C "$copy" remote add upstream https://github.com/example/first-project.git
  git -C "$copy" worktree add -q -b fm/renamed "$wt"
  out=$(spawn renamed "$copy" "$wt") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a renamed clone started'
  assert_contains "$out" 'has a project work block' 'renamed clone did not reach the work block'
  pass 'a renamed clone remains blocked'
  if ! command -v tasks-axi >/dev/null 2>&1; then
    pass 'skipped queued start fixture (tasks-axi unavailable)'
    return 0
  fi
  printf '%s\n' 'backend = "markdown"' > "$HOME_DIR/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" add queued-block 'Run a queued project task' --kind ship >/dev/null \
    || fail 'could not seed the queued task'
  brief queued-block
  rc=0
  out=$(fm_test_run_spawn "$HOME_DIR" "$TMP_ROOT/no-pane" "$FAKEBIN" "queued-block=$HOME_DIR/projects/first-project" --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'queued blocked project started'
  assert_contains "$out" 'has a project work block' 'queued start did not reach the work block'
  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" list --state queued)
  assert_contains "$out" 'queued-block' 'blocked queued task did not remain queued'
  [ ! -e "$HOME_DIR/state/queued-block.meta" ] || fail 'blocked queued start created a task'
  pass 'a blocked queued start leaves the task queued'
}

test_promotion() {
  local out rc=0 meta="$HOME_DIR/state/pending.meta"
  brief pending
  fm_write_meta "$meta" 'kind=scout' "project=$HOME_DIR/projects/first-project" "worktree=$HOME_DIR/projects/first-project"
  out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-promote.sh" pending --mode direct-PR --yolo off 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'blocked scout promotion succeeded'
  assert_contains "$out" 'has a project work block' 'promotion did not reach the work block'
  grep -qx 'kind=scout' "$meta" || fail 'blocked promotion changed the task kind'
  [ ! -e "$HOME_DIR/data/pending/ship-instructions.md" ] || fail 'blocked promotion wrote ship instructions'
  pass 'promotion refuses before changing the scout task'
}

test_pr_merge() {
  local out rc=0 meta="$HOME_DIR/state/pending.meta" file="$HOME_DIR/config/project-work-block"
  fm_write_meta "$meta" 'kind=ship' 'mode=direct-PR' "project=$HOME_DIR/projects/other-project" "worktree=$HOME_DIR/projects/other-project"
  rc=0
  out=$(PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-pr-merge.sh" pending https://github.com/example/first-project/pull/7 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'blocked destination merge succeeded'
  assert_contains "$out" 'has a project work block' 'PR destination did not reach the work block'
  printf '%s\n' 'GITLAB.EXAMPLE/Org/Group/Project' >> "$file"
  rc=0
  out=$(PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-pr-merge.sh" pending https://gitlab.example/org/group/project/-/merge_requests/7 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'blocked GitLab destination merge succeeded'
  assert_contains "$out" 'repository gitlab.example/org/group/project has a project work block' \
    'GitLab merge destination did not reach the work block'
  pass 'GitHub and nested GitLab merge destinations are checked against the block'
}

test_local_merge() {
  local out rc=0 meta="$HOME_DIR/state/pending.meta" head base wt="$TMP_ROOT/local-merge-worker"
  base=$(git -C "$HOME_DIR/projects/first-project" rev-parse HEAD)
  git -C "$HOME_DIR/projects/first-project" worktree add -q -b fm/pending "$wt"
  printf 'approved work\n' > "$wt/approved.txt"
  git -C "$wt" add approved.txt
  git -C "$wt" commit -q -m 'Add approved work'
  head=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$meta" 'kind=ship' 'mode=local-only' 'branch=fm/pending' "local_done_head=$head" "project=$HOME_DIR/projects/first-project" "worktree=$wt"
  rc=0
  out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-merge-local.sh" pending 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'blocked local merge succeeded'
  assert_contains "$out" 'has a project work block' 'local merge did not reach the work block'
  [ "$(git -C "$HOME_DIR/projects/first-project" rev-parse HEAD)" = "$base" ] || fail 'blocked local merge changed the branch'
  [ ! -e "$HOME_DIR/projects/first-project/approved.txt" ] || fail 'blocked local merge changed the checkout'
  pass 'local merge refuses without moving the branch'
}

test_routed_homes_and_persistence() {
  local mate="$TMP_ROOT/mate" remote="$TMP_ROOT/remote" out rc=0 bytes hash wt="$TMP_ROOT/routed-worker"
  git -C "$HOME_DIR/projects/first-project" worktree add -q -b fm/routed "$wt"
  fm_test_spawn_home "$mate" codex
  fm_test_spawn_home "$remote" codex
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$HOME_DIR" > "$mate/.fm-secondmate-parent"
  fm_test_spawn_brief "$mate" local-route 'Start a task in the routed home.'
  out=$(fm_test_run_spawn "$mate" "$wt" "$FAKEBIN" local-route "$HOME_DIR/projects/first-project" --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'local routed home started the blocked project'
  assert_contains "$out" 'has a project work block' 'local routed home did not read the root work block'
  bytes=$(wc -c < "$HOME_DIR/config/project-work-block" | tr -d ' ')
  if command -v shasum >/dev/null 2>&1; then
    hash=$(shasum -a 256 "$HOME_DIR/config/project-work-block" | awk '{print $1}')
  else
    hash=$(sha256sum "$HOME_DIR/config/project-work-block" | awk '{print $1}')
  fi
  FM_HOME="$remote" bash "$ROOT/bin/fm-remote-inherit.sh" put config/project-work-block "$bytes" "$hash" 1 < "$HOME_DIR/config/project-work-block" >/dev/null || fail 'remote inheritance refused the block'
  printf '%s\n' schema=fm-secondmate-parent.v1 route=remote parent_host=fixture > "$remote/.fm-secondmate-parent"
  fm_test_spawn_brief "$remote" remote-route 'Start a task in the remote home.'
  rc=0
  out=$(fm_test_run_spawn "$remote" "$wt" "$FAKEBIN" remote-route "$HOME_DIR/projects/first-project" --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'remote routed home started the blocked project'
  assert_contains "$out" 'has a project work block' 'remote routed home did not use its inherited work block'
  rc=0
  out=$(fm_test_run_spawn "$remote" "$wt" "$FAKEBIN" remote-route "$HOME_DIR/projects/first-project" --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'a later process started the blocked project'
  assert_contains "$out" 'has a project work block' 'the persisted remote work block was not read by the later process'
  git -C "$HOME_DIR/projects/first-project" log -1 --format=%s | grep -q . || fail 'the blocked project could not be read'
  pass 'local and remote routed homes retain the block across independent processes and allow reads'
}

test_invalid_block_refuses_work() {
  local file="$HOME_DIR/config/project-work-block" out rc=0 wt="$TMP_ROOT/malformed-worker"
  git -C "$HOME_DIR/projects/other-project" worktree add -q -b fm/malformed "$wt"
  printf '%s\n' github.com/example/first-project.git > "$file"
  out=$(spawn malformed "$HOME_DIR/projects/other-project" "$wt") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a noncanonical declaration allowed a start'
  assert_contains "$out" 'invalid project work block identity' 'noncanonical declaration was not diagnosed'
  printf 'github.com/example/first-\000project\n' > "$file"
  rc=0
  out=$(spawn nul "$HOME_DIR/projects/other-project" "$TMP_ROOT/no-pane") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a NUL-bearing declaration allowed a start'
  assert_contains "$out" 'contains a NUL byte' 'NUL-bearing declaration was not diagnosed'
  rm "$file"
  ln -s "$TMP_ROOT/first-project.git/config" "$file"
  rc=0
  out=$(spawn symlink "$HOME_DIR/projects/other-project" "$TMP_ROOT/no-pane") || rc=$?
  [ "$rc" -ne 0 ] || fail 'a symlink declaration allowed a start'
  assert_contains "$out" 'not a readable file' 'symlink declaration was not diagnosed'
  rm "$file"
  printf '%s\n' github.com/example/first-project > "$file"
  pass 'malformed and unsafe declarations refuse instead of allowing work'
}

test_relaunch_refuses_before_stopping() {
  local meta="$HOME_DIR/state/allowed.meta" out rc=0 before wt
  if [ ! -f "$meta" ]; then
    wt="$TMP_ROOT/unrelated-worker"
    git -C "$HOME_DIR/projects/other-project" worktree add -q -b fm/allowed "$wt"
    out=$(spawn allowed "$HOME_DIR/projects/other-project" "$wt") || fail "could not prepare a running task: $out"
  fi
  before=$(cat "$meta")
  printf '%s\n' "$before" | sed "s|^project=.*|project=$HOME_DIR/projects/first-project|" > "$meta"
  before=$(cat "$meta")
  out=$(PATH="$FAKEBIN:$PATH" HOME="$HOME_DIR/user-home" FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-control.sh" allowed relaunch --note 'Continue the existing task.' 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'a blocked relaunch succeeded'
  assert_contains "$out" 'has a project work block' 'relaunch did not reach the work block'
  [ "$(cat "$meta")" = "$before" ] || fail 'blocked relaunch changed the task record'
  [ ! -e "$HOME_DIR/state/allowed.control-relaunch" ] || fail 'blocked relaunch began its transaction'
  rm -f "$FAKEBIN/.spawn-window"
  rc=0
  out=$(fm_test_run_spawn "$HOME_DIR" "$TMP_ROOT/unrelated-worker" "$FAKEBIN" allowed --relaunch) || rc=$?
  [ "$rc" -ne 0 ] || fail 'a direct blocked relaunch succeeded'
  assert_contains "$out" 'has a project work block' 'direct relaunch did not reach the work block'
  [ "$(cat "$meta")" = "$before" ] || fail 'direct blocked relaunch changed the task record'
  pass 'control-plane and direct relaunch refuse before replacing the worker'
}

test_starts_and_unaffected_project
test_push_destination_alias
test_configured_identity_survives_url_rewrite
test_selected_checkout_is_checked
test_aliases_and_queued_start
test_promotion
test_pr_merge
test_local_merge
test_routed_homes_and_persistence
test_invalid_block_refuses_work
test_relaunch_refuses_before_stopping
