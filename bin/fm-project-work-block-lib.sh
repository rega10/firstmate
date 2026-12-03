#!/usr/bin/env bash
# Enforce config/project-work-block against the checkouts and forge destination
# of a write operation. Callers load the path helpers directly or through fm-wake-lib.sh.

fm_project_work_block_decode_url() {
  if [[ "$1" != *%* ]]; then
    printf '%s' "$1"
    return
  fi
  perl -e '
    $_ = shift;
    s/%((?!00)[0-9a-f]{2})/chr hex $1/egi;
    exit 1 if /[\x00-\x1f\x7f]/;
    print;
  ' -- "$1"
}

# Normalize Git URL and scp-style remotes to lowercase host/project-path.
# A local-path remote may identify a forge repository through its origin.
# Resolve one hop only so local repositories can point at each other safely.
fm_project_work_block_identity() {
  local url=$1 dir=${2:-} scheme='' host='' address path prefix origin
  case "$url" in
    *://*)
      scheme=${url%%://*}
      address=${url#*://}
      case "$scheme" in
        http|https) address=${address%%[?#]*} ;;
        *) address=$(fm_project_work_block_decode_url "$address") || return 0 ;;
      esac
      if [ "$scheme" = file ]; then
        path=$address
      else
        [ "${address%%/*}" != "$address" ] || return 0
        host=${address%%/*}
        host=${host##*@}
        host=${host%%:*}
        path=${address#*/}
        case "$scheme" in
          http|https)
            host=$(fm_project_work_block_decode_url "$host") || return 0
            path=$(fm_project_work_block_decode_url "$path") || return 0
            ;;
        esac
      fi
      ;;
    /*|./*|../*) path=$url ;;
    *:*)
      scheme=ssh
      host=${url%%:*}
      path=${url#*:}
      host=${host##*@}
      case "$host" in ''|*[!a-zA-Z0-9.-]*) return 0 ;; esac
      ;;
    *) path=$url ;;
  esac
  if [ -z "$host" ]; then
    [ -n "$dir" ] && [ -n "$path" ] || return 0
    case "$path" in
      /*) ;;
      \~/*) path="${HOME}/${path#\~/}" ;;
      *) path="$dir/$path" ;;
    esac
    prefix=$(git -C "$path" rev-parse --show-prefix 2>/dev/null) && [ -z "$prefix" ] || return 0
    origin=$(git -C "$path" remote get-url origin 2>/dev/null) || return 0
    fm_project_work_block_identity "$origin"
    return
  fi
  path=${path#"${path%%[!/]*}"}
  path=${path%"${path##*[!/]}"}
  [ -n "$path" ] || return 0
  url=$(printf '%s/%s' "${host%.}" "$path" | LC_ALL=C tr '[:upper:]' '[:lower:]')
  case "$scheme:$url" in
    ssh:ssh.github.com/*|git+ssh:ssh.github.com/*|ssh+git:ssh.github.com/*)
      url="github.com/${url#*/}"
      ;;
  esac
  printf '%s\n' "${url%.git}"
}

fm_project_work_block_file() {  # <home>
  local root
  root=$(fm_firstmate_root_home "$1") || return 1
  printf '%s/config/project-work-block\n' "$root"
}

fm_project_work_block_check() {  # <home> <action> <forge-project-url-or-empty> [checkout ...]
  local home=$1 action=$2 destination=$3 file present contents nul=0 line identity
  local dir remote remotes fetch_urls push_urls configured status urls=""
  local blocked=$'\n' identity_pattern='^[a-z0-9][a-z0-9.-]*/[a-z0-9._-]+(/[a-z0-9._-]+)*$'
  shift 3
  file=$(fm_project_work_block_file "$home") || {
    echo "error: $action refused: cannot resolve the Firstmate root home for the project work block" >&2
    return 1
  }
  if ! present=$(fm_path_presence "$file" 2>/dev/null); then
    echo "error: $action refused: cannot inspect project work block at $file" >&2
    return 1
  fi
  [ "$present" = 1 ] || return 0
  # Read one snapshot, preserving the difference between EOF and a NUL delimiter.
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ] ||
    ! { if IFS= read -r -d '' contents; then nul=1; fi; } < "$file"; then
    echo "error: $action refused: project work block is not a readable file" >&2
    return 1
  fi
  if [ "$nul" -ne 0 ]; then
    echo "error: $action refused: project work block contains a NUL byte" >&2
    return 1
  fi
  while IFS= read -r line; do
    line=${line%$'\r'}
    case "$line" in ''|\#*) continue ;; esac
    identity=$(printf '%s' "$line" | LC_ALL=C tr '[:upper:]' '[:lower:]')
    if ! [[ "$identity" =~ $identity_pattern ]] ||
      [[ "$identity" = *.git || "$identity" = */./* || "$identity" = */../* ||
         "$identity" = */. || "$identity" = */.. || "${identity%%/*}" = *. ]]; then
      echo "error: $action refused: invalid project work block identity" >&2
      return 1
    fi
    blocked+="$identity"$'\n'
  done <<< "$contents"
  [ "$blocked" != $'\n' ] || return 0

  identity=$(fm_project_work_block_identity "$destination")
  if [[ "$blocked" = *$'\n'"$identity"$'\n'* ]]; then
    echo "error: $action refused: repository $identity has a project work block" >&2
    return 1
  fi
  for dir in "$@"; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || continue
    # Check both configured identities and Git's effective destinations. A URL
    # rewrite can hide a declared forge URL behind a mirror or a local proxy.
    status=0
    configured=$(git -C "$dir" config --get-regexp '^remote\..*\.(url|pushurl)$' 2>/dev/null) || status=$?
    remotes=$(git -C "$dir" remote 2>/dev/null) || status=2
    if [ "$status" -gt 1 ]; then
      echo "error: $action refused: cannot read repository remotes" >&2
      return 1
    fi
    urls=
    while IFS= read -r line; do
      urls+="${line#* }"$'\n'
    done <<< "$configured"
    while IFS= read -r remote; do
      [ -n "$remote" ] || continue
      if ! fetch_urls=$(git -C "$dir" remote get-url --all "$remote" 2>/dev/null) ||
        ! push_urls=$(git -C "$dir" remote get-url --push --all "$remote" 2>/dev/null); then
        echo "error: $action refused: cannot read repository fetch or push destinations" >&2
        return 1
      fi
      urls+="$fetch_urls"$'\n'"$push_urls"$'\n'
    done <<< "$remotes"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      identity=$(fm_project_work_block_identity "$line" "$dir")
      if [[ "$blocked" = *$'\n'"$identity"$'\n'* ]]; then
        echo "error: $action refused: repository $identity has a project work block" >&2
        return 1
      fi
    done <<< "$urls"
  done
}
