#!/bin/bash
# Installs the host software on Amazon Linux 2023: PHP 8.3, MariaDB, Valkey,
# Apache with HTTPS support, Node, GDAL, Composer and Claude Code. Run as root.
# Safe to run again.

bootstrap_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/common.sh
. "$bootstrap_dir/lib/common.sh"

[[ $EUID == 0 ]] || fail 'Run as root.'
# shellcheck source=/dev/null
. /etc/os-release
[[ "${ID:-}" == amzn && "${VERSION_ID:-}" == 2023 ]] ||
  fail 'The host installer requires Amazon Linux 2023.'
id "$owner" >/dev/null || fail "The account $owner is missing."

work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT

log 'Installing Amazon Linux packages.'
dnf -y install \
  awscli-2 bubblewrap ca-certificates certbot docker file git gzip httpd \
  mariadb123 mariadb123-server mod_ssl nodejs24 nodejs24-npm patch \
  php8.3-cli php8.3-common php8.3-fpm php8.3-gd php8.3-intl php8.3-mbstring \
  php8.3-mysqlnd php8.3-opcache php8.3-pdo php8.3-pecl-apcu php8.3-pecl-redis6 \
  php8.3-pgsql php8.3-process php8.3-xml php8.3-zip \
  gdal310 python3-gdal310 python3-pip postgresql16 python3-certbot-apache \
  ImageMagick cronie logrotate poppler-utils rsync spal-release tar unzip valkey zip
# mod_ssl's self-signed certificate is made on httpd's first start, but
# install-site.sh checks the configuration before that; make it now.
[[ -s /etc/pki/tls/certs/localhost.crt ]] || /usr/libexec/httpd-ssl-gencerts
alternatives --set node /usr/bin/node-24
node --version
npm --version
php -r 'exit(PHP_MAJOR_VERSION === 8 && PHP_MINOR_VERSION === 3 ? 0 : 1);'

# Composer, PHP and MariaDB need more memory than a small instance has.
if [[ -z "$(swapon --show --noheadings)" ]] &&
  (( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) < 8 * 1024 * 1024 )); then
  log 'Adding a 2 GB swap file.'
  [[ -e /swapfile ]] || { fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile; }
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || printf '/swapfile none swap defaults 0 0\n' >> /etc/fstab
fi

log 'Installing Composer and the GIS Python environment.'
curl_options=(--fail --silent --show-error --location --retry 3 --proto '=https')
if [[ ! -x /usr/local/bin/composer ]]; then
  curl "${curl_options[@]}" -o "$work_dir/composer-setup.php" https://getcomposer.org/installer
  signature="$(curl "${curl_options[@]}" https://composer.github.io/installer.sig)"
  printf '%s  %s\n' "$signature" "$work_dir/composer-setup.php" | sha384sum --check --status
  php "$work_dir/composer-setup.php" --2 --install-dir="$work_dir" --filename=composer
  install -m 0755 "$work_dir/composer" /usr/local/bin/composer
fi
/usr/local/bin/composer --version --no-plugins --no-interaction
python3 -m venv --system-site-packages /opt/akp-gis
/opt/akp-gis/bin/python -m pip install --disable-pip-version-check --only-binary=:all: \
  'numpy<2' 'matplotlib>=3.9,<3.10'
/opt/akp-gis/bin/python -c 'from osgeo import gdal_array; import matplotlib'
ogr2ogr --version

log "Installing Claude Code for $owner."
runuser -u "$owner" -- env HOME="/home/$owner" /bin/bash -s <<'USER_INSTALL'
set -euo pipefail
cd ~
if [[ ! -x ~/.local/bin/claude ]]; then
  curl -fsSL --retry 3 --proto '=https' https://claude.ai/install.sh | bash -s stable
fi
~/.local/bin/claude --version
USER_INSTALL

log 'Starting MariaDB, PHP-FPM and Docker.'
cat >/etc/my.cnf.d/zz-akp-local.cnf <<'MARIADB'
[mysqld]
bind-address=127.0.0.1
MARIADB
systemctl enable --now mariadb php-fpm docker
mariadb-admin ping
php-fpm --test
printf 'Host software is ready.\n'
