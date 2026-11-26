# akp-bootstrap: a new AKP server on Amazon Linux 2023

These scripts build a site from GitLab on a fresh EC2 instance. The instance's user data runs one
`curl`, and the scripts do the rest, in this order:

1. The host software (PHP 8.3, MariaDB, Valkey, Apache, Node, GDAL, Composer, cron).
2. A clone of `https://gitlab.com/biopama-devs/composer_json.git` into `/var/www/akp`.
3. Clones of the custom modules and themes listed in `repos.tsv`.
4. `composer install`: Drupal core, the contributed modules, Drush, and the browser libraries in
   `web/libraries`.
5. Apache and HTTPS.
6. With `APP_BACKUP_URL`: the database from the S3 backup, then the public and private files.
   Without a backup there (or without `APP_BACKUP_URL`): a new, empty Drupal install with an admin
   account.
7. With `APP_BACKUP_URL`: a cron job that backs up the database and the files to S3 every hour, and a
   first backup straight away.

## The short way: code from a composer.json in S3

`build-from-s3.sh` builds the code without cloning `composer_json`. Put these in one S3 folder,
copied from a checkout of `composer_json`; `composer install` needs all of them, not only
`composer.json`:

```bash
aws s3 sync . s3://my-private-bucket/akp-composer/ --exclude '*' \
  --include composer.json --include composer.lock --include libraries.lock.json \
  --include robots-additions.txt --include 'patches/*' --include 'scripts/Libraries/*'
```

**On a new EC2 instance, the only thing to run** is this, as the instance's user data (or as root
over SSH). It downloads these scripts, installs the host software, downloads the Composer files,
runs `composer install`, clones the custom modules and themes, then sets up the database, Apache and
HTTPS. The instance role needs `s3:ListBucket` on the bucket and `s3:GetObject` on the folder (as in
the Backups policy example):

```bash
#!/bin/bash
export APP_BOOTSTRAP_URL=https://my-bucket-name.s3.amazonaws.com/akp-bootstrap
export APP_COMPOSER_URL=s3://my-private-bucket/akp-composer
export APP_DOMAIN="example.org"
export APP_EMAIL="you@example.org"
curl -fsSL "$APP_BOOTSTRAP_URL/ec2-bootstrap.sh" | bash
```

Add `APP_BACKUP_URL` to restore a database and files from S3 (see "Backups"); without it a new, empty
Drupal site is installed. Follow it with `sudo tail -f /var/log/akp-bootstrap.log`.

The code step alone, on a host already prepared by `install-host.sh`:

```bash
sudo bash /opt/akp-bootstrap/build-from-s3.sh s3://my-private-bucket/akp-composer /var/www/akp
```

It downloads the files, runs `composer install` (core, contrib, Drush, `web/libraries`), then clones
the custom modules and themes in `repos.tsv`. The database, `settings.php` and Apache come after, from
`install-site.sh`. A branch that is not on GitLab cannot be cloned: push it first, or put it in
`repos.tsv` only once it is there.

## 1. Upload the folder to S3

From the folder that holds `akp-bootstrap/`:

```bash
aws s3 cp akp-bootstrap/ s3://my-bucket-name/akp-bootstrap/ --recursive
```

Upload the whole folder again after any change, so every file stays in step.

## 2. Let curl read it

`curl` has no AWS login, so the files must be public. They hold no passwords or other secrets. In the
S3 console, open the bucket, then **Permissions**:

