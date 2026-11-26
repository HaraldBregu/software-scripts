#!/bin/bash
# Backs up the database and the files to S3. Cron runs it every hour as root
# (/etc/cron.d/app-backup); its settings are in /etc/app-backup.env
# (APP_BACKUP_URL, APP_PROJECT_DIR), both written by install-site.sh.
#
# What it writes under APP_BACKUP_URL:
#   db/latest.sql.gz                    the newest dump; restore-data.sh loads it
#   db/history/YYYY/MM/DD/HHMM.sql.gz   every dump (expire them with an S3
#                                       lifecycle rule)
#   files/  private/                    the public and private files; only new
#                                       and changed files are sent, and a file
#                                       deleted on the site stays in S3

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ $EUID == 0 ]] || fail 'Run as root.'
# shellcheck source=/dev/null
. /etc/app-backup.env
backup="${APP_BACKUP_URL%/}"
root="$APP_PROJECT_DIR"

exec 9>/run/app-backup.lock
if ! flock -n 9; then
  warn 'The previous backup is still running; skipped this one.'
  exit 0
fi

dump="$(mktemp --suffix=.sql.gz /var/tmp/app-backup.XXXXXX)"
trap 'rm -f -- "$dump"' EXIT
drush_as_apache "$root" sql:dump --structure-tables-list='cache,cache_*,sessions,watchdog' |
  gzip > "$dump"
stamp="$(date -u +%Y/%m/%d/%H%M)"
aws s3 cp --only-show-errors "$dump" "$backup/db/history/$stamp.sql.gz"
aws s3 cp --only-show-errors "$backup/db/history/$stamp.sql.gz" "$backup/db/latest.sql.gz"

# Generated folders are left out; Drupal rebuilds them.
aws s3 sync --only-show-errors "$root/web/sites/default/files/" "$backup/files/" \
  --exclude 'css/*' --exclude 'js/*' --exclude 'php/*' --exclude 'styles/*'
aws s3 sync --only-show-errors "$root/private_files/" "$backup/private/"
printf '%s backup done: db/history/%s.sql.gz\n' "$(date -u +%FT%TZ)" "$stamp"
