#!/bin/bash
# Handles the requests queued from the plugin pages ("Sync now", "Find registrar", a changed registrar).
# Run by root every minute from /etc/cron.d/da_dnssec_sync_manager: the pages run as diradmin, which cannot read
# the DNSSEC key files in /var/named, so they only write the request to data/sync_queue.txt:
#   domain|action|requested_by|time      action: sync or lookup
# Each line is checked before use, as diradmin writes the file that root reads here.

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
QUEUE="$PLUGIN_PATH/data/sync_queue.txt"
LOCK="$PLUGIN_PATH/data/queue.lock"
SYNC_SCRIPT="$PLUGIN_PATH/sync/da-odr-dnssec-sync.sh"

grep -q "^active=yes" "$PLUGIN_PATH/plugin.conf" 2>/dev/null || exit 0
[ -s "$QUEUE" ] || exit 0

# One run at a time: a run can take longer than the minute between two.
exec 8> "$LOCK"
flock -n 8 || exit 0

# Take the queued requests and empty the queue, under the lock the pages take when they add a request.
WORK=$(mktemp)
trap 'rm -f "$WORK"' EXIT
(
    flock 9
    cat "$QUEUE" > "$WORK"
    : > "$QUEUE"
) 9>> "$QUEUE"

# Each domain once, in the order asked; a lookup also syncs, so it wins over a sync of the same domain.
awk -F'|' '
    $2 != "sync" && $2 != "lookup" { next }
    NF >= 2 { if (!($1 in order)) { order[$1] = ++n; dom[n] = $1 }
              if ($2 == "lookup" || !($1 in act)) { act[$1] = $2; by[$1] = $3 } }
    END     { for (i = 1; i <= n; i++) print dom[i] "|" act[dom[i]] "|" by[dom[i]] }
' "$WORK" | while IFS='|' read -r domain action requested_by; do
    [[ "$domain" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || continue
    case "$action" in sync|lookup) ;; *) continue ;; esac
    [[ "$requested_by" =~ ^[A-Za-z0-9_.-]*$ ]] || requested_by=""
    env -u domain bash "$SYNC_SCRIPT" "$domain" "$action" "$requested_by" > /dev/null 2>&1 < /dev/null
done
