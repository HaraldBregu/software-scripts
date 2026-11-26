#!/bin/bash
# Turns a built checkout into a running site: database, cache, settings.php,
# Apache, HTTPS, the database and files from the S3 backup (or a new Drupal
# install when there is none), and the hourly backup. Run as root after
# build-app.sh. Safe to run again: a database that already has tables is kept
# and only gets Drupal's database updates.
#
# Usage: install-site.sh PROJECT_DIR [--domain NAME]... [--email ADDRESS]
#                        [--backup-url s3://BUCKET/PREFIX] [--bundle DIR]
#   --domain NAME    a host name the site answers to; the first is the main one.
#   --email ADDRESS  the admin account's address; with --domain, also gets a
#                    Let's Encrypt certificate.
#   --backup-url     where backup.sh keeps the backups: restored from first,
#                    then written to every hour.
#   --bundle DIR     an unpacked export-site.sh archive: the database and files
#                    are restored from it instead of the backup.
# The passwords it makes, the admin's included, are kept in /root/akp-site.env
# (root only).

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"
[[ $# -ge 1 && -r "$1/composer.json" ]] || fail 'The first argument must be the composer_json checkout.'
root="$(cd -- "$1" && pwd -P)"
shift

domains=()
email=
backup_url=
bundle=
while (( $# )); do
  case "$1" in
    --domain|--email|--backup-url|--bundle)
      [[ $# -ge 2 && -n "$2" ]] || fail "$1 requires a value."
      case "$1" in
        --domain) domains+=("$2") ;;
        --email) email="$2" ;;
        --backup-url) backup_url="${2%/}" ;;
        --bundle) bundle="${2%/}" ;;
      esac
      shift
      ;;
    *) fail "Unknown option $1." ;;
  esac
  shift
