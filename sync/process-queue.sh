#!/bin/bash
# Run by root every minute from /etc/cron.d/da_dnssec_sync_manager. The plugin pages run as diradmin, which can neither
# read /var/named nor ask DirectAdmin to sign a zone, so this job does that for them:
#  1. data/dnssec_state.txt: whether DNSSEC is on in DirectAdmin ("#dnssec=1"), and domain|signed or domain|keys
#     (keys, zone not signed) for every zone with DNSSEC keys. The DNSSEC column of the Domains tab.
#  2. The requests in data/sync_queue.txt (domain|action|requested_by|time), from the Domains tab and from the hooks for
#     new domains (sync/new-domain.sh). action: sync, lookup, enable or new.
#  3. The retries that are due in data/retry.txt (domain|next try|until, epoch seconds): new domains that were not at
#     any registrar yet. The sync script adds, moves and removes them.
# What a run is busy with is in data/sync_running.txt, for the Domains tab. Each line is checked before use, as
# diradmin writes the queue that root reads here.

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
DATA="$PLUGIN_PATH/data"
QUEUE="$DATA/sync_queue.txt"
RUNNING="$DATA/sync_running.txt"
RETRY="$DATA/retry.txt"
STATE="$DATA/dnssec_state.txt"
LOCK="$DATA/queue.lock"
SYNC_SCRIPT="$PLUGIN_PATH/sync/da-odr-dnssec-sync.sh"

grep -q "^active=yes" "$PLUGIN_PATH/plugin.conf" 2>/dev/null || exit 0
[ -d "$DATA" ] || exit 0

DA_BIN=$(command -v da 2>/dev/null)
[ -z "$DA_BIN" ] && [ -x /usr/local/directadmin/directadmin ] && DA_BIN=/usr/local/directadmin/directadmin
da_config() {
    [ -n "$DA_BIN" ] && "$DA_BIN" config-get "$1" 2>/dev/null | head -n1
}

# 1. The DNSSEC state, rewritten only when it changed. Also while a long run holds the lock (below).
write_state() {
    local named tmp
    named=$(da_config nameddir)
    [ -n "$named" ] && [ -d "$named" ] || named="/var/named"
    tmp=$(mktemp "$DATA/.dnssec_state.XXXXXX") || return
    {
        echo "#dnssec=$(da_config dnssec)"
        find "$named" -maxdepth 1 -type f \( -name '*.zsk.key' -o -name '*.ksk.key' -o -name '*.db.signed' \) -printf '%f\n' 2>/dev/null \
        | awk '
            /\.zsk\.key$/   { d = substr($0, 1, length($0) - 8);  z[d] = 1; all[d] = 1 }
            /\.ksk\.key$/   { d = substr($0, 1, length($0) - 8);  k[d] = 1; all[d] = 1 }
            /\.db\.signed$/ { d = substr($0, 1, length($0) - 10); s[d] = 1; all[d] = 1 }
            END { for (d in all) if (s[d]) print d "|signed"; else if (z[d] && k[d]) print d "|keys" }
        ' | LC_ALL=C sort
    } > "$tmp"
    if cmp -s "$tmp" "$STATE"; then
        rm -f "$tmp"
    else
        chmod 644 "$tmp"
        mv -f "$tmp" "$STATE"
    fi
}
write_state

# Markers of DNSSEC being turned on (the sync script's data/enabling/<domain>) are only needed for a few minutes
find "$DATA/enabling" -type f -mmin +60 -delete 2>/dev/null

# One run at a time: a run can take longer than the minute between two.
exec 8> "$LOCK"
flock -n 8 || exit 0

WORK=$(mktemp)
trap 'rm -f "$WORK" "$RUNNING"' EXIT

# 3. The retries that are due (read under the lock the sync script takes when it changes the file)
if [ -s "$RETRY" ]; then
    (
        flock 9
        awk -F'|' -v now="$(date +%s)" '$2 ~ /^[0-9]+$/ && $2 <= now { print $1 "|new|retry" }' "$RETRY"
    ) 9>> "$RETRY" >> "$WORK"
fi

# 2. Take the queued requests and empty the queue, under the lock the pages take when they add a request.
if [ -s "$QUEUE" ]; then
    (
        flock 9
        cat "$QUEUE" >> "$WORK"
        : > "$QUEUE"
    ) 9>> "$QUEUE"
fi
[ -s "$WORK" ] || exit 0

# Each domain once, in the order asked. Turning DNSSEC on also syncs, and a lookup also syncs: enable wins over new,
# new over lookup, lookup over sync.
mapfile -t ITEMS < <(awk -F'|' '
    BEGIN   { rank["sync"] = 1; rank["lookup"] = 2; rank["new"] = 3; rank["enable"] = 4 }
    !($2 in rank) { next }
    { if (!($1 in order)) { order[$1] = ++n; dom[n] = $1 }
      if (!($1 in act) || rank[$2] > rank[act[$1]]) { act[$1] = $2; by[$1] = $3 } }
    END     { for (i = 1; i <= n; i++) print dom[i] "|" act[dom[i]] "|" by[dom[i]] }
' "$WORK")

for ((i = 0; i < ${#ITEMS[@]}; i++)); do
    # What is left of this run, for the Domains tab
    printf '%s\n' "${ITEMS[@]:i}" > "$RUNNING"
    chmod 644 "$RUNNING"
    IFS='|' read -r domain action requested_by <<< "${ITEMS[i]}"
    [[ "$domain" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || continue
    case "$action" in sync|lookup|enable|new) ;; *) continue ;; esac
    [[ "$requested_by" =~ ^[A-Za-z0-9_.-]*$ ]] || requested_by=""
    env -u domain bash "$SYNC_SCRIPT" "$domain" "$action" "$requested_by" > /dev/null 2>&1 < /dev/null
done
rm -f "$RUNNING"

# DNSSEC may have been turned on for some domains: show it now rather than in a minute
write_state
