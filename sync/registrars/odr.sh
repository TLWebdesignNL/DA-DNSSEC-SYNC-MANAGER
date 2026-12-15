#!/bin/bash
# ODR (Open Domain Registry) registrar module
# Sourced by da-odr-dnssec-sync.sh — do not execute directly. Defines functions only; the sync script runs
# odr_domain_exists and odr_sync in a subshell (see "REGISTRAR MODULES" there for the exit codes).
# Expects: DOMAIN, OWNER, RESELLER, ADMINUSERNAME, DIRECTADMIN_ZSK_*, DIRECTADMIN_KSK_*
# Uses: write_status(), send_notification(), reg_note()
# Credentials expected: ODR_PUBLIC_KEY, ODR_PRIVATE_KEY

ODR_API="https://api.opendomainregistry.net"

odr_label() { echo "ODR"; }

odr_configured() {
    [ -n "$ODR_PUBLIC_KEY" ] && [ -n "$ODR_PRIVATE_KEY" ]
}

odr_sha1() {
    if command -v sha1sum > /dev/null 2>&1; then
        echo -n "$1" | sha1sum | awk '{print $1}'
    else
        echo -n "$1" | shasum | awk '{print $1}'
    fi
}

odr_post() {
    local url="$1"
    local json_data="$2"
    echo "Sending POST request to $url with data: $json_data" >&2
    curl -v --max-time 60 -X POST -H "Content-Type: application/json" -d "$json_data" "$url"
}

odr_get() {
    local url="$1"
    local token="$2"
    echo "Sending GET request to $url" >&2
    curl -s --max-time 60 -H "X-Access-Token: $token" "$url"
}

odr_put() {
    local url="$1"
    local json_data="$2"
    local token="$3"
    echo "Sending PUT request to $url with data: $json_data" >&2
    curl -s --max-time 60 -X PUT -H "Content-Type: application/json" -H "X-Access-Token: $token" -d "$json_data" "$url"
}

# Logs in; sets ACCESS_TOKEN, or ODR_LOGIN_ERROR and returns 1.
odr_login() {
    local secret_sha1 timestamp signature json_data response status code msg
    secret_sha1=$(odr_sha1 "$ODR_PRIVATE_KEY")
    timestamp=$(date +%s)
    signature=$(odr_sha1 "$ODR_PUBLIC_KEY $timestamp $secret_sha1")
    json_data=$(jq -cn --arg k "$ODR_PUBLIC_KEY" --arg s "token\$$signature" --arg t "$timestamp" \
        '{api_key: $k, signature: $s, timestamp: $t}')

    response=$(odr_post "$ODR_API/user/login" "$json_data")
    echo "POST Response: $response"
    status=$(echo "$response" | jq -r '.status // empty' 2>/dev/null)
    ACCESS_TOKEN=$(echo "$response" | jq -r '.response.token // empty' 2>/dev/null)

    if [ "$status" != "success" ] || [ -z "$ACCESS_TOKEN" ]; then
        code=$(echo "$response" | jq -r '.code // empty' 2>/dev/null)
        msg=$(echo "$response" | jq -r '.response.message // .message // empty' 2>/dev/null)
        ODR_LOGIN_ERROR="ODR login failed for reseller $RESELLER${code:+ ($code)}: ${msg:-no valid response from ODR}"
        return 1
    fi
}

# Fetches the domain into DOMAININFO_RESPONSE; returns 1 when ODR does not have it (DOMAININFO_NOTE says why).
odr_domain_info() {
    local status code msg
    DOMAININFO_RESPONSE=$(odr_get "$ODR_API/domain/$DOMAIN/info" "$ACCESS_TOKEN")
    echo "GET Response: $DOMAININFO_RESPONSE"
    status=$(echo "$DOMAININFO_RESPONSE" | jq -r '.status // empty' 2>/dev/null)
    if [ "$status" != "success" ]; then
        code=$(echo "$DOMAININFO_RESPONSE" | jq -r '.code // empty' 2>/dev/null)
        msg=$(echo "$DOMAININFO_RESPONSE" | jq -r '.response.message // empty' 2>/dev/null)
        DOMAININFO_NOTE="not found in ODR${code:+ ($code)}${msg:+: $msg}"
        return 1
    fi
}

odr_domain_exists() {
    if ! odr_login; then
        echo "$ODR_LOGIN_ERROR"
        reg_note "$ODR_LOGIN_ERROR"
        exit 2
    fi
    odr_domain_info && exit 0
    echo "Domain $DOMAIN $DOMAININFO_NOTE"
    reg_note "$DOMAININFO_NOTE"
    exit 1
}

