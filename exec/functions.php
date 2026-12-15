<?php

/**
 * Fills $_GET and $_POST from the QUERY_STRING and POST variables DirectAdmin passes to the plugin. parse_str()
 * url-decodes, once: decoding again would turn a '+' into a space and '%41' into 'A' (in a reason, a password, an API
 * key). Only plain string values are kept, so a crafted 'name[]' cannot reach the string functions as an array.
 */
function convertEnvToPost() {
    $parse = function ($raw) {
        if ($raw === false || $raw === '') {
            return [];
        }
        parse_str(html_entity_decode($raw), $fields);
        return array_filter($fields, 'is_string');
    };
    $_GET  = $parse(getenv('QUERY_STRING'));
    $_POST = $parse(getenv('POST'));
    return $_POST;
}

/** [flash message (escaped), ok] from the query string flashRedirectUrl() made. */
function flashFromQuery() {
    convertEnvToPost();
    $flash = isset($_GET['flash']) ? htmlspecialchars($_GET['flash']) : '';
    return [$flash, ($_GET['ok'] ?? '') === '1'];
}

const DA_USERS_DIR = '/usr/local/directadmin/data/users';

/** One setting from a DirectAdmin user's user.conf (e.g. 'creator', 'usertype'), or '' when absent. */
function daUserSetting($user, $key) {
    $conf = DA_USERS_DIR . '/' . basename($user) . '/user.conf';
    if (!is_readable($conf)) {
        return '';
    }
    foreach (file($conf, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        if (strpos($line, $key . '=') === 0) {
            return substr($line, strlen($key) + 1);
        }
    }
    return '';
}

/** The DirectAdmin user that has $domain as a domain or a domain pointer, or '' (the sync script's lookup). */
function findDomainOwner($domain) {
    foreach (glob(DA_USERS_DIR . '/*/domains.list') ?: [] as $list) {
        if (in_array($domain, file($list, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES), true)) {
            return basename(dirname($list));
        }
    }
    foreach (glob(DA_USERS_DIR . '/*/domains/*.pointers') ?: [] as $pointers) {
        foreach (file($pointers, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
            if (explode('=', $line, 2)[0] === $domain) {
                return basename(dirname(dirname($pointers)));
            }
        }
    }
    return '';
}

/** True when $domain belongs to the reseller's own account or to a user the reseller created. */
function resellerOwnsDomain($reseller, $domain) {
    $owner = findDomainOwner($domain);
    return $owner !== '' && ($owner === $reseller || daUserSetting($owner, 'creator') === $reseller);
}

function checkDataDir($pluginPath, $dataFile) {
    $dataDir = $pluginPath . '/data';

    if (!file_exists($dataDir)) {
        mkdir($dataDir, 0755, true);
        chown($dataDir, 'diradmin');
    }

    if (!file_exists($dataFile)) {
        if (!is_writable($dataDir)) {
            return ['success' => false, 'message' => 'Error: Data directory is not writable.'];
        }
        file_put_contents($dataFile, '');
        chmod($dataFile, 0644);
        chown($dataFile, 'diradmin');
    }

    return ['success' => true, 'message' => ''];
}

// Returns ['success' => bool, 'message' => string]
// $onlyOwnDomains: a reseller may only exclude its own domains and those of its users
function saveDomain($domainName, $dataFile, $user, $reason = '', $expires = '', $onlyOwnDomains = false) {
    if (empty($domainName)) {
        return ['success' => false, 'message' => 'Error: No domain submitted.'];
    }

    $domain = strtolower(trim($domainName));
    $domain = preg_replace('/[^a-z0-9.\-]/', '', $domain);

    if (!preg_match('/^(?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.)+(?:[a-z]{2,}|xn--[a-z0-9\-]{1,59})$/', $domain)) {
        return ['success' => false, 'message' => 'Error: Invalid domain format. Please enter a valid domain (e.g., example.com).'];
    }

    if ($onlyOwnDomains && !resellerOwnsDomain($user, $domain)) {
        return ['success' => false, 'message' => 'Error: ' . $domain . ' is not one of your domains or your users\' domains.'];
    }

    $expires = trim($expires);
    if ($expires !== '' && !preg_match('/^\d{4}-\d{2}-\d{2}$/', $expires)) {
        return ['success' => false, 'message' => 'Error: Invalid expiry date format. Use YYYY-MM-DD.'];
    }

    $existing = file_exists($dataFile)
        ? file($dataFile, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES)
        : [];

    foreach ($existing as $line) {
        $parts = explode('|', $line, 3);
        if ($parts[0] === $user && $parts[1] === $domain) {
            return ['success' => false, 'message' => $domain . ' is already in the exclusion list.'];
        }
    }

    $reason   = str_replace(['|', "\n", "\r"], [' ', '', ''], trim($reason));
    $addedAt  = date('Y-m-d');
    $entry    = $user . '|' . $domain . '|' . $reason . '|' . $addedAt . '|' . $expires;

    file_put_contents($dataFile, $entry . PHP_EOL, FILE_APPEND | LOCK_EX);
    return ['success' => true, 'message' => $domain . ' added to the exclusion list.'];
}

// Returns ['success' => bool, 'message' => string]
// $owner is whose entry to delete (admin may pass a different owner than themselves)
function deleteDomain($domainName, $dataFile, $owner) {
    if (empty($domainName)) {
        return ['success' => false, 'message' => 'Error: No domain specified.'];
    }

    $domain = strtolower(trim($domainName));
    $domain = preg_replace('/[^a-z0-9.\-]/', '', $domain);

    if (!file_exists($dataFile)) {
        return ['success' => false, 'message' => 'Error: Exclusion list not found.'];
    }

    $lines    = file($dataFile, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
    $filtered = array_values(array_filter($lines, function($line) use ($owner, $domain) {
        $parts = explode('|', $line, 3);
        return !($parts[0] === $owner && $parts[1] === $domain);
    }));

    if (count($filtered) === count($lines)) {
        return ['success' => false, 'message' => $domain . ' was not found in the exclusion list.'];
    }

    $content = empty($filtered) ? '' : implode(PHP_EOL, $filtered) . PHP_EOL;
    file_put_contents($dataFile, $content, LOCK_EX);
    return ['success' => true, 'message' => $domain . ' removed from the exclusion list.'];
}

// Parses a single excluded.txt line into an associative array
// Handles both old format (user|domain) and new format (user|domain|reason|added_at|expires)
function parseExclusionEntry($line) {
    $parts = explode('|', $line, 5);
    return [
        'owner'    => $parts[0] ?? '',
        'domain'   => $parts[1] ?? '',
        'reason'   => $parts[2] ?? '',
        'added_at' => $parts[3] ?? '',
        'expires'  => $parts[4] ?? '',
    ];
}

// Returns true if the entry is expired (has a non-empty expires date in the past)
function isExclusionExpired($entry) {
    if (empty($entry['expires'])) {
        return false;
    }
    return strtotime($entry['expires']) < strtotime(date('Y-m-d'));
}

/*
 * The registrars the plugin can sync to. Each key is the registrar's id: it is stored as REGISTRAR in the credentials
 * file, used in tld_exceptions.txt, and names its sync module (sync/registrars/<id>.sh). Each field is one input on the
 * Credentials page: its POST name is the key, 'conf' the variable written to the credentials file for the module.
 * Adding a registrar: an entry here plus its module.
 *   pattern/invalid  optional check of the value, and the error shown when it fails
 */
const REGISTRARS = [
    'odr' => [
        'name'     => 'ODR (Open Domain Registry)',
        'short'    => 'ODR',
        'required' => 'Error: Both ODR public and private key are required.',
        'fields'   => [
            'public_key'  => ['conf' => 'ODR_PUBLIC_KEY', 'label' => 'ODR Public Key', 'placeholder' => 'public$...',
                              'secret' => false, 'pattern' => '/^[A-Za-z0-9\$\._\-]+$/',
                              'invalid' => 'Error: ODR keys may only contain letters, digits, $, ., _ and -.'],
            'private_key' => ['conf' => 'ODR_PRIVATE_KEY', 'label' => 'ODR Private Key', 'placeholder' => 'secret$...',
                              'secret' => true, 'pattern' => '/^[A-Za-z0-9\$\._\-]+$/',
                              'invalid' => 'Error: ODR keys may only contain letters, digits, $, ., _ and -.'],
        ],
    ],
    'oxxa' => [
        'name'     => 'OXXA',
        'short'    => 'OXXA',
        'required' => 'Error: Both OXXA username and password are required.',
        'fields'   => [
            'oxxa_user' => ['conf' => 'OXXA_USER', 'label' => 'OXXA Username', 'placeholder' => 'username', 'secret' => false],
            'oxxa_pass' => ['conf' => 'OXXA_PASS', 'label' => 'OXXA Password', 'placeholder' => 'password', 'secret' => true],
        ],
    ],
    'realtimeregister' => [
        'name'     => 'Realtime Register',
        'short'    => 'Realtime Register',
        'required' => 'Error: The Realtime Register API key is required.',
        'fields'   => [
            'rtr_api_key' => ['conf' => 'RTR_API_KEY', 'label' => 'Realtime Register API key', 'placeholder' => 'API key',
                              'secret' => true, 'pattern' => '/^[A-Za-z0-9+\/=._\-]+$/',
                              'invalid' => 'Error: The Realtime Register API key may only contain letters, digits, +, /, =, ., _ and -.'],
        ],
    ],
];

function supportedRegistrars() {
    return array_keys(REGISTRARS);
}

/** Short display name of a registrar id ('ODR', 'Realtime Register'); unknown ids (old data) in capitals. */
function registrarLabel($id) {
    return REGISTRARS[$id]['short'] ?? strtoupper($id);
}

// Parses a tld_exceptions.txt line into ['registrar' => ..., 'tld' => ...]
// Returns null for malformed lines.
function parseTldException($line) {
    $parts = explode('|', $line, 2);
    if (count($parts) !== 2) {
        return null;
    }
    $reg = strtolower(trim($parts[0]));
    $tld = strtolower(trim($parts[1]));
    if ($reg === '' || $tld === '') {
        return null;
    }
    return ['registrar' => $reg, 'tld' => $tld];
}

// Returns ['success' => bool, 'message' => string]
function saveTld($registrar, $tldName, $dataFile) {
    $registrar = strtolower(trim($registrar));
    if (!in_array($registrar, supportedRegistrars(), true)) {
        return ['success' => false, 'message' => 'Error: Unknown registrar.'];
    }

    if (empty($tldName)) {
        return ['success' => false, 'message' => 'Error: No TLD submitted.'];
    }

    $tld = strtolower(trim($tldName));
    $tld = ltrim($tld, '.');
    $tld = preg_replace('/[^a-z0-9.\-]/', '', $tld);

    if (!preg_match('/^[a-z0-9](?:[a-z0-9\-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9\-]*[a-z0-9])?)*$/', $tld) || strlen($tld) < 2) {
        return ['success' => false, 'message' => 'Error: Invalid TLD format. Use e.g. com, co.uk, care.'];
    }

    $existing = file_exists($dataFile)
        ? file($dataFile, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES)
        : [];

    foreach ($existing as $line) {
        $entry = parseTldException($line);
        if ($entry && $entry['registrar'] === $registrar && $entry['tld'] === $tld) {
            return ['success' => false, 'message' => '.' . $tld . ' is already excluded for ' . registrarLabel($registrar) . '.'];
        }
    }

    file_put_contents($dataFile, $registrar . '|' . $tld . PHP_EOL, FILE_APPEND | LOCK_EX);
    return ['success' => true, 'message' => '.' . $tld . ' added to the exception list for ' . registrarLabel($registrar) . '.'];
}

// Returns ['success' => bool, 'message' => string]
function deleteTld($registrar, $tldName, $dataFile) {
    $registrar = strtolower(trim($registrar));
    if (!in_array($registrar, supportedRegistrars(), true)) {
        return ['success' => false, 'message' => 'Error: Unknown registrar.'];
    }

    if (empty($tldName)) {
        return ['success' => false, 'message' => 'Error: No TLD specified.'];
    }

    $tld = strtolower(trim($tldName));
    $tld = ltrim($tld, '.');
    $tld = preg_replace('/[^a-z0-9.\-]/', '', $tld);

    if (!file_exists($dataFile)) {
        return ['success' => false, 'message' => 'Error: TLD exception list not found.'];
    }

    $lines    = file($dataFile, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES);
    $filtered = array_values(array_filter($lines, function($line) use ($registrar, $tld) {
        $entry = parseTldException($line);
        if (!$entry) return true;
        return !($entry['registrar'] === $registrar && $entry['tld'] === $tld);
    }));

    if (count($filtered) === count($lines)) {
        return ['success' => false, 'message' => '.' . $tld . ' was not found in the exception list for ' . registrarLabel($registrar) . '.'];
    }

    $content = empty($filtered) ? '' : implode(PHP_EOL, $filtered) . PHP_EOL;
    file_put_contents($dataFile, $content, LOCK_EX);
    return ['success' => true, 'message' => '.' . $tld . ' removed from the exception list for ' . registrarLabel($registrar) . '.'];
}

/** The last $count lines of a file, read from its end, so a large log is never loaded whole. */
function tailLines($file, $count) {
    $fh = @fopen($file, 'rb');
    if (!$fh) {
        return [];
    }
    fseek($fh, 0, SEEK_END);
    $pos = ftell($fh);
    $buf = '';
    while ($pos > 0 && substr_count($buf, "\n") <= $count) {
        $read = min(65536, $pos);
        $pos -= $read;
        fseek($fh, $pos);
        $buf = fread($fh, $read) . $buf;
    }
    fclose($fh);
    if ($buf === '') {
        return [];
    }
    return array_slice(explode("\n", rtrim($buf, "\n")), -$count);
}

// Format an ISO-8601 UTC timestamp ("2026-06-01T14:46:30Z") for display.
// Returns "Jun 1, 2026 14:46 UTC" — keep UTC since the sync script writes UTC.
function formatSyncTime($iso) {
    if (empty($iso)) return '';
    $ts = strtotime($iso);
    if ($ts === false) return htmlspecialchars($iso);
    return gmdate('M j, Y H:i', $ts) . ' UTC';
}

// Builds a redirect URL with a flash message encoded in the query string
function flashRedirectUrl($baseUrl, $result) {
    $ok    = $result['success'] ? '1' : '0';
    $flash = urlencode($result['message']);
    return $baseUrl . '?ok=' . $ok . '&flash=' . $flash;
}

/*
 * Credentials: one file per reseller (or admin), data/credentials/<user>.conf, with bash single-quoted variables the
 * sync script sources. It holds the fields of every registrar the reseller has set up (REGISTRARS[..]['fields'][..]
 * ['conf']) and REGISTRAR: the default registrar, used for domains that have no registrar of their own.
 */

/** The credentials file's variables, key => value. */
function readCredentials($username, $credsDir) {
    $file = $credsDir . '/' . basename($username) . '.conf';
    if (!is_readable($file)) return [];
    $result = [];
    foreach (file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        if (preg_match("/^(\w+)='(.*)'$/", $line, $m)) {
            $result[$m[1]] = str_replace("'\\''", "'", $m[2]);   // writeCredentials() writes ' as '\''
        }
    }
    return $result;
}

/** Writes the variables (key => value) as the credentials file, REGISTRAR first; deletes the file when $creds is empty. */
function writeCredentials($username, $credsDir, $creds) {
    $file = $credsDir . '/' . basename($username) . '.conf';
    if (empty($creds)) {
        return !file_exists($file) || unlink($file);
    }
    if (!is_dir($credsDir)) {
        mkdir($credsDir, 0700, true);
        chown($credsDir, 'diradmin');
    }
    if (isset($creds['REGISTRAR'])) {
        $creds = ['REGISTRAR' => $creds['REGISTRAR']] + $creds;
    }
    $content = '';
    foreach ($creds as $key => $value) {
        if (preg_match('/^\w+$/', $key)) {
            $content .= $key . "='" . str_replace("'", "'\\''", $value) . "'\n";
        }
    }
    if (file_put_contents($file, $content, LOCK_EX) === false) {
        return false;
    }
    chmod($file, 0600);
    chown($file, 'diradmin');
    return true;
}

/** True when $creds hold every field of the registrar. */
function registrarConfigured($creds, $registrar) {
    if (!isset(REGISTRARS[$registrar])) {
        return false;
    }
    foreach (REGISTRARS[$registrar]['fields'] as $field) {
        if (($creds[$field['conf']] ?? '') === '') {
            return false;
        }
    }
    return true;
}

/** The registrars $creds hold, in REGISTRARS order (as the sync script lists them). */
function configuredRegistrars($creds) {
    return array_values(array_filter(supportedRegistrars(), function ($id) use ($creds) {
        return registrarConfigured($creds, $id);
    }));
}

/** The default registrar, as the sync script picks it: REGISTRAR when set up, else the first one set up; '' if none. */
function defaultRegistrar($creds) {
    $configured = configuredRegistrars($creds);
    $default    = $creds['REGISTRAR'] ?? 'odr';
    return in_array($default, $configured, true) ? $default : ($configured[0] ?? '');
}

// The submitted value of one registrar field, trimmed.
function credentialFieldValue($field, $name, $post) {
    $value = $post[$name] ?? '';
    return is_string($value) ? trim($value) : '';
}

// True when every field of the registrar was left empty.
function credentialFieldsBlank($registrar, $post) {
    if (!isset(REGISTRARS[$registrar])) {
        return false;
    }
    foreach (REGISTRARS[$registrar]['fields'] as $name => $field) {
        if (credentialFieldValue($field, $name, $post) !== '') {
            return false;
        }
    }
    return true;
}

/**
 * Saves one registrar's credentials; the other registrars' stay. The first registrar set up becomes the default.
 * $fields: POST field name => value (only the registrar's own fields are read). All fields empty for a registrar
 * that is already set up: nothing changes.
 * Returns ['success' => bool, 'message' => string]
 */
function saveCredentials($registrar, $fields, $username, $credsDir) {
    $registrar = strtolower(trim($registrar));
    if (!isset(REGISTRARS[$registrar])) {
        return ['success' => false, 'message' => 'Error: Unknown registrar.'];
    }
    $def        = REGISTRARS[$registrar];
    $creds      = readCredentials($username, $credsDir);
    $hadDefault = defaultRegistrar($creds) !== '';

    if (credentialFieldsBlank($registrar, $fields) && registrarConfigured($creds, $registrar)) {
        return ['success' => true, 'message' => 'No changes made — existing ' . $def['short'] . ' credentials kept.'];
    }

    foreach ($def['fields'] as $name => $field) {
        $value = credentialFieldValue($field, $name, $fields);
        if ($value === '') {
            return ['success' => false, 'message' => $def['required']];
        }
        if (isset($field['pattern']) && !preg_match($field['pattern'], $value)) {
            return ['success' => false, 'message' => $field['invalid']];
        }
        $creds[$field['conf']] = $value;
    }

    if (!$hadDefault) {
        $creds['REGISTRAR'] = $registrar;
    }

    if (!writeCredentials($username, $credsDir, $creds)) {
        return ['success' => false, 'message' => 'Error: Could not write credentials file.'];
    }
    return ['success' => true, 'message' => $def['short'] . ' credentials saved.'
        . ($hadDefault ? '' : ' ' . $def['short'] . ' is your default registrar.')];
}

/**
 * Removes one registrar's credentials; when it was the default, the next registrar set up becomes the default. The
 * file goes when no registrar is left (or when $registrar is null: everything).
 * Returns ['success' => bool, 'message' => string]
 */
function deleteCredentials($username, $credsDir, $registrar = null) {
    if (!credentialsExist($username, $credsDir)) {
        return ['success' => false, 'message' => 'Error: No credentials file found.'];
    }
    if ($registrar === null) {
        return writeCredentials($username, $credsDir, [])
            ? ['success' => true, 'message' => 'Credentials removed.']
            : ['success' => false, 'message' => 'Error: Could not delete credentials file.'];
    }
    if (!isset(REGISTRARS[$registrar])) {
        return ['success' => false, 'message' => 'Error: Unknown registrar.'];
    }

    $creds      = readCredentials($username, $credsDir);
    $wasDefault = defaultRegistrar($creds) === $registrar;
    foreach (REGISTRARS[$registrar]['fields'] as $field) {
        unset($creds[$field['conf']]);
    }
    $left = configuredRegistrars($creds);
    if (empty($left)) {
        $creds = [];
    } elseif ($wasDefault) {
        $creds['REGISTRAR'] = $left[0];
    }

    if (!writeCredentials($username, $credsDir, $creds)) {
        return ['success' => false, 'message' => 'Error: Could not write credentials file.'];
    }
    $message = REGISTRARS[$registrar]['short'] . ' credentials removed.';
    if (!empty($left) && $wasDefault) {
        $message .= ' Your default registrar is now ' . registrarLabel($left[0]) . '.';
    }
    return ['success' => true, 'message' => $message];
}

/** Returns ['success' => bool, 'message' => string] */
function setDefaultRegistrar($username, $credsDir, $registrar) {
    $creds = readCredentials($username, $credsDir);
    if (!registrarConfigured($creds, $registrar)) {
        return ['success' => false, 'message' => 'Error: Set up the credentials of that registrar first.'];
    }
    $creds['REGISTRAR'] = $registrar;
    if (!writeCredentials($username, $credsDir, $creds)) {
        return ['success' => false, 'message' => 'Error: Could not write credentials file.'];
    }
    return ['success' => true, 'message' => registrarLabel($registrar) . ' is now your default registrar.'];
}

// Returns true if a credentials file exists for the given username
function credentialsExist($username, $credsDir) {
    return file_exists($credsDir . '/' . basename($username) . '.conf');
}

/*
 * Domains, the registrar chosen per domain, DNSSEC per domain, and the sync queue.
 *   data/domain_registrars.txt  domain|registrar|set_by|date   set_by: a user, 'auto' (found by the sync script after
 *                               "not found" at the default) or 'lookup' (a registrar search)
 *   data/sync_queue.txt         domain|action|requested_by|time   action: sync, lookup, enable (turn DNSSEC on) or new
 *                               (a new domain, from the hooks); run by root's cron job (sync/process-queue.sh), as the
 *                               pages can neither read the DNSSEC keys nor have DirectAdmin sign a zone
 *   data/sync_running.txt       domain|action|requested_by: what the cron job's current run has still to do (root)
 *   data/dnssec_state.txt       "#dnssec=1" (DNSSEC on in DirectAdmin), then domain|signed or domain|keys (keys, zone
 *                               not signed) per zone with keys; written every minute by the cron job (root)
 *   data/auto_dnssec.txt        the users with "Turn on DNSSEC for new domains" on, one per line
 *   data/retry.txt              domain|next try|until: new domains not at any registrar yet, tried again (root)
 */
const PLUGIN_DATA_DIR = '/usr/local/directadmin/plugins/da_dnssec_sync_manager/data';

/** Every DirectAdmin user: name => ['usertype' => ..., 'creator' => ...], sorted by name. */
function daUsers() {
    $users = [];
    foreach (glob(DA_USERS_DIR . '/*/user.conf') ?: [] as $conf) {
        $u = ['usertype' => '', 'creator' => ''];
        foreach (@file($conf, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [] as $line) {
            foreach (['usertype', 'creator'] as $key) {
                if (strpos($line, $key . '=') === 0) {
                    $u[$key] = substr($line, strlen($key) + 1);
                }
            }
        }
        $users[basename(dirname($conf))] = $u;
    }
    ksort($users);
    return $users;
}

/**
 * Whose credentials the sync script uses for the domains of $owner: a reseller's or admin's own domains its own, when
 * it has them; any other domain those of the reseller (or admin) that created the owner. $u: the owner's daUsers() entry.
 */
function credentialsHolder($owner, $u, $credsDir) {
    if (in_array($u['usertype'] ?? '', ['reseller', 'admin'], true) && credentialsExist($owner, $credsDir)) {
        return $owner;
    }
    return $u['creator'] ?? '';
}

/**
 * The domains and domain pointers on the server, or with $reseller those of the reseller's own account and of the users
 * it created: domain => ['domain', 'owner', 'holder' (credentialsHolder), 'reseller' (the reseller or admin account the
 * domain falls under: the owner itself for a reseller or admin, else its creator), 'pointer_of' ('' for a domain)].
 */
function listDomains($credsDir, $reseller = null) {
    $users = daUsers();
    $rows  = [];
    foreach ($users as $name => $u) {
        if ($reseller !== null && $name !== $reseller && $u['creator'] !== $reseller) {
            continue;
        }
        $holder = credentialsHolder($name, $u, $credsDir);
        $group  = in_array($u['usertype'], ['reseller', 'admin'], true) ? $name : $u['creator'];
        $list   = DA_USERS_DIR . '/' . $name . '/domains.list';
        foreach (is_readable($list) ? file($list, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) : [] as $domain) {
            $domain = strtolower(trim($domain));
            if ($domain === '') continue;
            $rows[$domain] = ['domain' => $domain, 'owner' => $name, 'holder' => $holder, 'reseller' => $group, 'pointer_of' => ''];
            $pointers = DA_USERS_DIR . '/' . $name . '/domains/' . $domain . '.pointers';
            foreach (is_readable($pointers) ? file($pointers, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) : [] as $line) {
                $pointer = strtolower(trim(explode('=', $line, 2)[0]));
                if ($pointer !== '' && !isset($rows[$pointer])) {
                    $rows[$pointer] = ['domain' => $pointer, 'owner' => $name, 'holder' => $holder, 'reseller' => $group, 'pointer_of' => $domain];
                }
            }
        }
    }
    ksort($rows);
    return $rows;
}

/** Normalises a submitted domain name; '' when it is not one. */
function cleanDomain($domain) {
    $domain = strtolower(trim((string) $domain));
    return preg_match('/^[a-z0-9](?:[a-z0-9.\-]*[a-z0-9])?$/', $domain) && strpos($domain, '.') !== false ? $domain : '';
}

/** domain => ['registrar', 'set_by', 'date'] from data/domain_registrars.txt. */
function readDomainRegistrars($dataDir = PLUGIN_DATA_DIR) {
    $file   = $dataDir . '/domain_registrars.txt';
    $result = [];
    foreach (is_readable($file) ? file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) : [] as $line) {
        $p = explode('|', $line);
        if (count($p) >= 2 && $p[0] !== '' && $p[1] !== '') {
            $result[$p[0]] = ['registrar' => $p[1], 'set_by' => $p[2] ?? '', 'date' => $p[3] ?? ''];
        }
    }
    return $result;
}

/** Sets (or with $registrar '' clears) the registrar of one domain, under the lock the sync script takes too. */
function setDomainRegistrar($domain, $registrar, $setBy, $dataDir = PLUGIN_DATA_DIR) {
    $file = $dataDir . '/domain_registrars.txt';
    $new  = !file_exists($file);
    $fh   = @fopen($file, 'c+');
    if (!$fh) {
        return false;
    }
    flock($fh, LOCK_EX);
    $lines = [];
    foreach (explode("\n", stream_get_contents($fh)) as $line) {
        if ($line !== '' && explode('|', $line, 2)[0] !== $domain) {
            $lines[] = $line;
        }
    }
    if ($registrar !== '') {
        $lines[] = $domain . '|' . $registrar . '|' . $setBy . '|' . date('Y-m-d');
    }
    ftruncate($fh, 0);
    rewind($fh);
    fwrite($fh, empty($lines) ? '' : implode("\n", $lines) . "\n");
    fflush($fh);
    flock($fh, LOCK_UN);
    fclose($fh);
    if ($new) {
        chmod($file, 0644);
    }
    return true;
}

/** The queue actions, ranked as the cron job ranks them for one domain: the highest wins (it includes the others). */
const QUEUE_ACTIONS = ['sync' => 1, 'lookup' => 2, 'new' => 3, 'enable' => 4];

/** Queues a request (sync, lookup or enable) for root's cron job. */
function enqueueSync($domain, $action, $requestedBy, $dataDir = PLUGIN_DATA_DIR) {
    return enqueueSyncs([$domain], $action, $requestedBy, $dataDir);
}

/** Queues the same request for several domains at once. */
function enqueueSyncs(array $domains, $action, $requestedBy, $dataDir = PLUGIN_DATA_DIR) {
    if (!in_array($action, ['sync', 'lookup', 'enable'], true) || empty($domains)) {
        return false;
    }
    $lines = '';
    foreach ($domains as $domain) {
        $lines .= $domain . '|' . $action . '|' . $requestedBy . '|' . time() . "\n";
    }
    $file = $dataDir . '/sync_queue.txt';
    $new  = !file_exists($file);
    $ok   = file_put_contents($file, $lines, FILE_APPEND | LOCK_EX) !== false;
    if ($ok && $new) {
        chmod($file, 0644);
    }
    return $ok;
}

/**
 * What is waiting in the queue or being run: domain => ['action' (the one that wins), 'time' (earliest; 0 while
 * running), 'running' (the cron job's current run has it)].
 */
function queuedSyncs($dataDir = PLUGIN_DATA_DIR) {
    $result = [];
    $add = function ($line, $running) use (&$result) {
        $p = explode('|', $line);
        if (count($p) < 2 || !isset(QUEUE_ACTIONS[$p[1]])) return;
        $time = $running ? 0 : (int) ($p[3] ?? 0);
        if (!isset($result[$p[0]])) {
            $result[$p[0]] = ['action' => $p[1], 'time' => $time, 'running' => $running];
            return;
        }
        $r = &$result[$p[0]];
        if (QUEUE_ACTIONS[$p[1]] > QUEUE_ACTIONS[$r['action']]) $r['action'] = $p[1];
        $r['running'] = $r['running'] || $running;
        $r['time']    = $r['time'] === 0 ? $time : ($time === 0 ? $r['time'] : min($r['time'], $time));
    };
    foreach (['sync_running.txt' => true, 'sync_queue.txt' => false] as $name => $running) {
        $file = $dataDir . '/' . $name;
        foreach (is_readable($file) ? file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) : [] as $line) {
            $add($line, $running);
        }
    }
    return $result;
}

/**
 * DNSSEC in DirectAdmin and per zone, as root's cron job last saw it (data/dnssec_state.txt):
 * ['known' => the cron job has written it, 'enabled' => DNSSEC on in DirectAdmin (null: unknown),
 *  'domains' => domain => 'signed' or 'keys' (keys, zone not signed); a zone that is not listed has no keys].
 */
function readDnssecState($dataDir = PLUGIN_DATA_DIR) {
    $file   = $dataDir . '/dnssec_state.txt';
    $result = ['known' => false, 'enabled' => null, 'domains' => []];
    if (!is_readable($file)) {
        return $result;
    }
    $result['known'] = true;
    foreach (file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [] as $line) {
        if (strpos($line, '#dnssec=') === 0) {
            $v = trim(substr($line, 8));
            $result['enabled'] = $v === '1' ? true : ($v === '0' ? false : null);
            continue;
        }
        $p = explode('|', $line);
        if (count($p) >= 2 && in_array($p[1], ['signed', 'keys'], true)) {
            $result['domains'][$p[0]] = $p[1];
        }
    }
    return $result;
}

/** signed, keys or off (no keys); unknown when the cron job has not written the state yet. */
function dnssecOf($state, $domain) {
    return $state['known'] ? ($state['domains'][$domain] ?? 'off') : 'unknown';
}

/** The users with "Turn on DNSSEC for new domains" on. */
function autoDnssecUsers($dataDir = PLUGIN_DATA_DIR) {
    $file = $dataDir . '/auto_dnssec.txt';
    return is_readable($file) ? array_values(array_filter(array_map('trim', file($file, FILE_IGNORE_NEW_LINES)), 'strlen')) : [];
}

/** Turns "Turn on DNSSEC for new domains" on or off for $user. */
function setAutoDnssec($user, $on, $dataDir = PLUGIN_DATA_DIR) {
    $file = $dataDir . '/auto_dnssec.txt';
    $new  = !file_exists($file);
    $fh   = @fopen($file, 'c+');
    if (!$fh) {
        return false;
    }
    flock($fh, LOCK_EX);
    $users = array_values(array_filter(array_map('trim', explode("\n", stream_get_contents($fh))), function ($u) use ($user) {
        return $u !== '' && $u !== $user;
    }));
    if ($on) {
        $users[] = $user;
    }
    sort($users);
    ftruncate($fh, 0);
    rewind($fh);
    fwrite($fh, empty($users) ? '' : implode("\n", $users) . "\n");
    fflush($fh);
    flock($fh, LOCK_UN);
    fclose($fh);
    if ($new) {
        chmod($file, 0644);
    }
    return true;
}

/** New domains that are tried again because no registrar had them yet: domain => ['next' => epoch, 'until' => epoch]. */
function readRetries($dataDir = PLUGIN_DATA_DIR) {
    $file   = $dataDir . '/retry.txt';
    $result = [];
    foreach (is_readable($file) ? file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) : [] as $line) {
        $p = explode('|', $line);
        if (count($p) >= 3 && ctype_digit($p[1]) && ctype_digit($p[2])) {
            $result[$p[0]] = ['next' => (int) $p[1], 'until' => (int) $p[2]];
        }
    }
    return $result;
}

/** The domains the exclusion list currently excludes (an expired exclusion no longer does): domain => true. */
function excludedDomains($dataDir = PLUGIN_DATA_DIR) {
    $file   = $dataDir . '/excluded.txt';
    $result = [];
    foreach (is_readable($file) ? file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) : [] as $line) {
        $entry = parseExclusionEntry($line);
        if ($entry['domain'] !== '' && !isExclusionExpired($entry)) {
            $result[$entry['domain']] = true;
        }
    }
    return $result;
}

