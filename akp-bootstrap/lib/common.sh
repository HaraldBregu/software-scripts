# Shared by the bootstrap scripts. Sourced, never run on its own.
# shellcheck shell=bash

set -Eeuo pipefail
umask 022

# The account that owns the checkout on Amazon Linux.
owner=ec2-user

log() {
  printf '\n==> %s\n' "$*"
}

warn() {
  printf '%s: warning: %s\n' "${0##*/}" "$*" >&2
}

fail() {
  printf '%s: %s\n' "${0##*/}" "$*" >&2
  exit 1
}

trap 'printf "%s: failed at line %s (exit %s)\n" "${0##*/}" "$LINENO" "$?" >&2' ERR

# Hex digits from the kernel's random source; safe inside SQL and config files.
random_hex() {
  od -An -N"${1:-24}" -tx1 /dev/urandom | tr -d ' \n'
}

# Runs a command as the checkout owner, with that account's home.
as_owner() {
  runuser -u "$owner" -- env HOME="/home/$owner" "$@"
}

# Whether an S3 object exists. A missing object returns 1; any other answer
# (no permission, no bucket) stops the script, so an unreadable backup is never
# mistaken for no backup.
s3_object_exists() {
  local path="${1#s3://}" error
  if error="$(aws s3api head-object --bucket "${path%%/*}" --key "${path#*/}" 2>&1 >/dev/null)"; then
    return 0
  fi
  if [[ "$error" == *"Not Found"* || "$error" == *"(404)"* ]]; then
    return 1
  fi
  fail "Cannot read $1: $error"
}

# Runs Drush as the web server's account, which owns settings.php.
drush_as_apache() {
  local root="$1"
  shift
  (cd -- "$root" && runuser -u apache -- env HOME=/usr/share/httpd \
    "$root/vendor/bin/drush" --root="$root/web" "$@")
}
