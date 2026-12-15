<?php
/*
 * The Domains tab (admin and reseller): per domain the registrar it is synced at, its last sync result, and buttons to
 * sync it or to find its registrar. Those requests go into the sync queue, which root's cron job runs every minute.
 */

require_once(__DIR__ . '/functions.php');

function domainsBase($level) {
    return ($level === 'admin' ? '/CMD_PLUGINS_ADMIN' : '/CMD_PLUGINS_RESELLER') . '/da_dnssec_sync_manager';
}

/** "found by the sync on 2026-12-15", "set by admin on ..." for a domain_registrars.txt entry. */
function domainRegistrarOrigin($entry) {
    $date = $entry['date'] !== '' ? ' on ' . $entry['date'] : '';
    switch ($entry['set_by']) {
        case 'auto':   return 'Found by the sync' . $date;
        case 'lookup': return 'Found by a registrar search' . $date;
        case '':       return 'Set' . $date;
        default:       return 'Set by ' . $entry['set_by'] . $date;
    }
}

/**
 * Handles a form of the Domains tab: action set (registrar, '' for the default), sync or lookup.
 * Returns ['success' => bool, 'message' => string]
 */
function handleDomainAction($level, $user, $post) {
    $credsDir = PLUGIN_DATA_DIR . '/credentials';
    $action   = $post['action'] ?? '';
    $domain   = cleanDomain($post['domain'] ?? '');
    if ($domain === '') {
        return ['success' => false, 'message' => 'Error: Invalid domain.'];
    }
    $owner = findDomainOwner($domain);
    if ($owner === '') {
        return ['success' => false, 'message' => 'Error: ' . $domain . ' is not a domain on this server.'];
    }
    $ownerInfo = ['usertype' => daUserSetting($owner, 'usertype'), 'creator' => daUserSetting($owner, 'creator')];
    if ($level !== 'admin' && $owner !== $user && $ownerInfo['creator'] !== $user) {
        return ['success' => false, 'message' => 'Error: ' . $domain . ' is not one of your domains or your users\' domains.'];
    }

    $holder     = credentialsHolder($owner, $ownerInfo, $credsDir);
    $creds      = $holder !== '' ? readCredentials($holder, $credsDir) : [];
    $configured = configuredRegistrars($creds);
    if (empty($configured)) {
        return ['success' => false, 'message' => 'Error: No registrar credentials are set up for ' . $domain
            . ($holder !== '' ? ' (credentials of ' . $holder . ')' : '') . '. Set them up on the Credentials tab first.'];
    }

    switch ($action) {
        case 'set':
            $registrar = $post['registrar'] ?? '';
            if ($registrar !== '' && !in_array($registrar, $configured, true)) {
                return ['success' => false, 'message' => 'Error: No credentials are set up for that registrar.'];
            }
            if (!setDomainRegistrar($domain, $registrar, $user)) {
                return ['success' => false, 'message' => 'Error: Could not save the registrar of ' . $domain . '.'];
            }
            $label = $registrar !== '' ? registrarLabel($registrar) : 'the default (' . registrarLabel(defaultRegistrar($creds)) . ')';
            if (!enqueueSync($domain, 'sync', $user)) {
                return ['success' => true, 'message' => 'Registrar of ' . $domain . ' set to ' . $label . ', but the sync could not be queued: use Sync now.'];
            }
            return ['success' => true, 'message' => 'Registrar of ' . $domain . ' set to ' . $label . '. A sync is queued and runs within a minute.'];
        case 'sync':
        case 'lookup':
            if (!enqueueSync($domain, $action, $user)) {
                return ['success' => false, 'message' => 'Error: Could not queue the request.'];
            }
            return ['success' => true, 'message' => ($action === 'sync' ? 'Sync of ' : 'Registrar search for ') . $domain
                . ' queued. It runs within a minute; this page shows the result.'];
        default:
            return ['success' => false, 'message' => 'Error: Invalid action.'];
    }
}

