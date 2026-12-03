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

test_transport_aliases_and_config_authority() {
  local project="$HOME_DIR/projects/first-project" override="$TMP_ROOT/alternate-config" out url
  mkdir -p "$override"
  printf '%s\n' github.com/example/other-project > "$override/project-work-block"
  for url in 'ssh://git@ssh.github.com:443/example/first-project.git' \
             'git+ssh://git@ssh.github.com:443/example/first-project.git' \
             'ssh+git://git@ssh.github.com:443/example/first-project.git' \
             'ssh://git@github.com/ex%61mple/first%2Dproject.git'; do
    git -C "$project" remote set-url upstream "$url"
    out=$(FM_HOME="$HOME_DIR" FM_CONFIG_OVERRIDE="$override" "$ROOT/bin/fm-fleet-sync.sh" "$project" 2>&1)
    assert_contains "$out" 'skipped: repository github.com/example/first-project has a project work block' \
      "fleet sync missed the canonical block for $url"
  done
  git -C "$project" remote set-url upstream git@github.com:example/first-project.git
  if [ "$(id -u)" -ne 0 ]; then
    chmod u-x "$HOME_DIR/config" || fail 'could not remove search permission from the canonical config directory'
    out=$(FM_HOME="$HOME_DIR" FM_CONFIG_OVERRIDE="$override" "$ROOT/bin/fm-fleet-sync.sh" "$project" 2>&1)
    chmod u+x "$HOME_DIR/config" || fail 'could not restore search permission'
    assert_contains "$out" 'skipped: cannot inspect project work block' 'fleet sync treated inaccessible config as absent'
  fi
  pass 'fleet sync honors GitHub SSH names and requires access to the canonical block'
}

test_new_block_during_spawn_admission() {
  local project="$TMP_ROOT/admission-project" remote="$TMP_ROOT/admission-remote.git"
  local wt="$TMP_ROOT/admission-worker" lock hash base out rc=0
  local fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$TMP_ROOT/admission-tools" gh gh-axi no-mistakes)
  fm_git_init_commit "$project"
  fm_git_add_origin "$project" "$remote"
  git -C "$project" fetch -q origin || fail 'could not seed the tracking ref for spawn'
  git -C "$project" remote add upstream git@github.com:example/admission.git
  git -C "$project" worktree add -q -b fm/admission "$wt"
  base=$(git -C "$project" rev-parse origin/main)
  git -C "$wt" commit -q --allow-empty -m 'Advance the remote'
  git -C "$wt" push -q "$remote" HEAD:refs/heads/main
  [ "$(git -C "$project" rev-parse origin/main)" = "$base" ] || fail 'the fixture updated the tracking ref before spawn'
  hash=$(printf '%s' "$(git -C "$project" remote get-url origin)" | git hash-object --stdin)
  lock="$HOME_DIR/state/.treehouse-project-$hash.lock"
  mkdir "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "$1" = 0.1 ] && [ -f "$FM_TEST_PROJECT_LOCK/pid" ]; then
  printf '%s\n' github.com/example/admission >> "$FM_HOME/config/project-work-block"
  rm "$FM_TEST_PROJECT_LOCK/pid"
  rmdir "$FM_TEST_PROJECT_LOCK"
else
  exec /bin/sleep "$@"
fi
SH
  chmod +x "$fakebin/sleep"
  brief admission
  out=$(FM_TEST_PROJECT_LOCK="$lock" fm_test_run_spawn "$HOME_DIR" "$wt" "$fakebin" \
    admission "$project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 1 "$rc" "spawn should refuse after the project block arrives while waiting: $out"
  [ ! -e "$lock/pid" ] || fail 'the fixture never released the project lock'
  assert_contains "$out" 'repository github.com/example/admission has a project work block' 'spawn missed the new block'
  [ "$(git -C "$project" rev-parse origin/main)" = "$base" ] || fail 'spawn fetched after the block was installed'
  [ ! -e "$HOME_DIR/state/admission.meta" ] || fail 'blocked spawn created a task'
  pass 'spawn checks for a new project block after the project lock wait and before refreshing'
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
  local project="$HOME_DIR/projects/other-project" wt="$TMP_ROOT/blocked-worker"
  local endpoint="$TMP_ROOT/wrong-checkout.window" fakebin head out rc=0
  fakebin=$(fm_test_make_spawn_fakebin "$TMP_ROOT/blocked-checkout-tools" gh gh-axi no-mistakes)
  mv "$fakebin/tmux" "$fakebin/tmux-base"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  new-window) touch "$FM_FAKE_ALLOCATION_ENDPOINT" ;;
  kill-window)
    [ "$*" = 'kill-window -t =firstmate:=fm-wrong-checkout' ] || exit 1
    rm "$FM_FAKE_ALLOCATION_ENDPOINT"
    ;;