/** The last sync result of a domain (the sync script's data/sync/<domain>.json), or []. */
function readSyncStatus($domain, $dataDir = PLUGIN_DATA_DIR) {
    $file = $dataDir . '/sync/' . $domain . '.json';
    $json = is_readable($file) ? json_decode(file_get_contents($file), true) : null;
    return is_array($json) ? $json : [];
}

/** A badge for a sync status (ok, excluded, pending, error). */
function syncStatusBadge($status) {
    switch ($status) {
        case 'ok':       return evoBadge('success', 'OK');
        case 'excluded': return evoBadge('warning', 'Excluded');
        case 'pending':  return evoBadge('neutral', 'Pending');
        default:         return evoBadge('error', 'Error');
    }
}

/*
 * Look and feel: class lists of DirectAdmin's Evolution skin (taken from its own components on DA 1.716), so the pages
 * look like the panel's own; exec/base.php loads the panel's stylesheets into the plugin frame. Kept in one place:
 * when a DA update renames something, fix it here. evo-* classes are this plugin's own (base.php) for what the skin
 * has no class for.
 */
const EVO_UI = [
    'title'          => 'm-0 truncate font-sans text-lg font-medium leading-relaxed md:text-2xl',
    'title-bar'      => 'flex grow items-center gap-2 overflow-hidden sm:border-b',
    'stack'          => 'flex flex-col gap-6',
    'heading'        => 'm-0 text-lg font-medium',
    'muted'          => 'm-0 text-gray-600 dark:text-gray-400',
    'hint'           => 'text-xs text-gray-600 dark:text-gray-400',
    'tabs'           => 'route-tabs',
    'tab'            => 'tw-button -tw-button-plain -tw-button-primary -tw-button-xs rounded-md focus:border-0',
    'tab-active'     => 'tw-button -tw-button-outline -tw-button-primary -tw-button-xs rounded-md focus:border-0',
    'table-wrap'     => 'tw-table-wrapper',
    'table'          => 'tw-table m-0 min-w-full border-collapse border-spacing-0 -separators-horizontal -spacing-default -striped-rows -align-left',
    'button'         => 'tw-button -tw-button-solid -tw-button-primary -tw-button-sm rounded-md w-fit whitespace-nowrap',
    'button-danger'  => 'tw-button -tw-button-solid -tw-button-danger -tw-button-sm rounded-md w-fit whitespace-nowrap',
    'button-addon'   => 'tw-button -tw-button-outline -tw-button-neutral -tw-button-sm',
    'row-button'     => 'tw-button -tw-button-outline -tw-button-primary -tw-button-xs rounded-md w-fit whitespace-nowrap',
    'row-button-del' => 'tw-button -tw-button-outline -tw-button-danger -tw-button-xs rounded-md w-fit',
    'notice'         => 'flex min-h-16 w-full items-center gap-4 rounded-md px-4 py-2 text-sm font-medium leading-relaxed ring-1',
    'notice-error'   => 'bg-danger-100/50 text-danger-700 ring-danger dark:bg-danger-900/25 dark:text-danger-200',
    'notice-success' => 'bg-safe-100/50 text-safe-700 ring-safe dark:bg-safe-900/25 dark:text-safe-200',
    'notice-info'    => 'bg-primary-100/50 text-primary-700 ring-primary dark:bg-primary-900/25 dark:text-primary-200',
    'notice-warning' => 'evo-notice-warning ring-1',
    'badge'          => 'inline-flex items-center font-sans font-medium px-2 py-1 gap-2 text-xs rounded-md',
    'badge-neutral'  => 'bg-neutral-100 text-on-surface dark:border dark:border-neutral-700 dark:bg-neutral-900',
    'badge-success'  => 'bg-safe-100 text-safe-800 dark:bg-safe-900/25 dark:text-safe-200',
    'badge-error'    => 'bg-danger-100 text-danger-800 dark:bg-danger-900/25 dark:text-danger-200',
    'badge-warning'  => 'evo-badge-warning',
    'box'            => 'm-0 rounded border p-4',
    'legend'         => 'px-1 text-lg font-medium',
    'row-dim'        => 'text-gray-500',
];

