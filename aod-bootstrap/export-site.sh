#!/bin/bash
# Writes one archive (a site bundle) holding everything a new server needs to
# rebuild this site that GitLab and Composer cannot give it. Run as root on the
# server that has the site; clone-repos.sh and restore-data.sh take the unpacked archive.
#
# Usage: export-site.sh PROJECT_DIR [--out FILE]
#   --out  where to write the archive (default
#          /var/tmp/akp-site-bundle-YYYYMMDD-HHMM.tar).
#
# The archive holds:
#   composer_json.commit   the project checkout's commit
#   composer_json.branch   and its branch
#   repos.tsv              each custom repository: path, url, branch, commit
#   git/PATH.bundle        the commits a repository has that GitLab lacks (PATH
#                          with each / as __)
#   code/                  custom folders that are no repository, and the files
#                          in web/ that neither Composer nor its scaffold writes
#   config/sync/           the exported configuration
#   db/latest.sql.gz       the database, without cache, session and log rows
#   files/  private/       the public files (without the folders Drupal
#                          rebuilds) and the private files
# It holds the database and the private files: keep it private.

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ $# -ge 1 && -r "$1/composer.json" ]] || fail 'The first argument must be the composer_json checkout.'
root="$(cd -- "$1" && pwd -P)"
shift

out="/var/tmp/akp-site-bundle-$(date -u +%Y%m%d-%H%M).tar"
while (( $# )); do
  case "$1" in
    --out)
      [[ $# -ge 2 && -n "$2" ]] || fail '--out requires a value.'
      out="$2"
      shift
      ;;
    *) fail "Unknown option $1." ;;
  esac
  shift
done
[[ $EUID == 0 ]] || fail 'Run as root.'
[[ ! -e "$out" ]] || fail "$out exists already."

# The archive holds the database and private files: no one else may read it,
# even while it is written. A failed run removes the part written.
umask 077
stage="$(mktemp -d /var/tmp/akp-site-bundle.XXXXXX)"
done=false
trap 'rm -rf -- "$stage"; "$done" || rm -f -- "$out"' EXIT
mkdir -- "$stage/db" "$stage/git" "$stage/code"

# Git runs as each checkout's owner, so root never writes into a repository.
# GIT_OPTIONAL_LOCKS=0 keeps status from rewriting the index. Each checkout
# fetches first, so "on GitLab" means GitLab now, not at the last fetch.
git_in() {
  local dir="$1"
  shift
  runuser -u "$(stat -c %U -- "$dir")" -- env GIT_OPTIONAL_LOCKS=0 git -C "$dir" "$@"
}

log 'Recording the project checkout.'
git_in "$root" fetch --quiet origin
[[ -z "$(git_in "$root" status --porcelain --untracked-files=no)" ]] ||
  fail "$root has uncommitted changes to tracked files."
[[ -n "$(git_in "$root" branch -r --contains HEAD)" ]] ||
  fail "$root: its commit is not on GitLab; push composer_json first."
git_in "$root" rev-parse HEAD > "$stage/composer_json.commit"
git_in "$root" branch --show-current > "$stage/composer_json.branch"
[[ -s "$stage/composer_json.branch" ]] || fail "$root is not on a branch."

log 'Recording the custom modules and themes.'
code=()
printf '# path\turl\tbranch\tcommit (tab-separated), written by export-site.sh.\n' > "$stage/repos.tsv"
for dir in "$root"/web/modules/custom/* "$root"/web/themes/custom/*; do
  [[ -d "$dir" ]] || continue
  path="${dir#"$root"/}"
  if [[ ! -e "$dir/.git" ]]; then
    # Inside the project checkout, git would answer for composer_json instead.
    code+=("$path")
    printf 'carried %s (not a repository)\n' "$path"
    continue
  fi
  git_in "$dir" fetch --quiet origin
  [[ -z "$(git_in "$dir" status --porcelain --untracked-files=no)" ]] ||
    fail "$path has uncommitted changes; commit them first."
  branch="$(git_in "$dir" branch --show-current)"
  [[ -n "$branch" ]] || fail "$path is not on a branch."
  printf '%s\t%s\t%s\t%s\n' "$path" "$(git_in "$dir" remote get-url origin)" "$branch" \
    "$(git_in "$dir" rev-parse HEAD)" >> "$stage/repos.tsv"
  ahead="$(git_in "$dir" rev-list --count HEAD --not --remotes=origin)"
  if (( ahead > 0 )); then
    git_in "$dir" bundle create --quiet - "$branch" --not --remotes=origin > "$stage/git/${path//\//__}.bundle"
    printf 'bundled %s: %d commits GitLab lacks (%s)\n' "$path" "$ahead" "$branch"
  fi
done

log 'Listing the files in web/ that Composer does not write.'
# The folders Composer installs into, and every name its scaffold writes.
mapfile -t composer_names < <(cd -- "$root" && php <<'PHP'
<?php
$names = ['core', 'libraries', 'modules', 'profiles', 'themes', 'sites', 'autoload.php'];
// The packages' mappings, then the project's, which overrides them.
$mapping = [];
foreach (json_decode(file_get_contents('vendor/composer/installed.json'), TRUE)['packages'] as $package) {
  $mapping = array_merge($mapping, $package['extra']['drupal-scaffold']['file-mapping'] ?? []);
}
$mapping = array_merge($mapping, json_decode(file_get_contents('composer.json'), TRUE)['extra']['drupal-scaffold']['file-mapping'] ?? []);
foreach ($mapping as $target => $source) {
  // FALSE means the scaffold leaves that file to the site.
  if ($source !== FALSE && str_starts_with($target, '[web-root]/')) {
    $names[] = explode('/', substr($target, strlen('[web-root]/')))[0];
  }
}
echo implode("\n", array_unique($names)), "\n";
PHP
)
for entry in "$root"/web/* "$root"/web/.[!.]*; do
  [[ -e "$entry" || -L "$entry" ]] || continue
  name="${entry##*/}"
  if [[ ! " ${composer_names[*]} " == *" $name "* ]]; then
    code+=("web/$name")
    printf 'carried web/%s\n' "$name"
  fi
done

log 'Dumping the database.'
drush_as_apache "$root" sql:dump --structure-tables-list='cache,cache_*,sessions,watchdog' |
  gzip > "$stage/db/latest.sql.gz"

# The new server reads these as the checkout owner, and rsync gives code/'s
# mode to the project folder; only the dump stays root's. The archive is 0600.
chmod -R u=rwX,go=rX -- "$stage"
chmod -R go= -- "$stage/db"

log "Writing $out."
# Each source keeps its path inside the archive, renamed by the transforms:
# private_files/ becomes private/, web/… becomes code/web/…, and
# web/sites/default/files/ becomes files/. The generated folders are left out.
tar --create --file="$out" \
  --anchored --exclude=files/css --exclude=files/js --exclude=files/php --exclude=files/styles \
  --transform='s,^private_files,private,S' --transform='s,^web/,code/web/,S' \
  -C "$stage" composer_json.commit composer_json.branch repos.tsv db git code \
  -C "$root" config/sync private_files "${code[@]}" \
  -C "$root/web/sites/default" files
done=true
printf 'The site bundle is %s (%s).\n' "$out" "$(du -h -- "$out" | cut -f1)"
