#!/bin/bash
# *******************************************************************************
#* @file        da-odr-dnssec-sync.sh
#*
#* @brief       DNSSEC sync core — routes to the correct registrar module
#*
#* @details     Handles domain detection, key file reading, owner/reseller lookup,
#*              exclusion check, credentials loading and the choice of registrar
#*              (per domain, or the reseller's default). The registrar-specific
#*              API logic lives in sync/registrars/<registrar>.sh.
#*
#*              Usage: run by DirectAdmin's dnssec_sign_post.sh hook (domain in
#*              the environment), or: da-odr-dnssec-sync.sh DOMAIN [sync|lookup] [USER]
#*                sync    push the keys to the domain's registrar (the default)
#*                lookup  ask every registrar the reseller has credentials for
#*                        whether it has the domain, remember the one that does,
#*                        and sync there. USER: who asked (from the plugin queue)
#*
#* @author      Tom van der Laan - TLWebdesign.nl
#* @contact     info@tlwebdesign.nl
#* @website     https://tlwebdesign.nl
#* @version     4.4.0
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
trap 'echo "///////////////////////////////////////////////"; echo "END OF DNSSEC SYNC FOR ${DOMAIN:-?}"; echo "//////////////////////////$(date)//////////////////////////"' EXIT

ADMINUSERNAME=$(grep -m1 "^adminuser=" /usr/local/directadmin/conf/directadmin.conf 2>/dev/null | cut -d= -f2)
ADMINUSERNAME="${ADMINUSERNAME:-admin}"

DOMAIN_REGISTRARS_FILE="$PLUGIN_PATH/data/domain_registrars.txt"
TLD_EXCEPTION_FILE="$PLUGIN_PATH/data/tld_exceptions.txt"

#------------------------------------------------
# SHARED FUNCTIONS
#------------------------------------------------
# write_status DOMAIN STATUS OWNER RESELLER MESSAGE — the registrar is REGISTRAR_USED, when one was chosen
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
        --arg registrar "${REGISTRAR_USED:-}" \
        --arg message   "$message" \
        '{domain:$domain,last_sync:$last_sync,status:$status,owner:$owner,reseller:$reseller,registrar:$registrar,message:$message}' \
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
    local today u d reason added expires rest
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
    local reg ex_tld _rest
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

# dnskey_field LINE N|key — a field of a DNSKEY record ("name. [ttl] IN DNSKEY flags protocol algorithm key..."),
# counted from DNSKEY so a TTL does not shift it: 1 = flags, 3 = algorithm, key = the public key (its parts joined)
dnskey_field() {
    printf '%s\n' "$1" | awk -v want="$2" '{
        for (i = 1; i < NF; i++) if ($i == "DNSKEY") {
            if (want == "key") { for (j = i + 4; j <= NF; j++) printf "%s", $j; print "" }
            else print $(i + want)
            exit
        }
    }'
}

# join_by SEPARATOR ITEM... — the items joined into one string
join_by() {
    local sep="$1" out="" item
    shift
    for item in "$@"; do
        out="${out:+$out$sep}$item"
    done
    printf '%s' "$out"
}

#------------------------------------------------
# REGISTRAR MODULES
# Each sync/registrars/<id>.sh defines, and does nothing else when sourced:
#   <id>_label            prints the registrar's name
#   <id>_configured       true when the sourced credentials hold this registrar's keys
#   <id>_domain_exists    exit 0: the registrar has DOMAIN; 1: it does not; 2: could not tell
#   <id>_sync             syncs DOMAIN and writes its status (exit 0), or exit 3 when the registrar does not have
#                         DOMAIN: it then writes no status and sends no notification, so another one can be tried
# run_module runs one of these in a subshell, where the module may exit. A module can leave a one-line note
# (why it said "not found" or "could not tell") with reg_note; run_module puts it in REG_NOTE.
#------------------------------------------------
reg_note() {
    [ -n "$REG_NOTE_FILE" ] && printf '%s' "$1" > "$REG_NOTE_FILE"
}