/** Class attribute value for one or more EVO_UI keys. */
function ui(...$keys) {
    return implode(' ', array_map(function ($k) { return EVO_UI[$k]; }, $keys));
}

/** Heroicons (MIT), as the skin uses them in its notices. */
const EVO_ICONS = [
    'success' => 'M10 18a8 8 0 100-16 8 8 0 000 16zm3.857-9.809a.75.75 0 00-1.214-.882l-3.483 4.79-1.88-1.88a.75.75 0 10-1.06 1.061l2.5 2.5a.75.75 0 001.137-.089l4-5.5z',
    'error'   => 'M18 10a8 8 0 11-16 0 8 8 0 0116 0zm-8-5a.75.75 0 01.75.75v4.5a.75.75 0 01-1.5 0v-4.5A.75.75 0 0110 5zm0 10a1 1 0 100-2 1 1 0 000 2z',
    'warning' => 'M8.485 2.495c.673-1.167 2.357-1.167 3.03 0l6.28 10.875c.673 1.167-.17 2.625-1.516 2.625H3.72c-1.347 0-2.189-1.458-1.515-2.625L8.485 2.495zM10 5a.75.75 0 01.75.75v3.5a.75.75 0 01-1.5 0v-3.5A.75.75 0 0110 5zm0 9a1 1 0 100-2 1 1 0 000 2z',
    'info'    => 'M18 10a8 8 0 11-16 0 8 8 0 0116 0zm-7-4a1 1 0 11-2 0 1 1 0 012 0zM9 9a.75.75 0 000 1.5h.253a.25.25 0 01.244.304l-.459 2.066A1.75 1.75 0 0010.747 15H11a.75.75 0 000-1.5h-.253a.25.25 0 01-.244-.304l.459-2.066A1.75 1.75 0 009.253 9H9z',
];