odr_sync() {
    if ! odr_login; then
        echo "$ODR_LOGIN_ERROR"
        send_notification "$ADMINUSERNAME" "ODR login failed for $DOMAIN" "${ODR_LOGIN_ERROR//&/and}"
        send_notification "$RESELLER" "ODR login failed for $DOMAIN" "${ODR_LOGIN_ERROR//&/and}"
        write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "$ODR_LOGIN_ERROR"
        exit 0
    fi

    if ! odr_domain_info; then
        echo "Domain $DOMAIN $DOMAININFO_NOTE"
        reg_note "$DOMAININFO_NOTE"
        exit 3
    fi

    local ODR_ZSK_FLAG="" ODR_ZSK_PUBKEY="" ODR_ZSK_ALGORITHM=""
    local ODR_KSK_FLAG="" ODR_KSK_PUBKEY="" ODR_KSK_ALGORITHM=""
    local DNSSEC_ENTRIES entry flag
    DNSSEC_ENTRIES=$(echo "$DOMAININFO_RESPONSE" | jq -c '.response.dnssec[]' 2>/dev/null)
    if [ -n "$DNSSEC_ENTRIES" ]; then
        while IFS= read -r entry; do
            flag=$(echo "$entry" | jq -r '.flag')
            if [ "$flag" -eq 256 ] 2>/dev/null; then
                ODR_ZSK_FLAG="$flag"
                ODR_ZSK_PUBKEY=$(echo "$entry" | jq -r '.pubkey')
                ODR_ZSK_ALGORITHM=$(echo "$entry" | jq -r '.algorithm')
                echo "ODR ZSK Flag: $ODR_ZSK_FLAG"
                echo "ODR ZSK Public Key: $ODR_ZSK_PUBKEY"
                echo "ODR ZSK Algorithm: $ODR_ZSK_ALGORITHM"
            elif [ "$flag" -eq 257 ] 2>/dev/null; then
                ODR_KSK_FLAG="$flag"
                ODR_KSK_PUBKEY=$(echo "$entry" | jq -r '.pubkey')
                ODR_KSK_ALGORITHM=$(echo "$entry" | jq -r '.algorithm')
                echo "ODR KSK Flag: $ODR_KSK_FLAG"
                echo "ODR KSK Public Key: $ODR_KSK_PUBKEY"
                echo "ODR KSK Algorithm: $ODR_KSK_ALGORITHM"
            fi
        done <<< "$DNSSEC_ENTRIES"
    fi

    #------------------------------------------------
    # COMPARE AND UPDATE
    #------------------------------------------------
    local update_needed=false

    if [ "$ODR_ZSK_FLAG" != "$DIRECTADMIN_ZSK_FLAG" ] \
        || [ "$ODR_ZSK_PUBKEY" != "$DIRECTADMIN_ZSK_PUBKEY" ] \
        || [ "$ODR_ZSK_ALGORITHM" != "$DIRECTADMIN_ZSK_ALGORITHM" ]; then
        update_needed=true
        echo "ODR ZSK NEEDS UPDATING"
    fi

    if [ "$ODR_KSK_FLAG" != "$DIRECTADMIN_KSK_FLAG" ] \
        || [ "$ODR_KSK_PUBKEY" != "$DIRECTADMIN_KSK_PUBKEY" ] \
        || [ "$ODR_KSK_ALGORITHM" != "$DIRECTADMIN_KSK_ALGORITHM" ]; then
        update_needed=true
        echo "ODR KSK NEEDS UPDATING"
    fi

    if [ "$update_needed" != true ]; then
        echo "No update needed. ODR DNSSEC settings are up to date."
        write_status "$DOMAIN" "ok" "$OWNER" "$RESELLER" "DNSSEC keys are already in sync"
        exit 0
    fi

    local PUT_JSON_DATA PUT_RESPONSE PUT_STATUS PUT_CODE PUT_RESPONSE_STATUS TO_APPEND MESSAGEX PUT_MESSAGE
    local ODR_ZSK_PUBKEY_RESPONSE ODR_KSK_PUBKEY_RESPONSE VERIFY_RESPONSE verify_source message encoded_message
    PUT_JSON_DATA=$(cat <<EOF
{
    "domain_name": "$DOMAIN",
    "dnssec1": {
        "flag": "$DIRECTADMIN_ZSK_FLAG",
        "protocol": 3,
        "pubkey": "$DIRECTADMIN_ZSK_PUBKEY",
        "algorithm": "$DIRECTADMIN_ZSK_ALGORITHM"
    },
    "dnssec2": {
        "flag": "$DIRECTADMIN_KSK_FLAG",
        "protocol": 3,
        "pubkey": "$DIRECTADMIN_KSK_PUBKEY",
        "algorithm": "$DIRECTADMIN_KSK_ALGORITHM"
    }
}
EOF
    )

    PUT_RESPONSE=$(odr_put "$ODR_API/domain/$DOMAIN/dnssec" "$PUT_JSON_DATA" "$ACCESS_TOKEN")
    echo "PUT Response: $PUT_RESPONSE"

    PUT_STATUS=$(echo "$PUT_RESPONSE" | jq -r '.status')
    PUT_CODE=$(echo "$PUT_RESPONSE" | jq -r '.code')
    PUT_RESPONSE_STATUS=$(echo "$PUT_RESPONSE" | jq -r '.response.status')
    TO_APPEND=$(echo "$PUT_RESPONSE" | jq -r '.response.data.to_append.dnssec // empty')
    MESSAGEX=$(echo "$PUT_RESPONSE" | jq -r '.response.data.messagex // empty')

    if [ "$PUT_STATUS" = "success" ] && [ "$PUT_RESPONSE_STATUS" = "COMPLETED" ]; then
        # Determine the keys ODR now has for the domain. Two cases:
        # 1) PUT echoed to_append.dnssec — verify against that (cheap, no extra call).
        # 2) PUT returned no keys (e.g. .cloud) — re-fetch /domain/$DOMAIN/info and read
        #    the current dnssec[] entries. Same call we made before the PUT.
        if [ -n "$TO_APPEND" ]; then
            ODR_ZSK_PUBKEY_RESPONSE=$(echo "$PUT_RESPONSE" | jq -r '.response.data.to_append.dnssec[] | select(.flag == "256") | .pubkey' | head -n1)
            ODR_KSK_PUBKEY_RESPONSE=$(echo "$PUT_RESPONSE" | jq -r '.response.data.to_append.dnssec[] | select(.flag == "257") | .pubkey' | head -n1)
            verify_source="PUT echo"
        else
            echo "ODR returned COMPLETED with no keys echoed — re-fetching domain info to verify"
            sleep 2
            VERIFY_RESPONSE=$(odr_get "$ODR_API/domain/$DOMAIN/info" "$ACCESS_TOKEN")
            echo "Verify GET Response: $VERIFY_RESPONSE"
            ODR_ZSK_PUBKEY_RESPONSE=$(echo "$VERIFY_RESPONSE" | jq -r '.response.dnssec[]? | select((.flag|tostring) == "256") | .pubkey' | head -n1)
            ODR_KSK_PUBKEY_RESPONSE=$(echo "$VERIFY_RESPONSE" | jq -r '.response.dnssec[]? | select((.flag|tostring) == "257") | .pubkey' | head -n1)
            verify_source="post-update GET"
        fi

        if [ "$ODR_ZSK_PUBKEY_RESPONSE" = "$DIRECTADMIN_ZSK_PUBKEY" ] && [ "$ODR_KSK_PUBKEY_RESPONSE" = "$DIRECTADMIN_KSK_PUBKEY" ]; then
            message="DNSSEC update at ODR completed for domain $DOMAIN (verified via $verify_source)."
            echo "$message"
            encoded_message=$(echo -e "$message" | sed ':a;N;$!ba;s/\n/%0A/g')
            send_notification "$RESELLER" "DNSSEC Update Completed for domain $DOMAIN" "$encoded_message"
            write_status "$DOMAIN" "ok" "$OWNER" "$RESELLER" "DNSSEC update completed and verified ($verify_source)"
        else
            message="DNSSEC update at ODR failed for domain $DOMAIN. Pubkeys do not match (verified via $verify_source)."
            echo "$message"
            encoded_message=$(echo -e "$message" | sed ':a;N;$!ba;s/\n/%0A/g')
            send_notification "$ADMINUSERNAME" "DNSSEC Update Failed for domain $DOMAIN" "$encoded_message"
            send_notification "$RESELLER" "DNSSEC Update Failed for domain $DOMAIN" "$encoded_message"
            write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "DNSSEC update at ODR failed: pubkeys do not match ($verify_source)"
        fi
    elif [ "$PUT_STATUS" = "success" ]; then
        message="DNSSEC update at ODR failed or incomplete for domain $DOMAIN. Status: $PUT_RESPONSE_STATUS. Message: $MESSAGEX"
        echo "$message"
        encoded_message=$(echo -e "$message" | sed ':a;N;$!ba;s/\n/%0A/g')
        send_notification "$ADMINUSERNAME" "DNSSEC Update Failed for domain $DOMAIN" "$encoded_message"
        send_notification "$RESELLER" "DNSSEC Update Failed for domain $DOMAIN" "$encoded_message"
        write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "DNSSEC update failed or incomplete: $PUT_RESPONSE_STATUS $MESSAGEX"
    else
        PUT_MESSAGE=$(echo "$PUT_RESPONSE" | jq -r '.response.message // empty')
        message="DNSSEC update failed for $DOMAIN in ODR ($PUT_CODE): $PUT_MESSAGE"
        echo "$message"
        encoded_message=$(echo -e "$message" | sed ':a;N;$!ba;s/\n/%0A/g')
        send_notification "$ADMINUSERNAME" "DNSSEC update failed for $DOMAIN in ODR ($PUT_CODE)" "$encoded_message"
        send_notification "$RESELLER" "DNSSEC update failed for $DOMAIN in ODR ($PUT_CODE)" "$encoded_message"
        write_status "$DOMAIN" "error" "$OWNER" "$RESELLER" "DNSSEC update failed in ODR ($PUT_CODE): $PUT_MESSAGE"
    fi
    exit 0
}
