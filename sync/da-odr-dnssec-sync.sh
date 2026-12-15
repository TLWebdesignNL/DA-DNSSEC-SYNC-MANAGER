#!/bin/bash
# *******************************************************************************
#* @file        da-odr-dnssec-sync.sh
#*
#* @brief       DNSSEC sync core — routes to the correct registrar module
#*
#* @details     Handles domain detection, key file reading, owner/reseller lookup,
#*              exclusion check, and credentials loading. The registrar-specific
#*              API logic lives in sync/registrars/<registrar>.sh.
#*
#* @author      Tom van der Laan - TLWebdesign.nl
#* @contact     info@tlwebdesign.nl
#* @website     https://tlwebdesign.nl
#* @version     4.3.0
#* @copyright   GNU General Public License version 3 or later
#*
#* @date        2024-07-03
#*
#*******************************************************************************

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
LOGFILE="/var/log/da-odr-dnssec-sync.log"

# The plugin is deactivated in DirectAdmin (active=no) or no longer installed: the DNSSEC hook may still call
# this script, but then nothing is synced.
if ! grep -q "^active=yes" "$PLUGIN_PATH/plugin.conf" 2>/dev/null; then
    if [ -f "$PLUGIN_PATH/plugin.conf" ]; then
        echo "$(date) DNSSEC sync skipped for ${domain:-$1}: the plugin is deactivated in DirectAdmin" >> "$LOGFILE"
    fi
    exit 0
fi

exec > >(tee -a "$LOGFILE") 2>&1

echo "//////////////////////////$(date)//////////////////////////"
echo "START OF DNSSEC SYNC"
echo "///////////////////////////////////////////////"

ADMINUSERNAME=$(grep -m1 "^adminuser=" /usr/local/directadmin/conf/directadmin.conf 2>/dev/null | cut -d= -f2)
ADMINUSERNAME="${ADMINUSERNAME:-admin}"

#------------------------------------------------
# SHARED FUNCTIONS
#------------------------------------------------
write_status() {
    local domain="$1"
    local status="$2"
    local owner="${3:-}"
    local reseller="${4:-}"
    local message="$5"
    [ -z "$domain" ] && return
    local dir="$PLUGIN_PATH/data/sync"
    mkdir -p "$dir"
    local ts
    ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    jq -n \
        --arg domain    "$domain" \
        --arg last_sync "$ts" \
        --arg status    "$status" \
        --arg owner     "$owner" \
        --arg reseller  "$reseller" \
        --arg message   "$message" \
        '{domain:$domain,last_sync:$last_sync,status:$status,owner:$owner,reseller:$reseller,message:$message}' \
        > "$dir/${domain}.json"
    chown diradmin:diradmin "$dir/${domain}.json" 2>/dev/null
    chmod 644 "$dir/${domain}.json"
}

send_notification() {
    local user="$1"
    local subject="$2"
    local message="$3"
    echo "action=notify&value=users&subject=$subject&message=$message&users=select1=$user" \
        >> /usr/local/directadmin/data/task.queue
    echo "Notification sent to $user"
}

