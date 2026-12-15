#!/bin/bash
# Realtime Register registrar module (REST API v2)
# Sourced by da-odr-dnssec-sync.sh — do not execute directly. Defines functions only; the sync script runs
# realtimeregister_domain_exists and realtimeregister_sync in a subshell (see "REGISTRAR MODULES" there).
# Expects: DOMAIN, OWNER, RESELLER, ADMINUSERNAME, DIRECTADMIN_ZSK_*, DIRECTADMIN_KSK_*
# Uses: write_status(), send_notification(), reg_note()
# Credentials expected: RTR_API_KEY
#
# API (https://dm.realtimeregister.com/docs/api/domains):
#   GET  /v2/domains/{domain}          the domain, with its DNSSEC keys in keyData[]
#                                      ({protocol, flags, algorithm, publicKey})
#   POST /v2/domains/{domain}/update   {"keyData": [...]} replaces the domain's keys.
#                                      200 = updated; 202 = accepted, the registry finishes it later.
# Errors are JSON {"type", "message", "violations": [{"field", "message"}]}; an unknown domain is a 404 with an
# empty body. keyData cannot be set while Realtime Register hosts the domain's DNS (a zone in the GET response).

RTR_API="https://api.yoursrs.com/v2"

realtimeregister_label() { echo "Realtime Register"; }

realtimeregister_configured() {
    [ -n "$RTR_API_KEY" ]
}

#------------------------------------------------
# HELPERS
#------------------------------------------------

# rtr_fail SUBJECT MESSAGE — log, tell the admin and the reseller, record the error, stop.
rtr_fail() {
    local subject="$1"
    local message="$2"
    echo "$message"
    local safe="${message//&/and}"   # task.queue entries are &-separated
    send_notification "$ADMINUSERNAME" "$subject" "$safe"
    send_notification "$RESELLER" "$subject" "$safe"
    write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$message"
    exit 0
}

# rtr_request METHOD PATH [JSON_BODY]
# Sets RTR_HTTP_CODE (000 when the API could not be reached), RTR_BODY and RTR_PROCESS_ID.
# Call it directly, not inside $( ): it sets those variables for the caller.
# The API key reaches curl through a config file descriptor, so it never shows in the process list.
rtr_request() {
    local method="$1"
    local path="$2"
    local body="$3"
    local out hdr
    out=$(mktemp)
    hdr=$(mktemp)
    if [ -n "$body" ]; then
        RTR_HTTP_CODE=$(curl -s --max-time 60 -X "$method" -o "$out" -D "$hdr" -w '%{http_code}' \
            -K <(printf 'header = "Authorization: ApiKey %s"\n' "$RTR_API_KEY") \
            -H "Accept: application/json" -H "Content-Type: application/json" \
            --data-binary "$body" "${RTR_API}${path}")
    else
        RTR_HTTP_CODE=$(curl -s --max-time 60 -X "$method" -o "$out" -D "$hdr" -w '%{http_code}' \
            -K <(printf 'header = "Authorization: ApiKey %s"\n' "$RTR_API_KEY") \
            -H "Accept: application/json" "${RTR_API}${path}")
    fi
    RTR_HTTP_CODE="${RTR_HTTP_CODE:-000}"
    RTR_BODY=$(cat "$out")
    RTR_PROCESS_ID=$(grep -i '^x-process-id:' "$hdr" | tail -n1 | cut -d: -f2- | tr -d ' \r')
    rm -f "$out" "$hdr"
}

# ": <type>: <message> (<field>: <message>; ...)" for the error in RTR_BODY, or ": " and the start of the raw body
# when it is not that JSON; nothing for an empty body. Appended to a message as is.
rtr_error_text() {
    local text
    text=$(printf '%s' "$RTR_BODY" | jq -r '
        ([.type, .message] | map(select(type == "string" and . != "")) | join(": "))
        + ([.violations[]? | [.field, .message] | map(select(type == "string")) | join(": ")]
           | if length > 0 then " (" + join("; ") + ")" else "" end)' 2>/dev/null)
    [ -z "$text" ] && text=$(printf '%s' "$RTR_BODY" | tr -d '\r\n' | cut -c1-300)
    [ -n "$text" ] && printf ': %s' "$text"
}

# A domain's keys from a GET response on stdin, in a fixed shape and order for comparing.
rtr_keys() {
    jq -cS '[.keyData[]? | {protocol: (.protocol | tonumber), flags: (.flags | tonumber),
             algorithm: (.algorithm | tonumber), publicKey: .publicKey}] | sort' 2>/dev/null
}

