#!/bin/bash

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
SYNC_SCRIPT_PATH="/usr/local/directadmin/scripts/custom/da-odr-dnssec-sync.sh"
HOOK_PATH="/usr/local/directadmin/scripts/custom/dnssec_sign_post.sh"
BACKUP_DIR="/root/da_dnssec_sync_manager_backup"
MARKER="# managed-by: da_dnssec_sync_manager"

# Keep the settings for a later reinstall, which restores them: the exclusion list, the TLD exceptions, the
# registrar chosen per domain, who has DNSSEC for new domains on, and the registrar credentials. Root-only, as the credentials hold API keys. Delete the folder to remove them for good.
if [ -d "$PLUGIN_PATH/data" ]; then
    rm -rf "$BACKUP_DIR"
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    for f in excluded.txt tld_exceptions.txt domain_registrars.txt auto_dnssec.txt; do
        [ -s "$PLUGIN_PATH/data/$f" ] && cp "$PLUGIN_PATH/data/$f" "$BACKUP_DIR/"
    done
    if [ -d "$PLUGIN_PATH/data/credentials" ]; then
        cp -a "$PLUGIN_PATH/data/credentials" "$BACKUP_DIR/"
    fi
    echo "Settings saved to $BACKUP_DIR (restored on reinstall; delete the folder to remove them)."
    rm -rf "$PLUGIN_PATH/data"
fi

# Remove the sync script
if [ -f "$SYNC_SCRIPT_PATH" ]; then
    rm -f "$SYNC_SCRIPT_PATH"
    echo "Sync script removed."
fi

# Remove our call from the post-hook: the whole file if this plugin created it, otherwise only the lines that
# install.sh appended to a hook of your own.
if [ -f "$HOOK_PATH" ]; then
    if grep -q "$MARKER" "$HOOK_PATH" 2>/dev/null; then
        rm -f "$HOOK_PATH"
        echo "Post-hook removed."
    elif grep -q "^# Added by da_dnssec_sync_manager$" "$HOOK_PATH" 2>/dev/null; then
        sed -i '/^# Added by da_dnssec_sync_manager$/{N;/\nbash .*da-odr-dnssec-sync\.sh$/d}' "$HOOK_PATH"
        echo "Removed the sync script call from $HOOK_PATH"
    fi
    if grep -q "da-odr-dnssec-sync.sh" "$HOOK_PATH" 2>/dev/null; then
        echo "Note: $HOOK_PATH still calls da-odr-dnssec-sync.sh (a line you added yourself); remove it by hand."
    fi
fi

# Remove the hooks for new domains (and their folders, when nothing else is in them)
for hook in user_create_post domain_create_post domain_pointer_create_post; do
    hook_file="/usr/local/directadmin/scripts/custom/$hook/da_dnssec_sync_manager.sh"
    if grep -q "$MARKER" "$hook_file" 2>/dev/null; then
        rm -f "$hook_file"
        rmdir "/usr/local/directadmin/scripts/custom/$hook" 2>/dev/null
    fi
done

rm -f /etc/logrotate.d/da_dnssec_sync_manager
rm -f /etc/cron.d/da_dnssec_sync_manager

echo "DA DNSSEC Sync Manager uninstalled."
exit 0
