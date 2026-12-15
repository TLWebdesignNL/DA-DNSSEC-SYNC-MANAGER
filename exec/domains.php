<?php
/*
 * The Domains tab (admin and reseller): per domain whether DNSSEC is on, the registrar it is synced at and its last sync
 * result, with buttons to turn DNSSEC on, to sync or to find its registrar; and the setting that turns DNSSEC on for new
 * domains. Requests go into the sync queue, which root's cron job runs every minute.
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

/** Why DNSSEC cannot be turned on for a domain from this tab, or '' when it can. */
function enableBlocker($dnssec, $configured, $excluded, $state) {
    if ($state['enabled'] === false) return 'DNSSEC is turned off in DirectAdmin';
    if ($dnssec === 'unknown')       return 'The DNSSEC state is not known yet';
    if (empty($configured))          return 'No registrar credentials are set up for this domain';
    if ($excluded)                   return 'The domain is in the exclusion list (Domain Exceptions tab)';
    return '';
}

/**
 * The domains of this tab that DNSSEC can be turned on for: no signed zone yet, registrar credentials set up, not
 * excluded, and not already queued to be turned on. domain => true.
 */
function enableCandidates($level, $user, $state) {
    $credsDir   = PLUGIN_DATA_DIR . '/credentials';
    $excluded   = excludedDomains();
    $queue      = queuedSyncs();
    $configured = [];   // holder => its configured registrars
    $result     = [];
    foreach (listDomains($credsDir, $level === 'admin' ? null : $user) as $domain => $row) {
        $holder = $row['holder'];
        if (!isset($configured[$holder])) {
            $configured[$holder] = $holder !== '' ? configuredRegistrars(readCredentials($holder, $credsDir)) : [];
        }
        $dnssec = dnssecOf($state, $domain);
        $queued = $queue[$domain]['action'] ?? '';
        if (in_array($dnssec, ['off', 'keys'], true) && $queued !== 'enable' && $queued !== 'new'
            && enableBlocker($dnssec, $configured[$holder], isset($excluded[$domain]), $state) === '') {
            $result[$domain] = true;
        }
    }
    return $result;
}

/**
 * Handles a form of the Domains tab: action set (registrar, '' for the default), sync, lookup, enable (turn DNSSEC on),
 * enable_all (for every domain it can be turned on for) or auto (DNSSEC for new domains: auto=1 on, else off).
 * Returns ['success' => bool, 'message' => string]
 */
function handleDomainAction($level, $user, $post) {
    $credsDir = PLUGIN_DATA_DIR . '/credentials';
    $action   = $post['action'] ?? '';

    if ($action === 'auto') {
        $on = ($post['auto'] ?? '') === '1';
        if ($on && empty(configuredRegistrars(readCredentials($user, $credsDir)))) {
            return ['success' => false, 'message' => 'Error: Set up a registrar on the Credentials tab first: new domains are synced with your registrar credentials.'];
        }
        if (!setAutoDnssec($user, $on)) {
            return ['success' => false, 'message' => 'Error: Could not save the setting.'];
        }
        return ['success' => true, 'message' => $on
            ? 'DNSSEC is now turned on for every new domain that uses your registrar credentials.'
            : 'New domains no longer get DNSSEC automatically.'];
    }

    if ($action === 'enable_all') {
        $state = readDnssecState();
        if ($state['enabled'] === false) {
            return ['success' => false, 'message' => 'Error: DNSSEC is turned off in DirectAdmin.'];
        }
        $domains = array_keys(enableCandidates($level, $user, $state));
        if (empty($domains)) {
            return ['success' => false, 'message' => 'There are no domains to turn DNSSEC on for.'];
        }
        if (!enqueueSyncs($domains, 'enable', $user)) {
            return ['success' => false, 'message' => 'Error: Could not queue the request.'];
        }
        return ['success' => true, 'message' => 'DNSSEC is being turned on for ' . count($domains) . ' domain' . (count($domains) === 1 ? '' : 's')
            . ', one after the other, starting within a minute. This page shows the progress.'];
    }

    $domain = cleanDomain($post['domain'] ?? '');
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
            if (in_array(dnssecOf(readDnssecState(), $domain), ['off', 'keys'], true)) {
                return ['success' => true, 'message' => 'Registrar of ' . $domain . ' set to ' . $label . '. It is used once DNSSEC is on for the domain.'];
            }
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
        case 'enable':
            $state  = readDnssecState();
            $dnssec = dnssecOf($state, $domain);
            if ($dnssec === 'signed') {
                return ['success' => true, 'message' => 'DNSSEC is already on for ' . $domain . '.'];
            }
            // Not known yet (the cron job has not run): the sync script checks the zone itself
            $blocker = enableBlocker($dnssec === 'unknown' ? 'off' : $dnssec, $configured, isset(excludedDomains()[$domain]), $state);
            if ($blocker !== '') {
                return ['success' => false, 'message' => 'Error: DNSSEC cannot be turned on for ' . $domain . ' (' . $blocker . ').'];
            }
            if (!enqueueSync($domain, 'enable', $user)) {
                return ['success' => false, 'message' => 'Error: Could not queue the request.'];
            }
            return ['success' => true, 'message' => 'DNSSEC for ' . $domain . ' is turned on within a minute: DirectAdmin generates the keys and'
                . ' signs the zone, then, once every nameserver of the domain serves the signed zone, the keys go to the registrar.'
                . ' This page shows the result.'];
        default:
            return ['success' => false, 'message' => 'Error: Invalid action.'];
    }
}

