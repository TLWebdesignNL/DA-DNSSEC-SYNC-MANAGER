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
#*              the environment), or: da-odr-dnssec-sync.sh DOMAIN [ACTION] [USER]
#*                sync    push the keys to the domain's registrar (the default)
#*                lookup  ask every registrar the reseller has credentials for
#*                        whether it has the domain, remember the one that does,
#*                        and sync there
#*                enable  turn DNSSEC on for the domain through DirectAdmin
#*                        (generate the keys, sign the zone), then sync. Asked
#*                        for on the Domains tab, which shows the result: sends
#*                        no notifications
#*                new     a domain just created: as enable, but only when its
#*                        reseller has "Turn on DNSSEC for new domains" on. Not
#*                        at any of its registrars yet: tried again every 6
#*                        hours for 7 days before the usual notifications go out
#*              USER: who asked (from the plugin queue)
#*
#* @author      Tom van der Laan - TLWebdesign.nl
#* @contact     info@tlwebdesign.nl
#* @website     https://tlwebdesign.nl
#* @version     4.5.0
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
on_exit() {
    # A new domain that is not waiting for its registrar (any more): no further tries
    [ "$ORIGIN" = "new" ] && [ -z "$RETRY_KEPT" ] && retry_remove
    echo "///////////////////////////////////////////////"
    echo "END OF DNSSEC SYNC FOR ${DOMAIN:-?}"
    echo "//////////////////////////$(date)//////////////////////////"
}
trap on_exit EXIT

DA_USERS_DIR="/usr/local/directadmin/data/users"
DA_BIN=$(command -v da 2>/dev/null)
[ -z "$DA_BIN" ] && [ -x /usr/local/directadmin/directadmin ] && DA_BIN=/usr/local/directadmin/directadmin

# da_config KEY — a DirectAdmin setting (directadmin.conf with its defaults)
da_config() {
    [ -n "$DA_BIN" ] && "$DA_BIN" config-get "$1" 2>/dev/null | head -n1
}

