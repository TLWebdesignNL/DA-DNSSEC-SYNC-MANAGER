#!/bin/bash
# Called by the hooks the plugin installs in DirectAdmin's custom script folders when a domain or domain pointer is
# created (user_create_post for an account's first domain, domain_create_post, domain_pointer_create_post):
#   new-domain.sh DOMAIN [USER]
# Queues the domain for root's cron job (sync/process-queue.sh), which turns DNSSEC on for it when its reseller has
# "Turn on DNSSEC for new domains" on. Quick, and never fails: the hook must not get in the way of creating the domain.

PLUGIN_PATH="/usr/local/directadmin/plugins/da_dnssec_sync_manager"
DATA="$PLUGIN_PATH/data"
QUEUE="$DATA/sync_queue.txt"

grep -q "^active=yes" "$PLUGIN_PATH/plugin.conf" 2>/dev/null || exit 0
[ -s "$DATA/auto_dnssec.txt" ] || exit 0   # nobody has it on

domain=$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')
[[ "$domain" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] && [[ "$domain" == *.* ]] || exit 0
user="${2:-}"
[[ "$user" =~ ^[A-Za-z0-9_.-]*$ ]] || user=""

created=""
[ -f "$QUEUE" ] || created=1
(
    flock 9
    printf '%s|new|%s|%s\n' "$domain" "$user" "$(date +%s)" >&9
) 9>> "$QUEUE"
if [ -n "$created" ]; then
    chown diradmin:diradmin "$QUEUE" 2>/dev/null
    chmod 644 "$QUEUE"
fi
exit 0
