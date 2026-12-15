#!/bin/bash

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
CUSTOM_PATH="/usr/local/directadmin/scripts/custom"
SYNC_SCRIPT_PATH="$CUSTOM_PATH/da-odr-dnssec-sync.sh"
HOOK_PATH="$CUSTOM_PATH/dnssec_sign_post.sh"
MARKER="# managed-by: da_dnssec_sync_manager"

# Verify diradmin user exists before attempting chown
if ! id "diradmin" &>/dev/null; then
    echo "Error: diradmin user not found. Aborting install."
    exit 1
fi

# Apply ownership and permissions to plugin files
chown -R diradmin:diradmin "$PLUGIN_PATH"
find "$PLUGIN_PATH" -type d -exec chmod 755 {} \;
find "$PLUGIN_PATH" -type f -exec chmod 644 {} \;

chmod 755 "$PLUGIN_PATH/scripts/install.sh"
chmod 755 "$PLUGIN_PATH/scripts/uninstall.sh"
chmod 755 "$PLUGIN_PATH/scripts/update.sh"

for dir in admin reseller; do
    if [ -d "$PLUGIN_PATH/$dir" ]; then
        chmod 755 "$PLUGIN_PATH/$dir/"*
    fi
done

# Credentials hold registrar API keys. The blanket chmod above makes them world-readable,
# so lock them down again: only diradmin (and root) may read them.
if [ -d "$PLUGIN_PATH/data/credentials" ]; then
    chmod 700 "$PLUGIN_PATH/data/credentials"
    find "$PLUGIN_PATH/data/credentials" -type f -exec chmod 600 {} \;
fi

# Create plugin data directory and runtime files
mkdir -p "$PLUGIN_PATH/data"
chown diradmin:diradmin "$PLUGIN_PATH/data"
chmod 755 "$PLUGIN_PATH/data"

if [ ! -f "$PLUGIN_PATH/data/excluded.txt" ]; then
    touch "$PLUGIN_PATH/data/excluded.txt"
    chown diradmin:diradmin "$PLUGIN_PATH/data/excluded.txt"
    chmod 644 "$PLUGIN_PATH/data/excluded.txt"
fi

# Ensure the sync log file exists and is writable by diradmin
touch /var/log/da-odr-dnssec-sync.log
chown diradmin:diradmin /var/log/da-odr-dnssec-sync.log
chmod 640 /var/log/da-odr-dnssec-sync.log

# Create sync status directory (written by the sync script after each run)
mkdir -p "$PLUGIN_PATH/data/sync"
chown diradmin:diradmin "$PLUGIN_PATH/data/sync"
chmod 755 "$PLUGIN_PATH/data/sync"

# Create credentials directory (chmod 700 — contains per-reseller API keys)
mkdir -p "$PLUGIN_PATH/data/credentials"
chown diradmin:diradmin "$PLUGIN_PATH/data/credentials"
chmod 700 "$PLUGIN_PATH/data/credentials"

# Create empty TLD exception list — admin configures it via the UI.
# Format: one "registrar|tld" entry per line (e.g. "odr|care").
if [ ! -f "$PLUGIN_PATH/data/tld_exceptions.txt" ]; then
    touch "$PLUGIN_PATH/data/tld_exceptions.txt"
    chown diradmin:diradmin "$PLUGIN_PATH/data/tld_exceptions.txt"
    chmod 644 "$PLUGIN_PATH/data/tld_exceptions.txt"
fi

