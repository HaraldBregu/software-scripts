# akp-bootstrap: install the AKP application on Amazon Linux 2023

`bootstrap.sh` installs the application on a fresh EC2 instance from the `composer.json` in this
folder. The instance's user data runs one `curl`, which downloads this folder from GitHub, and the
script does the rest, in this order:

1. The host software: PHP 8.3, MariaDB, Valkey, Apache, Node, GDAL, Composer, Git, the AWS CLI,
   Docker and Claude Code (`install-host.sh`).
2. The Composer files copied from this folder, then `composer install`: Drupal core, the contributed
   modules, Drush, and the browser libraries in `web/libraries` (`build-app.sh`).
3. The custom modules and themes listed in `repos.tsv`, cloned from GitLab (`clone-repos.sh`).

It stops there: no database, no uploaded files, no `settings.php`, no Apache site. The application
is in `/var/www/akp`, owned by `ec2-user`. S3 is not used for the build; it is only for the data
(database and files), which these scripts do not restore.

## 1. Put the scripts on GitHub

Push this folder to a GitHub repository, either as the whole repository or as a folder in one. It
holds no passwords or other secrets, so the repository can be public. Push again after any change:
each new instance downloads the branch as it is then.

`bootstrap.sh` downloads the repository as one archive and keeps only this folder, so a new script
needs no other change. Three settings say where it is:

| Setting | Default | What it is |
|---|---|---|
| `APP_BOOTSTRAP_REPO` | (required) | The repository, `OWNER/NAME` |
| `APP_BOOTSTRAP_REF` | `main` | The branch, tag or commit |
| `APP_BOOTSTRAP_PATH` | the top folder | The folder holding these scripts, for example `akp-bootstrap` |

## 2. Keep the Composer files in this folder

`composer install` needs more than `composer.json`. This folder holds copies of these six from
`composer_json`, and `bootstrap.sh` stops if one is missing:

| Item | What Composer does with it |
|---|---|
| `composer.json`, `composer.lock` | The packages and their exact versions |
| `libraries.lock.json` | The checksums of the browser libraries in `web/libraries` |
| `robots-additions.txt` | Appended to `web/robots.txt` |
| `patches/` | The patches applied to contributed modules |
| `scripts/Libraries/` | The code that installs `web/libraries` during `composer install` |

When `composer_json` changes, copy them again from a checkout of it, then push:

```bash
cp composer.json composer.lock libraries.lock.json robots-additions.txt /path/to/akp-bootstrap/
rm -rf /path/to/akp-bootstrap/patches /path/to/akp-bootstrap/scripts/Libraries
mkdir -p /path/to/akp-bootstrap/scripts
cp -r patches /path/to/akp-bootstrap/
cp -r scripts/Libraries /path/to/akp-bootstrap/scripts/
```

## 3. Launch the instance

- **Image:** Amazon Linux 2023.
- **Size:** at least 4 GB of memory (for example `t3.medium`) and 30 GB of disk. A 2 GB swap file is
  added on small instances.
- **Advanced details → User data** (scripts in `akp-bootstrap/` on branch `main`):

```bash
#!/bin/bash
export APP_BOOTSTRAP_REPO=my-account/my-repo
export APP_BOOTSTRAP_PATH=akp-bootstrap
curl -fsSL "https://raw.githubusercontent.com/$APP_BOOTSTRAP_REPO/main/$APP_BOOTSTRAP_PATH/bootstrap.sh" | bash
```

For scripts at the top of the repository, leave out `APP_BOOTSTRAP_PATH` and its part of the
address. For another branch or tag, set `APP_BOOTSTRAP_REF` and use the same name in the address.
To check the address, open it in a browser: it should show the script.

**A private repository:** make a fine-grained GitHub token with read-only access to that
repository's contents, and send it with both downloads:

```bash
#!/bin/bash
export APP_BOOTSTRAP_REPO=my-account/my-repo
export APP_BOOTSTRAP_PATH=akp-bootstrap
export APP_GITHUB_TOKEN=github_pat_...
curl -fsSL -H "Authorization: Bearer $APP_GITHUB_TOKEN" \
  "https://raw.githubusercontent.com/$APP_BOOTSTRAP_REPO/main/$APP_BOOTSTRAP_PATH/bootstrap.sh" | bash
```

User data can be read by anyone who may describe the instance and by any process on it, so the token
should be read-only, for that one repository, and short-lived.

## 4. Follow it

Connect over SSH as `ec2-user` and run `sudo tail -f /var/log/akp-bootstrap.log`. It takes about
10–20 minutes, most of it packages, `composer install` and the clones. It is finished when the log
ends with `The application is installed in /var/www/akp.`

## Run it again

If a step fails, fix the cause and run it again over SSH:

```bash
sudo bash /opt/akp-bootstrap/bootstrap.sh
```

Every step can run again: the Composer files are copied again, and repositories already cloned are
kept. That runs the folder already on the instance; to take a newer push, run the `curl` line
again. The folder's Composer files always replace those in the project folder, so keep them in step
with `composer_json`: older copies would make the next `composer install` go back to older packages. `--project-dir DIR` puts the application elsewhere; `--help` lists the options.

`repos.tsv` lists the custom repositories and the branch each is cloned at (columns separated by
tabs). Add a line there when a new custom module or theme gets its own repository. A branch must be
on GitLab to be cloned. The clones are partial, because some histories hold gigabytes of old files:
git fetches an old file version the first time something needs it, such as `git log -p`.

## What each script does

| Script | Runs as | Does |
|---|---|---|
| `bootstrap.sh` | root | Downloads this folder from GitHub when run through `curl`, runs `install-host.sh`, copies the Composer files, then runs the two below |
| `install-host.sh` | root | Packages (PHP 8.3, MariaDB 12.3, Valkey, Apache, mod_ssl, certbot, Node 24, GDAL, AWS CLI, Docker), swap, Composer, the GIS Python environment, Claude Code |
| `build-app.sh` | ec2-user | `composer install`, checks the browser libraries, Drush |
| `clone-repos.sh` | ec2-user | Clones each repository in `repos.tsv` at its branch |

Not run by `bootstrap.sh`, kept for setting up a running site later:

| Script | Does |
|---|---|
| `install-site.sh` | Database, cache password, `settings.php`, Apache, HTTPS, a restore from S3 or a new Drupal install, an hourly backup |
| `restore-data.sh` | Loads a database dump and the files from an S3 backup or an unpacked site bundle |
| `backup.sh` | The hourly backup of the database and files to S3 |
| `export-site.sh` | On a running site's server: writes one private archive of the database, files, configuration and unpushed commits |