/** The Domains tab. $level: admin (every domain) or reseller (its own and its users' domains). */
function evoDomainsPage($level, $user) {
    $credsDir = PLUGIN_DATA_DIR . '/credentials';
    $action   = domainsBase($level) . '/domains_save.html';
    $domains  = listDomains($credsDir, $level === 'admin' ? null : $user);
    $prefs    = readDomainRegistrars();
    $queue    = queuedSyncs();
    $credsOf  = [];   // holder => readCredentials(), read once per holder

    [$flash, $flashOk] = flashFromQuery();
    evoPageStart($level, 'domains.html', $flash, $flashOk);

    echo '<p class="' . ui('muted') . '">The registrar each domain\'s DNSSEC keys are sent to. A domain uses the default registrar'
        . ($level === 'admin' ? ' of its reseller' : '') . ' unless you choose another one here. When the registrar reports that it does not have a domain,'
        . ' the sync looks the domain up at the other registrars with credentials and remembers where it was found.'
        . ' <strong>Find registrar</strong> does that lookup now. Changes and requests are carried out within a minute.</p>';

    $oldest = empty($queue) ? 0 : min(array_column($queue, 'time'));
    if ($oldest > 0 && time() - $oldest > 300) {
        evoNotice('warning', 'Requests have been waiting in the queue for ' . (int) floor((time() - $oldest) / 60) . ' minutes.'
            . ' They are run every minute by the cron job <code>/etc/cron.d/da_dnssec_sync_manager</code>: check that it exists'
            . ' (updating or reinstalling the plugin puts it back) and that cron is running.');
    }

    if (empty($domains)) {
        echo '<p class="' . ui('muted') . '">No domains found.</p>';
        evoPageEnd();
        return;
    }

    echo '<div class="flex flex-wrap items-center gap-2"><input type="search" id="domain-filter" class="evo-grow max-w-md"'
        . ' placeholder="Filter domains" aria-label="Filter domains" autocomplete="off">'
        . '<span class="' . ui('hint') . '" id="domain-count">' . count($domains) . ' domains</span></div>';

    echo '<div class="' . ui('table-wrap') . '"><table class="' . ui('table') . '" data-evo-sort id="domains-table"><thead><tr>'
        . '<th scope="col">Domain</th><th scope="col">Owner</th>'
        . ($level === 'admin' ? '<th scope="col">Credentials of</th>' : '')
        . '<th scope="col">Registrar</th><th scope="col">Last sync</th><th scope="col" data-nosort>Message</th>'
        . '<th scope="col" data-nosort><span class="sr-only">Actions</span></th></tr></thead><tbody>';

    foreach ($domains as $domain => $row) {
        $holder = $row['holder'];
        if (!isset($credsOf[$holder])) {
            $credsOf[$holder] = $holder !== '' ? readCredentials($holder, $credsDir) : [];
        }
        $configured = configuredRegistrars($credsOf[$holder]);
        $default    = defaultRegistrar($credsOf[$holder]);
        $pref       = $prefs[$domain] ?? null;
        $status     = readSyncStatus($domain);
        $queued     = $queue[$domain] ?? null;
        $d          = htmlspecialchars($domain);
        $effective  = ($pref && in_array($pref['registrar'], $configured, true)) ? $pref['registrar'] : $default;

        echo '<tr data-filter="' . htmlspecialchars(implode(' ', [$domain, $row['owner'], $holder, $effective !== '' ? registrarLabel($effective) : ''])) . '">';

        // Domain, owner, credentials holder
        echo '<td class="evo-break">' . $d
            . ($row['pointer_of'] !== '' ? '<div class="' . ui('hint') . '">Pointer to ' . htmlspecialchars($row['pointer_of']) . '</div>' : '')
            . '</td><td>' . htmlspecialchars($row['owner']) . '</td>';
        if ($level === 'admin') {
            echo '<td>' . htmlspecialchars($holder) . '</td>';
        }

        // Registrar
        echo '<td data-sort="' . htmlspecialchars($effective !== '' ? registrarLabel($effective) : '~') . '">';
        if (empty($configured)) {
            echo evoBadge('warning', 'No credentials')
                . '<div class="' . ui('hint') . '">' . ($holder === $user || $holder === ''
                    ? 'Set up a registrar on the Credentials tab'
                    : 'Not set up by ' . htmlspecialchars($holder)) . '</div>';
        } else {
            echo '<form method="post" action="' . $action . '" class="m-0">'
                . '<input type="hidden" name="action" value="set"><input type="hidden" name="domain" value="' . $d . '">'
                . '<select name="registrar" aria-label="Registrar of ' . $d . '" onchange="this.form.submit()">'
                . '<option value="">Default (' . htmlspecialchars(registrarLabel($default)) . ')</option>';
            foreach ($configured as $id) {
                echo '<option value="' . htmlspecialchars($id) . '"' . ($pref && $pref['registrar'] === $id ? ' selected' : '') . '>'
                    . htmlspecialchars(registrarLabel($id)) . '</option>';
            }
            if ($pref && !in_array($pref['registrar'], $configured, true)) {
                echo '<option value="' . htmlspecialchars($pref['registrar']) . '" selected disabled>'
                    . htmlspecialchars(registrarLabel($pref['registrar'])) . ' (no credentials: default used)</option>';
            }
            echo '</select><noscript> <button type="submit" class="' . ui('row-button') . '">Set</button></noscript></form>';
            if ($pref) {
                echo '<div class="' . ui('hint') . '">' . htmlspecialchars(domainRegistrarOrigin($pref)) . '</div>';
            }
        }
        echo '</td>';

        // Last sync
        $lastSync = $status['last_sync'] ?? '';
        echo '<td class="whitespace-nowrap" data-sort="' . htmlspecialchars($lastSync) . '">';
        if ($queued) {
            echo evoBadge('neutral', $queued['action'] === 'lookup' ? 'Search queued' : 'Sync queued') . ' ';
        }
        if ($status) {
            echo syncStatusBadge($status['status'] ?? '')
                . '<div class="' . ui('hint') . '">' . htmlspecialchars(formatSyncTime($lastSync))
                . (($status['registrar'] ?? '') !== '' ? ' · ' . htmlspecialchars(registrarLabel($status['registrar'])) : '') . '</div>';
        } elseif (!$queued) {
            echo '<span class="' . ui('hint') . '">Not synced yet</span>';
        }
        echo '</td><td class="' . ui('hint') . ' evo-break">' . htmlspecialchars($status['message'] ?? '') . '</td>';

        // Actions
        echo '<td><form method="post" action="' . $action . '" class="m-0 flex flex-wrap gap-2">'
            . '<input type="hidden" name="domain" value="' . $d . '">'
            . '<button type="submit" name="action" value="sync" class="' . ui('row-button') . '"' . (empty($configured) ? ' disabled' : '') . '>Sync now</button>'
            . '<button type="submit" name="action" value="lookup" class="' . ui('row-button') . '"' . (empty($configured) ? ' disabled' : '')
            . ' title="Ask every registrar with credentials whether it has this domain, use the one that does, and sync there">Find registrar</button>'
            . '</form></td></tr>';
    }
    echo '</tbody></table></div>';
    ?>
<script>
(function () {
    var input = document.getElementById('domain-filter');
    var count = document.getElementById('domain-count');
    var rows  = document.querySelectorAll('#domains-table tbody tr');
    function apply() {
        var q = input.value.trim().toLowerCase(), shown = 0;
        rows.forEach(function (r) {
            var on = q === '' || r.getAttribute('data-filter').toLowerCase().indexOf(q) !== -1;
            r.style.display = on ? '' : 'none';
            if (on) shown++;
        });
        count.textContent = (q === '' ? rows.length : shown + ' of ' + rows.length) + ' domains';
    }
    input.addEventListener('input', apply);
    <?php if (!empty($queue)): ?>
    // Something is queued: look again in a while, unless the filter is in use.
    setTimeout(function () {
        if (input.value === '' && document.activeElement !== input) { location.replace(location.pathname); }
    }, 20000);
    <?php endif; ?>
})();
</script>
    <?php
    evoPageEnd();
}