/** A notice like the skin's own, as a string; $html is already escaped markup. type: success, error, warning, info. */
function evoNoticeHtml($type, $html) {
    return '<div class="' . ui('notice', 'notice-' . $type) . '" role="' . ($type === 'error' ? 'alert' : 'status') . '">'
        . '<svg class="size-8 shrink-0" viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path fill-rule="evenodd" clip-rule="evenodd" d="'
        . EVO_ICONS[$type] . '"/></svg><div class="grow word-break-word">' . $html . '</div></div>';
}

function evoNotice($type, $html) {
    echo evoNoticeHtml($type, $html);
}

/** A badge; type: neutral, success, error, warning. $text is plain text. */
function evoBadge($type, $text) {
    return '<span class="' . ui('badge', 'badge-' . $type) . '">' . htmlspecialchars($text) . '</span>';
}

/**
 * Page title, tabs and the flash message; opens the page container that evoPageEnd() closes.
 * $level: admin or reseller; $active: the page file of the active tab ('' for the first tab).
 */
function evoPageStart($level, $active, $flash = '', $flashOk = false) {
    $base = $level === 'admin' ? '/CMD_PLUGINS_ADMIN/da_dnssec_sync_manager' : '/CMD_PLUGINS_RESELLER/da_dnssec_sync_manager';
    $tabs = ['' => 'Domain Exceptions', 'domains.html' => 'Domains', 'tld_exceptions.html' => 'TLD Exceptions', 'credentials.html' => 'Credentials'];
    if ($level === 'admin') {
        $tabs += ['status.html' => 'Status', 'logs.html' => 'Logs'];
    }
    // The tab last opened (in this browser): opening the plugin from the panel's menu (its bare URL, no query string)
    // goes back to it. The Domain Exceptions tab itself links to index.html, so it can still be chosen.
    $here = isset($tabs[$active]) && $active !== '' ? $active : 'index.html';
    echo '<script>(function () {'
        . ' var key = ' . json_encode('da_dnssec_sync_manager:tab:' . $level) . ', here = ' . json_encode($here) . ';'
        . ' try {'
        . '  var last = localStorage.getItem(key);'
        . '  if (/\/da_dnssec_sync_manager\/?$/.test(location.pathname) && location.search === "" && last && last !== here'
        . '   && /^[a-z_]+\.html$/.test(last)) { location.replace(' . json_encode($base . '/') . ' + last); return; }'
        . '  localStorage.setItem(key, here);'
        . ' } catch (e) { /* no storage */ }'
        . '})();</script>';
    echo '<div class="evo-page"><div class="flex flex-col gap-2 pb-4"><div class="' . ui('title-bar') . '">'
        . '<h2 class="' . ui('title') . '">DNSSEC Sync Manager</h2></div></div><div class="' . ui('stack') . '">';
    echo '<nav class="' . ui('tabs') . '">';
    foreach ($tabs as $page => $label) {
        $on = $page === $active;
        echo '<a class="' . ui($on ? 'tab-active' : 'tab') . '"' . ($on ? ' aria-current="page"' : '')
            . ' href="' . $base . '/' . ($page !== '' ? $page : 'index.html') . '">' . htmlspecialchars($label) . '</a>';
    }
    echo '</nav>';
    if ($flash !== '') {
        evoNotice($flashOk ? 'success' : 'error', $flash);   // the pages pass $flash already escaped
    }
}