1. Under **Block public access**, allow public bucket policies.
2. Under **Bucket policy**, add this. It opens only the `akp-bootstrap/` folder, not the rest of the
   bucket:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow", "Principal": "*", "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::my-bucket-name/akp-bootstrap/*"
  }]
}
```

To check, open `https://my-bucket-name.s3.amazonaws.com/akp-bootstrap/README.md` in a browser: it
should show this file. If the bucket is not in `us-east-1` and that address fails, use the regional
one, for example `https://my-bucket-name.s3.eu-north-1.amazonaws.com/akp-bootstrap`.

## 3. Launch the instance

- **Image:** Amazon Linux 2023.
- **Size:** at least 4 GB of memory (for example `t3.medium`) and 30 GB of disk. A 2 GB swap file is
  added on small instances.
- **Security group:** ports 22, 80 and 443.
- **IAM instance profile** (needed for backups): a role that may read and write the backup location.
  For `s3://my-backup-bucket/site`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::my-backup-bucket" },
    { "Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject"],
      "Resource": "arn:aws:s3:::my-backup-bucket/site/*" }
  ]
}
```

- **Advanced details → User data:**

```bash
#!/bin/bash
export APP_BOOTSTRAP_URL=https://my-bucket-name.s3.amazonaws.com/akp-bootstrap
export APP_DOMAIN="example.org"
export APP_EMAIL="you@example.org"
export APP_BACKUP_URL=s3://my-backup-bucket/site
curl -fsSL "$APP_BOOTSTRAP_URL/ec2-bootstrap.sh" | bash
```

Only `APP_BOOTSTRAP_URL` is required; delete the lines you don't need. The settings:

| Setting | Required | What it is |
|---|---|---|
| `APP_BOOTSTRAP_URL` | yes | The S3 folder holding these scripts: `https://…` (public) or `s3://…` (private, see below) |
| `APP_DOMAIN` | no | The site's address. Several names are separated by spaces: `"example.org www.example.org"`. The site answers only to these names |
| `APP_EMAIL` | no | The admin account's e-mail. With `APP_DOMAIN`, also gets a free Let's Encrypt certificate for HTTPS |
| `APP_BACKUP_URL` | no | Where the backups live, `s3://bucket/prefix`. The site is restored from there, then backed up there every hour (see "Backups") |
| `APP_COMPOSER_URL` | no | The S3 folder with `composer.json` and its companions (see "The short way"): used instead of cloning `composer_json` |
| `APP_BUNDLE` | no | A site bundle from `export-site.sh`, `s3://…` or a path on the instance: the site is rebuilt from it (see "Move a site with a bundle") |
| `APP_BRANCH` | no | The branch of `composer_json` to clone (default `main`) |
| `APP_PROJECT_DIR` | no | Where the site goes (default `/var/www/akp`) |

With a domain, point its DNS at the instance's public address as soon as you know it: the
certificate step needs it. If DNS isn't ready in time, the site still installs and the log shows the
`certbot` command to run later. Without a domain, the site works at `https://<public IP>/` with a
browser warning, because the certificate is self-signed.

**A private bucket instead:** skip step 2, give the instance an IAM role with `s3:GetObject` on
`arn:aws:s3:::my-bucket-name/akp-bootstrap/*`, and use this user data:

```bash
#!/bin/bash
export APP_BOOTSTRAP_URL=s3://my-bucket-name/akp-bootstrap
export APP_DOMAIN="example.org"
export APP_EMAIL="you@example.org"
command -v aws >/dev/null || dnf -y install awscli-2
aws s3 cp "$APP_BOOTSTRAP_URL/ec2-bootstrap.sh" - | bash
```

## 4. Follow it and log in

Connect over SSH as `ec2-user` and run:

```bash
sudo tail -f /var/log/akp-bootstrap.log
```

It takes about 15–30 minutes, most of it packages, clones, `composer install` and the restore. It is
finished when the log ends with `The site is running at https://…`.

- **Restored from a backup:** log in with the accounts and passwords of the restored site.
- **New site:** log in as `admin`; the password is in `sudo grep ADMIN_PASSWORD /root/akp-site.env`.

Login works only over `https://`: the session cookie is marked secure.

## Backups

With `APP_BACKUP_URL=s3://my-backup-bucket/site`, cron runs `backup.sh` at the start of every hour and
writes:

| In S3 | What |
|---|---|
| `site/db/latest.sql.gz` | The newest database dump. A new instance restores this one |
| `site/db/history/YYYY/MM/DD/HHMM.sql.gz` | Every hourly dump, to go back further |
| `site/files/` | The public files (`web/sites/default/files`), without the folders Drupal rebuilds (`css`, `js`, `php`, `styles`) |
| `site/private/` | The private files (`private_files`) |

- The dumps leave out the cache, session and log tables.
- Only new and changed files are sent each hour. A file deleted on the site stays in S3.
- The hourly dumps pile up: add an S3 lifecycle rule on the prefix `site/db/history/` that expires
  them, for example after 30 days.
- The log is `/var/log/app-backup.log`. To back up now: `sudo bash /opt/akp-bootstrap/backup.sh`.

The restore on a new instance is careful:

- The database is loaded only into an empty database, and each files folder only when it is empty, so
  running the script again never overwrites a working site.
- If the bucket is missing or the instance may not read it, the script stops rather than installing an
  empty site. An empty site's hourly backup would otherwise replace `latest.sql.gz`.
- If there is no `db/latest.sql.gz` yet, a new site is installed and its backups start there.

### Move a site with a bundle

A bundle is one archive, made on the running site's server, that holds what GitLab and Composer cannot
give a new server:

- the commit of `composer_json`, and each custom repository's branch and commit;
- the commits a repository has that GitLab lacks (a branch never pushed), as git bundles;
- custom folders that are no repository (such as `akp_tutorials`), and the files in `web/` that
  neither Composer nor its scaffold writes (the site's `.htaccess`, `images/`, the energy tool files);
- `config/sync`, the database, the public files and the private files.

It holds the database and the private files: keep it private, never in the public `akp-bootstrap/`
folder. On the running site's server, from its project folder:

```bash
sudo bash akp-bootstrap/export-site.sh "$PWD"
```

It fetches every repository first, so it knows what GitLab has; it stops when a repository has
uncommitted changes, and writes
`/var/tmp/akp-site-bundle-YYYYMMDD-HHMM.tar` (`--out FILE` for another place). Copy it to a private
bucket, or with `scp` to the new instance, then add one line to the user data:

```bash
export APP_BUNDLE=s3://my-private-bucket/akp-site-bundle-20261126-0900.tar
```

The instance role then needs `s3:GetObject` on that object. For an archive copied to the instance, run
the script over SSH with `--bundle /path/to/the.tar`. With a bundle, `composer_json` is cloned at the
bundle's branch and commit, and `--branch` is not used.

The new server clones every repository at its recorded commit, copies the bundle's code and
configuration, runs `composer install`, and restores the database and files from the bundle. With
`APP_BACKUP_URL` as well, the hourly backups then go there. A new `settings.php` is written (new
database and cache passwords, a new hash salt); the old server's is not carried. The unpacked bundle
is deleted when the run succeeds.

A branch that came from the bundle (never pushed) has no upstream on the new server: push it from
there with `git push -u origin BRANCH` when it should go to GitLab.

### Start from an existing site's S3 backup

To move a running site, put its data where the restore looks for it, from that site's server (with
the AWS CLI and write access to the bucket), in the site's project folder:

```bash
sudo -u apache vendor/bin/drush sql:dump --structure-tables-list='cache,cache_*,sessions,watchdog' \
  | gzip > /tmp/latest.sql.gz
aws s3 cp /tmp/latest.sql.gz s3://my-backup-bucket/site/db/latest.sql.gz
aws s3 sync web/sites/default/files/ s3://my-backup-bucket/site/files/ \
  --exclude 'css/*' --exclude 'js/*' --exclude 'php/*' --exclude 'styles/*'
aws s3 sync private_files/ s3://my-backup-bucket/site/private/
rm /tmp/latest.sql.gz
```

The new instance then restores that site. Its modules and themes must all be in `repos.tsv`.

## Run it again

If a step fails, fix the cause and run the script again over SSH, with the same settings as the first
run: without them it drops the domain from Apache and from Drupal's trusted host names.

```bash
sudo APP_DOMAIN="example.org" APP_EMAIL="you@example.org" APP_BACKUP_URL=s3://my-backup-bucket/site \
  bash /opt/akp-bootstrap/ec2-bootstrap.sh
```

Every step can run again: repositories already cloned are kept, and a database that already has tables
is kept and gets `drush updatedb`. `settings.php` is rewritten from `/root/akp-site.env`, which holds the
passwords made on the first run (root only).

The same settings also work as options: `--domain`, `--email`, `--backup-url`, `--branch`,
`--project-dir`, `--composer-url`, `--bundle`, and
`--with-npm` to install the npm lint tooling. `bash /opt/akp-bootstrap/ec2-bootstrap.sh --help` lists
them.

## What each script does

| Script | Runs as | Does |
|---|---|---|
| `ec2-bootstrap.sh` | root | Downloads the rest of the folder into `/opt/akp-bootstrap` when run through `curl`, clones `composer_json`, then runs the others in order |
| `install-host.sh` | root | Packages (PHP 8.3, MariaDB 12.3, Valkey, Apache, mod_ssl, certbot, Node 24, GDAL), swap, Composer, the GIS Python environment, Claude Code |
| `clone-repos.sh` | ec2-user | Clones each repository in `repos.tsv` at its branch, or a bundle's repositories at their commits, then the bundle's code and configuration |
| `build-app.sh` | ec2-user | `composer install`, checks the browser libraries, Drush |
| `install-site.sh` | root | Database, Valkey with a password, `settings.php`, Apache, HTTPS, the restore, `drush site:install` when nothing was restored (else `drush updatedb`), the hourly cron job |
| `restore-data.sh` | root | Loads `db/latest.sql.gz` into an empty database and the files into empty folders, from S3 or a bundle |
| `build-from-s3.sh` | root | Downloads the Composer files from S3, `composer install`, then clones `repos.tsv` |
| `export-site.sh` | root | Runs on the old server: writes the site bundle |
| `backup.sh` | root (cron) | The hourly backup: database dump, files and private files to S3 |

The three step scripts take the project folder as their first argument, so each can run on its own,
for example `sudo -u ec2-user bash /opt/akp-bootstrap/clone-repos.sh /var/www/akp`.

`repos.tsv` lists the custom repositories and the branch each is cloned at (columns separated by
tabs). Add a line there when a new custom module or theme gets its own repository.

The repositories are partial clones, because some histories hold gigabytes of old files: git fetches
an old file version from GitLab the first time something needs it, such as `git log -p`.

## On the new server

- The site is in `/var/www/akp`, owned by `ec2-user`; the uploaded files are in `web/sites/default/files`
  and `private_files`, owned by `apache`.
- `settings.php` and `services.yml` belong to `apache` and only it can read them, so run Drush as
  `sudo -u apache vendor/bin/drush` from `/var/www/akp`.
- The passwords (database, cache, admin) are in `/root/akp-site.env`.
- The backup settings are in `/etc/app-backup.env`, the cron job in `/etc/cron.d/app-backup`.

## Not done by these scripts

- On a new site (nothing restored): switching on the custom modules and themes, and the content.
- Mail sending and monitoring.
- Docker is installed and started but runs nothing yet; it was in the first version of the host setup.
