#!/bin/bash
# Installs the application on a fresh Amazon Linux 2023 instance: the host
# software, then composer install (Drupal core, contrib, Drush and the browser
# libraries) from the composer.json in this folder, then the custom modules and
# themes in repos.tsv. Creates the local Drupal database and serves the site
# with Apache. Run as root, or from EC2 user data.
#
# This folder holds, beside the scripts, what composer install reads:
# composer.json, composer.lock, libraries.lock.json, robots-additions.txt,
# patches/ and scripts/Libraries/ (copies of composer_json's).
#
# Run on its own (curl … | bash), it first downloads its folder from GitHub
# into /opt/akp-bootstrap: APP_BOOTSTRAP_REPO (OWNER/NAME), at
# APP_BOOTSTRAP_REF (default main), from the folder APP_BOOTSTRAP_PATH (default
# the repository's top folder); APP_GITHUB_TOKEN for a private repository.
#
# Usage: sudo bash bootstrap.sh [--project-dir DIR] [--build-only]
#   --project-dir   where the application goes (default /var/www/akp); also
#                   APP_PROJECT_DIR, which suits user data.
#   --build-only    stop after building the code, e.g. before a manual restore.

set -Eeuo pipefail
if [[ $EUID != 0 ]]; then
  printf 'bootstrap: run as root or from EC2 user data.\n' >&2
  exit 1
fi

# Under curl | bash there is no script file: download the folder from GitHub,
# then run the downloaded copy. The lock is taken first, so a second run never
# replaces the folder under a first one; the copy inherits it.
if [[ -z "${BASH_SOURCE[0]:-}" ]]; then
  exec 8>/run/akp-bootstrap.lock
  if ! flock -n 8; then
    printf 'bootstrap: another bootstrap is running.\n' >&2
    exit 1
  fi
  repo="${APP_BOOTSTRAP_REPO:-}"
  ref="${APP_BOOTSTRAP_REF:-main}"
  path="${APP_BOOTSTRAP_PATH:-}"
  path="${path#/}"
  path="${path%/}"
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf 'bootstrap: set APP_BOOTSTRAP_REPO to the GitHub repository holding these scripts (OWNER/NAME).\n' >&2
    exit 1
  fi
  if [[ -n "$path" && ( ! "$path" =~ ^[A-Za-z0-9_./-]+$ || "/$path/" == */../* ) ]]; then
    printf 'bootstrap: APP_BOOTSTRAP_PATH must be a folder of the repository, such as akp-bootstrap.\n' >&2
    exit 1
  fi
  # The whole repository as one archive, so no list of files to keep in step.
  auth=()
  if [[ -n "${APP_GITHUB_TOKEN:-}" ]]; then
    auth=(-H "Authorization: Bearer $APP_GITHUB_TOKEN")
  fi
  archive="$(mktemp)"
  curl -fsSL --retry 3 "${auth[@]}" -o "$archive" "https://api.github.com/repos/$repo/tarball/$ref"
  unset APP_GITHUB_TOKEN auth
  # Unpacked beside the old folder, then swapped in whole: a failed download
  # leaves the old folder (and the backup cron job that uses it) as it was.
  target=/opt/akp-bootstrap
  fresh="$(mktemp -d /opt/akp-bootstrap.new.XXXXXX)"
  # The archive's top folder is OWNER-NAME-COMMIT/; the scripts are in PATH below it.
  if [[ -n "$path" ]]; then
    slashes="${path//[^\/]/}"
    # The * stands for the top folder only, not for any depth.
    tar -xzf "$archive" -C "$fresh" --no-same-owner --wildcards --no-wildcards-match-slash \
      --strip-components=$(( ${#slashes} + 2 )) "*/$path"
  else
    tar -xzf "$archive" -C "$fresh" --no-same-owner --strip-components=1
  fi
  rm -f -- "$archive"
  if [[ ! -r "$fresh/lib/common.sh" ]]; then
    rm -rf -- "$fresh"
    printf 'bootstrap: %s at %s has no akp-bootstrap scripts in "%s"; check APP_BOOTSTRAP_PATH.\n' \
      "$repo" "$ref" "${path:-the top folder}" >&2
    exit 1
  fi
  chmod -R a+rX "$fresh"
  if [[ -e "$target" ]]; then
    mv -- "$target" "$fresh.old"
  fi
  mv -- "$fresh" "$target"
  rm -rf -- "$fresh.old"
  # stdin is the pipe from curl; the copy must not read the rest of it.
  AKP_BOOTSTRAP_LOCKED=1 exec bash "$target/bootstrap.sh" "$@" </dev/null
fi
bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"

project_dir="${APP_PROJECT_DIR:-/var/www/akp}"
build_only=false
while (( $# )); do
  case "$1" in
    --project-dir)
      [[ $# -ge 2 && -n "$2" ]] || fail "$1 requires a value."
      project_dir="$2"
      shift
      ;;
    --build-only) build_only=true ;;
    -h|--help) sed -n '2,/^$/p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) fail "Unknown option $1. Run with --help for usage." ;;
  esac
  shift
done
[[ "$project_dir" == /* ]] || fail '--project-dir must be an absolute path.'

exec > >(tee -a /var/log/akp-bootstrap.log) 2>&1
# Run from curl, the lock is already held (descriptor 8, inherited).
if [[ -z "${AKP_BOOTSTRAP_LOCKED:-}" ]]; then
  exec 8>/run/akp-bootstrap.lock
  flock -n 8 || fail 'Another bootstrap is running.'
fi

bash "$bootstrap_dir/install-host.sh"

# What composer install reads, from this folder. The two folders are replaced
# whole, so a file removed from the repository is gone here too.
composer_files=(composer.json composer.lock libraries.lock.json robots-additions.txt)
for entry in "${composer_files[@]}" patches scripts/Libraries; do
  [[ -e "$bootstrap_dir/$entry" ]] || fail "$bootstrap_dir lacks $entry, which composer install needs."
done
log "Copying the Composer files into $project_dir."
install -d -o "$owner" -g "$owner" -m 0755 -- "$project_dir"
rm -rf -- "$project_dir/patches" "$project_dir/scripts/Libraries"
as_owner mkdir -p -- "$project_dir/scripts"
as_owner cp -r -- "${composer_files[@]/#/$bootstrap_dir/}" "$bootstrap_dir/patches" "$project_dir/"
as_owner cp -r -- "$bootstrap_dir/scripts/Libraries" "$project_dir/scripts/"

log 'Installing Composer packages and browser libraries.'
as_owner COMPOSER_BIN=/usr/local/bin/composer bash "$bootstrap_dir/build-app.sh" "$project_dir"

log 'Cloning the custom modules and themes.'
as_owner bash "$bootstrap_dir/clone-repos.sh" "$project_dir"
if "$build_only"; then
  printf '\nApplication files are ready in %s.\n' "$project_dir"
else
  bash "$bootstrap_dir/install-site.sh" "$project_dir"
fi