function evoPageEnd() {
    echo '</div></div>';
}

/**
 * The Credentials page's forms for the logged-in user: the default registrar, and per registrar its credential inputs
 * with Save and Remove. $level: admin or reseller.
 */
function evoCredentialsForms($level, $username, $credsDir) {
    $action     = ($level === 'admin' ? '/CMD_PLUGINS_ADMIN' : '/CMD_PLUGINS_RESELLER') . '/da_dnssec_sync_manager/credentials_save.html';
    $creds      = readCredentials($username, $credsDir);
    $configured = configuredRegistrars($creds);
    $default    = defaultRegistrar($creds);

    if (empty($configured)) {
        evoNotice('info', 'No registrar is set up yet. Enter the API credentials of at least one registrar below; the first one becomes your default registrar.');
    } else {
        echo '<fieldset class="' . ui('box') . ' max-w-2xl"><legend class="' . ui('legend') . '">Default registrar</legend>';
        echo '<p class="' . ui('muted') . ' mb-3">Domains are synced at the default registrar, unless another registrar is chosen for them on the Domains tab.'
            . ' When the default registrar does not have a domain, the sync looks it up at your other registrars and remembers where it is.</p>';
        if (count($configured) > 1) {
            echo '<form method="post" action="' . $action . '" class="flex flex-wrap items-center gap-2">'
                . '<input type="hidden" name="action" value="default">'
                . '<select name="registrar" aria-label="Default registrar">';
            foreach ($configured as $id) {
                echo '<option value="' . htmlspecialchars($id) . '"' . ($id === $default ? ' selected' : '') . '>'
                    . htmlspecialchars(REGISTRARS[$id]['name']) . '</option>';
            }
            echo '</select><button type="submit" class="' . ui('button') . '">Save</button></form>';
        } else {
            echo '<p class="m-0">' . evoBadge('success', REGISTRARS[$default]['name']) . '</p>';
        }
        echo '</fieldset>';
    }

    echo '<div class="evo-cards">';   // the registrars side by side, wrapping when the page is narrow
    foreach (REGISTRARS as $id => $def) {
        $isSet   = in_array($id, $configured, true);
        $idSafe  = htmlspecialchars($id);
        echo '<fieldset class="' . ui('box') . '"><legend class="' . ui('legend') . '">' . htmlspecialchars($def['name']) . '</legend>';
        echo '<div class="mb-3 flex flex-wrap gap-2">'
            . ($isSet ? evoBadge('success', 'Configured') : evoBadge('neutral', 'Not configured'))
            . ($id === $default ? evoBadge('neutral', 'Default') : '') . '</div>';
        echo '<form method="post" action="' . $action . '">'
            . '<input type="hidden" name="action" value="save"><input type="hidden" name="registrar" value="' . $idSafe . '">';
        foreach ($def['fields'] as $name => $field) {
            $n     = htmlspecialchars($name);
            $input = '<input type="' . ($field['secret'] ? 'password' : 'text') . '" id="' . $n . '" name="' . $n . '" class="w-full"'
                . ' value="' . htmlspecialchars($creds[$field['conf']] ?? '') . '"'
                . ' placeholder="' . htmlspecialchars($field['placeholder']) . '"'
                . ' autocomplete="' . ($field['secret'] ? 'new-password' : 'off') . '">';
            echo '<div class="mb-4"><label for="' . $n . '" class="evo-label">' . htmlspecialchars($field['label']) . '</label>';
            if ($field['secret']) {
                echo '<div class="evo-input-group">' . $input
                    . '<button class="' . ui('button-addon') . '" type="button" onclick="toggleVisibility(this,\'' . $n . '\')" title="Show/hide">'
                    . eyeIcon() . '</button></div>';
            } else {
                echo $input;
            }
            echo '</div>';
        }
        echo '<div class="evo-card-actions flex flex-wrap items-center gap-2"><button type="submit" class="' . ui('button') . '">Save</button>';
        if ($isSet) {
            // The Remove button belongs to its own form, below (forms cannot be nested).
            echo '<button type="submit" form="remove-' . $idSafe . '" class="' . ui('button-danger') . '">Remove</button>';
        }
        echo '</div></form>';
        if ($isSet) {
            echo '<form id="remove-' . $idSafe . '" method="post" action="' . $action . '" hidden>'
                . '<input type="hidden" name="action" value="delete"><input type="hidden" name="registrar" value="' . $idSafe . '"></form>';
        }
        echo '</fieldset>';
    }
    echo '</div>';
    ?>
<script>
function toggleVisibility(btn, fieldId) {
    var input = document.getElementById(fieldId);
    var show  = input.type === 'password';
    input.type = show ? 'text' : 'password';
    btn.querySelector('.eye-show').style.display = show ? 'none' : '';
    btn.querySelector('.eye-hide').style.display = show ? ''     : 'none';
}
</script>
    <?php
}