find_domain_owner() {
    local domain="$1"
    for user_dir in /usr/local/directadmin/data/users/*; do
        [ -d "$user_dir" ] || continue
        local user
        user=$(basename "$user_dir")
        if grep -qxF "$domain" "$user_dir/domains.list" 2>/dev/null; then
            echo "$user"
            return
        fi
    done
    for pointer_file in /usr/local/directadmin/data/users/*/domains/*.pointers; do
        if awk -F= -v d="$domain" '$1 == d { found = 1 } END { exit !found }' "$pointer_file" 2>/dev/null; then
            local owner_domain
            owner_domain=$(basename "$pointer_file" .pointers)
            find_domain_owner "$owner_domain"
            return
        fi
    done
}

# user_setting USER KEY — one setting from the user's user.conf (creator, usertype, ...)
user_setting() {
    local conf="/usr/local/directadmin/data/users/$1/user.conf"
    [ -f "$conf" ] && grep -m1 "^$2=" "$conf" | cut -d= -f2-
}

find_reseller() {
    user_setting "$1" creator
}

is_domain_excluded() {
    local domain="$1"
    local list_file="$2"
    local today
    today=$(date +%F)
    while IFS='|' read -r u d reason added expires rest; do
        [ "$d" != "$domain" ] && continue
        # Expires YYYY-MM-DD: the exclusion still holds on that day, as in the plugin UI
        [ -n "$expires" ] && [[ "$today" > "$expires" ]] && continue
        return 0
    done < "$list_file"
    return 1
}

is_tld_excluded_for_registrar() {
    local domain="$1"
    local registrar="$2"
    local list_file="$3"
    [ -f "$list_file" ] || return 1
    while IFS='|' read -r reg ex_tld _rest; do
        [ -z "$reg" ] && continue
        [ -z "$ex_tld" ] && continue
        [ "$reg" != "$registrar" ] && continue
        if [[ "$domain" == *.${ex_tld} ]] || [ "$domain" = "$ex_tld" ]; then
            return 0
        fi
    done < "$list_file"
    return 1
}

#------------------------------------------------
# CHECK DEPENDENCIES
#------------------------------------------------
if ! command -v jq > /dev/null 2>&1; then
    echo "jq is not installed. Please install jq to proceed."
    send_notification "$ADMINUSERNAME" "jq not installed" "The DNSSEC sync script requires jq. Please install it."
    exit 0
fi

#------------------------------------------------
# DETERMINE DOMAIN
#------------------------------------------------
if [ -n "${domain}" ]; then
    echo "DIRECTADMIN DOMAIN SOURCE"
    DOMAIN="${domain}"
elif [ -n "$1" ]; then
    echo "CLI DOMAIN SOURCE"
    DOMAIN="$1"
else
    echo "NO DOMAIN INFORMATION AVAILABLE."
    send_notification "$ADMINUSERNAME" "No domain information available!" "The DNSSEC sync script was triggered but no domain was found."
    exit 0
fi

#------------------------------------------------
# EXCLUSION LIST CHECK
#------------------------------------------------
EXCEPTION_LIST="$PLUGIN_PATH/data/excluded.txt"
if [ -f "$EXCEPTION_LIST" ] && is_domain_excluded "$DOMAIN" "$EXCEPTION_LIST"; then
    echo "Domain $DOMAIN is in the exclusion list. Skipping sync."
    write_status "$DOMAIN" "excluded" "" "" "Domain is in the sync exclusion list"
    exit 0
fi

#------------------------------------------------
# READ ZSK KEY FILE
#------------------------------------------------
ZSK_KEY_FILE="/var/named/${DOMAIN}.zsk.key"
if [ -f "$ZSK_KEY_FILE" ]; then
    ZSK_LINE=$(grep -E 'IN\s+DNSKEY' "$ZSK_KEY_FILE")
    DIRECTADMIN_ZSK_FLAG=$(echo "$ZSK_LINE" | awk '{print $4}')
    DIRECTADMIN_ZSK_ALGORITHM=$(echo "$ZSK_LINE" | awk '{print $6}')
    DIRECTADMIN_ZSK_PUBKEY=$(echo "$ZSK_LINE" | awk '{for (i=7; i<=NF; i++) printf $i; print ""}')
    echo "DA ZSK Flag: $DIRECTADMIN_ZSK_FLAG"
    echo "DA ZSK Algorithm: $DIRECTADMIN_ZSK_ALGORITHM"
    echo "DA ZSK Key: $DIRECTADMIN_ZSK_PUBKEY"
else
    echo "DA ZSK FILE DOES NOT EXIST: $ZSK_KEY_FILE"
    send_notification "$ADMINUSERNAME" "$DOMAIN DOES NOT HAVE DNSSEC ENABLED" "ZSK FILE NOT FOUND: $ZSK_KEY_FILE"
    write_status "$DOMAIN" "error" "" "" "DNSSEC not enabled: ZSK key file not found ($ZSK_KEY_FILE)"
    exit 0
fi

#------------------------------------------------
# READ KSK KEY FILE
#------------------------------------------------
KSK_KEY_FILE="/var/named/${DOMAIN}.ksk.key"
if [ -f "$KSK_KEY_FILE" ]; then
    KSK_LINE=$(grep -E 'IN\s+DNSKEY' "$KSK_KEY_FILE")
    DIRECTADMIN_KSK_FLAG=$(echo "$KSK_LINE" | awk '{print $4}')
    DIRECTADMIN_KSK_ALGORITHM=$(echo "$KSK_LINE" | awk '{print $6}')
    DIRECTADMIN_KSK_PUBKEY=$(echo "$KSK_LINE" | awk '{for (i=7; i<=NF; i++) printf $i; print ""}')
    echo "DA KSK Flag: $DIRECTADMIN_KSK_FLAG"
    echo "DA KSK Algorithm: $DIRECTADMIN_KSK_ALGORITHM"
    echo "DA KSK Key: $DIRECTADMIN_KSK_PUBKEY"
else
    echo "DA KSK FILE DOES NOT EXIST: $KSK_KEY_FILE"
    send_notification "$ADMINUSERNAME" "$DOMAIN DOES NOT HAVE DNSSEC ENABLED" "KSK FILE NOT FOUND: $KSK_KEY_FILE"
    write_status "$DOMAIN" "error" "" "" "DNSSEC not enabled: KSK key file not found ($KSK_KEY_FILE)"
    exit 0
fi

#------------------------------------------------
# FIND DOMAIN OWNER AND RESELLER
#------------------------------------------------
OWNER=$(find_domain_owner "$DOMAIN")
if [ -z "$OWNER" ]; then
    echo "Domain owner not found for: $DOMAIN"
    send_notification "$ADMINUSERNAME" "Domain owner not found for $DOMAIN" "Could not determine owner for domain: $DOMAIN"
    write_status "$DOMAIN" "error" "" "" "Domain owner not found in DirectAdmin"
    exit 0
fi
echo "Owner of $DOMAIN: $OWNER"

# Whose registrar credentials to use: a reseller's or admin's own domains use its own credentials when it has
# them; any other domain uses those of the reseller (or admin) that created its owner.
OWNER_TYPE=$(user_setting "$OWNER" usertype)
if { [ "$OWNER_TYPE" = "reseller" ] || [ "$OWNER_TYPE" = "admin" ]; } \
    && [ -f "$PLUGIN_PATH/data/credentials/${OWNER}.conf" ]; then
    RESELLER="$OWNER"
else
    RESELLER=$(find_reseller "$OWNER")
fi
if [ -z "$RESELLER" ]; then
    echo "Reseller not found for user: $OWNER"
    send_notification "$ADMINUSERNAME" "Reseller not found for $DOMAIN" "Could not determine reseller for owner: $OWNER"
    write_status "$DOMAIN" "error" "$OWNER" "" "Reseller not found for owner $OWNER"
    exit 0
fi
echo "Reseller for $DOMAIN: $RESELLER"

#------------------------------------------------
# LOAD CREDENTIALS AND DETERMINE REGISTRAR
#------------------------------------------------
PLUGIN_CREDS_FILE="$PLUGIN_PATH/data/credentials/${RESELLER}.conf"
if [ ! -f "$PLUGIN_CREDS_FILE" ]; then
    echo "Credentials file not found for reseller $RESELLER"
    send_notification "$ADMINUSERNAME" "Credentials missing for $DOMAIN" "No credentials file found for reseller $RESELLER"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "Credentials not configured for reseller $RESELLER"
    exit 0
fi
source "$PLUGIN_CREDS_FILE"
REGISTRAR="${REGISTRAR:-odr}"
echo "Registrar for $RESELLER: $REGISTRAR"

#------------------------------------------------
# PER-REGISTRAR TLD EXCLUSION CHECK
# Skip sync entirely for TLDs the registrar doesn't support.
#------------------------------------------------
TLD_EXCEPTION_FILE="$PLUGIN_PATH/data/tld_exceptions.txt"
if is_tld_excluded_for_registrar "$DOMAIN" "$REGISTRAR" "$TLD_EXCEPTION_FILE"; then
    echo "TLD of $DOMAIN is excluded for registrar $REGISTRAR. Skipping sync."
    write_status "$DOMAIN" "excluded" "$OWNER" "$RESELLER" "TLD not supported for DNSSEC at $REGISTRAR (per TLD exception list)"
    exit 0
fi

#------------------------------------------------
# ROUTE TO REGISTRAR MODULE
#------------------------------------------------
MODULE="$PLUGIN_PATH/sync/registrars/${REGISTRAR}.sh"
if [ ! -f "$MODULE" ]; then
    echo "Registrar module not found: $MODULE"
    send_notification "$ADMINUSERNAME" "Unknown registrar for $DOMAIN" "Registrar '$REGISTRAR' is not supported (no module found) for reseller $RESELLER"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "Unknown registrar: $REGISTRAR"
    exit 0
fi

echo "Loading registrar module: $REGISTRAR"
source "$MODULE"