done
[[ $EUID == 0 ]] || fail 'Run as root.'
[[ -x "$root/vendor/bin/drush" ]] || fail 'Run build-app.sh first.'
for domain in "${domains[@]}"; do
  [[ "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Not a host name: $domain"
done
[[ -z "$backup_url" || "$backup_url" =~ ^s3://[a-z0-9.-]+(/[^[:space:]]*)?$ ]] ||
  fail "--backup-url must be s3://BUCKET or s3://BUCKET/PREFIX: $backup_url"

# Secrets: made once, kept for later runs.
secrets=/root/akp-site.env
if [[ -r "$secrets" ]]; then
  # shellcheck source=/dev/null
  . "$secrets"
fi
DB_NAME="${DB_NAME:-akp}"
DB_USER="${DB_USER:-akp}"
DB_PASSWORD="${DB_PASSWORD:-$(random_hex 24)}"
CACHE_PASSWORD="${CACHE_PASSWORD:-$(random_hex 24)}"
HASH_SALT="${HASH_SALT:-$(random_hex 48)}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(random_hex 12)}"
(
  umask 077
  printf 'DB_NAME=%q\nDB_USER=%q\nDB_PASSWORD=%q\nCACHE_PASSWORD=%q\nHASH_SALT=%q\nADMIN_PASSWORD=%q\n' \
    "$DB_NAME" "$DB_USER" "$DB_PASSWORD" "$CACHE_PASSWORD" "$HASH_SALT" "$ADMIN_PASSWORD" > "$secrets"
)

log 'Preparing the database.'
mariadb <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASSWORD';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
SQL

log 'Starting the Valkey cache with a password.'
cache_conf=/etc/valkey/akp.conf
(umask 027; printf 'requirepass %s\n' "$CACHE_PASSWORD" > "$cache_conf")
chown root:valkey "$cache_conf"
grep -qxF "include $cache_conf" /etc/valkey/valkey.conf ||
  printf '\ninclude %s\n' "$cache_conf" >> /etc/valkey/valkey.conf
systemctl enable valkey
systemctl restart valkey
# settings.php sends every cache to Valkey, so Drupal cannot start without it.
[[ "$(VALKEYCLI_AUTH="$CACHE_PASSWORD" valkey-cli ping 2>&1)" == PONG ]] ||
  fail 'Valkey does not answer with its password; see journalctl -u valkey.'

log 'Writing settings.php.'
site="$root/web/sites/default"
settings_tmp="$(mktemp)"
trap 'rm -f -- "$settings_tmp"' EXIT
{
  cat -- "$site/default.settings.php"
  APP_DB_NAME="$DB_NAME" APP_DB_USER="$DB_USER" APP_DB_PASSWORD="$DB_PASSWORD" \
    APP_HASH_SALT="$HASH_SALT" APP_CACHE_PASSWORD="$CACHE_PASSWORD" \
    php "$bootstrap_dir/lib/settings.php" "${domains[@]}"
} > "$settings_tmp"
install -m 0440 -o apache -g apache "$settings_tmp" "$site/settings.php"
[[ -e "$site/services.yml" ]] ||
  install -m 0440 -o apache -g apache "$site/default.services.yml" "$site/services.yml"

log 'Preparing the file folders.'
files_dir="$site/files"
private_dir="$root/private_files"
install -d -o "$owner" -m 0755 -- "$root/config" "$root/config/sync"
# Drupal (as apache) cannot write the sync folder's .htaccess, so write it here.
(cd -- "$root" && as_owner php -r 'require "vendor/autoload.php";
  Drupal\Component\FileSecurity\FileSecurity::writeHtaccess("config/sync");')
install -d -o apache -g apache -m 0775 -- "$files_dir" "$private_dir"

log 'Configuring Apache.'
{
  printf 'DocumentRoot "%s/web"\n' "$root"
  printf '<Directory "%s/web">\n' "$root"
  printf '    Options -Indexes +FollowSymLinks\n    AllowOverride All\n    Require all granted\n</Directory>\n'
  if (( ${#domains[@]} )); then
    printf '<VirtualHost *:80>\n    ServerName %s\n' "${domains[0]}"
    for domain in "${domains[@]:1}"; do
      printf '    ServerAlias %s\n' "$domain"
    done
    printf '    DocumentRoot "%s/web"\n</VirtualHost>\n' "$root"
  fi
} > /etc/httpd/conf.d/akp.conf
httpd -t

if [[ -n "$bundle" ]]; then
  bash "$bootstrap_dir/restore-data.sh" "$root" "$bundle"
elif [[ -n "$backup_url" ]]; then
  bash "$bootstrap_dir/restore-data.sh" "$root" "$backup_url"
fi

installed=false
table_count="$(mariadb -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$DB_NAME'")"
if (( table_count == 0 )); then
  log 'Installing Drupal.'
  install_args=(site:install standard --yes --quiet --account-name=admin "--account-pass=$ADMIN_PASSWORD")
  [[ -z "$email" ]] || install_args+=("--account-mail=$email" "--site-mail=$email")
  drush_as_apache "$root" "${install_args[@]}"
  installed=true
else
  log 'Running Drupal database updates.'
  drush_as_apache "$root" updatedb --yes
fi
drush_as_apache "$root" cache:rebuild
[[ "$(drush_as_apache "$root" status --field=bootstrap)" == Successful ]] ||
  fail 'Drupal does not start; see the Apache and PHP-FPM error logs.'

systemctl enable --now httpd
systemctl reload httpd

scheme=http
if (( ${#domains[@]} )) && [[ -n "$email" ]]; then
  log "Requesting a certificate for ${domains[*]}."
  certbot_args=(--apache --non-interactive --agree-tos --redirect -m "$email")
  for domain in "${domains[@]}"; do
    certbot_args+=(-d "$domain")
  done
  if certbot "${certbot_args[@]}"; then
    scheme=https
    systemctl enable --now certbot-renew.timer
  else
    warn "No certificate yet: point the domain's DNS at this instance and open port 80, then run: certbot ${certbot_args[*]}"
  fi
fi

if [[ -n "$backup_url" ]]; then
  log 'Setting up the hourly backup to S3.'
  (umask 077; printf 'APP_BACKUP_URL=%q\nAPP_PROJECT_DIR=%q\n' "$backup_url" "$root" > /etc/app-backup.env)
  cat > /etc/cron.d/app-backup <<CRON
# Backs up the database and the files to $backup_url every hour.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin
0 * * * * root bash $bootstrap_dir/backup.sh >> /var/log/app-backup.log 2>&1
CRON
  cat > /etc/logrotate.d/app-backup <<'ROTATE'
/var/log/app-backup.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
ROTATE
  systemctl enable --now crond
  # A first backup now proves the instance may write to the bucket.
  bash "$bootstrap_dir/backup.sh" ||
    fail "The first backup failed: the instance role needs s3:PutObject on $backup_url/*."
fi

# Prefer the public EC2 DNS name. IMDS can be disabled or the instance private.
public_address() {
  local metadata=http://169.254.169.254/latest token key address
  local -a request=(curl --noproxy '*' -fs --max-time 2)
  if token="$("${request[@]}" -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' "$metadata/api/token")"; then
    for key in public-hostname public-ipv4; do
      if address="$("${request[@]}" -H "X-aws-ec2-metadata-token: $token" "$metadata/meta-data/$key")" &&
        [[ -n "$address" ]]; then
        printf '%s\n' "$address"
        return
      fi
    done
  fi
  warn 'Public EC2 address unavailable from instance metadata. Using the local hostname.'
  hostname -f
}
address="${domains[0]:-$(public_address)}"
port=80
[[ "$scheme" == http ]] || port=443
url="$scheme://$address/"
# Exercise Apache and PHP-FPM using the browser hostname, even on a private subnet.
status="$(curl --noproxy '*' --silent --show-error --output /dev/null --write-out '%{http_code}' \
  --max-time 30 --resolve "$address:$port:127.0.0.1" "$url")"
[[ "$status" == 2?? || "$status" == 3?? ]] ||
  fail "Apache returned HTTP $status for $url. Check the Apache and PHP-FPM logs."
printf '\nThe site is running at %s\n' "$url"
if "$installed"; then
  printf 'Log in as admin; the password is ADMIN_PASSWORD in %s.\n' "$secrets"
else
  printf 'The existing Drupal accounts and passwords were kept.\n'
fi
[[ -z "$backup_url" ]] || printf 'Backups go to %s every hour; the log is /var/log/app-backup.log.\n' "$backup_url"
