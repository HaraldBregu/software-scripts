#!/bin/bash
# Builds the site's code from a composer.json kept in S3: downloads the
# Composer files, runs composer install (Drupal core, contrib, Drush and the
# browser libraries in web/libraries), then clones the custom modules and
# themes listed in repos.tsv. Run as root on a host prepared by
# install-host.sh. Safe to run again: the Composer files are downloaded again
# (patches/ and scripts/Libraries/ replaced whole) and a repository already
# cloned is kept.
#
# Usage: sudo bash build-from-s3.sh s3://BUCKET/PREFIX [PROJECT_DIR]
#   s3://BUCKET/PREFIX  holds composer.json and what Composer reads with it:
#                       composer.lock, libraries.lock.json,
#                       robots-additions.txt, patches/ and scripts/Libraries/.
#   PROJECT_DIR         where the site goes (default /var/www/akp).

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ ($# == 1 || $# == 2) && "$1" == s3://* ]] ||
  fail 'Usage: build-from-s3.sh s3://BUCKET/PREFIX [PROJECT_DIR]'
source="${1%/}"
project_dir="${2:-/var/www/akp}"
[[ $EUID == 0 ]] || fail 'Run as root.'
[[ "$project_dir" == /* ]] || fail 'PROJECT_DIR must be an absolute path.'

log "Downloading the Composer files from $source."
install -d -o "$owner" -g "$owner" -m 0755 -- "$project_dir"
# Only these items, whatever else the prefix holds; the two folders are
# replaced, so a file removed in S3 is gone here too.
rm -rf -- "$project_dir/patches" "$project_dir/scripts/Libraries"
as_owner aws s3 cp --only-show-errors --recursive "$source/" "$project_dir/" --exclude '*' \
  --include composer.json --include composer.lock --include libraries.lock.json \
  --include robots-additions.txt --include 'patches/*' --include 'scripts/Libraries/*'
for entry in composer.json composer.lock libraries.lock.json robots-additions.txt \
  patches scripts/Libraries/ComposerCommands.php; do
  [[ -e "$project_dir/$entry" ]] || fail "$source lacks $entry, which composer install needs."
done

log 'Installing Composer packages and browser libraries.'
as_owner COMPOSER_BIN=/usr/local/bin/composer bash "$bootstrap_dir/build-app.sh" "$project_dir"

log 'Cloning the custom modules and themes.'
as_owner bash "$bootstrap_dir/clone-repos.sh" "$project_dir"

printf 'The code is ready in %s. Next: install-site.sh %s (database, settings.php, Apache).\n' \
  "$project_dir" "$project_dir"