# Restore what an earlier uninstall saved (exclusions, TLD exceptions, domain registrars, DNSSEC for new domains,
# credentials), where this install has nothing yet.
BACKUP_DIR="/root/da_dnssec_sync_manager_backup"
LEGACY_BACKUP="/usr/local/directadmin/plugins/da_dnssec_sync_manager_excluded_backup.txt"   # uninstall before 4.3.0
restore_file() {
    if [ -s "$1" ] && [ ! -s "$2" ]; then
        cp "$1" "$2"
        echo "Restored $2 from $1"
    fi
}
restore_file "$BACKUP_DIR/excluded.txt"       "$PLUGIN_PATH/data/excluded.txt"
restore_file "$LEGACY_BACKUP"                 "$PLUGIN_PATH/data/excluded.txt"
restore_file "$BACKUP_DIR/tld_exceptions.txt" "$PLUGIN_PATH/data/tld_exceptions.txt"
restore_file "$BACKUP_DIR/domain_registrars.txt" "$PLUGIN_PATH/data/domain_registrars.txt"
restore_file "$BACKUP_DIR/auto_dnssec.txt"    "$PLUGIN_PATH/data/auto_dnssec.txt"
for conf in "$BACKUP_DIR"/credentials/*.conf; do
    [ -f "$conf" ] || continue
    if [ ! -e "$PLUGIN_PATH/data/credentials/$(basename "$conf")" ]; then
        cp "$conf" "$PLUGIN_PATH/data/credentials/"
        echo "Restored credentials $(basename "$conf")"
    fi
done
rm -rf "$BACKUP_DIR"
rm -f "$LEGACY_BACKUP"
for f in excluded.txt tld_exceptions.txt domain_registrars.txt auto_dnssec.txt; do
    if [ -f "$PLUGIN_PATH/data/$f" ]; then
        chown diradmin:diradmin "$PLUGIN_PATH/data/$f"
        chmod 644 "$PLUGIN_PATH/data/$f"
    fi
done
find "$PLUGIN_PATH/data/credentials" -type f -exec chown diradmin:diradmin {} \; -exec chmod 600 {} \;

# Rotate the sync log (it grows with every signing event)
if [ -d /etc/logrotate.d ]; then
    cp "$PLUGIN_PATH/scripts/logrotate.conf" /etc/logrotate.d/da_dnssec_sync_manager
    chown root:root /etc/logrotate.d/da_dnssec_sync_manager
    chmod 644 /etc/logrotate.d/da_dnssec_sync_manager
fi

# Every minute, root collects the DNSSEC state of the zones and runs the requests queued from the plugin pages and
# the hooks for new domains
if [ -d /etc/cron.d ]; then
    cp "$PLUGIN_PATH/scripts/cron.conf" /etc/cron.d/da_dnssec_sync_manager
    chown root:root /etc/cron.d/da_dnssec_sync_manager
    chmod 644 /etc/cron.d/da_dnssec_sync_manager
fi

# Copy the bundled DNSSEC sync script into the DA custom scripts folder
mkdir -p "$CUSTOM_PATH"
if [ -f "$PLUGIN_PATH/sync/da-odr-dnssec-sync.sh" ]; then
    cp "$PLUGIN_PATH/sync/da-odr-dnssec-sync.sh" "$SYNC_SCRIPT_PATH"
    chmod 755 "$SYNC_SCRIPT_PATH"
    chown diradmin:diradmin "$SYNC_SCRIPT_PATH"
    echo "Sync script installed at $SYNC_SCRIPT_PATH"
else
    echo "Warning: Bundled sync script not found in plugin package. Install it manually at:"
    echo "  $SYNC_SCRIPT_PATH"
fi

# Create or update dnssec_sign_post.sh:
#   1. Doesn't exist          → create our managed wrapper
#   2. Has our marker         → managed by us, rewrite it
#   3. Already calls our script (no marker) → already set up, leave it
#   4. Exists, custom, no call to our script → append our call at the bottom
if [ ! -f "$HOOK_PATH" ]; then
    cat > "$HOOK_PATH" <<EOF
#!/bin/bash
$MARKER
bash $SYNC_SCRIPT_PATH
EOF
    chmod 755 "$HOOK_PATH"
    chown diradmin:diradmin "$HOOK_PATH"
    echo "Post-hook created at $HOOK_PATH"
elif grep -q "$MARKER" "$HOOK_PATH" 2>/dev/null; then
    cat > "$HOOK_PATH" <<EOF
#!/bin/bash
$MARKER
bash $SYNC_SCRIPT_PATH
EOF
    chmod 755 "$HOOK_PATH"
    chown diradmin:diradmin "$HOOK_PATH"
    echo "Post-hook updated at $HOOK_PATH"
elif grep -q "da-odr-dnssec-sync.sh" "$HOOK_PATH" 2>/dev/null; then
    echo "Post-hook already calls the sync script — no changes made to $HOOK_PATH"
else
    printf '\n# Added by da_dnssec_sync_manager\nbash %s\n' "$SYNC_SCRIPT_PATH" >> "$HOOK_PATH"
    echo "Appended sync script call to existing $HOOK_PATH"
fi

# DNSSEC for new domains: a hook in DirectAdmin's hook folders for each way a domain is created. A hook only queues the
# domain (sync/new-domain.sh); whether DNSSEC is turned on for it is up to its reseller's setting on the Domains tab.
for hook in user_create_post:domain domain_create_post:domain domain_pointer_create_post:from; do
    dir="$CUSTOM_PATH/${hook%%:*}"
    if [ ! -d "$dir" ]; then
        mkdir -p "$dir"
        chown diradmin:diradmin "$dir"
        chmod 700 "$dir"
    fi
    cat > "$dir/da_dnssec_sync_manager.sh" <<EOF
#!/bin/bash
$MARKER
# Queues a new domain for the DA DNSSEC Sync Manager plugin, which turns DNSSEC on for it when its reseller wants that.
/bin/bash $PLUGIN_PATH/sync/new-domain.sh "\$${hook#*:}" "\$username" > /dev/null 2>&1
exit 0
EOF
    chown diradmin:diradmin "$dir/da_dnssec_sync_manager.sh"
    chmod 700 "$dir/da_dnssec_sync_manager.sh"
done
echo "Hooks for new domains installed"

echo "DA DNSSEC Sync Manager installed successfully."
exit 0
