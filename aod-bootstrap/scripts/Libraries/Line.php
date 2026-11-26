<?php

declare(strict_types=1);

namespace Akp\Libraries;

/**
 * One line of the library table: one library, at one version, from one source.
 *
 * A line that exists can be fetched and has one place: its key is a path
 * inside the libraries folder, and its address names the npm registry or
 * GitHub over https and contains the version, so the two cannot disagree.
 */
final class Line {

  /**
   * The download address, with "{$version}" still in it.
   */
  public readonly string $url;

  /**
   * The host the library is downloaded from.
   */
  public readonly Source $source;

  /**
   * The npm package or the GitHub repository the address names.
   */
  public readonly string $sourceName;

  /**
   * Constructs a line from its key and the properties the table gives it.
   *
   * @param string $key
   *   The folder, or for a single file the file, under the libraries folder.
   * @param string $version
   *   The version in use.
   * @param string $url
   *   The download address: "{$id}" stands for the key and "{$version}" for
   *   the version.
   * @param string|null $hold
   *   Why this line is never updated, when it is not.
   * @param string|null $set
   *   The name shared by lines that are updated together.
   */
  public function __construct(
    public readonly string $key,
    public readonly string $version,
    string $url,
    public readonly ?string $hold = NULL,
    public readonly ?string $set = NULL,
  ) {
    if (!preg_match('#^[A-Za-z0-9@][A-Za-z0-9@._-]*(/[A-Za-z0-9@][A-Za-z0-9@._-]*)*$#', $key)) {
      throw new \UnexpectedValueException('its key must be a folder or a file inside the libraries folder: names of letters, digits, ".", "_", "-" and "@", with "/" between them');
    }
    if (!preg_match('/^[0-9A-Za-z][0-9A-Za-z.+_-]*$/', $version)) {
      throw new \UnexpectedValueException("\"$version\" is not a version");
    }
    $this->url = str_replace('{$id}', $key, $url);
    if (!str_starts_with($this->url, 'https://')) {
      throw new \UnexpectedValueException('its url must begin with https://');
    }
    if (!str_contains($this->url, '{$version}')) {
      throw new \UnexpectedValueException('its url has no {$version} in it, so the file could be of another version');
    }
    $host = (string) parse_url($this->url, PHP_URL_HOST);
    $this->source = Source::tryFrom($host)
      ?? throw new \UnexpectedValueException("its url must name the npm registry or GitHub, not \"$host\"");
    $this->sourceName = $this->source->name((string) parse_url($this->url, PHP_URL_PATH));
  }

  /**
   * The address this version is downloaded from.
   */
  public function address(): string {
    return str_replace('{$version}', $this->version, $this->url);
  }

  /**
   * The kind of archive the address names.
   *
   * @return string|null
   *   "zip" or "tar" for a line that is a folder; NULL for a line that is a
   *   single file.
   */
  public function archive(): ?string {
    return match (TRUE) {
      str_ends_with($this->url, '.zip') => 'zip',
      str_ends_with($this->url, '.tgz'), str_ends_with($this->url, '.tar.gz') => 'tar',
      default => NULL,
    };
  }

  /**
   * This line at another version.
   */
  public function at(string $version): self {
    return new self($this->key, $version, $this->url, $this->hold, $this->set);
  }

}