# True (0) when RTR_BODY/RTR_HTTP_CODE say the domain is not in this account: a 404, or ObjectDoesNotExist.
rtr_not_found() {
    [ "$RTR_HTTP_CODE" = "404" ] && return 0
    [ "$(printf '%s' "$RTR_BODY" | jq -r '.type // empty' 2>/dev/null)" = "ObjectDoesNotExist" ]
}

realtimeregister_domain_exists() {
    rtr_request GET "/domains/$DOMAIN"
    echo "Realtime Register GET $DOMAIN: HTTP $RTR_HTTP_CODE"
    [ "$RTR_HTTP_CODE" = "200" ] && exit 0
    if rtr_not_found; then
        reg_note "not found in Realtime Register ($RTR_HTTP_CODE)"
        exit 1
    fi
    case "$RTR_HTTP_CODE" in
        000)     reg_note "Realtime Register could not be reached" ;;
        401|403) reg_note "Realtime Register refused the API key ($RTR_HTTP_CODE)" ;;
        *)       reg_note "Realtime Register answered $RTR_HTTP_CODE$(rtr_error_text)" ;;
    esac
    exit 2
}

realtimeregister_sync() {
    #------------------------------------------------
    # VALIDATE CREDENTIALS AND KEYS
    #------------------------------------------------
    if [ -z "$RTR_API_KEY" ]; then
        echo "Realtime Register API key not configured for reseller $RESELLER"
        send_notification "$ADMINUSERNAME" "Realtime Register credentials missing for $DOMAIN" "RTR_API_KEY not configured for reseller $RESELLER"
        write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "Realtime Register API key not configured for reseller $RESELLER"
        exit 0
    fi

    for value in "$DIRECTADMIN_ZSK_FLAG" "$DIRECTADMIN_ZSK_ALGORITHM" "$DIRECTADMIN_KSK_FLAG" "$DIRECTADMIN_KSK_ALGORITHM"; do
        if ! [[ "$value" =~ ^[0-9]+$ ]]; then
            echo "Unexpected flag or algorithm '$value' in the DNSKEY files of $DOMAIN"
            write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "Could not read flags/algorithm from the DNSKEY files of $DOMAIN"
            exit 0
        fi
    done

    # The keys DirectAdmin signs with, as the API expects them (numbers as numbers).
    WANTED_KEYS=$(jq -cn \
        --argjson zf "$DIRECTADMIN_ZSK_FLAG" --argjson za "$DIRECTADMIN_ZSK_ALGORITHM" --arg zk "$DIRECTADMIN_ZSK_PUBKEY" \
        --argjson kf "$DIRECTADMIN_KSK_FLAG" --argjson ka "$DIRECTADMIN_KSK_ALGORITHM" --arg kk "$DIRECTADMIN_KSK_PUBKEY" \
        '[{protocol: 3, flags: $zf, algorithm: $za, publicKey: $zk},
          {protocol: 3, flags: $kf, algorithm: $ka, publicKey: $kk}]')
    WANTED_SORTED=$(printf '%s' "$WANTED_KEYS" | jq -cS 'sort')

    #------------------------------------------------
    # FETCH THE DOMAIN FROM REALTIME REGISTER
    #------------------------------------------------
    echo "Fetching $DOMAIN from Realtime Register"
    rtr_request GET "/domains/$DOMAIN"
    echo "GET HTTP status: $RTR_HTTP_CODE"

    if [ "$RTR_HTTP_CODE" != "200" ]; then
        echo "GET Response: $RTR_BODY"
        error_text=$(rtr_error_text)
        case "$RTR_HTTP_CODE" in
            000)
                rtr_fail "Realtime Register unreachable for $DOMAIN" \
                    "Could not reach the Realtime Register API for $DOMAIN (network error or timeout)" ;;
            401|403)
                rtr_fail "Realtime Register refused the API key for $DOMAIN ($RTR_HTTP_CODE)" \
                    "Realtime Register refused the API key of reseller $RESELLER ($RTR_HTTP_CODE)$error_text" ;;
            *)
                if rtr_not_found; then
                    echo "Domain $DOMAIN not found in Realtime Register ($RTR_HTTP_CODE)"
                    reg_note "not found in Realtime Register ($RTR_HTTP_CODE)"
                    exit 3
                fi
                rtr_fail "Could not fetch $DOMAIN from Realtime Register ($RTR_HTTP_CODE)" \
                    "Could not fetch the domain from Realtime Register ($RTR_HTTP_CODE)$error_text" ;;
        esac
    fi

    echo "DNSSEC data at Realtime Register: $(printf '%s' "$RTR_BODY" | jq -c '{keyData, dsData}' 2>/dev/null)"
    CURRENT_SORTED=$(printf '%s' "$RTR_BODY" | rtr_keys)
    DS_COUNT=$(printf '%s' "$RTR_BODY" | jq '[.dsData[]?] | length' 2>/dev/null)
    if [ "${DS_COUNT:-0}" -gt 0 ] 2>/dev/null; then
        echo "Note: the domain has $DS_COUNT DS record(s) at Realtime Register; DS records matching the keys we set are removed by Realtime Register"
    fi

    #------------------------------------------------
    # COMPARE AND UPDATE
    #------------------------------------------------
    if [ "$CURRENT_SORTED" = "$WANTED_SORTED" ]; then
        echo "No update needed. Realtime Register DNSSEC keys are up to date."
        write_status "$DOMAIN" "ok" "$OWNER" "$RESELLER" "DNSSEC keys are already in sync"
        exit 0
    fi

    if printf '%s' "$RTR_BODY" | jq -e '.zone != null' > /dev/null 2>&1; then
        rtr_fail "DNSSEC not synced for $DOMAIN: DNS hosted at Realtime Register" \
            "Realtime Register hosts the DNS for $DOMAIN (a DNS zone is active there), so it does not accept DNSSEC keys from DirectAdmin. Point the domain to your own nameservers and remove the zone at Realtime Register, or exclude the domain."
    fi

    echo "Realtime Register keys differ from DirectAdmin — updating"
    UPDATE_BODY=$(jq -cn --argjson keys "$WANTED_KEYS" '{keyData: $keys}')
    echo "POST /domains/$DOMAIN/update with: $UPDATE_BODY"
    rtr_request POST "/domains/$DOMAIN/update" "$UPDATE_BODY"
    echo "POST HTTP status: $RTR_HTTP_CODE${RTR_PROCESS_ID:+ (process $RTR_PROCESS_ID)}"
    [ -n "$RTR_BODY" ] && echo "POST Response: $RTR_BODY"

    case "$RTR_HTTP_CODE" in
        200|202) ;;
        000)
            rtr_fail "DNSSEC update failed for $DOMAIN at Realtime Register" \
                "Could not reach the Realtime Register API to update $DOMAIN (network error or timeout)" ;;
        *)
            rtr_fail "DNSSEC update failed for $DOMAIN at Realtime Register ($RTR_HTTP_CODE)" \
                "DNSSEC update failed at Realtime Register ($RTR_HTTP_CODE)$(rtr_error_text)" ;;
    esac

    UPDATE_CODE="$RTR_HTTP_CODE"
    UPDATE_PROCESS="$RTR_PROCESS_ID"

    #------------------------------------------------
    # VERIFY
    # 200: the keys should be there now. 202: the registry may still be working on it.
    #------------------------------------------------
    sleep 2
    rtr_request GET "/domains/$DOMAIN"
    echo "Verify GET HTTP status: $RTR_HTTP_CODE"
    VERIFY_SORTED=""
    if [ "$RTR_HTTP_CODE" = "200" ]; then
        echo "DNSSEC data at Realtime Register after update: $(printf '%s' "$RTR_BODY" | jq -c '{keyData, dsData}' 2>/dev/null)"
        VERIFY_SORTED=$(printf '%s' "$RTR_BODY" | rtr_keys)
    fi

    if [ "$VERIFY_SORTED" = "$WANTED_SORTED" ]; then
        message="DNSSEC update at Realtime Register completed for domain $DOMAIN (verified)."
        echo "$message"
        send_notification "$RESELLER" "DNSSEC Update Completed for domain $DOMAIN" "$message"
        write_status "$DOMAIN" "ok" "$OWNER" "$RESELLER" "DNSSEC update completed and verified"
    elif [ "$UPDATE_CODE" = "202" ]; then
        message="DNSSEC update for $DOMAIN accepted by Realtime Register${UPDATE_PROCESS:+ (process $UPDATE_PROCESS)}; the registry has not confirmed it yet."
        echo "$message"
        send_notification "$RESELLER" "DNSSEC Update Requested for domain $DOMAIN" "$message"
        write_status "$DOMAIN" "pending" "$OWNER" "$RESELLER" "Update accepted by Realtime Register${UPDATE_PROCESS:+ (process $UPDATE_PROCESS)}, not yet confirmed by the registry; checked again at the next sync"
    else
        rtr_fail "DNSSEC Update Failed for domain $DOMAIN" \
            "DNSSEC update at Realtime Register failed for $DOMAIN: the keys do not match after the update (verify HTTP $RTR_HTTP_CODE)"
    fi

    exit 0
}
