#!/bin/bash
# Builds a new AKP site on a fresh Amazon Linux 2023 instance from GitLab:
# the host software, composer_json (or its Composer files from S3, with
# --composer-url), the custom modules and themes, Composer's
# packages and browser libraries, the database and files from the S3 backup
# or a site bundle (or a new Drupal install), and an hourly backup. Run as
# root, or from EC2 user data. Safe to run again.
#
# Run on its own (curl … | bash), it first downloads the rest of its folder
# from APP_BOOTSTRAP_URL (https://… or s3://…) into /opt/akp-bootstrap.
#
# Usage: sudo bash ec2-bootstrap.sh [--domain NAME]... [--email ADDRESS]
#                                   [--backup-url s3://BUCKET/PREFIX]
#                                   [--composer-url s3://BUCKET/PREFIX]
#                                   [--bundle FILE] [--branch BRANCH]
#                                   [--project-dir DIR] [--with-npm]
#   --domain       a host name the site answers to (repeat for more).
#   --email        the admin account's address; with --domain, also gets a
#                  Let's Encrypt certificate.
#   --backup-url   restore the database and files from there, then back them
#                  up there every hour.
#   --composer-url the S3 folder holding composer.json and what Composer reads
#                  with it (see build-from-s3.sh), used instead of cloning
#                  composer_json; Composer installs first, then the custom
#                  repositories are cloned. Not with --bundle or --with-npm.
#   --bundle       an archive from export-site.sh (a path or s3://…): the site
#                  is rebuilt from it at the recorded commits, with its
#                  database, files and configuration.
#   --branch       the branch of composer_json to clone (default main).
#   --project-dir  where the site goes (default /var/www/akp).
#   --with-npm     also install the npm lint tooling.
# The same values can come from APP_DOMAIN (space-separated), APP_EMAIL,
# APP_BACKUP_URL, APP_COMPOSER_URL, APP_BUNDLE, APP_BRANCH and APP_PROJECT_DIR,
# which suits user data.

set -Eeuo pipefail
bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd -P)"

# Without its folder: fetch it, then run the downloaded copy.
if [[ ! -r "$bootstrap_dir/lib/common.sh" ]]; then
  base="${APP_BOOTSTRAP_URL:-}"
  base="${base%/}"
  if [[ -z "$base" ]]; then
    printf 'ec2-bootstrap: set APP_BOOTSTRAP_URL to the folder holding these scripts.\n' >&2
    exit 1
  fi
  target=/opt/akp-bootstrap
  mkdir -p "$target/lib"
  # The minimal Amazon Linux 2023 image has no AWS CLI; install-host.sh comes
  # later, so an s3:// folder needs it now.
  if [[ "$base" == s3://* ]] && ! command -v aws >/dev/null; then
    dnf -y install awscli-2
  fi
  for file in ec2-bootstrap.sh install-host.sh clone-repos.sh build-app.sh install-site.sh \
    restore-data.sh backup.sh export-site.sh build-from-s3.sh repos.tsv README.md lib/common.sh lib/settings.php; do
    if [[ "$base" == s3://* ]]; then
      aws s3 cp --only-show-errors "$base/$file" "$target/$file"
    else
      curl -fsSL --retry 3 -o "$target/$file" "$base/$file"
    fi
  done
  chmod -R a+rX "$target"
  # stdin may be the pipe from curl; the copy must not read the rest of it.
  exec bash "$target/ec2-bootstrap.sh" "$@" </dev/null
fi

# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"

repo_url=https://gitlab.com/biopama-devs/composer_json.git
read -r -a domains <<< "${APP_DOMAIN:-}"
email="${APP_EMAIL:-}"
backup_url="${APP_BACKUP_URL:-}"
bundle_file="${APP_BUNDLE:-}"
composer_url="${APP_COMPOSER_URL:-}"
branch="${APP_BRANCH:-main}"
project_dir="${APP_PROJECT_DIR:-/var/www/akp}"
with_npm=false

while (( $# )); do
  case "$1" in
    --domain|--email|--backup-url|--composer-url|--bundle|--branch|--project-dir)
      [[ $# -ge 2 && -n "$2" ]] || fail "$1 requires a value."
      case "$1" in
        --domain) domains+=("$2") ;;
        --email) email="$2" ;;
        --backup-url) backup_url="$2" ;;
        --bundle) bundle_file="$2" ;;
        --composer-url) composer_url="$2" ;;
        --branch) branch="$2" ;;
        --project-dir) project_dir="$2" ;;
      esac
      shift
      ;;
    --with-npm) with_npm=true ;;
    -h|--help) sed -n '2,34p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) fail "Unknown option $1. Run with --help for usage." ;;
  esac
  shift
