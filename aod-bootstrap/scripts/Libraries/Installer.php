<?php

declare(strict_types=1);

namespace Akp\Libraries;

use Composer\Composer;
use Composer\IO\IOInterface;
use Composer\Package\Package;
use Composer\Util\Filesystem;

/**
 * Puts the lines of the library table into the libraries folder.
 *
 * In two halves, so that nothing served is touched before everything new has
 * arrived: stage() downloads into a folder outside the web root; swap() and
 * prune() then change the libraries folder. What they replace or remove is
 * moved to a holding folder, never deleted.
 *
 * Downloading and unpacking are Composer's own.
 */
final class Installer {

  /**
   * Where lines are downloaded to, relative to the project root.
   */
  private const STAGING = 'libraries-staging';

  /**
   * Where replaced and removed content is kept, relative to the project root.
   */
  private const REMOVED = 'libraries-removed';

  /**
   * Composer's file operations.
   */
  private readonly Filesystem $filesystem;

  /**
   * The absolute path of the staging folder.
   */
  private readonly string $staging;

  /**
   * The absolute path of this run's folder in the holding folder.
   */
  private readonly string $removed;

  /**
   * Constructs the installer.
   *
   * @param \Composer\Composer $composer
   *   The running Composer.
   * @param \Composer\IO\IOInterface $io
   *   Composer's input and output.
   * @param string $root
   *   The project root: the folder that holds composer.json.
   * @param string $folder
   *   The absolute path of the folder the libraries are served from.
   */
  public function __construct(
    private readonly Composer $composer,
    private readonly IOInterface $io,
    private readonly string $root,
    private readonly string $folder,
  ) {
    $this->filesystem = new Filesystem();
    $this->staging = $root . '/' . self::STAGING;
    $this->removed = $root . '/' . self::REMOVED . '/' . date('Ymd-His');
  }

  /**
   * Downloads lines into the staging folder, which is emptied first.
   *
   * Nothing that is served changes.
   *
   * @param \Akp\Libraries\Line[] $lines
   *   The lines to download.
   *
   * @return array<string, \Throwable>
   *   What went wrong, by key, for each line that could not be downloaded or
   *   unpacked. Empty when every line is staged.
   */
  public function stage(array $lines): array {
    $this->discard();
    $manager = $this->composer->getDownloadManager();
    $loop = $this->composer->getLoop();
    // One package object per line: Composer names a download after the object.
    $packages = [];
    foreach ($lines as $line) {
      $packages[$line->key] = $this->package($line);
    }
    $failures = [];
    $failed = static function (Line $line) use (&$failures): \Closure {
      return static function (\Throwable $e) use (&$failures, $line): void {
        $failures[$line->key] = $e;
      };
    };

    $loop->wait(array_map(
      fn (Line $line) => $manager->download($packages[$line->key], $this->download($line))->then(NULL, $failed($line)),
      $lines,
    ));
    $loop->wait(array_map(
      fn (Line $line) => $manager->prepare('install', $packages[$line->key], $this->download($line))
        ->then(fn () => $manager->install($packages[$line->key], $this->download($line)))
        ->then(NULL, $failed($line))
        ->then(fn () => $manager->cleanup('install', $packages[$line->key], $this->download($line))),
      array_filter($lines, static fn (Line $line): bool => !isset($failures[$line->key])),
    ));
    return $failures;
  }

  /**
   * Where a staged line is: a folder, or for a single-file line the file.
   */
  public function staged(Line $line): string {
    return $this->download($line) . ($line->archive() === NULL ? '/' . basename((string) parse_url($line->address(), PHP_URL_PATH)) : '');
  }

  /**
   * Drops what was staged for one line, so that it cannot be put in place.
   */
  public function unstage(Line $line): void {
    $this->filesystem->removeDirectory($this->download($line));
  }

