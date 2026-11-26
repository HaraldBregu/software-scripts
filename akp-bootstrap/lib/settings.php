<?php

/**
 * @file
 * Prints the lines install-site.sh appends to default.settings.php.
 *
 * Secrets come from the environment (APP_DB_NAME, APP_DB_USER,
 * APP_DB_PASSWORD, APP_HASH_SALT, APP_CACHE_PASSWORD); each argument is a host
 * name the site answers to.
 */

/**
 * Returns a required environment value.
 */
function app_bootstrap_env(string $name): string {
  $value = getenv($name);
  if ($value === FALSE || $value === '') {
    fwrite(STDERR, "$name is not set.\n");
    exit(1);
  }
  return $value;
}

$database = [
  'database' => app_bootstrap_env('APP_DB_NAME'),
  'username' => app_bootstrap_env('APP_DB_USER'),
  'password' => app_bootstrap_env('APP_DB_PASSWORD'),
  'prefix' => '',
  'host' => 'localhost',
  'port' => '3306',
  'namespace' => 'Drupal\\mysql\\Driver\\Database\\mysql',
  'driver' => 'mysql',
  'init_commands' => [
    'isolation_level' => 'SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED',
  ],
];
$hosts = array_map(
  static fn (string $host): string => '^' . preg_quote($host) . '$',
  array_slice($argv, 1),
);

$out = [];
$out[] = '';
$out[] = '// Written by install-site.sh, which rewrites this file on each run.';
$out[] = '$databases[\'default\'][\'default\'] = ' . var_export($database, TRUE) . ';';
$out[] = '$settings[\'hash_salt\'] = ' . var_export(app_bootstrap_env('APP_HASH_SALT'), TRUE) . ';';
$out[] = '$settings[\'config_sync_directory\'] = \'../config/sync\';';
$out[] = '$settings[\'file_private_path\'] = \'../private_files\';';
if ($hosts) {
  $out[] = '$settings[\'trusted_host_patterns\'] = ' . var_export($hosts, TRUE) . ';';
}
$out[] = '$settings[\'entity_update_batch_size\'] = 50;';
$out[] = '$settings[\'state_cache\'] = TRUE;';
$out[] = 'ini_set(\'memory_limit\', \'512M\');';
$out[] = 'ini_set(\'session.cookie_secure\', 1);';
$out[] = 'ini_set(\'session.cookie_httponly\', 1);';
$out[] = '$config[\'cas.settings\'][\'forced_login.enabled\'] = \'FALSE\';';
$out[] = '$config[\'cas.settings\'][\'logout.cas_logout\'] = \'FALSE\';';
$out[] = '$config[\'cas.settings\'][\'user_accounts.prevent_normal_login\'] = \'FALSE\';';

$redis = <<<'PHP'

/**
 * The cache: Valkey on this host, through the redis module.
 */
if (!class_exists('Drupal\Core\Installer\InstallerKernel') || !Drupal\Core\Installer\InstallerKernel::installationAttempted()) {
  if (extension_loaded('redis')) {
    $settings['redis.connection']['host'] = '127.0.0.1';
    $settings['redis.connection']['port'] = 6379;
    $settings['redis.connection']['password'] = %s;
    $settings['redis.connection']['interface'] = 'PhpRedis';
    $settings['cache']['default'] = 'cache.backend.redis';
    $settings['redis_compress_length'] = 100;
    $settings['cache_prefix'] = 'akp';
    $settings['redis_ttl_offset'] = 3600;
    $settings['redis_invalidate_all_as_delete'] = TRUE;
    $settings['container_yamls'][] = 'modules/contrib/redis/example.services.yml';
    $settings['container_yamls'][] = 'modules/contrib/redis/redis.services.yml';
    $class_loader->addPsr4('Drupal\\redis\\', 'modules/contrib/redis/src');
    $settings['bootstrap_container_definition'] = [
      'parameters' => [],
      'services' => [
        'redis.factory' => [
          'class' => 'Drupal\redis\ClientFactory',
        ],
        'cache.backend.redis' => [
          'class' => 'Drupal\redis\Cache\CacheBackendFactory',
          'arguments' => ['@redis.factory', '@cache_tags_provider.container', '@serialization.phpserialize'],
        ],
        'cache.container' => [
          'class' => '\Drupal\redis\Cache\PhpRedis',
          'factory' => ['@cache.backend.redis', 'get'],
          'arguments' => ['container'],
        ],
        'cache_tags_provider.container' => [
          'class' => 'Drupal\redis\Cache\RedisCacheTagsChecksum',
          'arguments' => ['@redis.factory'],
        ],
        'serialization.phpserialize' => [
          'class' => 'Drupal\Component\Serialization\PhpSerialize',
        ],
      ],
    ];
  }
}
PHP;
$out[] = sprintf($redis, var_export(app_bootstrap_env('APP_CACHE_PASSWORD'), TRUE));

echo implode("\n", $out), "\n";
