<?php

declare(strict_types=1);

namespace Akp\Libraries;

use Composer\Factory;
use Composer\Json\JsonManipulator;
use Composer\Script\Event;

/**
 * The library table's commands, as Composer calls them.
 *
 * The "scripts" of composer.json name these methods: fetch() before every
 * install and update and apply() after it; outdated(), update() and check()
 * as "composer libraries:outdated", ":update" and ":check".
 */
final class ComposerCommands {

  /**
   * The lines fetch() has staged in this run; NULL until it has run.
   *
   * @var \Akp\Libraries\Line[]|null
   */
  private static ?array $staged = NULL;

  /**
   * What this run could not put in place, and why, by line key.
   *
   * @var array<string, string>
   */
  private static array $skipped = [];

  /**
   * Before Composer changes anything: fetches and verifies what is missing.
   *
   * Every line that is not served as recorded is downloaded to the staging
   * folder and compared with libraries.lock.json. A line that cannot be
   * fetched, or that arrives as something other than what was recorded, is
   * left as it is served and named: a library is never a reason to stop a
   * server's install, and nothing unverified is ever put in place. The
   * strict commands are "composer libraries:check" and ":update".
   */
  public static function fetch(Event $event): void {
    self::$staged = [];
    self::$skipped = [];
    // This half runs unattended on every server: whatever goes wrong with
    // the libraries, Composer goes on with its own work.
    try {
      [$table, $installer] = self::open($event);
      $unrecorded = $table->unrecorded();
      $lines = array_diff_key(self::outOfStep($table, $installer), $unrecorded);
      if ($lines) {
        $event->getIO()->writeError('<info>Fetching ' . count($lines) . ' of ' . count($table->lines) . ' libraries</info>');
      }
      $problems = self::stageAndVerify($table, $installer, $lines);
      foreach (array_intersect_key($lines, $problems) as $line) {
        $installer->unstage($line);
      }
      self::$staged = array_diff_key($lines, $problems);
      self::$skipped = $problems + array_map(
        static fn (Line $line): string => 'libraries.lock.json does not record it as composer.json has it (composer libraries:update)',
        $unrecorded,
      );
    }
    catch (\Throwable $e) {
      self::$skipped = ['every library' => $e->getMessage()];
    }
    self::reportSkipped($event);
  }

  /**
   * After Composer has done its own work: swaps in what fetch() staged.
   *
   * Then moves whatever the libraries folder holds that is neither a line nor
   * a Composer package to the holding folder. Like fetch(), it never fails
   * the run: what could not be put in place is named.
   */
  public static function apply(Event $event): void {
    $staged = self::$staged ?? throw new \LogicException('Nothing was fetched in this run. The libraries are put in place by "composer install" and "composer update", not by this script alone.');
    self::$staged = NULL;
    try {
      [$table, $installer] = self::open($event);
      $installer->swap($staged);
      $installer->prune(array_keys($table->lines));
    }
    catch (\Throwable $e) {
      self::$skipped += ['putting the libraries in place' => $e->getMessage()];
    }
    self::reportSkipped($event);
    self::$skipped = [];
  }

  /**
   * Lists every library: its version, what is newer, who asks for it.
   */
  public static function outdated(Event $event): void {
    [$table, $installer, $root] = self::open($event);
    $io = $event->getIO();
    $newest = self::newestVersion($event);
    $asked = ModuleLists::read($root);

    $lines = $table->lines;
    uasort($lines, static fn (Line $a, Line $b): int => [$a->set ?? '', $a->key] <=> [$b->set ?? '', $b->key]);
    $rows = [['Library', 'Version', 'In its major', 'Newest', 'Asked for', 'On hold']];
    $unanswered = [];
    $set = NULL;
    foreach ($lines as $line) {
      if ($line->set !== $set) {
        $set = $line->set;
        $rows[] = ["Set \"$set\", updated together:"];
      }
      // A registry that does not answer leaves a gap in the list, not no list.
      try {
        $versions = [$newest->newestInMajor($line) ?? '-', $newest->newest($line)];
      }
      catch (\RuntimeException | \JsonException $e) {
        $versions = ['?', '?'];
        $unanswered[$line->key] = $e->getMessage();
      }
      $rows[] = [
        ($line->set !== NULL ? '  ' : '') . $line->key,
        $line->version,
        ...$versions,
        self::askedFor($asked[$line->key] ?? []),
        $line->hold ?? '',
      ];
    }
    $io->write(self::columns($rows));

    $packages = $installer->packages();
    if ($packages) {
      $io->write(['', 'Composer packages in the libraries folder, which move with their module:']);
      $io->write(self::columns(array_map(
        static fn (string $folder): array => [
          '  ' . $folder,
          $packages[$folder]->getPrettyVersion(),
          $packages[$folder]->getPrettyName(),
          self::askedFor($asked[$folder] ?? []),
        ],
        array_map('strval', array_keys($packages)),
      )));
    }
    $missing = array_diff_key($asked, $table->lines, $packages);
    if ($missing) {
      $io->write(['', 'Asked for by a module and not installed:']);
      $io->write(self::columns(array_map(
        static fn (string $folder): array => ['  ' . $folder, self::askedFor($asked[$folder])],
        array_map('strval', array_keys($missing)),
      )));
    }
    if ($unanswered) {
      $io->write(['', 'No answer about:', self::listed($unanswered)]);
    }
  }