# The admin account, which gets the notifications meant for the server's administrator. "da admin" knows it; older
# DirectAdmin versions had adminuser= in directadmin.conf.
find_admin_user() {
    local name conf
    [ -n "$DA_BIN" ] && name=$("$DA_BIN" admin 2>/dev/null | head -n1 | tr -d '[:space:]')
    [ -n "$name" ] && [ -d "$DA_USERS_DIR/$name" ] && { echo "$name"; return; }
    name=$(grep -m1 "^adminuser=" /usr/local/directadmin/conf/directadmin.conf 2>/dev/null | cut -d= -f2)
    [ -n "$name" ] && [ -d "$DA_USERS_DIR/$name" ] && { echo "$name"; return; }
    conf=$(grep -l -m1 "^usertype=admin$" "$DA_USERS_DIR"/*/user.conf 2>/dev/null | head -n1)
    [ -n "$conf" ] && { basename "$(dirname "$conf")"; return; }
    echo "admin"
}
ADMINUSERNAME=$(find_admin_user)

# Where DirectAdmin keeps the zones and their DNSSEC keys (/var/named, or /etc/bind on Debian)
NAMED_DIR=$(da_config nameddir)
[ -n "$NAMED_DIR" ] && [ -d "$NAMED_DIR" ] || NAMED_DIR="/var/named"

DOMAIN_REGISTRARS_FILE="$PLUGIN_PATH/data/domain_registrars.txt"
TLD_EXCEPTION_FILE="$PLUGIN_PATH/data/tld_exceptions.txt"
AUTO_DNSSEC_FILE="$PLUGIN_PATH/data/auto_dnssec.txt"   # users with "Turn on DNSSEC for new domains" on
RETRY_FILE="$PLUGIN_PATH/data/retry.txt"               # domain|next try|until (epoch seconds): new domains not at a registrar yet
ENABLING_DIR="$PLUGIN_PATH/data/enabling"              # a file per domain this script is turning DNSSEC on for
RETRY_EVERY=21600                                      # 6 hours
RETRY_FOR=604800                                       # 7 days

QUIET=""        # set (to the reason): notifications are only written to the log
ORIGIN=""       # enable or new, when this run turns DNSSEC on
RETRY_KEPT=""   # set when a new domain is tried again later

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
    if [ -n "$QUIET" ]; then
        echo "Notification to $user not sent ($QUIET): $subject"
        return
    fi
    echo "action=notify&value=users&subject=$subject&message=$message&users=select1=$user" \
        >> /usr/local/directadmin/data/task.queue
    echo "Notification sent to $user"
}

find_domain_owner() {
    local domain="$1"
    for user_dir in "$DA_USERS_DIR"/*; do
        [ -d "$user_dir" ] || continue
        local user
        user=$(basename "$user_dir")
        if grep -qxF "$domain" "$user_dir/domains.list" 2>/dev/null; then
            echo "$user"
            return
        fi
    done
    for pointer_file in "$DA_USERS_DIR"/*/domains/*.pointers; do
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
    local conf="$DA_USERS_DIR/$1/user.conf"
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

# list_put FILE [LINE] — in a domain|... list, replace DOMAIN's line by LINE (none: remove it). Rewrites the file in
# place, so it keeps its owner (diradmin, as the plugin pages write it too), under the same lock the pages take.
list_put() {
    local file="$1" entry="${2:-}" rest
    if [ ! -f "$file" ]; then
        [ -z "$entry" ] && return
        touch "$file"
        chown diradmin:diradmin "$file" 2>/dev/null
        chmod 644 "$file"
    fi
    (
        command -v flock > /dev/null 2>&1 && flock 9
        rest=$(awk -F'|' -v d="$DOMAIN" '$1 != d && $0 != ""' "$file")
        { [ -n "$rest" ] && printf '%s\n' "$rest"; [ -n "$entry" ] && printf '%s\n' "$entry"; } > "$file"
    ) 9>> "$file"
}

# save_domain_registrar REGISTRAR SET_BY — remember the registrar for DOMAIN
save_domain_registrar() {
    list_put "$DOMAIN_REGISTRARS_FILE" "$DOMAIN|$1|$2|$(date +%F)"
    echo "Registrar for $DOMAIN set to $1 (by $2)"
}

# The retries of a new domain that no registrar had yet (data/retry.txt, run by sync/process-queue.sh)
retry_until() {
    [ -f "$RETRY_FILE" ] && awk -F'|' -v d="$DOMAIN" '$1 == d && $3 ~ /^[0-9]+$/ { print $3; exit }' "$RETRY_FILE"
}
retry_remove() {
    [ -f "$RETRY_FILE" ] && grep -q "^${DOMAIN//./\\.}|" "$RETRY_FILE" && list_put "$RETRY_FILE"
}
# retry_new MESSAGE — a new domain: plan the next try (every RETRY_EVERY, until RETRY_FOR after the first), write
# MESSAGE as the status and exit. Returns when that time is over.
retry_new() {
    local now next retry_end message
    now=$(date +%s)
    retry_end=$(retry_until)
    [ -z "$retry_end" ] && retry_end=$((now + RETRY_FOR))
    [ "$now" -lt "$retry_end" ] || return 0
    next=$((now + RETRY_EVERY))
    [ "$next" -gt "$retry_end" ] && next="$retry_end"
    list_put "$RETRY_FILE" "$DOMAIN|$next|$retry_end"
    RETRY_KEPT=1
    message="$1: tried again every $((RETRY_EVERY / 3600)) hours until $(date -d "@$retry_end" '+%Y-%m-%d %H:%M')"
    echo "$message"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
    exit 0
}

#------------------------------------------------
# TURNING DNSSEC ON
# Through DirectAdmin's API, as the DNS Administration page's Generate Keys and Sign buttons do: DirectAdmin runs
# dnssec.sh and points named.conf at the signed zone (and on a Multi-Server Setup sends the signed zone). It does not
# reload named then, so this script has DirectAdmin do that and waits until named serves the signed zone, before the
# keys go to the registrar. DirectAdmin also runs dnssec_sign_post.sh, which calls this script again: that run sees
# the file in data/enabling and leaves the sync to this one.
#------------------------------------------------
# dnssec_state DOMAIN — signed, keys (keys, but no signed zone) or off
dnssec_state() {
    if [ -s "$NAMED_DIR/$1.zsk.key" ] && [ -s "$NAMED_DIR/$1.ksk.key" ]; then
        if [ -s "$NAMED_DIR/$1.db.signed" ]; then echo "signed"; else echo "keys"; fi
    else
        echo "off"
    fi
}

auto_dnssec_on() {
    [ -f "$AUTO_DNSSEC_FILE" ] && grep -qxF "$1" "$AUTO_DNSSEC_FILE"
}

# url_value QUERY KEY — one value from DirectAdmin's key=value&... answer, decoded
url_value() {
    local v
    v=$(printf '%s' "$1" | tr '&' '\n' | grep -m1 "^$2=" | cut -d= -f2-)
    v="${v//+/ }"
    printf '%b' "${v//%/\\x}"
}

# da_dnssec_request generate_keys|sign_zone — ask DirectAdmin, as the admin, to do that for DOMAIN. The login comes
# from "da api-url" (a short-lived login key); it goes to curl through a file descriptor, so it is never on a command
# line or in the log. Sets DA_ERROR when it fails.
da_dnssec_request() {
    local base response err
    DA_ERROR=""
    base=$("$DA_BIN" api-url --user="$ADMINUSERNAME" 2>/dev/null | grep -m1 -E '^https?://')
    if [ -z "$base" ]; then
        DA_ERROR="no API login from DirectAdmin (da api-url)"
        return 1
    fi
    base="${base//\\/\\\\}"
    response=$(curl -sS -k --max-time 300 -K <(printf 'url = "%s/CMD_API_DNS_ADMIN"\n' "${base//\"/\\\"}") \
        --data-urlencode "action=dnssec" --data-urlencode "domain=$DOMAIN" --data-urlencode "$1=yes" 2>&1)
    if [ "${response:0:1}" = "{" ]; then
        err=$(printf '%s' "$response" | jq -r '.error // empty' 2>/dev/null)
        DA_ERROR=$(printf '%s' "$response" | jq -r '[.text, .details] | map(select(. != null and . != "")) | join(": ")' 2>/dev/null)
    else
        err=$(url_value "$response" error)
        DA_ERROR=$(url_value "$response" text)
        local details; details=$(url_value "$response" details)
        [ -n "$details" ] && DA_ERROR="${DA_ERROR:+$DA_ERROR: }$details"
    fi
    if [ "$err" = "0" ]; then
        DA_ERROR=""
        return 0
    fi
    [ -z "$err" ] && DA_ERROR="unexpected answer from DirectAdmin: $(printf '%s' "$response" | tr -s '\r\n\t' '   ' | cut -c1-200)"
    DA_ERROR=$(printf '%s' "$DA_ERROR" | tr -s '\r\n\t' '   ' | sed 's/<[^>]*>//g')
    return 1
}

# named_serves_signed — named has loaded the signed zone of DOMAIN (true when rndc cannot tell)
named_serves_signed() {
    local status
    command -v rndc > /dev/null 2>&1 || return 0
    status=$(rndc zonestatus "$DOMAIN" 2>/dev/null) || return 0
    printf '%s\n' "$status" | grep -q '^secure: yes'
}

# reload_named — have DirectAdmin reload named (its own task, run at once; else through its task queue, within a
# minute) and wait, at most 3 minutes, until named serves the signed zone. DirectAdmin does not reload named after a
# signing asked for through its API.
reload_named() {
    local i
    echo "Reloading named (DirectAdmin)"
    if ! "$DA_BIN" taskq --run="action=named&value=reload" > /dev/null 2>&1; then
        echo "action=named&value=reload" >> /usr/local/directadmin/data/task.queue
    fi
    for ((i = 0; i < 36; i++)); do
        named_serves_signed && return 0
        sleep 5
    done
    return 1
}

# THE DOMAIN'S NAMESERVERS
# The keys may go to the registrar only when every nameserver of the domain serves this server's signed zone: a DS
# record at the registry for keys that a nameserver does not serve makes the domain fail for validating resolvers.
# On a Multi-Server Setup DirectAdmin sends the signed zone to the other servers within about a minute. The check
# before signing keeps DNSSEC off for a domain whose DNS is elsewhere (Cloudflare, say), or not delegated yet.
DIG_BIN=$(command -v dig)
NS_PROBLEM=""
dig_q() { "$DIG_BIN" +time=3 +tries=2 "$@" 2>/dev/null; }

# local_serial — the SOA serial named on this server serves for DOMAIN
local_serial() {
    local serial=""
    command -v rndc > /dev/null 2>&1 && serial=$(rndc zonestatus "$DOMAIN" 2>/dev/null | awk '/^serial:/ { print $2 }')
    [ -z "$serial" ] && serial=$(dig_q +norec +short SOA "$DOMAIN" @127.0.0.1 | awk '{ print $3 }')
    echo "$serial"
}

# dnskey_set SERVER — the DNSKEY records SERVER gives for DOMAIN, one per line, sorted
dnskey_set() {
    dig_q +norec +short DNSKEY "$DOMAIN" @"$1" | grep -E '^[0-9]+ [0-9]+ [0-9]+ ' | tr -d ' ' | sort
}

# soa_origin SOA — the primary nameserver and mailbox of an SOA record, lower case
soa_origin() {
    awk '{ print tolower($1), tolower($2) }' <<< "$1"
}

# check_nameservers zone|signed — every nameserver of DOMAIN (its NS records in DNS) serves the zone named serves here:
# the same SOA serial, and for signed the same DNSKEY records too. NS_PROBLEM says what is wrong; NS_LAGGING is set
# when the only problem is a nameserver with an older version of this zone (same SOA origin, lower serial): one
# DirectAdmin has yet to update.
check_nameservers() {
    local want="$1" serial origin keys="" ns ip ips soa answer problems=()
    NS_PROBLEM=""
    NS_LAGGING=""
    if [ -z "$DIG_BIN" ]; then
        NS_PROBLEM="dig was not found, so the nameservers of $DOMAIN could not be checked"
        return 1
    fi
    serial=$(local_serial)
    if [ -z "$serial" ]; then
        NS_PROBLEM="named on this server does not serve $DOMAIN"
        return 1
    fi
    origin=$(soa_origin "$(dig_q +norec +short SOA "$DOMAIN" @127.0.0.1 | head -n1)")
    if [ "$want" = "signed" ]; then
        keys=$(dnskey_set 127.0.0.1)
        if [ -z "$keys" ]; then
            NS_PROBLEM="named on this server does not serve DNSKEY records for $DOMAIN"
            return 1
        fi
    fi
    mapfile -t NS_NAMES < <(dig_q +short NS "$DOMAIN" | grep -E '^[A-Za-z0-9.-]+$' | sed 's/\.$//' | tr 'A-Z' 'a-z' | sort -u)
    if [ ${#NS_NAMES[@]} -eq 0 ]; then
        NS_PROBLEM="$DOMAIN has no nameservers in DNS (not registered or not delegated yet)"
        return 1
    fi
    NS_LAGGING=1
    for ns in "${NS_NAMES[@]}"; do
        ips=$(dig_q +short A "$ns" | grep -E '^[0-9.]+$')
        [ -z "$ips" ] && ips=$(dig_q +short AAAA "$ns" | grep -E '^[0-9a-fA-F:]+$')
        if [ -z "$ips" ]; then
            problems+=("$ns has no address")
            NS_LAGGING=""
            continue
        fi
        for ip in $ips; do
            soa=$(dig_q +norec +short SOA "$DOMAIN" @"$ip" | head -n1)
            answer=$(awk '{ print $3 }' <<< "$soa")
            if [ "$answer" != "$serial" ]; then
                if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -lt "$serial" ] \
                    && { [ -z "$origin" ] || [ "$(soa_origin "$soa")" = "$origin" ]; }; then
                    problems+=("$ns ($ip) has serial $answer, this server $serial")
                else
                    [ -n "$answer" ] && answer="serial $answer" || answer="no answer"
                    problems+=("$ns ($ip) does not serve this server's zone ($answer)")
                    NS_LAGGING=""
                fi
            elif [ "$want" = "signed" ] && [ "$(dnskey_set "$ip")" != "$keys" ]; then
                problems+=("$ns ($ip) does not serve this server's DNSKEY records")
            fi
        done
    done
    [ ${#problems[@]} -eq 0 ] && { NS_LAGGING=""; return 0; }
    NS_PROBLEM=$(join_by "; " "${problems[@]}")
    return 1
}

# wait_for_nameservers zone|signed SECONDS — check_nameservers until it passes, at most SECONDS. For zone only while a
# nameserver merely lags behind; for signed always (DirectAdmin updates its other servers within about a minute).
wait_for_nameservers() {
    local want="$1" until_at=$(($(date +%s) + $2))
    while ! check_nameservers "$want"; do
        [ "$want" = "zone" ] && [ -z "$NS_LAGGING" ] && return 1
        [ "$(date +%s)" -ge "$until_at" ] && return 1
        sleep 10
    done
    echo "Nameservers of $DOMAIN serve this server's $([ "$want" = "signed" ] && echo "signed zone" || echo "zone"): ${NS_NAMES[*]}"
    return 0
}

# enable_failed REASON — the status, and for a new domain (nobody watching the Domains tab) a notification to the admin
enable_failed() {
    local message="DNSSEC could not be turned on: $1"
    echo "$message"
    REGISTRAR_USED=""
    [ "$ORIGIN" = "new" ] && send_notification "$ADMINUSERNAME" "DNSSEC could not be turned on for $DOMAIN" "${message//&/and}"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
}

# turn_on_dnssec — generate the keys (when there are none) and sign the zone of DOMAIN. Writes the status on failure.
turn_on_dnssec() {
    local state started signed="$NAMED_DIR/$DOMAIN.db.signed"
    state=$(dnssec_state "$DOMAIN")
    if [ "$state" = "signed" ]; then
        # An earlier try may have signed the zone without named loading it
        if ! named_serves_signed && { [ -z "$DA_BIN" ] || ! reload_named; }; then
            enable_failed "the zone is signed, but named does not serve it, so the keys were not sent to the registrar. Use Sync now once named serves the signed zone"
            return 1
        fi
        if ! wait_for_nameservers signed 300; then
            enable_failed "the zone is signed, but not every nameserver serves it ($NS_PROBLEM), so the keys were not sent to the registrar. Use Sync now once they do"
            return 1
        fi
        echo "DNSSEC is already on for $DOMAIN"
        return 0
    fi
    if [ -z "$DA_BIN" ]; then
        enable_failed "DirectAdmin's command line tool (da) was not found"
        return 1
    fi
    if [ "$(da_config dnssec)" != "1" ]; then
        enable_failed "DNSSEC is turned off in DirectAdmin (dnssec=0); the admin can turn it on with: da config-set dnssec 1"
        return 1
    fi
    if [ ! -s "$NAMED_DIR/$DOMAIN.db" ]; then
        if [ "$ORIGIN" = "new" ]; then   # its DNS is elsewhere: nothing to sign here
            echo "There is no DNS zone for $DOMAIN on this server ($NAMED_DIR/$DOMAIN.db): DNSSEC left off"
            return 1
        fi
        enable_failed "there is no DNS zone for $DOMAIN on this server ($NAMED_DIR/$DOMAIN.db)"
        return 1
    fi
    if ! wait_for_nameservers zone 120; then
        if [ "$ORIGIN" = "new" ]; then   # not delegated yet, or its DNS is elsewhere
            REGISTRAR_USED=""
            retry_new "DNSSEC not turned on yet: $NS_PROBLEM; a new domain may not use this server's nameservers yet"
            message="DNSSEC not turned on: the nameservers of $DOMAIN do not serve this server's zone ($NS_PROBLEM; tried for $((RETRY_FOR / 86400)) days)"
            echo "$message"
            write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
            return 1
        fi
        enable_failed "the nameservers of $DOMAIN do not serve this server's zone ($NS_PROBLEM), so DNSSEC was left off"
        return 1
    fi
    mkdir -p "$ENABLING_DIR" && touch "$ENABLING_DIR/$DOMAIN"
    started=$(date +%s)
    if [ "$state" = "off" ]; then
        echo "Generating the DNSSEC keys of $DOMAIN (DirectAdmin)"
        if ! da_dnssec_request generate_keys; then
            enable_failed "generating the keys failed: $DA_ERROR"
            return 1
        fi
        if [ "$(dnssec_state "$DOMAIN")" = "off" ]; then
            enable_failed "DirectAdmin reported the keys as generated, but they are not in $NAMED_DIR"
            return 1
        fi
    fi
    echo "Signing the zone of $DOMAIN (DirectAdmin)"
    if ! da_dnssec_request sign_zone; then
        enable_failed "signing the zone failed: $DA_ERROR"
        return 1
    fi
    if [ ! -s "$signed" ] || [ "$(stat -c %Y "$signed" 2>/dev/null || echo 0)" -lt "$started" ]; then
        enable_failed "DirectAdmin reported the zone as signed, but there is no new $signed"
        return 1
    fi
    # The keys go to the registrar only once named serves the signed zone: a DS record at the registry for a zone that
    # is still served unsigned makes the domain fail for validating resolvers.
    if ! reload_named; then
        enable_failed "the zone is signed, but named did not load it within 3 minutes, so the keys were not sent to the registrar. Use Sync now once named serves the signed zone"
        return 1
    fi
    if ! wait_for_nameservers signed 300; then
        enable_failed "the zone is signed, but not every nameserver serves it within 5 minutes ($NS_PROBLEM), so the keys were not sent to the registrar. Use Sync now once they do"
        return 1
    fi
    echo "DNSSEC is on for $DOMAIN: keys generated, the zone signed and served by all its nameservers"
    return 0
}

#------------------------------------------------
# SYNC AND SEARCH AT THE REGISTRARS
#------------------------------------------------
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
FROM_HOOK=""
if [ -n "${domain}" ]; then
    echo "DIRECTADMIN DOMAIN SOURCE"
    DOMAIN="${domain}"
    FROM_HOOK=1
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
    sync|lookup|enable|new) ;;
    *) echo "Unknown action: $ACTION"; exit 0 ;;
esac
REQUESTED_BY="${3:-}"
[[ "$REQUESTED_BY" =~ ^[A-Za-z0-9_.-]*$ ]] || REQUESTED_BY=""
echo "Domain: $DOMAIN, action: $ACTION${REQUESTED_BY:+ (requested by $REQUESTED_BY)}"

# DirectAdmin signs the zone because this script asked it to turn DNSSEC on: that run syncs next. (Within 10 minutes:
# re-signing with the same keys right after, as DirectAdmin does when a record changes, needs no sync either.)
if [ -n "$FROM_HOOK" ] && [ -n "$(find "$ENABLING_DIR/$DOMAIN" -mmin -10 2>/dev/null)" ]; then
    echo "DNSSEC is being turned on for $DOMAIN by the plugin, which syncs it next: nothing to do here"
    exit 0
fi

case "$ACTION" in
    enable) ORIGIN="enable"; QUIET="requested on the Domains tab" ;;
    new)    ORIGIN="new" ;;
esac

#------------------------------------------------
# EXCLUSION LIST CHECK
#------------------------------------------------
EXCEPTION_LIST="$PLUGIN_PATH/data/excluded.txt"
if [ -f "$EXCEPTION_LIST" ] && is_domain_excluded "$DOMAIN" "$EXCEPTION_LIST"; then
    if [ -n "$ORIGIN" ]; then
        echo "Domain $DOMAIN is in the exclusion list. DNSSEC not turned on."
        write_status "$DOMAIN" "excluded" "" "" "Domain is in the sync exclusion list: DNSSEC not turned on"
    else
        echo "Domain $DOMAIN is in the exclusion list. Skipping sync."
        write_status "$DOMAIN" "excluded" "" "" "Domain is in the sync exclusion list"
    fi
    exit 0
fi

#------------------------------------------------
# READ THE KEY FILES (ZSK and KSK)
# Returns 1, with the status written, when one is missing.
#------------------------------------------------
read_key_files() {
    local kind file line flag algorithm pubkey
    for kind in ZSK KSK; do
        if [ "$kind" = "ZSK" ]; then file="$NAMED_DIR/${DOMAIN}.zsk.key"; else file="$NAMED_DIR/${DOMAIN}.ksk.key"; fi
        if [ ! -f "$file" ]; then
            echo "DA $kind FILE DOES NOT EXIST: $file"
            send_notification "$ADMINUSERNAME" "$DOMAIN DOES NOT HAVE DNSSEC ENABLED" "$kind FILE NOT FOUND: $file"
            write_status "$DOMAIN" "error" "${OWNER:-}" "${RESELLER:-}" "DNSSEC not enabled: $kind key file not found ($file)"
            return 1
        fi
        line=$(grep -m1 -E 'IN\s+DNSKEY' "$file")
        flag=$(dnskey_field "$line" 1)
        algorithm=$(dnskey_field "$line" 3)
        pubkey=$(dnskey_field "$line" key)
        printf -v "DIRECTADMIN_${kind}_FLAG" '%s' "$flag"
        printf -v "DIRECTADMIN_${kind}_ALGORITHM" '%s' "$algorithm"
        printf -v "DIRECTADMIN_${kind}_PUBKEY" '%s' "$pubkey"
        echo "DA $kind Flag: $flag"
        echo "DA $kind Algorithm: $algorithm"
        echo "DA $kind Key: $pubkey"
    done
    return 0
}

# Turning DNSSEC on reads them once the keys are there
if [ -z "$ORIGIN" ]; then
    read_key_files || exit 0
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

if [ "$ACTION" = "new" ] && ! auto_dnssec_on "$RESELLER"; then
    echo "$RESELLER does not have DNSSEC turned on for new domains: $DOMAIN is left as it is"
    exit 0
fi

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
# TURN DNSSEC ON (enable, new), THEN SYNC
#------------------------------------------------
if [ -n "$ORIGIN" ]; then
    if [ "$ORIGIN" = "new" ] && [ "$(dnssec_state "$DOMAIN")" != "signed" ] \
        && is_tld_excluded_for_registrar "$DOMAIN" "$PREFERRED" "$TLD_EXCEPTION_FILE"; then
        echo "$(registrar_label "$PREFERRED") has a TLD exception for $DOMAIN: DNSSEC not turned on automatically"
        exit 0
    fi
    turn_on_dnssec || exit 0
    read_key_files || exit 0
    ACTION="sync"
elif [ -z "$FROM_HOOK" ]; then
    # Sync now and Find registrar (the queue): send the keys only when every nameserver serves them. A run from
    # DirectAdmin's hook does not wait: it runs inside DirectAdmin's request.
    if ! wait_for_nameservers signed 300; then
        REGISTRAR_USED=""
        message="Keys not sent to the registrar: not every nameserver of $DOMAIN serves this server's signed zone ($NS_PROBLEM)"
        echo "$message"
        write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
        exit 0
    fi
fi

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

    # A new domain may not be at its registrar yet (just registered, still being transferred): try again later, and
    # notify only when it is still not found after RETRY_FOR.
    if [ "$ORIGIN" = "new" ]; then
        retry_new "$message; a new domain may not be at its registrar yet"
        message="$message (tried for $((RETRY_FOR / 86400)) days)"
    fi
fi
echo "$message"
send_notification "$ADMINUSERNAME" "$subject" "${message//&/and}"
send_notification "$RESELLER" "$subject" "${message//&/and}"
write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
exit 0
