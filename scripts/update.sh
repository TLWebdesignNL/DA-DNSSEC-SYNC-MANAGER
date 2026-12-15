#!/bin/bash
# Runs when the plugin is updated via the DirectAdmin GUI.
# Also updates the ODR DNSSEC sync script from the bundled version in the plugin package.

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
SYNC_SCRIPT_PATH="/usr/local/directadmin/scripts/custom/da-odr-dnssec-sync.sh"

# Reapply ownership and permissions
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

# Rotate the sync log (it grows with every signing event)
if [ -d /etc/logrotate.d ]; then
    cp "$PLUGIN_PATH/scripts/logrotate.conf" /etc/logrotate.d/da_dnssec_sync_manager
    chown root:root /etc/logrotate.d/da_dnssec_sync_manager
    chmod 644 /etc/logrotate.d/da_dnssec_sync_manager
fi

# Every minute, root runs the syncs queued from the plugin pages (Sync now, Find registrar, a changed registrar)
if [ -d /etc/cron.d ]; then
    cp "$PLUGIN_PATH/scripts/cron.conf" /etc/cron.d/da_dnssec_sync_manager
    chown root:root /etc/cron.d/da_dnssec_sync_manager
    chmod 644 /etc/cron.d/da_dnssec_sync_manager
fi

# Update the sync script only if it is already installed — never auto-install
if [ -f "$SYNC_SCRIPT_PATH" ]; then
    if [ -f "$PLUGIN_PATH/sync/da-odr-dnssec-sync.sh" ]; then
        cp "$PLUGIN_PATH/sync/da-odr-dnssec-sync.sh" "$SYNC_SCRIPT_PATH"
        chmod 755 "$SYNC_SCRIPT_PATH"
        chown diradmin:diradmin "$SYNC_SCRIPT_PATH"
        echo "Sync script updated successfully."
    else
        echo "Warning: Bundled sync script not found in plugin package. Manual update may be required."
    fi
else
    echo "Sync script not found at $SYNC_SCRIPT_PATH — skipping (not installed on this server)."
fi

echo "DA DNSSEC Sync Manager updated successfully."
exit 0