  /**
   * Updates the lines named, or records the lines that are not recorded yet.
   *
   * Arguments: a line's key or a set's name for the newest version, or
   * "key@version" for a chosen one; none to record every line that
   * libraries.lock.json does not have as composer.json has it. The new
   * versions are fetched first; composer.json, libraries.lock.json and the
   * libraries folder change only when all of them have arrived. The lines of
   * a set are fetched and changed together, each to its own newest version.
   * It writes composer.json, both lock files and the libraries folder, so it
   * refuses, before fetching anything, when the user running it cannot: on
   * the AKP servers they are root's, as `composer install` runs as root.
   */
  public static function update(Event $event): void {
    [$table, $installer, $root] = self::open($event);
    self::assertWritable([
      $root . '/composer.json',
      $root . '/composer.lock',
      $root . '/' . LibraryTable::LOCK,
      // A fresh checkout has no libraries folder yet: its parent is written.
      is_dir($table->folder) ? $table->folder : dirname($table->folder),
    ]);
    $io = $event->getIO();
    $arguments = $event->getArguments();
    $newest = self::newestVersion($event);
    $asked = ModuleLists::read($root);

    $targets = $arguments === []
      ? $table->unrecorded()
      : array_replace(...array_map(static fn (string $argument): array => self::targets($table, $argument, $newest, $asked), $arguments));
    $changes = array_filter($targets, static fn (Line $line): bool => $table->checksum($line) === NULL);

    $failures = $installer->stage($changes);
    if ($failures) {
      $installer->discard();
      throw new \RuntimeException("Nothing was changed, because not every library could be fetched:\n" . self::listed(array_map(static fn (\Throwable $e): string => $e->getMessage(), $failures)));
    }
    $updated = $table;
    foreach ($changes as $line) {
      $updated = $updated->with($line, LibraryTable::checksumOf($installer->staged($line)));
    }
    $moved = array_filter($changes, static fn (Line $line): bool => $line->version !== $table->lines[$line->key]->version);
    if ($moved) {
      self::writeVersions($moved);
    }
    $updated->writeLock();
    $installer->swap($changes);

    foreach ($targets as $line) {
      $from = $table->lines[$line->key]->version;
      $io->write(match (TRUE) {
        !isset($changes[$line->key]) => "$line->key $from is up to date",
        $from === $line->version => "$line->key $from is recorded",
        default => "$line->key $from => $line->version",
      });
    }
    if (!$targets) {
      $io->write('libraries.lock.json records every line as composer.json has it.');
    }
  }

