<?php

declare(strict_types=1);

namespace Akp\Libraries;

/**
 * What contrib modules ask for in their own library lists.
 *
 * The lists (composer.libraries.json) are read, never merged into the project:
 * the library table decides what is installed, and this says what each module
 * would have installed.
 */
final class ModuleLists {

  /**
   * Reads every contrib module's list.
   *
   * @param string $root
   *   The project root: the folder that holds composer.json.
   *
   * @return array<string, array<string, string>>
   *   For each folder under the libraries folder, the version each module's
   *   list names, by module.
   */
  public static function read(string $root): array {
    $asked = [];
    foreach (glob($root . '/web/modules/contrib/*/composer.libraries.json') as $file) {
      $list = json_decode(file_get_contents($file), TRUE, flags: JSON_THROW_ON_ERROR);
      foreach ($list['repositories'] ?? [] as $repository) {
        // A repository of another type has no package; one of type "package"
        // has one package or a list of them.
        $packages = $repository['package'] ?? [];
        foreach (array_is_list($packages) ? $packages : [$packages] as $package) {
          // A list is another project's file: an entry that is not a named,
          // versioned package says nothing about a library.
          if (!is_string($package['name'] ?? NULL) || !is_string($package['version'] ?? NULL) || !str_contains($package['name'], '/')) {
            continue;
          }
          $folder = $package['extra']['installer-name'] ?? explode('/', $package['name'])[1];
          $asked[$folder][basename(dirname($file))] = ltrim($package['version'], 'v');
        }
      }
    }
    ksort($asked, SORT_STRING);
    return $asked;
  }

}
