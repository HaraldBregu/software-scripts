#!/bin/bash
# Builds a checkout of composer_json: Composer packages, the browser libraries,
# and Drush. Run as the checkout's owner.
#
# Usage: build-app.sh PROJECT_DIR [--with-npm]
#   --with-npm   also install the npm lint tooling (development servers).
# COMPOSER_BIN names the Composer to use; a Composer inside vendor/ is never
# used, because the install can replace it.

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ $# -ge 1 && -r "$1/composer.json" ]] || fail 'The first argument must be the composer_json checkout.'
root="$(cd -- "$1" && pwd -P)"
shift

with_npm=false
while (( $# )); do
  case "$1" in
    --with-npm) with_npm=true ;;
    *) fail "Unknown option $1." ;;
  esac
  shift
done
[[ $EUID != 0 ]] || fail 'Run as the checkout owner, not root.'
cd -- "$root"

composer_bin="${COMPOSER_BIN:-}"
if [[ -z "$composer_bin" ]]; then
  while IFS= read -r candidate; do
    if [[ "$candidate" != "$root"/vendor/* && "$candidate" != vendor/* && "$candidate" != ./vendor/* ]]; then
      composer_bin="$candidate"
      break
    fi
  done < <(type -aP composer)
fi
[[ -n "$composer_bin" ]] || fail 'Install standalone Composer or set COMPOSER_BIN.'

for manifest in composer.json composer.lock libraries.lock.json; do
  [[ -r "$manifest" ]] || fail "Required project file is missing: $manifest"
done
if "$with_npm"; then
  [[ -r package.json && -r package-lock.json ]] || fail 'Missing npm manifests.'
  command -v npm >/dev/null || fail '--with-npm requires Node and npm.'
fi

# Hold a lock on the checkout while building.
exec 9<"$root"
flock -n 9 || fail 'Another build is running in this checkout.'

log 'Installing Composer packages.'
"$composer_bin" check-platform-reqs --lock --no-interaction
COMPOSER_EXIT_ON_PATCH_FAILURE=1 COMPOSER_MEMORY_LIMIT=-1 \
  "$composer_bin" install --prefer-dist --no-interaction

# Composer's library hooks can report a failed download and still exit zero.
php <<'PHP'
<?php
require 'vendor/autoload.php';

$table = \Akp\Libraries\LibraryTable::load(getcwd() . '/composer.json');
$invalid = array_filter($table->lines, static fn ($line) => !$table->inStep($line));
if ($invalid) {
  fwrite(STDERR, "Missing or mismatched browser libraries:\n  " . implode("\n  ", array_keys($invalid)) . "\n");
  exit(1);
}
printf("Verified %d browser libraries.\n", count($table->lines));
PHP

# The scaffold leaves .htaccess to the site, so a new site takes core's.
if [[ ! -e web/.htaccess && ! -L web/.htaccess ]]; then
  cp -- web/core/assets/scaffold/files/htaccess web/.htaccess
fi

if "$with_npm"; then
  log 'Installing the npm lint tooling.'
  npm ci --include=dev --engine-strict
fi

php -r 'require "vendor/autoload.php"; echo "Drupal ", \Drupal::VERSION, PHP_EOL;'
vendor/bin/drush --version
printf 'Application files are ready in %s/web.\n' "$root"