  /**
   * Puts staged lines in the place of what is served, then drops the staging.
   *
   * @param \Akp\Libraries\Line[] $lines
   *   Lines that stage() has staged.
   */
  public function swap(array $lines): void {
    foreach ($lines as $line) {
      $this->retire($line->key);
      // A file that is where one of the key's folders has to be makes way.
      for ($parent = dirname($line->key); $parent !== '.'; $parent = dirname($parent)) {
        if (is_file($this->folder . '/' . $parent)) {
          $this->retire($parent);
        }
      }
      $this->filesystem->ensureDirectoryExists(dirname($this->folder . '/' . $line->key));
      $this->filesystem->rename($this->staged($line), $this->folder . '/' . $line->key);
      $this->io->writeError("  - Library <info>$line->key</info> (<comment>$line->version</comment>) is in place");
    }
    $this->discard();
  }

  /**
   * Drops the staging folder.
   */
  public function discard(): void {
    $this->filesystem->removeDirectory($this->staging);
  }

  /**
   * Moves what the libraries folder should not hold to the holding folder.
   *
   * @param string[] $keys
   *   The keys of the table's lines.
   */
  public function prune(array $keys): void {
    foreach ($this->surplus($keys) as $path) {
      $this->retire($path);
      $this->io->writeError("  - <info>$path</info> is not in the library table: moved to " . self::REMOVED);
    }
  }

  /**
   * What the libraries folder holds that is no line and no Composer package.
   *
   * @param string[] $keys
   *   The keys of the table's lines.
   * @param string $within
   *   A folder that holds lines or packages, relative to the libraries folder
   *   and ending in "/"; the libraries folder itself when empty.
   *
   * @return string[]
   *   Paths relative to the libraries folder.
   */
  public function surplus(array $keys, string $within = ''): array {
    $expected = array_map('strval', [...$keys, ...array_keys($this->packages())]);
    $surplus = [];
    // A fresh clone has no libraries folder yet.
    $names = is_dir($this->folder . '/' . $within) ? array_diff(scandir($this->folder . '/' . $within), ['.', '..']) : [];
    foreach ($names as $name) {
      $path = $within . $name;
      if (in_array($path, $expected, TRUE)) {
        continue;
      }
      $holdsExpected = is_dir($this->folder . '/' . $path)
        && array_filter($expected, static fn (string $key): bool => str_starts_with($key, $path . '/'));
      $surplus = [...$surplus, ...($holdsExpected ? $this->surplus($keys, $path . '/') : [$path])];
    }
    return $surplus;
  }

  /**
   * The Composer packages that are installed in the libraries folder.
   *
   * @return array<string, \Composer\Package\PackageInterface>
   *   The packages, by their path relative to the libraries folder.
   */
  public function packages(): array {
    $manager = $this->composer->getInstallationManager();
    $packages = [];
    foreach ($this->composer->getRepositoryManager()->getLocalRepository()->getCanonicalPackages() as $package) {
      $path = (string) $manager->getInstallPath($package);
      $path = $this->filesystem->normalizePath($this->filesystem->isAbsolutePath($path) ? $path : $this->root . '/' . $path);
      if (str_starts_with($path, $this->folder . '/')) {
        $packages[substr($path, strlen($this->folder) + 1)] = $package;
      }
    }
    return $packages;
  }

  /**
   * Moves something out of the libraries folder into the holding folder.
   *
   * @param string $path
   *   A path relative to the libraries folder; nothing happens when nothing
   *   is there.
   */
  private function retire(string $path): void {
    $from = $this->folder . '/' . $path;
    if (file_exists($from) || is_link($from)) {
      $this->filesystem->ensureDirectoryExists(dirname($this->removed . '/' . $path));
      $this->filesystem->rename($from, $this->removed . '/' . $path);
    }
  }

  /**
   * The folder a line is downloaded into.
   */
  private function download(Line $line): string {
    return $this->staging . '/' . $line->key;
  }

  /**
   * A line as the package object Composer's downloaders work on.
   */
  private function package(Line $line): Package {
    $package = new Package('akp-libraries/' . $line->key, $line->version, $line->version);
    $package->setDistType($line->archive() ?? 'file');
    $package->setDistUrl($line->address());
    return $package;
  }

}