  /**
   * Says what the next install would do to the libraries, changing nothing.
   *
   * Fetches into the staging folder what the next install would fetch, so
   * this also says whether each source answers and delivers what was
   * recorded; the staging folder is dropped afterwards.
   */
  public static function check(Event $event): void {
    [$table, $installer] = self::open($event);
    $io = $event->getIO();
    $composer = $event->getComposer();

    $unrecorded = $table->unrecorded();
    $lines = array_diff_key(self::outOfStep($table, $installer), $unrecorded);
    $problems = self::stageAndVerify($table, $installer, $lines);
    $installer->discard();
    $surplus = $installer->surplus(array_keys($table->lines));
    $packages = $installer->packages();

    $served = count($table->lines) - count($lines) - count($unrecorded);
    $io->write(count($table->lines) . " libraries in the table, $served served as recorded.");
    if ($lines) {
      $fetches = array_map(
        static fn (Line $line): string => $line->version
          . (isset($packages[$line->key]) ? ' (its folder is the Composer package ' . $packages[$line->key]->getPrettyName() . ' today)' : '')
          . (isset($problems[$line->key]) ? ' - ' . $problems[$line->key] : ''),
        $lines,
      );
      $io->write(['', 'The next install fetches:', self::listed($fetches)]);
    }
    if ($unrecorded) {
      $io->write([
        '',
        'Not recorded in libraries.lock.json as composer.json has them (composer libraries:update):',
        self::listed(array_column($unrecorded, 'version', 'key')),
      ]);
    }
    if ($surplus) {
      $io->write(['', 'The next install moves out of the libraries folder:', '  ' . implode(', ', $surplus)]);
    }
    $locker = $composer->getLocker();
    if (!$locker->isLocked() || !$locker->isFresh()) {
      $io->write(['', 'composer.lock is out of step with composer.json: composer update --lock']);
    }
    if ($problems || $unrecorded) {
      throw new \RuntimeException('The next install would leave these libraries as they are: see above.');
    }
  }

  /**
   * Names what an install left as it was, where the run's reader sees it.
   */
  private static function reportSkipped(Event $event): void {
    if (self::$skipped) {
      $event->getIO()->writeError([
        '<warning>Not every library could be put in place. These stay as they are:</warning>',
        self::listed(self::$skipped),
        '<warning>Nothing else in this run is affected. The next composer install tries them again; composer libraries:check lists them.</warning>',
      ]);
    }
  }

  /**
   * The table, the installer and the project root for a command.
   *
   * @return array{\Akp\Libraries\LibraryTable, \Akp\Libraries\Installer, string}
   *   The three, in that order.
   */
  private static function open(Event $event): array {
    $file = self::composerFile();
    $root = dirname($file);
    $table = LibraryTable::load($file);
    return [$table, new Installer($event->getComposer(), $event->getIO(), $root, $table->folder), $root];
  }

  /**
   * Stops before any work when a path the run writes is not writable.
   *
   * @param string[] $paths
   *   The files and folders the run writes.
   */
  private static function assertWritable(array $paths): void {
    $refused = array_values(array_filter($paths, static fn (string $path): bool => !is_writable($path)));
    if ($refused) {
      $user = function_exists('posix_getpwuid') ? (posix_getpwuid(posix_geteuid())['name'] ?? (string) posix_geteuid()) : get_current_user();
      throw new \RuntimeException("Nothing was changed: $user cannot write " . implode(', ', $refused) . ". Run it as the owner of these files (root on the AKP servers, as composer install runs).");
    }
  }

  /**
   * The absolute path of the composer.json this run of Composer works on.
   */
  private static function composerFile(): string {
    return (string) realpath(Factory::getComposerFile());
  }

  /**
   * The reader of released versions, on Composer's own downloader.
   */
  private static function newestVersion(Event $event): NewestVersion {
    $http = $event->getComposer()->getLoop()->getHttpDownloader();
    return new NewestVersion(static fn (string $url, array $headers): string => (string) $http->get($url, ['http' => ['header' => $headers]])->getBody());
  }

  /**
   * The lines the next install has to fetch.
   *
   * Those not served as recorded, and those whose folder a Composer package
   * is in today: Composer removes that folder when it removes the package.
   *
   * @return \Akp\Libraries\Line[]
   *   The lines, by key.
   */
  private static function outOfStep(LibraryTable $table, Installer $installer): array {
    $packages = $installer->packages();
    return array_filter($table->lines, static fn (Line $line): bool => !$table->inStep($line) || isset($packages[$line->key]));
  }