esac
exec "$(dirname "$0")/tmux-base" "$@"
SH
  chmod +x "$fakebin/tmux"
  git -C "$HOME_DIR/projects/first-project" worktree add -q -b fm/wrong-checkout "$wt"
  head=$(git -C "$wt" rev-parse HEAD)
  brief wrong-checkout
  out=$(FM_FAKE_ALLOCATION_ENDPOINT="$endpoint" fm_test_run_spawn "$HOME_DIR" "$wt" "$fakebin" \
    wrong-checkout "$project" --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'a blocked worker checkout was accepted for another project'
  assert_contains "$out" 'has a project work block' 'the selected checkout did not reach the work block'
  [ "$(git -C "$wt" rev-parse HEAD)" = "$head" ] || fail 'the blocked checkout was refreshed'
  [ ! -e "$endpoint" ] || fail 'a blocked selected checkout left its tmux window open'
  [ -d "$fakebin/.treehouse-leases" ] && [ -z "$(ls -A "$fakebin/.treehouse-leases")" ] ||
    fail 'the refused checkout did not acquire and return its lease'
  [ ! -e "$HOME_DIR/state/wrong-checkout.meta" ] || fail 'a worker with the blocked checkout was recorded'
  rc=0
  out=$(FM_FAKE_ALLOCATION_ENDPOINT="$endpoint" fm_test_run_spawn "$HOME_DIR" "$project" "$fakebin" \
    wrong-checkout "$project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 1 "$rc" "a non-isolated checkout must refuse: $out"
  assert_contains "$out" 'did not yield an isolated worktree' 'spawn did not diagnose the returned primary checkout'
  [ -e "$endpoint" ] || fail 'the isolation refusal closed the window it asked the operator to inspect'
  [ ! -e "$HOME_DIR/state/wrong-checkout.meta" ] || fail 'a non-isolated checkout created a task record'
  pass 'a blocked checkout closes its window while an isolation refusal leaves its window for inspection'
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

test_review_and_cleanup_preserve_repository() {
  local project="$HOME_DIR/projects/first-project" wt="$TMP_ROOT/retained-worker"
  local base ref meta="$HOME_DIR/state/retained.meta" out rc=0
  git -C "$project" fetch -q origin || fail 'could not seed the tracking ref for review'
  git -C "$project" worktree add -q -b fm/retained "$wt"
  base=$(git -C "$project" rev-parse origin/main)
  git -C "$wt" commit -q --allow-empty -m 'Advance remote review refs'
  git -C "$wt" push -q "$TMP_ROOT/first-project.git" HEAD:refs/heads/main HEAD:refs/pull/7/head
  [ "$(git -C "$wt" rev-parse origin/main)" = "$base" ] || fail 'the fixture updated the tracking ref before review'
  for ref in 'pr=7' 'pr='; do
    fm_write_meta "$meta" 'kind=scout' 'branch=fm/retained' 'window=firstmate:fm-retained' \
      'endpoint_task_id=retained' 'spawn_gen=s1.1.1' "project=$project" "worktree=$wt" "$ref"
    rc=0
    out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-review-diff.sh" retained --stat 2>&1) || rc=$?
    expect_code 1 "$rc" 'review should refuse to fetch from the blocked repository'
    assert_contains "$out" 'review diff refused: repository github.com/example/first-project' 'review missed the block'
    ! git -C "$wt" show-ref --verify --quiet refs/fm-review/pull/7/head || fail 'review fetched the PR ref'
    [ "$(git -C "$wt" rev-parse origin/main)" = "$base" ] || fail 'review moved the base ref'
  done
  rc=0
  out=$(FM_HOME="$HOME_DIR" HOME="$HOME_DIR/user-home" FM_TEARDOWN_GUARD_DONE=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-teardown.sh" retained --force 2>&1) || rc=$?
  expect_code 1 "$rc" "cleanup should refuse while the repository is blocked: $out"
  assert_contains "$out" 'teardown refused: repository github.com/example/first-project' 'cleanup missed the block'
  [ "$(git -C "$wt" symbolic-ref --short HEAD)" = fm/retained ] || fail 'cleanup detached or removed the branch'
  [ -f "$meta" ] || fail 'cleanup removed the task record'
  pass 'review and cleanup preserve refs and the retained task while the repository is blocked'
}

test_local_review_reads_blocked_repository() {
  local project="$TMP_ROOT/local-review" wt="$TMP_ROOT/local-review-worker" refs out
  fm_git_init_commit "$project"
  git -C "$project" remote add upstream git@github.com:example/first-project.git
  git -C "$project" worktree add -q -b fm/local-review "$wt"
  printf '%s\n' 'locally reviewed content' > "$wt/review.txt"
  git -C "$wt" add review.txt
  git -C "$wt" commit -qm 'Add local review content'
  fm_write_meta "$HOME_DIR/state/local-review.meta" 'branch=fm/local-review' "project=$project" "worktree=$wt"
  refs=$(git -C "$wt" show-ref)
  out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-review-diff.sh" local-review 2>&1) ||
    fail "review should read a blocked repository when no fetch is needed: $out"
  assert_contains "$out" '+locally reviewed content' 'review did not show the local change'
  [ "$(git -C "$wt" show-ref)" = "$refs" ] || fail 'read-only review changed repository refs'
  pass 'Firstmate reviews local changes in a blocked repository without changing refs'
}

test_retirement_preserves_idle_project_clones() {
  local scope primary mate owner project out rc
  for scope in direct descendant; do
    primary="$TMP_ROOT/retire-primary-$scope"
    mate="$TMP_ROOT/retire-mate-$scope"
    fm_test_spawn_home "$primary" codex
    fm_test_spawn_home "$mate" codex
    git init -q "$mate"
    printf '%s\n' retire > "$mate/.fm-secondmate-home"
    printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$primary" > "$mate/.fm-secondmate-parent"
    fm_write_secondmate_meta "$primary/state/retire.meta" "$mate"
    set -- retire
    owner=$mate
    if [ "$scope" = descendant ]; then
      set -- retire --force
      owner="$mate/child-home"
      fm_test_spawn_home "$owner" codex
      git init -q "$owner"
      printf '%s\n' child > "$owner/.fm-secondmate-home"
      printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$mate" > "$owner/.fm-secondmate-parent"
      fm_write_secondmate_meta "$mate/state/child.meta" "$owner"
    fi
    project="$owner/projects/idle-clone"
    fm_git_init_commit "$project"
    git -C "$project" remote add origin git@github.com:example/idle-clone.git
    printf '%s\n' github.com/example/idle-clone > "$primary/config/project-work-block"

    rc=0
    out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$primary" HOME="$primary" FM_TEARDOWN_GUARD_DONE=1 \
      PATH="$FAKEBIN:$PATH" bash "$ROOT/bin/fm-teardown.sh" "$@" 2>&1) || rc=$?
    [ -d "$project/.git" ] || fail "$scope retirement removed a blocked project clone"
    expect_code 1 "$rc" "$scope retirement should refuse: $out"
    assert_contains "$out" 'teardown refused: repository github.com/example/idle-clone' "$scope retirement missed the block"
    [ -f "$primary/state/retire.meta" ] || fail "$scope retirement removed the task record"

    rm "$primary/config/project-work-block"
    out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$primary" HOME="$primary" FM_TEARDOWN_GUARD_DONE=1 \
      PATH="$FAKEBIN:$PATH" bash "$ROOT/bin/fm-teardown.sh" "$@" 2>&1) ||
      fail "$scope retirement did not resume after handoff: $out"
    [ ! -e "$mate" ] || fail "$scope retirement left the returned home in place"
  done
  pass 'direct and forced descendant retirement preserve idle blocked clones until handoff ends'
}

test_routed_homes_and_persistence() {
  local mate="$TMP_ROOT/mate" remote="$TMP_ROOT/remote" out rc=0 wt="$TMP_ROOT/routed-worker"
  local alternate="$TMP_ROOT/alternate-config" block="$HOME_DIR/config/project-work-block"
  local transport="$TMP_ROOT/inherit-ssh"
  local -a push=()
  git -C "$HOME_DIR/projects/first-project" worktree add -q -b fm/routed "$wt"
  fm_test_spawn_home "$mate" codex
  fm_test_spawn_home "$remote"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$HOME_DIR" > "$mate/.fm-secondmate-parent"
  fm_test_spawn_brief "$mate" local-route 'Start a task in the routed home.'
  out=$(fm_test_run_spawn "$mate" "$wt" "$FAKEBIN" local-route "$HOME_DIR/projects/first-project" --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'local routed home started the blocked project'
  assert_contains "$out" 'has a project work block' 'local routed home did not read the root work block'
  (
    # shellcheck source=bin/fm-config-inherit-lib.sh
    . "$ROOT/bin/fm-config-inherit-lib.sh"
    propagate_secondmate_inheritance "$HOME_DIR" "$mate"
    FM_CONFIG_INHERIT_LIVE=1 propagate_secondmate_inheritance "$HOME_DIR" "$mate"
  ) || fail 'local inheritance failed'
  [ ! -e "$mate/config/project-work-block" ] || fail 'local inheritance made a second copy of the block'
  printf -- '- remote-block - Remote (host: inherit-host; root: %s; home: %s; scope: test; projects: ; added 2026-09-05)\n' \
    "$ROOT" "$remote" > "$mate/data/secondmates.md"
  cat > "$transport" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$#" -eq 6 ] && [ "$1" = inherit-host ] && [ "$2" = fm-remote-entrypoint.sh ] && [ "$3" = 1 ] || exit 91
root=$(printf '%s' "$4" | base64 --decode)
home=$(printf '%s' "$5" | base64 --decode)
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(printf '%s' "$6" | base64 --decode)
[ "${args[0]}" = fm-remote-inherit.sh ] || exit 92
if [ "${FM_TEST_OLD_REMOTE:-0}" = 1 ] && [ "${args[2]}" = config/project-work-block ]; then
  printf 'error: path is not remote inherited material: %s\n' "${args[2]}" >&2
  exit 1
fi
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" exec "$root/bin/${args[0]}" "${args[@]:1}"
SH
  chmod +x "$transport"
  : > "$TMP_ROOT/inherit-state-obstruction"
  push=(env FM_HOME="$mate" FM_CONFIG_OVERRIDE="$alternate" FM_SSH_BIN="$transport"
    FM_STATE_OVERRIDE="$TMP_ROOT/inherit-state-obstruction/state"
    bash "$ROOT/bin/fm-remote-inherit-push.sh" remote-block)
  cat > "$mate/data/captain-shared.md" <<'MD'
# Shared captain preferences

This file is main-authoritative in the main firstmate home.
It is read-only in secondmate homes and must not be edited there.
Send updates to the main firstmate through marked status.
MD
  mv "$block" "$block.saved"
  FM_TEST_OLD_REMOTE=1 "${push[@]}" 1 >/dev/null || fail 'an absent block broke inheritance on older code'
  cmp -s "$mate/data/captain-shared.md" "$remote/data/captain-shared.md" ||
    fail 'older code did not receive shared preferences with no block'
  mv "$block.saved" "$block"
  printf '\nUpdated preference.\n' >> "$mate/data/captain-shared.md"
  rc=0
  out=$(FM_CONFIG_INHERIT_LIVE=1 FM_TEST_OLD_REMOTE=1 "${push[@]}" 2 2>&1) || rc=$?
  expect_code 1 "$rc" 'older code cannot confirm a repository handoff'
  assert_contains "$out" 'remote handoff unconfirmed' 'the failed transfer did not report the unconfirmed handoff'
  cmp -s "$mate/data/captain-shared.md" "$remote/data/captain-shared.md" ||
    fail 'block rejection prevented shared preferences transfer'

  "${push[@]}" 3 >/dev/null || fail 'remote inheritance refused the block'
  cmp -s "$block" "$remote/config/project-work-block" || fail 'remote inheritance sent a different declaration'
  rc=0
  out=$(FM_HOME="$remote" bash "$ROOT/bin/fm-remote-inherit.sh" absent config/project-work-block 0 \
    e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 4 </dev/null 2>&1) || rc=$?
  expect_code 1 "$rc" "the receiver must reject removing the block with absent: $out"
  cmp -s "$block" "$remote/config/project-work-block" || fail 'the refused absent operation removed the block'
  printf '%s\n' schema=fm-secondmate-parent.v1 route=remote parent_host=fixture > "$remote/.fm-secondmate-parent"
  fm_test_spawn_brief "$remote" remote-route 'Start a task in the remote home.'
  # Inheritance can remove the static harness pin. Use an explicit launch so
  # both attempts exercise the inherited block without harness detection.
  rc=0
  out=$(fm_test_run_spawn "$remote" "$wt" "$FAKEBIN" remote-route "$HOME_DIR/projects/first-project" \
    --harness codex --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'remote routed home started the blocked project'
  assert_contains "$out" 'has a project work block' 'remote routed home did not use its inherited work block'
  rc=0
  out=$(fm_test_run_spawn "$remote" "$wt" "$FAKEBIN" remote-route "$HOME_DIR/projects/first-project" \
    --harness codex --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail 'a later process started the blocked project'
  assert_contains "$out" 'has a project work block' 'the persisted remote work block was not read by the later process'
  mv "$block" "$block.saved"
  "${push[@]}" 4 >/dev/null || fail 'remote inheritance failed with no source block'
  cmp -s "$block.saved" "$remote/config/project-work-block" || fail 'an absent source changed the remote block'
  : > "$block"
  "${push[@]}" 5 >/dev/null || fail 'remote inheritance refused to publish an empty block'
  [ -f "$remote/config/project-work-block" ] && [ ! -s "$remote/config/project-work-block" ] ||
    fail 'publishing an empty block did not clear the inherited declaration'
  mv "$block.saved" "$block"
  pass 'remote inheritance preserves shared preferences and clears the block with an explicit empty file'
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
test_transport_aliases_and_config_authority
test_new_block_during_spawn_admission
test_configured_identity_survives_url_rewrite
test_selected_checkout_is_checked
test_aliases_and_queued_start
test_promotion
test_pr_merge
test_local_merge
test_review_and_cleanup_preserve_repository
test_local_review_reads_blocked_repository
test_retirement_preserves_idle_project_clones
test_routed_homes_and_persistence
test_invalid_block_refuses_work
test_relaunch_refuses_before_stopping