run_module() {
    local rc
    REG_NOTE_FILE=$(mktemp)
    ( "${1}_$2" )
    rc=$?
    REG_NOTE=$(cat "$REG_NOTE_FILE" 2>/dev/null)
    rm -f "$REG_NOTE_FILE"
    REG_NOTE_FILE=""
    return $rc
}

registrar_label() {
    if declare -F "${1}_label" > /dev/null; then "${1}_label"; else echo "$1"; fi
}

# The registrar remembered for DOMAIN (data/domain_registrars.txt: domain|registrar|set_by|date), if any
domain_registrar_preference() {
    [ -f "$DOMAIN_REGISTRARS_FILE" ] || return
    awk -F'|' -v d="$DOMAIN" '$1 == d { r = $2 } END { if (r != "") print r }' "$DOMAIN_REGISTRARS_FILE"
}

# save_domain_registrar REGISTRAR SET_BY — remember the registrar for DOMAIN. Rewrites the file in place (it stays
# diradmin's, which the plugin pages write as), under the same lock the pages take.
save_domain_registrar() {
    local entry rest
    entry="$DOMAIN|$1|$2|$(date +%F)"
    if [ ! -f "$DOMAIN_REGISTRARS_FILE" ]; then
        touch "$DOMAIN_REGISTRARS_FILE"
        chown diradmin:diradmin "$DOMAIN_REGISTRARS_FILE" 2>/dev/null
        chmod 644 "$DOMAIN_REGISTRARS_FILE"
    fi
    (
        command -v flock > /dev/null 2>&1 && flock 9
        rest=$(awk -F'|' -v d="$DOMAIN" '$1 != d && $0 != ""' "$DOMAIN_REGISTRARS_FILE")
        { [ -n "$rest" ] && printf '%s\n' "$rest"; printf '%s\n' "$entry"; } > "$DOMAIN_REGISTRARS_FILE"
    ) 9>> "$DOMAIN_REGISTRARS_FILE"
    echo "Registrar for $DOMAIN set to $1 (by $2)"
}

# sync_at REGISTRAR — sync at that registrar; returns 3 when it does not have the domain
sync_at() {
    REGISTRAR_USED="$1"
    echo "Syncing $DOMAIN at $(registrar_label "$1")"
    run_module "$1" sync
}

# search_registrars [SKIP] — ask every configured registrar but SKIP whether it has the domain. Registrars with a
# TLD exception for it are left out. Sets FOUND (ids), MISSES, UNCHECKED and SKIPPED (names, with a note).
search_registrars() {
    local reg rc
    FOUND=(); MISSES=(); UNCHECKED=(); SKIPPED=()
    for reg in "${CONFIGURED[@]}"; do
        [ "$reg" = "$1" ] && continue
        if is_tld_excluded_for_registrar "$DOMAIN" "$reg" "$TLD_EXCEPTION_FILE"; then
            SKIPPED+=("$(registrar_label "$reg") (TLD exception)")
            continue
        fi
        echo "Checking whether $(registrar_label "$reg") has $DOMAIN"
        run_module "$reg" domain_exists
        rc=$?
        case "$rc" in
            0) FOUND+=("$reg") ;;
            1) MISSES+=("$(registrar_label "$reg")") ;;
            *) UNCHECKED+=("$(registrar_label "$reg") (${REG_NOTE:-could not check})") ;;
        esac
    done
}