/** Show/hide icons (Bootstrap Icons, MIT) for the button beside a secret input. */
function eyeIcon() {
    return '
<svg class="eye-show" xmlns="http://www.w3.org/2000/svg" width="16" height="16" fill="currentColor" viewBox="0 0 16 16">
  <path d="M16 8s-3-5.5-8-5.5S0 8 0 8s3 5.5 8 5.5S16 8 16 8zM1.173 8a13.133 13.133 0 0 1 1.66-2.043C4.12 4.668 5.88 3.5 8 3.5c2.12 0 3.879 1.168 5.168 2.457A13.133 13.133 0 0 1 14.828 8c-.058.087-.122.183-.195.288-.335.48-.83 1.12-1.465 1.755C11.879 11.332 10.119 12.5 8 12.5c-2.12 0-3.879-1.168-5.168-2.457A13.134 13.134 0 0 1 1.172 8z"/>
  <path d="M8 5.5a2.5 2.5 0 1 0 0 5 2.5 2.5 0 0 0 0-5zM4.5 8a3.5 3.5 0 1 1 7 0 3.5 3.5 0 0 1-7 0z"/>
</svg>
<svg class="eye-hide" xmlns="http://www.w3.org/2000/svg" width="16" height="16" fill="currentColor" viewBox="0 0 16 16" style="display:none">
  <path d="M13.359 11.238C15.06 9.72 16 8 16 8s-3-5.5-8-5.5a7.028 7.028 0 0 0-2.79.588l.77.771A5.944 5.944 0 0 1 8 3.5c2.12 0 3.879 1.168 5.168 2.457A13.134 13.134 0 0 1 14.828 8c-.058.087-.122.183-.195.288-.335.48-.83 1.12-1.465 1.755-.165.165-.337.328-.517.486l.708.709z"/>
  <path d="M11.297 9.176a3.5 3.5 0 0 0-4.474-4.474l.823.823a2.5 2.5 0 0 1 2.829 2.829l.822.822zm-2.943 1.299.822.822a3.5 3.5 0 0 1-4.474-4.474l.823.823a2.5 2.5 0 0 0 2.829 2.829z"/>
  <path d="M3.35 5.47c-.18.16-.353.322-.518.487A13.134 13.134 0 0 0 1.172 8l.195.288c.335.48.83 1.12 1.465 1.755C4.121 11.332 5.881 12.5 8 12.5c.716 0 1.39-.133 2.02-.36l.77.772A7.029 7.029 0 0 1 8 13.5C3 13.5 0 8 0 8s.939-1.721 2.641-3.238l.708.709zm10.296 8.884-12-12 .708-.708 12 12-.708.708z"/>
</svg>';
}
