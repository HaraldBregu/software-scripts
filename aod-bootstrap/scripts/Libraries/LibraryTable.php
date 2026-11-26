<?php

declare(strict_types=1);

namespace Akp\Libraries;

/**
 * The library table of composer.json and its checksums.
 *
 * The table is "extra.libraries": one line per library version. The checksums
 * are in libraries.lock.json, beside composer.lock: for each line the version,
 * the address and the checksum of what that address delivered when the line
 * was recorded.
 *
 * This class, Line, Source, ModuleLists and NewestVersion use nothing of
 * Composer's, so Drupal can load them too.
 */
final class LibraryTable {

  /**
   * The folder the libraries are served from, relative to the project root.
   */
  private const FOLDER = 'web/libraries';

  /**
   * The file that records the checksums, relative to the project root.
   */
  public const LOCK = 'libraries.lock.json';

  /**
   * The absolute path of the folder the libraries are served from.
   */
  public readonly string $folder;

  /**
   * Constructs the table.
   *
   * @param string $root
   *   The project root: the folder that holds composer.json.
   * @param array<string, \Akp\Libraries\Line> $lines
   *   The lines, by key.
   * @param array<string, array{version: string, url: string, checksum: string}> $lock
   *   What libraries.lock.json records, by key.
   */
  private function __construct(
    private readonly string $root,
    public readonly array $lines,
    private readonly array $lock,
  ) {
    $this->folder = $root . '/' . self::FOLDER;
  }

  /**
   * Reads the table and its checksums.
   *
   * The one place where composer.json's hand-written table is checked: a line
   * that cannot be read stops here, with its key.
   *
   * @param string $file
   *   The absolute path of composer.json; the project root is its folder.
   */
  public static function load(string $file): self {
    $root = dirname($file);
    $rows = self::json($file)['extra']['libraries'];
    $default = $rows['*'] ?? [];
    unset($rows['*']);

    $lines = [];
    foreach ($rows as $key => $row) {
      try {
        $lines[$key] = new Line((string) $key, ...$row + $default);
      }
      catch (\Error | \UnexpectedValueException $e) {
        throw new \UnexpectedValueException("composer.json, extra.libraries, \"$key\": " . $e->getMessage(), 0, $e);
      }
    }
    $ambiguous = array_intersect_key($lines, array_flip(array_filter(array_column($lines, 'set'))));
    if ($ambiguous) {
      throw new \UnexpectedValueException('composer.json, extra.libraries: a set has the name of a line: ' . implode(', ', array_keys($ambiguous)));
    }
    $keys = array_map('strval', array_keys($lines));
    foreach ($keys as $key) {
      $inside = array_filter($keys, static fn (string $other): bool => str_starts_with($other, $key . '/'));
      if ($inside) {
        throw new \UnexpectedValueException("composer.json, extra.libraries: \"$key\" is a line and also the folder of the line \"" . reset($inside) . '".');
      }
    }

    $lock = $root . '/' . self::LOCK;
    return new self($root, $lines, is_file($lock) ? self::json($lock) : []);
  }

  /**
   * Where a line is served from.
   */
  public function path(Line $line): string {
    return $this->folder . '/' . $line->key;
  }

  /**
   * The checksum recorded for a line.
   *
   * @return string|null
   *   NULL when libraries.lock.json does not record this line at this version
   *   and address.
   */
  public function checksum(Line $line): ?string {
    $record = $this->lock[$line->key] ?? NULL;
    return $record !== NULL && $record['version'] === $line->version && $record['url'] === $line->address()
      ? $record['checksum']
      : NULL;
  }

  /**
   * The lines libraries.lock.json does not record as composer.json has them.
   *
   * @return \Akp\Libraries\Line[]
   *   The lines, by key: new ones, and ones whose version or address was
   *   edited by hand.
   */
  public function unrecorded(): array {
    return array_filter($this->lines, fn (Line $line): bool => $this->checksum($line) === NULL);
  }

  /**
   * Whether what is served for a line is what was recorded for it.
   */
  public function inStep(Line $line): bool {
    $path = $this->path($line);
    return file_exists($path) && self::checksumOf($path) === $this->checksum($line);
  }

  /**
   * The lines a name stands for: a set's lines, or the one line of that key.
   *
   * @return \Akp\Libraries\Line[]
   *   The lines, by key.
   */
  public function named(string $name): array {
    $set = array_filter($this->lines, static fn (Line $line): bool => $line->set === $name);
    if ($set) {
      return $set;
    }
    $line = $this->lines[$name] ?? throw new \InvalidArgumentException("extra.libraries has no line and no set named \"$name\".");
    if ($line->set !== NULL) {
      throw new \InvalidArgumentException("\"$name\" belongs to the set \"$line->set\", whose lines move together: name the set.");
    }
    return [$name => $line];
  }

  /**
   * This table with one line replaced and recorded.
   *
   * @param \Akp\Libraries\Line $line
   *   The line as it now is.
   * @param string $checksum
   *   The checksum of what its address delivered.
   */
  public function with(Line $line, string $checksum): self {
    return new self(
      $this->root,
      [$line->key => $line] + $this->lines,
      [$line->key => ['version' => $line->version, 'url' => $line->address(), 'checksum' => $checksum]] + $this->lock,
    );
  }

  /**
   * Writes libraries.lock.json: what is recorded, for the lines the table has.
   */
  public function writeLock(): void {
    $lock = array_intersect_key($this->lock, $this->lines);
    ksort($lock, SORT_STRING);
    file_put_contents($this->root . '/' . self::LOCK, json_encode($lock, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR) . "\n");
  }

  /**
   * The checksum of a folder or of a single file.
   *
   * @return string
   *   For a file, its SHA-256. For a folder, the SHA-256 of the sorted list of
   *   "relative path, SHA-256" of its regular files.
   */
  public static function checksumOf(string $path): string {
    if (is_file($path)) {
      return hash_file('sha256', $path);
    }
    $files = [];
    $all = new \RecursiveIteratorIterator(new \RecursiveDirectoryIterator($path, \FilesystemIterator::SKIP_DOTS));
    foreach ($all as $file) {
      if ($file->isFile() && !$file->isLink()) {
        $files[] = substr($file->getPathname(), strlen($path) + 1) . ' ' . hash_file('sha256', $file->getPathname());
      }
    }
    sort($files, SORT_STRING);
    return hash('sha256', implode("\n", $files));
  }

  /**
   * Reads a JSON file.
   */
  private static function json(string $file): array {
    return json_decode(file_get_contents($file), TRUE, flags: JSON_THROW_ON_ERROR);
  }

}
