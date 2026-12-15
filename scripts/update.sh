#!/bin/bash
# Runs when the plugin is updated via the DirectAdmin GUI.
# Also updates the ODR DNSSEC sync script from the bundled version in the plugin package.

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
CUSTOM_PATH="/usr/local/directadmin/scripts/custom"
SYNC_SCRIPT_PATH="$CUSTOM_PATH/da-odr-dnssec-sync.sh"
MARKER="# managed-by: da_dnssec_sync_manager"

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

# Every minute, root collects the DNSSEC state of the zones and runs the requests queued from the plugin pages and
# the hooks for new domains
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

echo "DA DNSSEC Sync Manager updated successfully."
exit 0