/** The DNSSEC cell of a domain: its state, or what is happening to it. */
function dnssecCell($dnssec, $queued, $retry) {
    $turningOn = $queued && in_array($queued['action'], ['enable', 'new'], true) && $dnssec !== 'signed';
    if ($turningOn) {
        $html = evoBadge('neutral', $queued['running'] ? 'Turning on…' : 'Turn on queued');
    } else {
        switch ($dnssec) {
            case 'signed':  $html = evoBadge('success', 'On'); break;
            case 'keys':    $html = evoBadge('warning', 'Not signed')
                                . '<div class="' . ui('hint') . '">Keys, but the zone is not signed</div>'; break;
            case 'off':     $html = evoBadge('neutral', 'Off'); break;
            default:        $html = '<span class="' . ui('hint') . '">Unknown</span>';
        }
    }
    if ($retry) {
        $html .= '<div class="' . ui('hint') . '">New domain: tried again until ' . htmlspecialchars(date('Y-m-d H:i', $retry['until'])) . '</div>';
    }
    return $html;
}

/** The Domains tab. $level: admin (every domain) or reseller (its own and its users' domains). */
function evoDomainsPage($level, $user) {
    $credsDir = PLUGIN_DATA_DIR . '/credentials';
    $action   = domainsBase($level) . '/domains_save.html';
    $domains  = listDomains($credsDir, $level === 'admin' ? null : $user);
    $prefs    = readDomainRegistrars();
    $queue    = queuedSyncs();
    $state    = readDnssecState();
    $retries  = readRetries();
    $excluded = excludedDomains();
    $credsOf  = [];   // holder => readCredentials(), read once per holder

    [$flash, $flashOk] = flashFromQuery();
    evoPageStart($level, 'domains.html', $flash, $flashOk);

    echo '<p class="' . ui('muted') . '">Per domain: whether DNSSEC is on, and the registrar its DNSSEC keys are sent to. A domain uses the default registrar'
        . ($level === 'admin' ? ' of its reseller' : '') . ' unless you choose another one here. When the registrar reports that it does not have a domain,'
        . ' the sync looks the domain up at the other registrars with credentials and remembers where it was found.'
        . ' <strong>Turn on DNSSEC</strong> has DirectAdmin generate the keys and sign the zone, then sends the keys to the registrar;'
        . ' <strong>Find registrar</strong> does the registrar lookup now. Changes and requests are carried out within a minute.</p>';

    $waiting = array_filter(array_column($queue, 'time'));
    $oldest  = empty($waiting) ? 0 : min($waiting);
    if ($oldest > 0 && time() - $oldest > 300) {
        evoNotice('warning', 'Requests have been waiting in the queue for ' . (int) floor((time() - $oldest) / 60) . ' minutes.'
            . ' They are run every minute by the cron job <code>/etc/cron.d/da_dnssec_sync_manager</code>: check that it exists'
            . ' (updating or reinstalling the plugin puts it back) and that cron is running.');
    }
    if (!$state['known']) {
        evoNotice('info', 'Whether DNSSEC is on per domain shows up here within a minute, once the plugin\'s cron job'
            . ' (<code>/etc/cron.d/da_dnssec_sync_manager</code>) has run.');
    } elseif ($state['enabled'] === false) {
        evoNotice('warning', $level === 'admin'
            ? 'DNSSEC is turned off in DirectAdmin, so it cannot be turned on for domains. Turn it on as root with <code>da config-set dnssec 1</code>.'
            : 'DNSSEC is turned off on this server, so it cannot be turned on for domains. Ask the server administrator to turn it on.');
    }

    // DNSSEC for new domains: the logged-in user's own setting, for the domains that use its credentials
    $ownConfigured = configuredRegistrars(readCredentials($user, $credsDir));
    $autoOn        = in_array($user, autoDnssecUsers(), true);
    echo '<fieldset class="' . ui('box') . ' max-w-2xl"><legend class="' . ui('legend') . '">DNSSEC for new domains</legend>'
        . '<form method="post" action="' . $action . '" class="flex flex-col gap-3 m-0"><input type="hidden" name="action" value="auto">'
        . '<label class="flex items-start gap-2"><input type="checkbox" name="auto" value="1"' . ($autoOn ? ' checked' : '')
        . (empty($ownConfigured) && !$autoOn ? ' disabled' : '') . '><span>Turn on DNSSEC for every new domain and domain pointer that uses my registrar credentials'
        . ($level === 'admin' ? ' (my own and those of users I created)' : ' (mine and my users\')') . ', and send its keys to the registrar</span></label>'
        . '<p class="' . ui('hint') . ' m-0">A new domain that none of your registrars has yet (just registered, or still being transferred) is tried again every 6 hours for 7 days;'
        . ' only then are you notified. Domains with a TLD exception for their registrar are left as they are.</p>'
        . (empty($ownConfigured) ? '<p class="' . ui('hint') . ' m-0">Set up a registrar on the Credentials tab first.</p>' : '')
        . '<div><button type="submit" class="' . ui('button') . '"' . (empty($ownConfigured) && !$autoOn ? ' disabled' : '') . '>Save</button></div>'
        . '</form></fieldset>';

    if (empty($domains)) {
        echo '<p class="' . ui('muted') . '">No domains found.</p>';
        evoPageEnd();
        return;
    }

    $candidates = enableCandidates($level, $user, $state);
    echo '<div class="flex flex-wrap items-center gap-2"><input type="search" id="domain-filter" class="evo-grow max-w-md"'
        . ' placeholder="Filter domains" aria-label="Filter domains" autocomplete="off">'
        . '<select id="dnssec-filter" aria-label="Show domains"><option value="">All domains</option>'
        . '<option value="on">DNSSEC on</option><option value="off">DNSSEC off</option></select>'
        . '<span class="' . ui('hint') . '" id="domain-count">' . count($domains) . ' domains</span>';
    if (!empty($candidates)) {
        $n = count($candidates);
        echo '<form method="post" action="' . $action . '" class="m-0 ml-auto" onsubmit="return confirm(\'Turn on DNSSEC for '
            . $n . ' domain' . ($n === 1 ? '' : 's') . '? DirectAdmin signs their zones and their keys are sent to the registrars.\')">'
            . '<input type="hidden" name="action" value="enable_all"><button type="submit" class="' . ui('button') . '"'
            . ' title="Every domain listed here without DNSSEC that has registrar credentials and is not excluded">'
            . 'Turn on DNSSEC for all ' . $n . ' domain' . ($n === 1 ? '' : 's') . ' without it</button></form>';
    }
    echo '</div>';

    echo '<div class="' . ui('table-wrap') . '"><table class="' . ui('table') . '" data-evo-sort id="domains-table"><thead><tr>'
        . '<th scope="col">Domain</th><th scope="col">Owner</th>'
        . ($level === 'admin' ? '<th scope="col">Credentials of</th>' : '')
        . '<th scope="col">DNSSEC</th><th scope="col">Registrar</th><th scope="col">Last sync</th><th scope="col" data-nosort>Message</th>'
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
        $dnssec     = dnssecOf($state, $domain);
        $d          = htmlspecialchars($domain);
        $effective  = ($pref && in_array($pref['registrar'], $configured, true)) ? $pref['registrar'] : $default;

        echo '<tr data-filter="' . htmlspecialchars(implode(' ', [$domain, $row['owner'], $holder, $effective !== '' ? registrarLabel($effective) : ''])) . '"'
            . ' data-dnssec="' . ($dnssec === 'signed' ? 'on' : ($dnssec === 'unknown' ? '' : 'off')) . '">';

        // Domain, owner, credentials holder
        echo '<td class="evo-break">' . $d
            . ($row['pointer_of'] !== '' ? '<div class="' . ui('hint') . '">Pointer to ' . htmlspecialchars($row['pointer_of']) . '</div>' : '')
            . '</td><td>' . htmlspecialchars($row['owner']) . '</td>';
        if ($level === 'admin') {
            echo '<td>' . htmlspecialchars($holder) . '</td>';
        }

        // DNSSEC
        $dnssecSort = ['signed' => 1, 'keys' => 2, 'off' => 3][$dnssec] ?? 4;
        echo '<td class="whitespace-nowrap" data-sort="' . $dnssecSort . '">'
            . dnssecCell($dnssec, $queued, $retries[$domain] ?? null) . '</td>';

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
        if ($queued && in_array($queued['action'], ['sync', 'lookup'], true)) {
            $what = $queued['action'] === 'lookup' ? 'Search' : 'Sync';
            echo evoBadge('neutral', $queued['running'] ? $what . ' running…' : $what . ' queued') . ' ';
        }
        if ($status) {
            echo syncStatusBadge($status['status'] ?? '')
                . '<div class="' . ui('hint') . '">' . htmlspecialchars(formatSyncTime($lastSync))
                . (($status['registrar'] ?? '') !== '' ? ' · ' . htmlspecialchars(registrarLabel($status['registrar'])) : '') . '</div>';
        } elseif (!$queued) {
            echo '<span class="' . ui('hint') . '">Not synced yet</span>';
        }
        echo '</td><td class="' . ui('hint') . ' evo-break">' . htmlspecialchars($status['message'] ?? '') . '</td>';

        // Actions: turn DNSSEC on while it is off; sync and find the registrar once it is on
        echo '<td><form method="post" action="' . $action . '" class="m-0 flex flex-wrap gap-2">'
            . '<input type="hidden" name="domain" value="' . $d . '">';
        if ($dnssec === 'off' || $dnssec === 'keys') {
            $blocker   = enableBlocker($dnssec, $configured, isset($excluded[$domain]), $state);
            $turningOn = $queued && in_array($queued['action'], ['enable', 'new'], true);
            echo '<button type="submit" name="action" value="enable" class="' . ui('row-button') . '"'
                . ($blocker !== '' || $turningOn ? ' disabled' : '')
                . ' title="' . htmlspecialchars($blocker !== '' ? $blocker
                    : ($dnssec === 'keys' ? 'Have DirectAdmin sign the zone with its keys, then send the keys to the registrar'
                        : 'Have DirectAdmin generate the keys and sign the zone, then send the keys to the registrar')) . '">Turn on DNSSEC</button>';
        } else {
            echo '<button type="submit" name="action" value="sync" class="' . ui('row-button') . '"' . (empty($configured) ? ' disabled' : '') . '>Sync now</button>'
                . '<button type="submit" name="action" value="lookup" class="' . ui('row-button') . '"' . (empty($configured) ? ' disabled' : '')
                . ' title="Ask every registrar with credentials whether it has this domain, use the one that does, and sync there">Find registrar</button>';
        }
        echo '</form></td></tr>';
    }
    echo '</tbody></table></div>';
    ?>
<script>
(function () {
    var input  = document.getElementById('domain-filter');
    var select = document.getElementById('dnssec-filter');
    var count  = document.getElementById('domain-count');
    var rows   = document.querySelectorAll('#domains-table tbody tr');
    function apply() {
        var q = input.value.trim().toLowerCase(), s = select.value, shown = 0;
        rows.forEach(function (r) {
            var on = (q === '' || r.getAttribute('data-filter').toLowerCase().indexOf(q) !== -1)
                && (s === '' || r.getAttribute('data-dnssec') === s);
            r.style.display = on ? '' : 'none';
            if (on) shown++;
        });
        count.textContent = (q === '' && s === '' ? rows.length : shown + ' of ' + rows.length) + ' domains';
    }
    input.addEventListener('input', apply);
    select.addEventListener('change', apply);
    <?php if (!empty($queue)): ?>
    // Something is queued or running: look again in a while, unless the filters are in use.
    setTimeout(function () {
        if (input.value === '' && select.value === '' && document.activeElement !== input) { location.replace(location.pathname); }
    }, 20000);
    <?php endif; ?>
})();
</script>
    <?php
    evoPageEnd();
}