done
[[ $EUID == 0 ]] || fail 'Run as root or from EC2 user data.'
[[ "$project_dir" == /* ]] || fail '--project-dir must be an absolute path.'
if [[ -n "$composer_url" ]]; then
  [[ "$composer_url" == s3://* ]] || fail '--composer-url must be s3://BUCKET/PREFIX.'
  [[ -z "$bundle_file" ]] || fail '--composer-url and --bundle cannot be used together.'
  ! "$with_npm" || fail '--with-npm needs the composer_json checkout; leave out --composer-url.'
fi
runuser -u "$owner" -- test -r "$bootstrap_dir/clone-repos.sh" ||
  fail "$owner cannot read $bootstrap_dir; put this folder somewhere readable, such as /opt/akp-bootstrap."

exec > >(tee -a /var/log/akp-bootstrap.log) 2>&1
exec 8>/run/akp-bootstrap.lock
flock -n 8 || fail 'Another bootstrap is running.'

bash "$bootstrap_dir/install-host.sh"

bundle_dir=
if [[ -n "$composer_url" ]]; then
  # Composer files from S3: composer install, then the custom repositories.
  bash "$bootstrap_dir/build-from-s3.sh" "$composer_url" "$project_dir"
else
  # The bundle is unpacked afresh on each run; the owner may read it, no one else.
  if [[ -n "$bundle_file" ]]; then
    log "Unpacking the site bundle $bundle_file."
    bundle_dir=/var/tmp/akp-site-bundle
    rm -rf -- "$bundle_dir"
    install -d -o root -g "$owner" -m 0750 -- "$bundle_dir"
    if [[ "$bundle_file" == s3://* ]]; then
      aws s3 cp --only-show-errors "$bundle_file" - | tar -x --no-same-owner -f - -C "$bundle_dir"
    else
      tar -x --no-same-owner -f "$bundle_file" -C "$bundle_dir"
    fi
    for entry in composer_json.commit composer_json.branch repos.tsv git code config/sync \
      db/latest.sql.gz files private; do
      [[ -e "$bundle_dir/$entry" ]] || fail "$bundle_file is not a site bundle: it lacks $entry."
    done
    # The bundle's checkout is on that branch; --branch is not used with it.
    branch="$(< "$bundle_dir/composer_json.branch")"
  fi

  if [[ ! -r "$project_dir/composer.json" ]]; then
    log "Cloning composer_json ($branch) into $project_dir."
    if [[ -e "$project_dir" && -n "$(ls -A -- "$project_dir")" ]]; then
      fail "$project_dir exists and is not a checkout; use an empty or new folder."
    fi
    install -d -o "$owner" -g "$owner" -m 0755 -- "$project_dir"
    as_owner git clone --quiet --branch "$branch" "$repo_url" "$project_dir"
    if [[ -n "$bundle_dir" ]]; then
      as_owner git -C "$project_dir" checkout --quiet -B "$branch" "$(< "$bundle_dir/composer_json.commit")"
    fi
  fi

  log 'Cloning the custom modules and themes.'
  as_owner bash "$bootstrap_dir/clone-repos.sh" "$project_dir" ${bundle_dir:+"$bundle_dir"}

  log 'Installing Composer packages and browser libraries.'
  build_args=("$project_dir")
  if "$with_npm"; then build_args+=(--with-npm); fi
  as_owner COMPOSER_BIN=/usr/local/bin/composer bash "$bootstrap_dir/build-app.sh" "${build_args[@]}"
fi

site_args=("$project_dir")
for domain in "${domains[@]}"; do site_args+=(--domain "$domain"); done
[[ -z "$email" ]] || site_args+=(--email "$email")
[[ -z "$backup_url" ]] || site_args+=(--backup-url "$backup_url")
[[ -z "$bundle_dir" ]] || site_args+=(--bundle "$bundle_dir")
bash "$bootstrap_dir/install-site.sh" "${site_args[@]}"

# It holds the database and the private files; a later run unpacks it again.
[[ -z "$bundle_dir" ]] || rm -rf -- "$bundle_dir"
