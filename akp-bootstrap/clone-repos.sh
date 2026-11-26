#!/bin/bash
# Clones the custom modules and themes into a checkout of composer_json. Run as
# the checkout's owner. A folder already present is kept.
#
# Usage: clone-repos.sh PROJECT_DIR [BUNDLE_DIR]
#   Without BUNDLE_DIR: each repository in repos.tsv, at its branch.
#   With BUNDLE_DIR (an unpacked export-site.sh archive): each repository in the
#   bundle's repos.tsv at its recorded commit, with the commits GitLab lacks
#   taken from the bundle's git/ folder; then the bundle's code/ and
#   config/sync/, without replacing a file already present (needs rsync).

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ $# -ge 1 && -r "$1/composer.json" ]] || fail 'The first argument must be the composer_json checkout.'
root="$(cd -- "$1" && pwd -P)"
shift

bundle=
if (( $# )); then
  bundle="$(cd -- "$1" && pwd -P)"
  shift
fi
(( $# == 0 )) || fail 'Usage: clone-repos.sh PROJECT_DIR [BUNDLE_DIR]'
[[ $EUID != 0 ]] || fail 'Run as the checkout owner, not root.'

# A partial clone: all commits, but only the file versions checked out. Some
# histories hold gigabytes of old files. Extra arguments go to git clone.
clone() {
  local path="$1" url="$2" dir="$root/$1"
  shift 2
  for attempt in 1 2 3; do
    if git clone --quiet --filter=blob:none "$@" "$url" "$dir" </dev/null; then
      return
    fi
    rm -rf -- "$dir"
    (( attempt < 3 )) || fail "$path: the clone failed three times."
    warn "$path: the clone failed; trying again."
    sleep 10
  done
}

manifest="${bundle:+$bundle/repos.tsv}"
cloned=0
while IFS=$'\t' read -r path url branch commit _; do
  [[ -z "$path" || "$path" == \#* ]] && continue
  dir="$root/$path"
  if [[ -e "$dir" ]]; then
    printf 'kept %s (already present)\n' "$path"
    continue
  fi
  git_bundle="${bundle:+$bundle/git/${path//\//__}.bundle}"
  if [[ -n "$git_bundle" && -e "$git_bundle" ]]; then
    # Commits GitLab lacks: clone the default branch, then fetch the branch
    # from the bundle into a side ref (git refuses to fetch into the branch
    # checked out, which it is when the unpushed commits are on main).
    printf 'cloning %s (%s, from the bundle)\n' "$path" "$branch"
    clone "$path" "$url"
    git -C "$dir" fetch --quiet "$git_bundle" "refs/heads/$branch:refs/bundle/$branch"
  else
    printf 'cloning %s (%s)\n' "$path" "$branch"
    clone "$path" "$url" --branch "$branch"
  fi
  if [[ -n "$commit" ]]; then
    git -C "$dir" checkout --quiet -B "$branch" "$commit"
  fi
  if [[ -n "$git_bundle" && -e "$git_bundle" ]]; then
    git -C "$dir" update-ref -d "refs/bundle/$branch"
  fi
  cloned=$((cloned + 1))
done < "${manifest:-$bootstrap_dir/repos.tsv}"
printf 'Cloned %d repositories.\n' "$cloned"

if [[ -n "$bundle" ]]; then
  log 'Copying the code and configuration from the bundle.'
  mkdir -p -- "$root/config/sync"
  rsync -a --ignore-existing -- "$bundle/code/" "$root/"
  rsync -a --ignore-existing -- "$bundle/config/sync/" "$root/config/sync/"
fi