  /**
   * Stages lines and compares what arrived with what is recorded.
   *
   * @param \Akp\Libraries\LibraryTable $table
   *   The table.
   * @param \Akp\Libraries\Installer $installer
   *   The installer.
   * @param \Akp\Libraries\Line[] $lines
   *   Recorded lines.
   *
   * @return array<string, string>
   *   What is wrong, by key; empty when every line is staged and verified.
   */
  private static function stageAndVerify(LibraryTable $table, Installer $installer, array $lines): array {
    $problems = array_map(static fn (\Throwable $e): string => $e->getMessage(), $installer->stage($lines));
    foreach ($lines as $line) {
      if (!isset($problems[$line->key]) && LibraryTable::checksumOf($installer->staged($line)) !== $table->checksum($line)) {
        $problems[$line->key] = 'what ' . $line->address() . ' delivered is not what libraries.lock.json records';
      }
    }
    return $problems;
  }

  /**
   * The lines an argument of the update command names, at their new versions.
   *
   * @param \Akp\Libraries\LibraryTable $table
   *   The table.
   * @param string $argument
   *   A key, a set's name, or "key@version".
   * @param \Akp\Libraries\NewestVersion $newest
   *   The reader of released versions.
   * @param array<string, array<string, string>> $asked
   *   What the contrib modules' lists name, from ModuleLists::read().
   *
   * @return \Akp\Libraries\Line[]
   *   The lines, by key: as they are when nothing newer applies.
   */
  private static function targets(LibraryTable $table, string $argument, NewestVersion $newest, array $asked): array {
    [$name, $version] = explode('@', $argument, 2) + [1 => NULL];
    $lines = $table->named($name);
    if ($version !== NULL && !isset($lines[$name])) {
      throw new \InvalidArgumentException("The lines of the set \"$name\" each have their own version: give none.");
    }
    return array_map(static function (Line $line) use ($table, $version, $newest, $asked): Line {
      // A line that is not recorded yet is recorded as it is written.
      if ($version === NULL && $table->checksum($line) === NULL) {
        return $line;
      }
      if ($line->hold !== NULL) {
        throw new \InvalidArgumentException("\"$line->key\" is on hold: $line->hold");
      }
      if ($version !== NULL) {
        return $line->at($version);
      }
      // A library a module asks for follows its module; any other, its
      // source. Neither ever moves a line backwards.
      $versions = array_values($asked[$line->key] ?? [$newest->newest($line)]);
      usort($versions, 'version_compare');
      return version_compare(end($versions), $line->version, '>') ? $line->at(end($versions)) : $line;
    }, $lines);
  }

  /**
   * Writes the new versions of lines into composer.json.
   *
   * @param \Akp\Libraries\Line[] $lines
   *   The lines whose version changed.
   */
  private static function writeVersions(array $lines): void {
    $file = self::composerFile();
    $contents = file_get_contents($file);
    $rows = json_decode($contents, TRUE, flags: JSON_THROW_ON_ERROR)['extra']['libraries'];
    $manipulator = new JsonManipulator($contents);
    foreach ($lines as $line) {
      $manipulator->addSubNode('extra', 'libraries.' . $line->key, array_replace($rows[$line->key], ['version' => $line->version]))
        || throw new \RuntimeException("composer.json could not be rewritten for \"$line->key\".");
    }
    file_put_contents($file, $manipulator->getContents());
  }

  /**
   * What modules ask for, as text.
   *
   * @param array<string, string> $versions
   *   The version each module's list names, by module.
   */
  private static function askedFor(array $versions): string {
    return implode(', ', array_map(static fn (string $module, string $version): string => "$module $version", array_keys($versions), $versions));
  }

  /**
   * Keyed remarks as indented lines of text.
   *
   * @param array<string, string> $remarks
   *   A remark for each key.
   */
  private static function listed(array $remarks): string {
    return implode("\n", array_map(static fn (string $key, string $remark): string => "  $key: $remark", array_map('strval', array_keys($remarks)), $remarks));
  }

  /**
   * Rows of text as aligned columns.
   *
   * @param string[][] $rows
   *   The rows; a row may have fewer cells than the others.
   *
   * @return string[]
   *   One line of text for each row.
   */
  private static function columns(array $rows): array {
    $widths = [];
    foreach ($rows as $row) {
      foreach (array_values($row) as $column => $cell) {
        $widths[$column] = max($widths[$column] ?? 0, count($row) > 1 ? strlen($cell) : 0);
      }
    }
    return array_map(
      static fn (array $row): string => rtrim(implode('  ', array_map(static fn (string $cell, int $column): string => str_pad($cell, $widths[$column]), array_values($row), array_keys(array_values($row))))),
      $rows,
    );
  }

}
