<?php

declare(strict_types=1);

namespace Akp\Libraries;

/**
 * The released versions of a line's library, asked from its source.
 *
 * From npm, the registry's versions of the package; from GitHub, the
 * repository's tags, a leading "v" ignored. Stable versions only: digits and
 * dots.
 */
final class NewestVersion {

  /**
   * The versions already asked for, by source and name.
   *
   * @var array<string, string[]>
   */
  private array $asked = [];

  /**
   * Constructs the reader around the function that fetches an address.
   *
   * @param \Closure $fetch
   *   Takes an address and a list of request header lines; returns the body.
   *   Composer's downloader serves here, and Drupal's HTTP client can.
   */
  public function __construct(private readonly \Closure $fetch) {}

  /**
   * The stable versions of a line's library, oldest first.
   *
   * @return string[]
   *   Version numbers without a leading "v".
   */
  public function versions(Line $line): array {
    return $this->asked[$line->source->value . ' ' . $line->sourceName] ??= $this->ask($line);
  }

  /**
   * The newest stable version of a line's library.
   */
  public function newest(Line $line): string {
    $versions = $this->versions($line);
    return end($versions);
  }

  /**
   * The newest stable version that has the major number the line is at.
   *
   * @return string|null
   *   NULL when that major number has no stable version.
   */
  public function newestInMajor(Line $line): ?string {
    $versions = array_filter($this->versions($line), static fn (string $version): bool => (int) $version === (int) $line->version);
    return end($versions) ?: NULL;
  }

  /**
   * Asks the source for its versions.
   *
   * The one place where the answer of a registry is read.
   *
   * @return string[]
   *   The stable versions, oldest first.
   */
  private function ask(Line $line): array {
    $names = match ($line->source) {
      Source::Npm => array_keys((array) ($this->json('https://registry.npmjs.org/' . $line->sourceName, ['Accept: application/vnd.npm.install-v1+json'])['versions'] ?? [])),
      Source::GitHub, Source::GitHubFile => $this->tags($line->sourceName),
    };
    $versions = array_values(preg_filter('/^v?(\d+(\.\d+)*)$/', '$1', array_filter($names, 'is_string')));
    if (!$versions) {
      throw new \UnexpectedValueException("{$line->source->value} lists no stable version of $line->sourceName.");
    }
    usort($versions, 'version_compare');
    return $versions;
  }

  /**
   * The names of a GitHub repository's tags.
   *
   * @return string[]
   *   Every tag name, read a hundred at a time.
   */
  private function tags(string $repository): array {
    $names = [];
    $page = 0;
    do {
      $tags = $this->json("https://api.github.com/repos/$repository/tags?per_page=100&page=" . ++$page, ['Accept: application/vnd.github+json']);
      $names = [...$names, ...array_column($tags, 'name')];
    } while (count($tags) === 100);
    return $names;
  }

  /**
   * Fetches an address and reads its JSON.
   */
  private function json(string $url, array $headers): array {
    return json_decode(($this->fetch)($url, $headers), TRUE, flags: JSON_THROW_ON_ERROR);
  }

}
