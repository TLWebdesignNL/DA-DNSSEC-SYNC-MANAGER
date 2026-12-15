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

// The submitted value of one registrar field, trimmed.
function credentialFieldValue($field, $name, $post) {
    $value = $post[$name] ?? '';
    return is_string($value) ? trim($value) : '';
}

// True when every field of the registrar was left empty (the save pages then keep the stored credentials).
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

// Returns ['success' => bool, 'message' => string]
// $registrar: a key of REGISTRARS
// $fields: array of POST field name => value (only the registrar's own fields are read)
function saveCredentials($registrar, $fields, $username, $credsDir) {
    $registrar = strtolower(trim($registrar));
    if (!isset(REGISTRARS[$registrar])) {
        return ['success' => false, 'message' => 'Error: Unknown registrar.'];
    }

    $escaped = function($v) { return str_replace("'", "'\\''", $v); };
    $def    = REGISTRARS[$registrar];
    $values = [];

    foreach ($def['fields'] as $name => $field) {
        $values[$name] = credentialFieldValue($field, $name, $fields);
        if ($values[$name] === '') {
            return ['success' => false, 'message' => $def['required']];
        }
    }

    $confFields = [];
    foreach ($def['fields'] as $name => $field) {
        if (isset($field['pattern']) && !preg_match($field['pattern'], $values[$name])) {
            return ['success' => false, 'message' => $field['invalid']];
        }
        $confFields[$field['conf']] = $values[$name];
    }

    if (!is_dir($credsDir)) {
        mkdir($credsDir, 0700, true);
        chown($credsDir, 'diradmin');
    }

    $file    = $credsDir . '/' . $username . '.conf';
    $content = "REGISTRAR='" . $escaped($registrar) . "'\n";
    foreach ($confFields as $key => $value) {
        $content .= $key . "='" . $escaped($value) . "'\n";
    }

    if (file_put_contents($file, $content, LOCK_EX) === false) {
        return ['success' => false, 'message' => 'Error: Could not write credentials file.'];
    }

    chmod($file, 0600);
    chown($file, 'diradmin');
    return ['success' => true, 'message' => 'Credentials saved successfully.'];
}

// Returns key => value pairs from a bash single-quoted credentials conf file
function readCredentials($username, $credsDir) {
    $file = $credsDir . '/' . $username . '.conf';
    if (!file_exists($file)) return [];
    $result = [];
    foreach (file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) as $line) {
        if (preg_match("/^(\w+)='(.*)'$/", $line, $m)) {
            $result[$m[1]] = str_replace("'\\''", "'", $m[2]);   // saveCredentials() writes ' as '\''
        }
    }
    return $result;
}

// Returns ['success' => bool, 'message' => string]
function deleteCredentials($username, $credsDir) {
    $file = $credsDir . '/' . $username . '.conf';

    if (!file_exists($file)) {
        return ['success' => false, 'message' => 'Error: No credentials file found.'];
    }

    if (!unlink($file)) {
        return ['success' => false, 'message' => 'Error: Could not delete credentials file.'];
    }

    return ['success' => true, 'message' => 'Credentials removed.'];
}

// Returns true if a credentials file exists for the given username
function credentialsExist($username, $credsDir) {
    return file_exists($credsDir . '/' . $username . '.conf');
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
    $tabs = ['' => 'Domain Exceptions', 'tld_exceptions.html' => 'TLD Exceptions', 'credentials.html' => 'Credentials'];
    if ($level === 'admin') {
        $tabs += ['status.html' => 'Status', 'logs.html' => 'Logs'];
    }
    echo '<div class="evo-page"><div class="flex flex-col gap-2 pb-4"><div class="' . ui('title-bar') . '">'
        . '<h2 class="' . ui('title') . '">DNSSEC Sync Manager</h2></div></div><div class="' . ui('stack') . '">';
    echo '<nav class="' . ui('tabs') . '">';
    foreach ($tabs as $page => $label) {
        $on = $page === $active;
        echo '<a class="' . ui($on ? 'tab-active' : 'tab') . '"' . ($on ? ' aria-current="page"' : '')
            . ' href="' . $base . ($page !== '' ? '/' . $page : '') . '">' . htmlspecialchars($label) . '</a>';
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
 * The registrar picker and each registrar's credential inputs for the Credentials page form, with the script that
 * shows only the chosen registrar's inputs. $currentCreds: the stored credentials (readCredentials()), shown in the inputs.
 */
function evoRegistrarFields($currentReg, $currentCreds) {
    echo '<div class="mb-4"><label for="registrar" class="evo-label">Registrar</label>'
        . '<select id="registrar" name="registrar" class="w-full" onchange="toggleRegistrarFields(this.value)">';
    foreach (REGISTRARS as $id => $def) {
        echo '<option value="' . htmlspecialchars($id) . '"' . ($id === $currentReg ? ' selected' : '') . '>'
            . htmlspecialchars($def['name']) . '</option>';
    }
    echo '</select></div>';

    foreach (REGISTRARS as $id => $def) {
        echo '<div id="fields-' . htmlspecialchars($id) . '" data-registrar-fields="' . htmlspecialchars($id) . '">';
        foreach ($def['fields'] as $name => $field) {
            $n     = htmlspecialchars($name);
            $input = '<input type="' . ($field['secret'] ? 'password' : 'text') . '" id="' . $n . '" name="' . $n . '" class="w-full"'
                . ' value="' . htmlspecialchars($currentCreds[$field['conf']] ?? '') . '"'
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
        echo '</div>';
    }
    ?>
<script>
function toggleRegistrarFields(registrar) {
    document.querySelectorAll('[data-registrar-fields]').forEach(function (el) {
        el.style.display = el.getAttribute('data-registrar-fields') === registrar ? '' : 'none';
    });
}
function toggleVisibility(btn, fieldId) {
    var input = document.getElementById(fieldId);
    var show  = input.type === 'password';
    input.type = show ? 'text' : 'password';
    btn.querySelector('.eye-show').style.display = show ? 'none' : '';
    btn.querySelector('.eye-hide').style.display = show ? ''     : 'none';
}
toggleRegistrarFields(document.getElementById('registrar').value);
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