# The outcome of search_registrars as text: "; not at A, B; could not check C (...); skipped D (...)"
search_details() {
    local out=""
    [ ${#MISSES[@]} -gt 0 ]    && out="$out; not at $(join_by ', ' "${MISSES[@]}")"
    [ ${#UNCHECKED[@]} -gt 0 ] && out="$out; could not check $(join_by ', ' "${UNCHECKED[@]}")"
    [ ${#SKIPPED[@]} -gt 0 ]   && out="$out; skipped $(join_by ', ' "${SKIPPED[@]}")"
    printf '%s' "$out"
}

found_labels() {
    local reg names=()
    for reg in "${FOUND[@]}"; do names+=("$(registrar_label "$reg")"); done
    join_by ' and ' "${names[@]}"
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
# DETERMINE DOMAIN AND ACTION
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
DOMAIN=$(printf '%s' "$DOMAIN" | tr 'A-Z' 'a-z')
if ! [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
    echo "Invalid domain name: $DOMAIN"
    exit 0
fi

ACTION="${2:-sync}"
case "$ACTION" in
    sync|lookup) ;;
    *) echo "Unknown action: $ACTION"; exit 0 ;;
esac
REQUESTED_BY="${3:-}"
[[ "$REQUESTED_BY" =~ ^[A-Za-z0-9_.-]*$ ]] || REQUESTED_BY=""
echo "Domain: $DOMAIN, action: $ACTION${REQUESTED_BY:+ (requested by $REQUESTED_BY)}"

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
    ZSK_LINE=$(grep -m1 -E 'IN\s+DNSKEY' "$ZSK_KEY_FILE")
    DIRECTADMIN_ZSK_FLAG=$(dnskey_field "$ZSK_LINE" 1)
    DIRECTADMIN_ZSK_ALGORITHM=$(dnskey_field "$ZSK_LINE" 3)
    DIRECTADMIN_ZSK_PUBKEY=$(dnskey_field "$ZSK_LINE" key)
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
    KSK_LINE=$(grep -m1 -E 'IN\s+DNSKEY' "$KSK_KEY_FILE")
    DIRECTADMIN_KSK_FLAG=$(dnskey_field "$KSK_LINE" 1)
    DIRECTADMIN_KSK_ALGORITHM=$(dnskey_field "$KSK_LINE" 3)
    DIRECTADMIN_KSK_PUBKEY=$(dnskey_field "$KSK_LINE" key)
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
# LOAD CREDENTIALS AND THE REGISTRAR MODULES
#------------------------------------------------
PLUGIN_CREDS_FILE="$PLUGIN_PATH/data/credentials/${RESELLER}.conf"
if [ ! -f "$PLUGIN_CREDS_FILE" ]; then
    echo "Credentials file not found for reseller $RESELLER"
    send_notification "$ADMINUSERNAME" "Credentials missing for $DOMAIN" "No credentials file found for reseller $RESELLER"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "Credentials not configured for reseller $RESELLER"
    exit 0
fi
source "$PLUGIN_CREDS_FILE"

# The registrars this reseller has credentials for, in a fixed order (that of the module files)
CONFIGURED=()
for module in "$PLUGIN_PATH"/sync/registrars/*.sh; do
    [ -f "$module" ] || continue
    source "$module"
    id=$(basename "$module" .sh)
    if declare -F "${id}_configured" > /dev/null && "${id}_configured"; then
        CONFIGURED+=("$id")
    fi
done
if [ ${#CONFIGURED[@]} -eq 0 ]; then
    echo "No registrar credentials configured for reseller $RESELLER"
    send_notification "$ADMINUSERNAME" "Credentials missing for $DOMAIN" "No registrar credentials configured for reseller $RESELLER"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "No registrar credentials configured for reseller $RESELLER"
    exit 0
fi

is_configured() {
    local reg
    for reg in "${CONFIGURED[@]}"; do [ "$reg" = "$1" ] && return 0; done
    return 1
}

DEFAULT_REGISTRAR="${REGISTRAR:-odr}"
is_configured "$DEFAULT_REGISTRAR" || DEFAULT_REGISTRAR="${CONFIGURED[0]}"

PREFERENCE=$(domain_registrar_preference)
if [ -n "$PREFERENCE" ] && ! is_configured "$PREFERENCE"; then
    echo "Registrar set for $DOMAIN ($PREFERENCE) has no credentials for $RESELLER; using the default"
    PREFERENCE=""
fi
PREFERRED="${PREFERENCE:-$DEFAULT_REGISTRAR}"
echo "Registrars with credentials for $RESELLER: ${CONFIGURED[*]}; default: $DEFAULT_REGISTRAR; for $DOMAIN: $PREFERRED"

#------------------------------------------------
# LOOKUP: FIND THE REGISTRAR THAT HAS THE DOMAIN, THEN SYNC THERE
#------------------------------------------------
if [ "$ACTION" = "lookup" ]; then
    search_registrars ""
    if [ ${#FOUND[@]} -eq 1 ]; then
        found="${FOUND[0]}"
        echo "Registrar search: $DOMAIN is at $(registrar_label "$found")"
        if [ "$found" != "$PREFERENCE" ]; then
            save_domain_registrar "$found" lookup
        fi
        sync_at "$found"
        if [ $? -eq 3 ]; then
            write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "Registrar search found $DOMAIN at $(registrar_label "$found"), but the sync there did not: ${REG_NOTE:-not found}"
        fi
        exit 0
    fi
    REGISTRAR_USED=""
    if [ ${#FOUND[@]} -gt 1 ]; then
        message="Registrar search: $DOMAIN is at both $(found_labels); choose its registrar on the Domains tab"
    else
        message="Registrar search: $DOMAIN was not found$(search_details)"
    fi
    echo "$message"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
    exit 0
fi

#------------------------------------------------
# SYNC AT THE DOMAIN'S REGISTRAR
# Skip the sync entirely for TLDs the registrar doesn't support (per-registrar TLD exceptions).
#------------------------------------------------
if is_tld_excluded_for_registrar "$DOMAIN" "$PREFERRED" "$TLD_EXCEPTION_FILE"; then
    REGISTRAR_USED="$PREFERRED"
    echo "TLD of $DOMAIN is excluded for registrar $PREFERRED. Skipping sync."
    write_status "$DOMAIN" "excluded" "$OWNER" "$RESELLER" "TLD not supported for DNSSEC at $(registrar_label "$PREFERRED") (per TLD exception list)"
    exit 0
fi

sync_at "$PREFERRED"
[ $? -eq 3 ] || exit 0

#------------------------------------------------
# NOT AT THAT REGISTRAR: LOOK AT THE RESELLER'S OTHER REGISTRARS
# Found at exactly one: remember it for the domain and sync there.
#------------------------------------------------
MISS_NOTE="$REG_NOTE"
echo "$(registrar_label "$PREFERRED") does not have $DOMAIN; checking the other registrars of $RESELLER"
search_registrars "$PREFERRED"

if [ ${#FOUND[@]} -eq 1 ]; then
    found="${FOUND[0]}"
    message="$DOMAIN is not at $(registrar_label "$PREFERRED") but at $(registrar_label "$found"); its registrar is now set to $(registrar_label "$found")."
    echo "$message"
    save_domain_registrar "$found" auto
    send_notification "$RESELLER" "Registrar of $DOMAIN changed to $(registrar_label "$found")" "$message"
    sync_at "$found"
    if [ $? -eq 3 ]; then
        write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$(registrar_label "$found") reported $DOMAIN, but the sync there did not find it: ${REG_NOTE:-not found}"
    fi
    exit 0
fi

REGISTRAR_USED="$PREFERRED"
if [ ${#FOUND[@]} -gt 1 ]; then
    message="$DOMAIN is not at $(registrar_label "$PREFERRED") but at both $(found_labels): choose its registrar on the Domains tab"
    subject="Choose the registrar of $DOMAIN"
else
    message="Domain $DOMAIN ${MISS_NOTE:-not found at $(registrar_label "$PREFERRED")}$(search_details)"
    subject="Domain $DOMAIN not found at $(registrar_label "$PREFERRED")"
fi
echo "$message"
send_notification "$ADMINUSERNAME" "$subject" "${message//&/and}"
send_notification "$RESELLER" "$subject" "${message//&/and}"
write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
exit 0
