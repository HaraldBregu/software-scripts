#!/bin/bash
# Restores the database and the files, from the backups backup.sh makes or from
# an unpacked export-site.sh bundle (both hold db/latest.sql.gz, files/ and
# private/). Run as root after install-site.sh has made the database and the
# folders.
#
# Usage: restore-data.sh PROJECT_DIR s3://BUCKET/PREFIX|BUNDLE_DIR
# The database is loaded only into an empty database, and each files folder
# only when it is empty, so a running site is never overwritten.

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ $# == 2 && -r "$1/composer.json" && ( "$2" == s3://* || -r "$2/db/latest.sql.gz" ) ]] ||
  fail 'Usage: restore-data.sh PROJECT_DIR s3://BUCKET/PREFIX|BUNDLE_DIR'
root="$(cd -- "$1" && pwd -P)"
source="${2%/}"
[[ $EUID == 0 ]] || fail 'Run as root.'
# shellcheck source=/dev/null
. /root/akp-site.env
if [[ "$source" == s3://* ]]; then
  # A missing object and a missing bucket both answer "Not Found", so check the
  # bucket first: a misspelt name must stop the script, not install a new site.
  bucket="${source#s3://}"
  bucket="${bucket%%/*}"
  aws s3api head-bucket --bucket "$bucket" >/dev/null ||
    fail "Cannot reach the bucket $bucket: check its name and the instance role."
fi

# Writes one file of the source to stdout.
read_source() {
  if [[ "$source" == s3://* ]]; then
    aws s3 cp --only-show-errors "$source/$1" -
  else
    cat -- "$source/$1"
  fi
}

tables="$(mariadb -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$DB_NAME'")"
if (( tables > 0 )); then
  printf 'Kept the database %s: it already has tables.\n' "$DB_NAME"
elif [[ "$source" != s3://* ]] || s3_object_exists "$source/db/latest.sql.gz"; then
  log "Restoring the database from $source."
  if ! read_source db/latest.sql.gz | gunzip | mariadb "$DB_NAME"; then
    # A half-loaded database would be kept by the next run, so empty it.
    mariadb -e "DROP DATABASE \`$DB_NAME\`; CREATE DATABASE \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;"
    fail 'The database restore failed; the database was emptied so a new run restores it again.'
  fi
else
  printf 'No database backup at %s/db/latest.sql.gz: a new site will be installed.\n' "$source"
fi

restore_folder() {
  local name="$1" dir="$2"
  if [[ -n "$(ls -A -- "$dir")" ]]; then
    printf 'Kept %s: it is not empty.\n' "$dir"
    return
  fi
  log "Restoring $name from $source."
  if [[ "$source" == s3://* ]]; then
    aws s3 sync --only-show-errors "$source/$name/" "$dir/"
  else
    cp -a -- "$source/$name/." "$dir/"
  fi
  chown -R apache:apache -- "$dir"
}
restore_folder files "$root/web/sites/default/files"
restore_folder private "$root/private_files"
