<?php

declare(strict_types=1);

namespace Akp\Libraries;

/**
 * Where a library is downloaded from: the host of its address.
 *
 * These are the only hosts a line of the library table may name. A CDN is not
 * among them.
 */
enum Source: string {

  case Npm = 'registry.npmjs.org';
  case GitHub = 'github.com';
  case GitHubFile = 'raw.githubusercontent.com';

  /**
   * The npm package or the GitHub repository that an address names.
   *
   * @param string $path
   *   The path of an address on this host.
   *
   * @return string
   *   A package name ("echarts", "@scope/name") or "owner/repository".
   */
  public function name(string $path): string {
    $pattern = match ($this) {
      self::Npm => '#^/((?:@[^/]+/)?[^/]+)/-/#',
      self::GitHub, self::GitHubFile => '#^/([^/]+/[^/]+)/#',
    };
    return preg_match($pattern, $path, $found)
      ? $found[1]
      : throw new \UnexpectedValueException('its url does not name ' . ($this === self::Npm ? 'a file of an npm package' : 'a file of a GitHub repository'));
  }

}
