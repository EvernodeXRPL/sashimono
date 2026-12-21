#!/bin/bash
# Shared root-owned domain SSL & NPMplus proxy-host manager.
# Usage: /usr/bin/sashimono/domain_ssl_update.sh <sashi_user>
version=3.1

target_user="${1:-}"
if [[ ! "$target_user" =~ ^sashi[0-9]+$ ]]; then
    echo "Error: invalid or missing sashi user argument: '$target_user'" >&2
    exit 1
fi
sashi_meta_dir="/etc/sashimono/users/${target_user}"
if [[ ! -f "${sashi_meta_dir}/ssl.env" ]]; then
    echo "Error: missing ${sashi_meta_dir}/ssl.env" >&2
    exit 1
fi
source "${sashi_meta_dir}/ssl.env"
script_dir="${script_dir:-/usr/bin/sashimono}"
npm_resources="${npm_resources:-${sashi_meta_dir}/npm_resources}"

default_slot_domain="${EVERNODE_HOSTNAME%%.*}${instance_slot}.${EVERNODE_HOSTNAME#*.}"
display_domain="${custom_docker_domain:-${fallback_assigned_domain:-}}"
if [[ -z "$display_domain" && -n "$custom_docker_subdomain" ]]; then
    display_domain="${custom_docker_subdomain}.${EVERNODE_HOSTNAME#*.}"
elif [[ -z "$display_domain" ]]; then
    display_domain="$default_slot_domain"
fi
echo "##########################################################" && echo "#" && echo "## script running version: $version at date: $(date) for domain: $display_domain" && echo

NPM_URL="$(jq -r '.proxy.npm_url | select( . != null )' "$MBXRPL_CONFIG")"
NPM_TOKEN_PATH="$(jq -r '.proxy.npm_tokenPath | select( . != null )' "$MBXRPL_CONFIG")"
NPM_TOKEN="$(jq -r '.npm.token | select( . != null )' "$NPM_TOKEN_PATH")"
instance_publickey="$(cat "${sashi_meta_dir}/instance_publickey" 2>/dev/null || echo "")"
SSL_PRIVATE_KEY="/home/sashimbxrpl/.evernode-host/.host-ssl-private.key"

# ---------------------------------------------------------------------------
# Helper: npm_api METHOD PATH [JSON_DATA] [TIMEOUT_SECS]
# Executes an authenticated JSON API request against NPMplus with consistent
# TLS, timeout, Authorization Bearer, and __Host-Http-token cookie headers.
# ---------------------------------------------------------------------------
npm_api() {
    local method="$1"
    local path="$2"
    local data="${3:-}"
    local timeout="${4:-100}"
    if [[ -n "$data" ]]; then
        curl -k -sS -m "$timeout" -X "$method" \
            -H "Content-Type: application/json; charset=UTF-8" \
            -H "Authorization: Bearer $NPM_TOKEN" \
            -H "cookie: __Host-Http-token=$NPM_TOKEN" \
            -d "$data" \
            "${NPM_URL}${path}"
    else
        curl -k -sS -m "$timeout" -X "$method" \
            -H "Content-Type: application/json; charset=UTF-8" \
            -H "Authorization: Bearer $NPM_TOKEN" \
            -H "cookie: __Host-Http-token=$NPM_TOKEN" \
            "${NPM_URL}${path}"
    fi
}

# ---------------------------------------------------------------------------
# Helper: npm_upload_cert CERT_ID CERT_FILE KEY_FILE
# Uploads a PEM certificate & private key pair to an existing NPMplus cert ID.
# ---------------------------------------------------------------------------
npm_upload_cert() {
    local cert_id="$1"
    local cert_file="$2"
    local key_file="$3"
    curl -k -sS -m 100 -X POST \
        "${NPM_URL}/api/nginx/certificates/${cert_id}/upload" \
        -H "Authorization: Bearer $NPM_TOKEN" \
        -H "cookie: __Host-Http-token=$NPM_TOKEN" \
        -F "certificate=@${cert_file}" \
        -F "certificate_key=@${key_file}"
}

# ---------------------------------------------------------------------------
# Helper: npm_download_cert CERT_ID OUT_ZIP
# Downloads an NPMplus certificate bundle zip to a root-owned staging path.
# ---------------------------------------------------------------------------
npm_download_cert() {
    local cert_id="$1"
    local out_zip="$2"
    curl -k -sS -m 10 -X GET \
        --output "$out_zip" \
        -H "Content-Type: application/json; charset=UTF-8" \
        -H "Authorization: Bearer $NPM_TOKEN" \
        -H "cookie: __Host-Http-token=$NPM_TOKEN" \
        "${NPM_URL}/api/nginx/certificates/${cert_id}/download"
}

# ---------------------------------------------------------------------------
# Helper: is_public_routable_ip IP
# Pure-bash check returning 0 only if IP (canonical IPv4 or IPv6 from getent)
# is strictly globally routable unicast (rejects RFC1918, loopback, link-local,
# cloud metadata, CGNAT, multicast, reserved, ULA, and IPv4-mapped ::ffff:).
# ---------------------------------------------------------------------------
is_public_routable_ip() {
    local ip="${1,,}"
    ip="${ip%%%*}"

    if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        local a=$((10#${BASH_REMATCH[1]}))
        local b=$((10#${BASH_REMATCH[2]}))
        local c=$((10#${BASH_REMATCH[3]}))
        local d=$((10#${BASH_REMATCH[4]}))
        (( a > 255 || b > 255 || c > 255 || d > 255 )) && return 1
        if (( a == 0 || a == 10 || a == 127 || a >= 224 || \
              (a == 100 && b >= 64 && b <= 127) || \
              (a == 169 && b == 254) || \
              (a == 172 && b >= 16 && b <= 31) || \
              (a == 192 && b == 168) || \
              (a == 192 && b == 0 && (c == 0 || c == 2)) || \
              (a == 198 && (b == 18 || b == 19)) || \
              (a == 198 && b == 51 && c == 100) || \
              (a == 203 && b == 0 && c == 113) )); then
            return 1
        fi
        return 0
    fi

    if [[ "$ip" =~ ^[23][0-9a-f]{3}:[0-9a-f:]+$ ]]; then
        [[ "$ip" == 2001:db8:* || "$ip" == 2001:0db8:* || "$ip" == 2001:2:* || "$ip" == 2001:0002:* || "$ip" == 2001:10:* || "$ip" == 2001:0010:* ]] && return 1
        return 0
    fi

    return 1
}

# ---------------------------------------------------------------------------
# Helper: resolve_public_peer_host HOST
# Pure-bash SSRF guard for peer Evernode hostnames (_acme-challenge NS records):
#   - Requires a valid public FQDN (no IP literals, localhost, or local TLDs).
#   - Resolves DNS once via getent ahosts and rejects if ANY returned IP is non-global.
#   - Prints "<clean_host> <curl_resolve_ip>" for curl --resolve IP pinning.
# ---------------------------------------------------------------------------
resolve_public_peer_host() {
    local host="${1,,}"
    host="${host%.}"
    [[ -z "$host" ]] && return 1
    (( ${#host} > 253 )) && return 1

    local fqdn_re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
    [[ "$host" =~ $fqdn_re ]] || return 1
    if [[ "$host" == "localhost" || "$host" == *.localhost || "$host" == *.local || \
          "$host" == *.internal || "$host" == *.lan || "$host" == *.home.arpa || "$host" == *.arpa ]]; then
        return 1
    fi

    local -a resolved_ips=()
    local ip=""
    while IFS= read -r ip; do
        [[ -n "$ip" ]] && resolved_ips+=("$ip")
    done < <(getent ahosts "$host" 2>/dev/null | awk '$2 == "STREAM" { print $1 }')

    (( ${#resolved_ips[@]} == 0 )) && return 1

    for ip in "${resolved_ips[@]}"; do
        is_public_routable_ip "$ip" || return 1
    done

    local chosen_ip="${resolved_ips[0]}"
    local curl_ip="$chosen_ip"
    [[ "$chosen_ip" == *:* ]] && curl_ip="[${chosen_ip}]"
    printf '%s %s\n' "$host" "$curl_ip"
}

# ---------------------------------------------------------------------------
# Helper: safe_extract_pem_zip SRC_ZIP DST_DIR
# Pure-bash + unzip safe extractor for certificate zip archives:
#   - Inspects archive metadata via 'unzip -Z -l' and skips symlinks (l...),
#     directories (d...), and any non-regular entries (blocks zip-symlink reads).
#   - Rejects entries with wildcards/spaces, strips paths (blocks Zip Slip ../),
#     and extracts ONLY safe *.pem basenames via 'unzip -p' (never creates symlinks).
#   - Caps total extracted size at 1 MiB (blocks zip bombs).
# ---------------------------------------------------------------------------
safe_extract_pem_zip() {
    local src_zip="$1"
    local dst_dir="$2"
    local max_bytes=1048576
    local total_bytes=0
    local extracted=0

    [[ -f "$src_zip" ]] || return 1
    mkdir -p "$dst_dir"

    local mode size entry_name base tmp_out actual_bytes
    while IFS=$'\t' read -r mode size entry_name; do
        [[ -n "$mode" && -n "$entry_name" ]] || continue
        # Accept only regular Unix (-) or DOS/default (?) file entries; reject symlinks (l) and dirs (d).
        if [[ "$mode" != -* && "$mode" != \?* ]]; then
            echo "SECURITY: skipping non-regular zip entry: $entry_name" >&2
            continue
        fi
        # Reject wildcard characters or whitespace that unzip -p would misinterpret.
        if [[ ! "$entry_name" =~ ^[a-zA-Z0-9._/\\-]+$ ]]; then
            continue
        fi
        local norm_path="${entry_name//\\//}"
        base="${norm_path##*/}"
        [[ "$base" =~ ^[a-zA-Z0-9._-]+\.pem$ ]] || continue

        if [[ ! "$size" =~ ^[0-9]+$ ]] || (( total_bytes + size > max_bytes )); then
            echo "SECURITY: certificate archive exceeded 1 MiB limit" >&2
            return 1
        fi

        tmp_out="${dst_dir}/.${base}.tmp.$$"
        if ! unzip -p "$src_zip" "$entry_name" 2>/dev/null | head -c $((max_bytes + 1)) > "$tmp_out"; then
            rm -f "$tmp_out"
            continue
        fi
        actual_bytes=$(wc -c < "$tmp_out")
        if (( actual_bytes > max_bytes || total_bytes + actual_bytes > max_bytes )); then
            rm -f "$tmp_out"
            echo "SECURITY: certificate archive exceeded 1 MiB limit" >&2
            return 1
        fi
        chmod 0600 "$tmp_out"
        mv -f "$tmp_out" "${dst_dir}/${base}"
        total_bytes=$((total_bytes + actual_bytes))
        extracted=$((extracted + 1))
    done < <(unzip -Z -l "$src_zip" 2>/dev/null | awk 'NR > 2 && NF >= 10 && $1 ~ /^[-?ldbcps]/ { name=$10; for (i=11; i<=NF; i++) name=name " " $i; print $1 "\t" $4 "\t" name }')

    (( extracted > 0 ))
}

# ---------------------------------------------------------------------------
# Helper: safe_install_tls_file SRC_FILE DST_NAME [QUIET]
# Installs a root-staged TLS file into the tenant's /contract/tls directory by
# dropping privileges to $user for all directory/file operations, eliminating
# root symlink TOCTOU races (the kernel enforces $user's DAC permissions).
# Uses 0755 dir + atomic 0644 file write (matching /contract/env.vars) so all
# container UIDs (root, node, nginx, www-data, hpuser) can read /contract/tls/*
# while host /home/$user (0750 $user:$user) keeps other host users isolated.
# ---------------------------------------------------------------------------
safe_install_tls_file() {
    local src_file="$1"
    local dst_name="$2"
    local quiet="${3:-}"
    local dst_dir="${user_dir}/${contract_dir}/tls"
    if [[ -L "$src_file" || ! -f "$src_file" ]]; then
        echo "Error: TLS source file missing or symlink: $src_file" >&2
        return 1
    fi
    sudo -H -u "$user" sh -c 'umask 022; mkdir -p "$1" && chmod 0755 "$1"' _ "$dst_dir" || {
        echo "Error: failed to prepare TLS directory ${dst_dir} as ${user}" >&2
        return 1
    }
    if ! sudo -H -u "$user" sh -c '
        umask 022
        dst_dir="$1"
        dst_name="$2"
        tmp=$(mktemp "${dst_dir}/.${dst_name}.XXXXXX") || exit 1
        if cat > "$tmp" && chmod 0644 "$tmp"; then
            mv -fT "$tmp" "${dst_dir}/${dst_name}"
        else
            rm -f "$tmp"
            exit 1
        fi
    ' _ "$dst_dir" "$dst_name" < "$src_file"; then
        echo "Error: failed to install TLS file ${dst_dir}/${dst_name} as ${user}" >&2
        return 1
    fi
    if [[ "$quiet" != "quiet" ]]; then
        echo "installed cert into instance: /contract/tls/${dst_name} (mode 0644)"
    fi
}

# Helper: safe_install_tls_dir SRC_DIR [STRIP_DIGITS]
# Installs all regular *.pem files from SRC_DIR into ${user_dir}/${contract_dir}/tls
# and returns non-zero if zero files were found or any installation failed.
# Guarantees both cert.pem and fullchain.pem exist if either one was present.
safe_install_tls_dir() {
    local src_dir="$1"
    local strip_digits="${2:-false}"
    local installed=0
    local pf dst_name
    local saw_cert="" saw_fullchain=""
    for pf in "${src_dir}/"*.pem; do
        [[ ! -L "$pf" && -f "$pf" ]] || continue
        dst_name=$(basename "$pf")
        if [[ "$strip_digits" == "true" ]]; then
            dst_name=$(printf '%s' "$dst_name" | sed 's/[0-9]*//g')
        fi
        safe_install_tls_file "$pf" "$dst_name" || return 1
        [[ "$dst_name" == "cert.pem" ]] && saw_cert="$pf"
        [[ "$dst_name" == "fullchain.pem" ]] && saw_fullchain="$pf"
        installed=$((installed + 1))
    done
    if [[ -n "$saw_fullchain" && -z "$saw_cert" ]]; then
        safe_install_tls_file "$saw_fullchain" "cert.pem" || return 1
    elif [[ -n "$saw_cert" && -z "$saw_fullchain" ]]; then
        safe_install_tls_file "$saw_cert" "fullchain.pem" || return 1
    fi
    (( installed > 0 ))
}

# Mask local/private forward host IPs in tenant-facing logs:
# - Matches this VM or another Evernode VM on the same NPMplus -> <evernode1>
# - Otherwise masks middle IPv4/IPv6 octets inline -> 192.*.*.95 / fd00:****:95
mask_fwd_host() {
    local ip="${1:-}" lbl="" base="${EVERNODE_HOSTNAME#*.}" pfx="${EVERNODE_HOSTNAME%%.*}"
    if [[ -n "$ip" && "$ip" == "${fwd_host:-}" && -n "${EVERNODE_HOSTNAME:-}" ]]; then
        printf '<%s>' "${EVERNODE_HOSTNAME%%.*}"; return
    fi
    if [[ -n "$ip" && -n "$base" && -n "${NPM_PROXYHOSTS_LIST:-}" ]]; then
        pfx="${pfx,,}"; pfx="${pfx%%[0-9]*}"
        lbl=$(jq -r --arg ip "$ip" --arg b ".${base,,}" --arg pfx "$pfx" '
            [ .[] | select(.forward_host == $ip and ((.forward_port | tostring) | test("^(80|443|3000)$")))
              | .domain_names[]? | ascii_downcase
              | select(endswith($b)) | sub($b + "$"; "")
              | select(test("^[a-z0-9-]+$") and . != "www")
            ] | sort_by([(if ($pfx != "" and startswith($pfx)) then 0 else 1 end), length]) | first // ""' <<< "$NPM_PROXYHOSTS_LIST" 2>/dev/null || true)
        [[ -n "$lbl" ]] && { printf '<%s>' "$lbl"; return; }
    fi
    if [[ "$ip" =~ ^([0-9]+)\.[0-9]+\.[0-9]+\.([0-9]+)$ ]]; then
        printf '%s.*.*.%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    elif [[ "$ip" == *:* ]]; then
        printf '%s:****:%s' "${ip%%:*}" "${ip##*:}"
    else
        printf '%s' "${ip:-unknown}"
    fi
}

# 1st check for blacklisted domain (--domain-- or --subdomain--) and host-label subdomain hijacks.
blacklist_domains=$(jq -r '.proxy.blacklist[]? | select(. != null and . != "")' "$MBXRPL_CONFIG" 2>/dev/null || true)
force_sync_domain="false"
if [[ -n "$custom_docker_domain" ]]; then
    custom_docker_domain="${custom_docker_domain,,}"
    for blacklist_domain_check in $blacklist_domains; do
        if [[ "$custom_docker_domain" == *"${blacklist_domain_check,,}"* ]]; then
            echo "blacklisted domain used in domain request :$blacklist_domain_check NOT adding domain!."
            tls_type="failed"
            break
        fi
    done
elif [[ -n "$custom_docker_subdomain" ]]; then
    custom_docker_subdomain="${custom_docker_subdomain,,}"
    host_label_lc="${EVERNODE_HOSTNAME%%.*}"
    host_label_lc="${host_label_lc,,}"
    sub_fqdn_lc="${custom_docker_subdomain}.${EVERNODE_HOSTNAME#*.}"
    sub_fqdn_lc="${sub_fqdn_lc,,}"
    if [[ -n "$host_label_lc" && "$custom_docker_subdomain" == *"$host_label_lc"* ]]; then
        echo "reserved/host subdomain '$custom_docker_subdomain' rejected; using default route: $default_slot_domain"
        custom_docker_subdomain=""
        force_sync_domain="true"
    else
        for blacklist_domain_check in $blacklist_domains; do
            if [[ "$sub_fqdn_lc" == *"${blacklist_domain_check,,}"* ]]; then
                echo "blacklisted subdomain '$custom_docker_subdomain' ($blacklist_domain_check); using default route: $default_slot_domain"
                custom_docker_subdomain=""
                force_sync_domain="true"
                break
            fi
        done
    fi
fi

# 2nd check if domain has authorization to be used in this instance.
if [[ -n "$custom_docker_domain" ]]; then
    domain_txtrecord=$(dig +short +time=10 +tries=3 TXT "$custom_docker_domain" "@$NAMESERVER_OVERRIDE")
    if [[ ${#instance_publickey} -gt 10 ]] && [[ ${#domain_txtrecord} -gt 10 ]] && echo "$domain_txtrecord" | grep -q "$instance_publickey"; then
        echo "contract public key, '$instance_publickey'."
        echo "domain $custom_docker_domain authorized, as contract public key present in the TXT records."
    else
        echo "contract public key, '$instance_publickey'."
        echo "domain resolved TXT records, $domain_txtrecord"
        echo "domain $custom_docker_domain NOT authorized as public key NOT found within the domains TXT records."
        echo "not adding domain !"
        tls_type="failed"
    fi
else
    echo "no custom domain requested, no authorization check needed."
fi

# Setup domain on NPM+ (if requested, passed checks above, and host has NPMplus installed)
if [[ "$tls_type" == "NPMplus" ]]; then
  echo "domain initial setup checks passed, continuing..."
  echo

  NPM_CERT_ID=""
  NPM_CERT_ID_WILD="false"
  NPM_CERT_UPDATE="false"
  NPM_CERT_ID_NUM=0
  NPM_SSL_FORCED=0
  NPM_DOMAIN_CONFLICT="false"

  npm_url_safe="$NPM_URL"
  [[ "$npm_url_safe" =~ ^(.*://)([0-9]+)\.[0-9]+\.[0-9]+\.([0-9]+)(.*)$ ]] && npm_url_safe="${BASH_REMATCH[1]}${BASH_REMATCH[2]}.*.*.${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
  if [[ -z "$NPM_URL" || -z "$NPM_TOKEN" ]]; then
    echo "NPMplus URL or Token not set... url=\"$npm_url_safe\" token=(empty)"
  else
    NPM_CHECK_EMAIL_RESPONSE=$(npm_api GET "/api/users/me" "" 10 2>/dev/null | jq -r '.email // "no user response"' || echo "no json output")
    if ! [[ $NPM_CHECK_EMAIL_RESPONSE =~ .+@.+ ]]; then
         echo "NPMplus URL incorrect... url=\"$npm_url_safe\" url_response=\"$NPM_CHECK_EMAIL_RESPONSE\""
    else
        is_subdomain_route="false"
        if [[ -z "$custom_docker_domain" ]]; then
            is_subdomain_route="true"
            if [[ -n "${fallback_assigned_domain:-}" ]]; then
                custom_docker_domain="$fallback_assigned_domain"
                custom_docker_subdomain="${custom_docker_domain%%.*}"
                echo "using previously assigned fallback route: $custom_docker_domain"
            elif [[ -n "$custom_docker_subdomain" ]]; then
                custom_docker_domain="${custom_docker_subdomain}.${EVERNODE_HOSTNAME#*.}"
                echo "subdomain request detected, assigning domain as $custom_docker_domain"
            else
                custom_docker_domain="$default_slot_domain"
                custom_docker_subdomain="${custom_docker_domain%%.*}"
                echo "no custom domain settings found, setting up a default route of, $custom_docker_domain"
            fi
        fi

        # Fetch existing NPMplus proxy hosts up front so we NEVER overwrite another VM/instance's domain/subdomain.
        fwd_host="$(hostname -I | xargs | cut -d' ' -f1)"
        base_dom="${custom_docker_domain#www.}"
        NPM_PROXYHOSTS_LIST=$(npm_api GET "/api/nginx/proxy-hosts" || { echo "something went wrong getting NPM list of proxy hosts" >&2; echo "[]"; })
        if ! echo "$NPM_PROXYHOSTS_LIST" | jq -e 'type == "array"' >/dev/null 2>&1; then
            echo "ERROR: failed to retrieve valid proxy-hosts array from NPMplus ($npm_url_safe): ${NPM_PROXYHOSTS_LIST:0:200}"
            NPM_PROXYHOSTS_LIST="[]"
        fi
        NPM_PROXYHOSTS_ID=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --arg d "$custom_docker_domain" --arg b "$base_dom" '.[] | select(any(.domain_names[]?; (. | ascii_downcase) == ($d | ascii_downcase) or (. | ascii_downcase) == ($b | ascii_downcase) or (. | ascii_downcase) == ("www." + ($b | ascii_downcase)))) | .id' | head -n1 || echo "")
        if [[ -n "$NPM_PROXYHOSTS_ID" ]]; then
            existing_fwd_host=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$NPM_PROXYHOSTS_ID" '.[] | select(.id == $id) | .forward_host // ""' | head -n1 || echo "")
            existing_fwd_port=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$NPM_PROXYHOSTS_ID" '.[] | select(.id == $id) | (.forward_port // "") | tostring' | head -n1 || echo "")
            if [[ "$existing_fwd_host" == "$fwd_host" && "$existing_fwd_port" == "${web_port:-80}" ]]; then
                echo "proxy host for $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID -> $(mask_fwd_host "$existing_fwd_host"):${existing_fwd_port}) matches this instance."
            elif [[ "$is_subdomain_route" == "true" ]]; then
                echo "proxy host already exists on NPMplus for $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID -> $(mask_fwd_host "$existing_fwd_host"):${existing_fwd_port}); selecting a fallback route..."
                fallback_found=""
                fallback_found_id=""
                fallback_candidates=("$default_slot_domain")
                [[ "${user_port:-}" =~ ^[0-9]+$ ]] && fallback_candidates+=("${EVERNODE_HOSTNAME%%.*}${user_port}.${EVERNODE_HOSTNAME#*.}")
                for fb_n in 2 3 4 5 6 7 8 9; do
                    fallback_candidates+=("${EVERNODE_HOSTNAME%%.*}${instance_slot}-${fb_n}.${EVERNODE_HOSTNAME#*.}")
                done
                for cand in "${fallback_candidates[@]}"; do
                    [[ "$cand" == "$custom_docker_domain" ]] && continue
                    cand_base="${cand#www.}"
                    cand_id=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --arg d "$cand" --arg b "$cand_base" '.[] | select(any(.domain_names[]?; (. | ascii_downcase) == ($d | ascii_downcase) or (. | ascii_downcase) == ($b | ascii_downcase) or (. | ascii_downcase) == ("www." + ($b | ascii_downcase)))) | .id' | head -n1 || echo "")
                    if [[ -z "$cand_id" ]]; then
                        fallback_found="$cand"; fallback_found_id=""; break
                    fi
                    c_host=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$cand_id" '.[] | select(.id == $id) | .forward_host // ""' | head -n1 || echo "")
                    c_port=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$cand_id" '.[] | select(.id == $id) | (.forward_port // "") | tostring' | head -n1 || echo "")
                    if [[ "$c_host" == "$fwd_host" && "$c_port" == "${web_port:-80}" ]]; then
                        fallback_found="$cand"; fallback_found_id="$cand_id"; break
                    fi
                done
                if [[ -n "$fallback_found" ]]; then
                    echo "assigned fallback route: $fallback_found"
                    custom_docker_domain="$fallback_found"
                    custom_docker_subdomain="${custom_docker_domain%%.*}"
                    base_dom="${custom_docker_domain#www.}"
                    NPM_PROXYHOSTS_ID="$fallback_found_id"
                    force_sync_domain="true"
                else
                    echo "ERROR: no empty fallback route available on NPMplus; refusing to overwrite or advertise $custom_docker_domain."
                    NPM_DOMAIN_CONFLICT="true"
                    if [[ -f "${sashi_meta_dir}/env.vars" ]]; then
                        sed -i "s|^CUSTOM_DOMAIN_ADDRESS=.*|CUSTOM_DOMAIN_ADDRESS=unavailable.domain.conflict|" "${sashi_meta_dir}/env.vars" 2>/dev/null || true
                        [[ -x "${sashi_meta_dir}/env_vars_update.sh" ]] && /bin/bash "${sashi_meta_dir}/env_vars_update.sh" || true
                    fi
                fi
            fi
        fi
        if [[ "$force_sync_domain" == "true" && "$NPM_DOMAIN_CONFLICT" != "true" ]]; then
            if [[ -f "${sashi_meta_dir}/env.vars" ]]; then
                sed -i "s|^CUSTOM_DOMAIN_ADDRESS=.*|CUSTOM_DOMAIN_ADDRESS=${custom_docker_domain}|" "${sashi_meta_dir}/env.vars" 2>/dev/null || true
                [[ -x "${sashi_meta_dir}/env_vars_update.sh" ]] && /bin/bash "${sashi_meta_dir}/env_vars_update.sh" || true
            fi
            if [[ -f "${sashi_meta_dir}/ssl.env" ]]; then
                ssl_tmp=$(mktemp "${sashi_meta_dir}/.ssl.env.XXXXXX" 2>/dev/null || echo "")
                if [[ -n "$ssl_tmp" ]]; then
                    { grep -v '^fallback_assigned_domain=' "${sashi_meta_dir}/ssl.env" 2>/dev/null || true; printf 'fallback_assigned_domain=%q\n' "$custom_docker_domain"; } > "$ssl_tmp" && chmod 0600 "$ssl_tmp" && mv -fT "$ssl_tmp" "${sashi_meta_dir}/ssl.env" || rm -f "$ssl_tmp"
                fi
            fi
        fi

      if [[ "$NPM_DOMAIN_CONFLICT" != "true" ]]; then

        # Root-owned staging dir for SSL downloads/decrypts (prevents container symlink races)
        TLS_STAGE_DIR="${sashi_meta_dir}/tls_stage"
        rm -rf "$TLS_STAGE_DIR" && mkdir -p "$TLS_STAGE_DIR" && chmod 0700 "$TLS_STAGE_DIR"
        trap 'rm -rf "$TLS_STAGE_DIR"' EXIT

        # Do we need SSL files?
        if [[ "$custom_docker_domain_ssl" == "true" ]]; then
            echo "checking for local domain TLS files... "
            # FIRST check NPM+ (match both domain_names AND nice_name case-insensitively so custom "other" certs always match)
            NPM_CERT_EMAIL=$(jq -r '.host.emailAddress | select( . != null )' "$MBXRPL_CONFIG")
            NPM_CERT_LIST=$(npm_api GET "/api/nginx/certificates" 2>/dev/null || echo "")
            if ! echo "$NPM_CERT_LIST" | jq -e 'type == "array"' >/dev/null 2>&1; then
                NPM_CERT_LIST="[]"
            fi
            NPM_CERT_JSON=$(echo "$NPM_CERT_LIST" | jq -r --arg d "$custom_docker_domain" --arg b "$base_dom" '
                [ .[] | select(
                    any(.domain_names[]?; (. | ascii_downcase) == ($d | ascii_downcase) or (. | ascii_downcase) == ($b | ascii_downcase))
                    or ((.nice_name // "" | ascii_downcase) == ($d | ascii_downcase))
                    or ((.nice_name // "" | ascii_downcase) == ($b | ascii_downcase))
                ) ] | if length == 0 then "" else (sort_by(.expires_on // "") | last | .) end
            ' || echo "")

            # Check for wildcard domain too (mainly needed for subdomain/defaulted domain)
            if [[ -z "$NPM_CERT_JSON" ]]; then
                NPM_CERT_JSON=$(echo "$NPM_CERT_LIST" | jq -r --arg d "*.${custom_docker_domain#*.}" '
                    [ .[] | select(
                        any(.domain_names[]?; (. | ascii_downcase) == ($d | ascii_downcase))
                        or ((.nice_name // "" | ascii_downcase) == ($d | ascii_downcase))
                    ) ] | if length == 0 then "" else (sort_by(.expires_on // "") | last | .) end
                ' || echo "")
                if [ -n "$NPM_CERT_JSON" ]; then
                    NPM_CERT_ID_WILD="true"
                fi
            fi

            # Get extra provider data and expiry if we now have ID
            if [[ -n "$NPM_CERT_JSON" ]]; then
                NPM_CERT_ID=$(echo "$NPM_CERT_JSON" | jq -r '.id')
                NPM_CERT_PROVIDER=$(echo "$NPM_CERT_JSON" | jq -r '.provider // empty')
                if [ "$NPM_CERT_PROVIDER" == "other" ]; then
                    NPM_CERT_META=$(echo "$NPM_CERT_JSON" | jq -r '.meta // empty')
                    NPM_CERT_META_CERT=$(echo "$NPM_CERT_META" | jq -r '.certificate // empty')
                    NPM_CERT_META_KEY=$(echo "$NPM_CERT_META" | jq -r '.certificate_key // empty')
                fi

                NPM_CERT_EXPIRE=$(echo "$NPM_CERT_JSON" | jq -r '.expires_on // empty')
                if [[ -z "$NPM_CERT_EXPIRE" && -n "${NPM_CERT_META_CERT:-}" ]]; then
                    NPM_CERT_EXPIRE=$(printf '%s\n' "$NPM_CERT_META_CERT" | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || echo "")
                fi
                if [[ -n "$NPM_CERT_EXPIRE" ]]; then
                    NPM_CERT_EXPIRE_epoch=$(date -d "$NPM_CERT_EXPIRE" +%s 2>/dev/null || echo 0)
                    inthree_days_epoch=$(date -d "$(date -d "+3 days" +%Y-%m-%d)" +%s)
                    if [ "$NPM_CERT_EXPIRE_epoch" -lt "$inthree_days_epoch" ]; then
                        echo "TLS files need updating, Expiry=$NPM_CERT_EXPIRE"
                        NPM_CERT_UPDATE="true"
                    fi
                fi
            fi

            if [[ -z ${NPM_CERT_ID//[[:space:]]/} || "$NPM_CERT_UPDATE" == "true" ]]; then
                echo "files for domain $custom_docker_domain, not found locally or need updating."
                echo "(INFO: updatingStatus=${NPM_CERT_UPDATE} provider=${NPM_CERT_PROVIDER:-} expiry=${NPM_CERT_EXPIRE:-})"
                echo

                # SECOND search on other authorized evernodes.
                if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" || "$NPM_CERT_UPDATE" == "true" ]] && [[ -z "$custom_docker_subdomain" ]]; then
                    while true; do
                        echo "checking other authorized evernodes for SSL files."
                        nameserver_override="@$NAMESERVER_OVERRIDE"
                        full_domain="_acme-challenge.$custom_docker_domain"
                        ENCRYPTED_FILE="${TLS_STAGE_DIR}/encrypted_tls_files.zip"
                        DECRYPTED_TLS_ZIP="${TLS_STAGE_DIR}/tls-files.zip"
                        if [[ "$SSL_PRIVATE_KEY" == "null" ]] || [[ -z "$SSL_PRIVATE_KEY" ]] || [[ ! -f "$SSL_PRIVATE_KEY" ]]; then
                            echo "Error: unable to confirm we have Private key for SSL decryption, contact evernode Admin"
                            break
                        else
                            if ! openssl pkey -in "$SSL_PRIVATE_KEY" -check -noout >/dev/null 2>&1; then
                                echo "Error: Invalid private key for the SSL decryption, contact evernode Admin"
                                break
                            fi
                        fi

                        # Step 1: Fetch authoritative nameservers for the authoritative domain.
                        zone_parent_domain=$(dig +noall +answer +authority SOA "$custom_docker_domain" "$nameserver_override" 2>/dev/null | awk '$4 == "SOA" {print $1}' | sed 's/\.$//' | head -n1)

                        if [ -z "$zone_parent_domain" ]; then
                            echo "Unable to determine the authoritative zone via SOA method, trying via trace..."
                            dots=$(echo "$custom_docker_domain" | tr -cd '.' | wc -c)
                            if [ "$dots" -gt 1 ]; then
                                zone_parent_domain=$(dig +trace +time=1 +tries=1 "$custom_docker_domain" "$nameserver_override" |
                                    grep -v "^;" |
                                    sed -n 's/^\([^[:space:]]\+\)[[:space:]]\+[0-9]\+[[:space:]]\+IN[[:space:]]\+NS[[:space:]].*/\1/p' |
                                    tail -n1)
                            else
                                zone_parent_domain="$custom_docker_domain"
                            fi
                        fi

                        if [ -z "$zone_parent_domain" ]; then
                            echo "Unable to determine the authoritative zone for $full_domain via $nameserver_override (maybe domain has not fully propagated to this DNS server)"
                            echo; break
                        else
                            echo "Authoritative zone for $full_domain is $zone_parent_domain."

                            ns_parent_domain=$(dig +short NS "$zone_parent_domain" "$nameserver_override")
                            if [ -z "$ns_parent_domain" ]; then
                                echo "NO authoritative nameservers found for $custom_docker_domain, unable to continue checking other Evernodes."
                                echo
                            else
                                echo "nameserver list secured, with $(echo "$ns_parent_domain" | wc -l) in list."
                                echo -e "$ns_parent_domain"
                                echo

                                for ns in $ns_parent_domain; do
                                    echo "Querying $ns for NS records of $full_domain..."
                                    echo

                                    ns_challenge_domain=$(dig +norecurse +noall +authority NS "$full_domain" "@$ns")
                                    ns_records=$(echo "$ns_challenge_domain" | sed -n '/IN[[:space:]]\+NS/{s/.*[[:space:]]\([^[:space:]]\+\)$/\1/;p}')

                                    if [ -z "$ns_records" ]; then
                                        echo "error in response from $ns. Trying next nameserver..."
                                        continue
                                    else
                                        echo -e "good response from $ns, with a list of $(echo "$ns_records" | wc -l) NS records to check..."
                                        echo -e "$ns_records"
                                        echo
                                    fi

                                    for ns_record in $ns_records; do
                                        echo "Processing NS record: $ns_record."
                                        if [[ "$ns_record" == "$EVERNODE_HOSTNAME"* ]]; then
                                            echo "skipping $ns_record, as that is this evernode."
                                            echo
                                            continue
                                        fi

                                        peer_resolved=""
                                        if ! peer_resolved=$(resolve_public_peer_host "$ns_record" 2>/dev/null); then
                                            echo "SECURITY: skipping non-public or invalid peer NS record: $ns_record"
                                            echo
                                            continue
                                        fi
                                        read -r peer_host peer_ip <<<"$peer_resolved"

                                        SSL_REQ_BODY=$(jq -n --arg d "$custom_docker_domain" --arg kd "$EVERNODE_HOSTNAME" '{type:"ssl_request",domain:$d,keyDomain:$kd}')
                                        API_RESPONSE=$(curl --proto =https --max-redirs 0 --resolve "${peer_host}:443:${peer_ip}" -s -m 30 -w "\n%{http_code}" -X POST -H "Content-Type: application/json; charset=UTF-8" -d "$SSL_REQ_BODY" --output "$ENCRYPTED_FILE" "https://${peer_host}/api-ssl")
                                        API_STATUS=$(echo "$API_RESPONSE" | tail -n1)
                                        if [[ "$API_STATUS" == "200" ]]; then
                                            if [[ -f "$ENCRYPTED_FILE" ]]; then
                                                echo "encrypted tls files obtained, now decrypting..."

                                                KEY_LEN=$(dd if="$ENCRYPTED_FILE" bs=1 count=4 status=none 2>/dev/null | od -An -tu4 --endian=big | tr -d ' ')
                                                if [[ -z "$KEY_LEN" ]] || [[ "$KEY_LEN" -lt 1 ]]; then
                                                    echo "Error: Failed to read encrypted key length = $KEY_LEN bytes"
                                                    continue
                                                fi

                                                OFFSET_KEY=4
                                                OFFSET_IV=$((4 + KEY_LEN))
                                                OFFSET_ZIP=$((4 + KEY_LEN + 16))

                                                echo "Decrypting AES key with RSA using this evernodes private key..."
                                                AES_KEY_HEX=$(dd if="$ENCRYPTED_FILE" bs=1 skip=$OFFSET_KEY count=$KEY_LEN status=none 2>/dev/null |
                                                    openssl pkeyutl -decrypt \
                                                        -inkey "$SSL_PRIVATE_KEY" \
                                                        -pkeyopt rsa_padding_mode:oaep \
                                                        -pkeyopt rsa_oaep_md:sha256 2>/dev/null |
                                                    xxd -p -c 256 | tr -d '\n')
                                                if [[ ${#AES_KEY_HEX} -ne 64 ]]; then
                                                    echo "Error: Failed to decrypt AES key (invalid length: ${#AES_KEY_HEX} chars, expected 64)"
                                                    continue
                                                fi

                                                echo "Extracting IV..."
                                                IV_HEX=$(dd if="$ENCRYPTED_FILE" bs=1 skip=$OFFSET_IV count=16 status=none 2>/dev/null | xxd -p -c 256 | tr -d '\n')
                                                if [[ ${#IV_HEX} -ne 32 ]]; then
                                                    echo "Error: Invalid IV length: ${#IV_HEX} chars, expected 32"
                                                    continue
                                                fi

                                                echo "Decrypting zip with AES_KEY using AES-256-CBC..."
                                                if ! dd if="$ENCRYPTED_FILE" bs=1 skip=$OFFSET_ZIP status=none 2>/dev/null |
                                                    openssl enc -d -aes-256-cbc \
                                                        -K "$AES_KEY_HEX" \
                                                        -iv "$IV_HEX" \
                                                        -out "$DECRYPTED_TLS_ZIP" 2>/dev/null; then
                                                    echo "Error: Failed to decrypt zip with AES-CBC"
                                                    continue
                                                fi

                                                echo "✓ Decryption successful! zipped size: $(wc -c < "$DECRYPTED_TLS_ZIP") bytes"
                                                echo "now unzipping..."

                                                rm -rf "${TLS_STAGE_DIR}/unzipped"
                                                if safe_extract_pem_zip "$DECRYPTED_TLS_ZIP" "${TLS_STAGE_DIR}/unzipped" && safe_install_tls_dir "${TLS_STAGE_DIR}/unzipped"; then
                                                    peer_cert_file="${TLS_STAGE_DIR}/unzipped/fullchain.pem"
                                                    [[ -f "$peer_cert_file" ]] || peer_cert_file="${TLS_STAGE_DIR}/unzipped/cert.pem"
                                                    peer_cert_created="false"
                                                    if [[ "$NPM_CERT_UPDATE" == "true" && "${NPM_CERT_PROVIDER:-}" == "other" && -n "$NPM_CERT_ID" && "$NPM_CERT_ID" != "null" ]]; then
                                                        echo "obtained new certificate, for domain $custom_docker_domain, updating existing NPM+ ID $NPM_CERT_ID, now uploading to NPM+ for future..."
                                                    else
                                                        NPM_CERT_PAYLOAD=$(jq -n --arg d "$custom_docker_domain" '{provider:"other",nice_name:$d}')
                                                        NPM_CERT_ADD=$(npm_api POST "/api/nginx/certificates" "$NPM_CERT_PAYLOAD") &&
                                                        NPM_CERT_ID=$(jq -r '.id // empty' <<< "$NPM_CERT_ADD") &&
                                                        [[ -n "$NPM_CERT_ID" && "$NPM_CERT_ID" != "null" ]] &&
                                                        peer_cert_created="true" &&
                                                        echo "obtained new certificate, for domain $custom_docker_domain, ID is $NPM_CERT_ID, now uploading to NPM+..."
                                                    fi &&
                                                    NPM_CERT_UPLOAD=$(npm_upload_cert "$NPM_CERT_ID" "$peer_cert_file" "${TLS_STAGE_DIR}/unzipped/privkey.pem") &&
                                                    jq -e '.error == null and (.id != null or .nice_name != null or .certificate != null)' <<< "$NPM_CERT_UPLOAD" >/dev/null 2>&1 &&
                                                    NPM_CERT_ID_NUM="$NPM_CERT_ID" &&
                                                    NPM_SSL_FORCED=1 &&
                                                    NPM_CERT_UPDATE="false" &&
                                                    echo "sleeping for 5 seconds to allow NPM+ processing time" && sleep 5 && break 4 \
                                                        || {
                                                            echo "failed to fetch, add certificate ID, or upload file to local NPM. debug_ADD:${NPM_CERT_ADD:-} debug_ID:${NPM_CERT_ID:-} debug_UPLOAD:${NPM_CERT_UPLOAD:-}"
                                                            if [[ "$peer_cert_created" == "true" && -n "$NPM_CERT_ID" && "$NPM_CERT_ID" != "null" ]]; then
                                                                echo "flushing newly created broken entry ID=$NPM_CERT_ID from NPMplus..."
                                                                npm_api DELETE "/api/nginx/certificates/$NPM_CERT_ID" >/dev/null 2>&1 || true
                                                            fi
                                                            NPM_CERT_ID=""
                                                        }
                                                fi
                                            else
                                                echo "error occured: no response from API call"
                                            fi
                                        else
                                            echo "error occured calling $peer_host, API response status was :$API_STATUS"
                                            echo
                                        fi
                                        echo
                                    done
                                    break
                                done
                            fi
                        fi
                        break
                    done
                fi

                # THIRD try obtain them via a DNS-01 method.
                if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" || "$NPM_CERT_UPDATE" == "true" ]] && [[ -z "$custom_docker_subdomain" ]] && [[ "$custom_docker_domain_dns" == "dns" ]]; then
                    echo "not found on other authorized evernodes, will use acme.sh DNS-01 challenge and evernodes DNS API to obtain SSL files..."
                    mkdir -p "${TLS_STAGE_DIR}/acme"
                    # NPMplus disables P-256 (ecdsa_secp256r1_sha256) by default (certbot.ini uses secp384r1).
                    # Issue ec-384 keys and drop any legacy cached prime256v1 key so acme.sh generates secp384r1 cleanly.
                    acme_cached_key="/root/.acme.sh/${custom_docker_domain}_ecc/${custom_docker_domain}.key"
                    if [[ -f "$acme_cached_key" ]] && openssl pkey -in "$acme_cached_key" -text -noout 2>/dev/null | grep -qi "prime256v1"; then
                        rm -f "$acme_cached_key" "/root/.acme.sh/${custom_docker_domain}_ecc/${custom_docker_domain}.csr"
                    fi
                    ssl_debug="${SSL_DEBUG:-$(jq -r '(.proxy.ssl_debug // false) | tostring | ascii_downcase' "$MBXRPL_CONFIG" 2>/dev/null || echo false)}"
                    acme_rc=0
                    if [[ "$ssl_debug" == "true" ]]; then
                        EVERNODE_DNS_RESOLVER="$NAMESERVER_OVERRIDE" "$script_dir/acme.sh" --home /root/.acme.sh --issue \
                            --server letsencrypt \
                            --dns dns_evernode \
                            --keylength ec-384 \
                            --domain "$custom_docker_domain" --force \
                            --accountemail "$NPM_CERT_EMAIL" \
                            --nocron \
                            --noprofile \
                            --useragent "evernode-domain-system" \
                            --cert-file "${TLS_STAGE_DIR}/acme/cert.pem" \
                            --key-file "${TLS_STAGE_DIR}/acme/privkey.pem" \
                            --ca-file "${TLS_STAGE_DIR}/acme/chain.pem" \
                            --fullchain-file "${TLS_STAGE_DIR}/acme/fullchain.pem" 2>&1 || acme_rc=$?
                    else
                        # Stream all DNS-01 / dns_evernode / verification progress live, stripping only the raw PEM
                        # cert dump, internal /root/.acme.sh paths, tls_stage paths, and ARI window noise.
                        EVERNODE_DNS_RESOLVER="$NAMESERVER_OVERRIDE" "$script_dir/acme.sh" --home /root/.acme.sh --issue \
                            --server letsencrypt \
                            --dns dns_evernode \
                            --keylength ec-384 \
                            --domain "$custom_docker_domain" --force \
                            --accountemail "$NPM_CERT_EMAIL" \
                            --nocron \
                            --noprofile \
                            --useragent "evernode-domain-system" \
                            --cert-file "${TLS_STAGE_DIR}/acme/cert.pem" \
                            --key-file "${TLS_STAGE_DIR}/acme/privkey.pem" \
                            --ca-file "${TLS_STAGE_DIR}/acme/chain.pem" \
                            --fullchain-file "${TLS_STAGE_DIR}/acme/fullchain.pem" 2>&1 \
                            | awk '
                                /-----BEGIN CERTIFICATE-----/ { in_pem=1; next }
                                /-----END CERTIFICATE-----/ { in_pem=0; next }
                                in_pem { next }
                                /Your cert is in:|Your cert key is in:|The intermediate CA cert is in:|And the full-chain cert is in:/ { next }
                                /ARI suggestedWindow:|Next renewal time picked from ARI window:/ { next }
                                /Installing (cert|CA|key|full chain) to: .*tls_stage\// { next }
                                { print; fflush() }
                            '
                        acme_rc=${PIPESTATUS[0]}
                    fi
                    if [[ "$acme_rc" -eq 0 ]]; then
                        echo "certs downloaded to host ok"
                        acme_cert_created="false"
                        if safe_install_tls_dir "${TLS_STAGE_DIR}/acme" \
                            && if [[ "$NPM_CERT_UPDATE" == "true" && "${NPM_CERT_PROVIDER:-}" == "other" && -n "$NPM_CERT_ID" && "$NPM_CERT_ID" != "null" ]]; then
                                echo "updated certificate for host domain $custom_docker_domain, with ID of $NPM_CERT_ID on NPMplus"
                            else
                                NPM_CERT_PAYLOAD=$(jq -n --arg d "$custom_docker_domain" '{provider:"other",nice_name:$d}')
                                NPM_CERT_ADD=$(npm_api POST "/api/nginx/certificates" "$NPM_CERT_PAYLOAD") \
                                && NPM_CERT_ID=$(jq -r '.id // empty' <<< "$NPM_CERT_ADD") \
                                && [[ -n "$NPM_CERT_ID" && "$NPM_CERT_ID" != "null" ]] \
                                && acme_cert_created="true" \
                                && echo "created new certificate for host domain $custom_docker_domain, with ID of $NPM_CERT_ID on NPMplus"
                            fi \
                            && NPM_CERT_UPLOAD=$(npm_upload_cert "$NPM_CERT_ID" "${TLS_STAGE_DIR}/acme/fullchain.pem" "${TLS_STAGE_DIR}/acme/privkey.pem") \
                            && jq -e '.error == null and (.id != null or .nice_name != null or .certificate != null)' <<< "$NPM_CERT_UPLOAD" >/dev/null 2>&1 \
                            && echo "now uploaded to NPM+" \
                            && NPM_CERT_ID_NUM="$NPM_CERT_ID" \
                            && NPM_SSL_FORCED=1 \
                            && NPM_CERT_UPDATE="false"; then
                            :
                        else
                            echo "failed to create, add certificate ID, or upload file. debug_ADD:${NPM_CERT_ADD:-} debug_ID:${NPM_CERT_ID:-} debug_UPLOAD:${NPM_CERT_UPLOAD:-}"
                            if [[ "$acme_cert_created" == "true" && -n "$NPM_CERT_ID" && "$NPM_CERT_ID" != "null" ]]; then
                                echo "flushing newly created broken entry ID=$NPM_CERT_ID from NPMplus..."
                                npm_api DELETE "/api/nginx/certificates/$NPM_CERT_ID" >/dev/null 2>&1 || true
                            fi
                            NPM_CERT_ID=""
                        fi
                    else
                        echo "acme.sh DNS-01 challenge failed for $custom_docker_domain (exit code: $acme_rc)."
                    fi
                fi

                # FOURTH fallback to HTTP-01 method via NPMplus
                if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" || "$NPM_CERT_UPDATE" == "true" ]] && [[ -z "$custom_docker_subdomain" ]] && [[ "$custom_docker_domain_dns" == "dns" ]]; then
                    echo "certificate creation via DNS-01 method failed, and wasn't found on other authorized evernodes."
                    echo
                    echo "trying via NPM+ with a more standard HTTP-01 method..."
                    NPM_CERT_PAYLOAD=$(jq -n --arg d "$custom_docker_domain" '{provider:"letsencrypt",nice_name:$d}')
                    NPM_CERT_ADD=$(npm_api POST "/api/nginx/certificates" "$NPM_CERT_PAYLOAD" 2>/dev/null) || echo "failed to create certificate for this evernode. ERROR; debug: $NPM_CERT_ADD"
                    NPM_CERT_ID=$(jq -r '.id' <<< "$NPM_CERT_ADD") && echo "created new certificate for host domain $custom_docker_domain, ID is $NPM_CERT_ID" || echo "failed to find certificate ID. debug1: $NPM_CERT_ADD debug2: $NPM_CERT_ID"
                    if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" ]]; then
                        echo "certificate add failed via http-01 method, setting up domain with no SSL. debug_ADD:$NPM_CERT_ADD debug_ID:$NPM_CERT_ID"
                        echo "flushing any broken ssl entries in NPMplus for domain $custom_docker_domain"
                        NPM_CERT_LIST=$(npm_api GET "/api/nginx/certificates" 2>/dev/null || echo "")
                        NPM_CERT_ID=$(echo "$NPM_CERT_LIST" | jq -r --arg d "$custom_docker_domain" '[ .[] | select(any(.domain_names[]?; . == $d)) ] | if length == 0 then "" else (sort_by(.expires_on) | last | .id) end' || echo "")
                        NPM_CERT_DELETE=$(npm_api DELETE "/api/nginx/certificates/$NPM_CERT_ID" || true)
                        echo "flushed? debug_ID:$NPM_CERT_ID debug_DELETE:$NPM_CERT_DELETE"
                        NPM_CERT_ID_NUM=0
                        NPM_SSL_FORCED=0
                    else
                        echo "certificate added, for host domain $custom_docker_domain, with ID:$NPM_CERT_ID WILDCARD:$NPM_CERT_ID_WILD"
                        rm -rf "${TLS_STAGE_DIR}/http01"
                        if {
                            npm_download_cert "$NPM_CERT_ID" "${TLS_STAGE_DIR}/tls_files.zip" &&
                            safe_extract_pem_zip "${TLS_STAGE_DIR}/tls_files.zip" "${TLS_STAGE_DIR}/http01" &&
                            echo "downloaded certificate ID $NPM_CERT_ID for evernode" &&
                            safe_install_tls_dir "${TLS_STAGE_DIR}/http01" "true"
                        }; then
                            NPM_CERT_ID_NUM="$NPM_CERT_ID"
                            NPM_SSL_FORCED=1
                            NPM_CERT_UPDATE="false"
                        else
                            echo "failed to download and unzip certificate ID $NPM_CERT_ID, setting up domain with no SSL."
                            echo "flushing broken ssl certificate with ID $NPM_CERT_ID from NPMplus."
                            npm_api DELETE "/api/nginx/certificates/$NPM_CERT_ID" || true
                            NPM_CERT_ID_NUM=0
                            NPM_SSL_FORCED=0
                        fi
                    fi
                fi

                if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" || "$NPM_CERT_UPDATE" == "true" ]]; then
                    if [[ "$custom_docker_domain_dns" == "dns" ]]; then
                        echo "certificate unable to be obtained, proxy will be setup with no SSL/https support."
                    else
                        echo "certificate unable to be obtained from other authorized evernodes, proxy will be setup with no SSL/https support."
                    fi
                    NPM_CERT_ID_NUM=0
                    NPM_SSL_FORCED=0
                fi
            elif [[ "$NPM_CERT_PROVIDER" == "other" && "${NPM_CERT_META_KEY:-}" != "" ]]; then
                echo "found custom certificate for host domain $custom_docker_domain, its already in date."
                echo "(with ID=$NPM_CERT_ID, expiry=$NPM_CERT_EXPIRE, WILDCARD=$NPM_CERT_ID_WILD)"
                if [[ -z "$custom_docker_subdomain" ]] && [[ "$NPM_CERT_ID_WILD" == "false" ]]; then
                    if {
                        jq -r '.certificate'     <<< "$NPM_CERT_META" > "${TLS_STAGE_DIR}/cert.pem" &&
                        jq -r '.certificate_key' <<< "$NPM_CERT_META" > "${TLS_STAGE_DIR}/privkey.pem" &&
                        safe_install_tls_file "${TLS_STAGE_DIR}/cert.pem" "cert.pem" &&
                        safe_install_tls_file "${TLS_STAGE_DIR}/cert.pem" "fullchain.pem" &&
                        safe_install_tls_file "${TLS_STAGE_DIR}/privkey.pem" "privkey.pem"
                    }; then
                        echo "extracted certificate ID $NPM_CERT_ID into /contract/tls path"
                        NPM_CERT_ID_NUM="$NPM_CERT_ID"
                        NPM_SSL_FORCED=1
                    else
                        echo "failed to extract certificate ID $NPM_CERT_ID, setting up domain with no SSL."
                        NPM_CERT_ID_NUM=0
                        NPM_SSL_FORCED=0
                    fi
                else
                    echo "due to security, host wildcard tls files will not be added to instance."
                    NPM_CERT_ID_NUM="$NPM_CERT_ID"
                    NPM_SSL_FORCED=1
                fi
            elif [[ -n "$NPM_CERT_ID" ]]; then
                echo "found existing certificate for host domain $custom_docker_domain."
                echo "(with ID:$NPM_CERT_ID, expiry=$NPM_CERT_EXPIRE, Type:$NPM_CERT_PROVIDER, WILDCARD=$NPM_CERT_ID_WILD)"
                if [[ -z "$custom_docker_subdomain" ]] && [[ "$NPM_CERT_ID_WILD" == "false" ]]; then
                    rm -rf "${TLS_STAGE_DIR}/existing"
                    if {
                        npm_download_cert "$NPM_CERT_ID" "${TLS_STAGE_DIR}/tls_files.zip" &&
                        safe_extract_pem_zip "${TLS_STAGE_DIR}/tls_files.zip" "${TLS_STAGE_DIR}/existing" &&
                        echo "downloaded certificate ID $NPM_CERT_ID for evernode" &&
                        safe_install_tls_dir "${TLS_STAGE_DIR}/existing" "true"
                    }; then
                        NPM_CERT_ID_NUM="$NPM_CERT_ID"
                        NPM_SSL_FORCED=1
                    else
                        echo "failed to download and unzip certificate ID $NPM_CERT_ID, setting up domain with no SSL."
                        NPM_CERT_ID_NUM=0
                        NPM_SSL_FORCED=0
                    fi
                else
                    echo "due to security, host wildcard tls files will not be added to instance."
                    NPM_CERT_ID_NUM="$NPM_CERT_ID"
                    NPM_SSL_FORCED=1
                fi
            fi
        else
            echo "SSL not requested. or there was an error."
            NPM_CERT_ID_NUM=0
            NPM_SSL_FORCED=0
        fi
        echo

        # ADD or UPDATE proxy host on NPMplus — NEVER overwrite a proxy host whose forward_host:forward_port belongs to another instance/VM.
        # Unified payload: omits optional CrowdSec/cert defaults when unused so it works cleanly across NPMplus v4 & v5.
        adv_cfg=$'proxy_intercept_errors on;\nreset_timedout_connection on;\nerror_page 500 501 502 503 504 505 506 507 508 @drop;\nlocation @drop {\n  if ($http_x_evr_failover) { return 444; }\n  recursive_error_pages on;\n  proxy_pass http://127.0.0.1:8444;\n  proxy_http_version 1.1;\n  proxy_set_header Host $host;\n  proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n  proxy_set_header X-Forwarded-Proto $scheme;\n  proxy_set_header Upgrade $http_upgrade;\n  proxy_set_header Connection $http_connection;\n  proxy_connect_timeout 2s;\n  proxy_read_timeout 60s;\n  proxy_intercept_errors on;\n  error_page 500 502 504 = @drop_final;\n}\nlocation @drop_final { return 444; }\nadd_header X-Served-By '"${EVERNODE_HOSTNAME}"';'
        npm_cs_disable_bool="false"
        [[ "${internal_block_exploits:-1}" == "0" || "${internal_block_exploits:-1}" == "false" ]] && npm_cs_disable_bool="true"
        if [[ -z "$NPM_PROXYHOSTS_ID" ]]; then
            echo "adding new proxy host domain $custom_docker_domain to NPMplus."
            NPM_PROXY_PAYLOAD=$(jq -n \
                --arg d1 "$base_dom" \
                --arg d2 "www.${base_dom}" \
                --arg fh "$fwd_host" \
                --argjson fp "${web_port:-80}" \
                --argjson cid "${NPM_CERT_ID_NUM:-0}" \
                --argjson cs_off "$npm_cs_disable_bool" \
                --arg ac "$adv_cfg" \
                --arg fs "$custom_docker_domain_scheme" \
                '{domain_names:[$d1,$d2],forward_host:$fh,forward_port:$fp,advanced_config:$ac,forward_scheme:$fs}
                 + (if $cid > 0 then {certificate_id:$cid,ssl_forced:true} else {} end)
                 + (if $cs_off then {npmplus_disable_crowdsec_appsec:true} else {} end)')
            NPM_ADD_RESPONSE=$(npm_api POST "/api/nginx/proxy-hosts" "$NPM_PROXY_PAYLOAD" || { echo "something went wrong when adding $custom_docker_domain proxy host" >&2; echo '{"error":"curl_failed"}'; })
            NPM_ADD_RESPONSE_CHECK=$(jq -r '.enabled // "no enabled entry"' <<< "$NPM_ADD_RESPONSE" || echo "jq error")
            if [[ "$NPM_ADD_RESPONSE_CHECK" == "1" || "$NPM_ADD_RESPONSE_CHECK" == "true" ]]; then
                NPM_PROXYHOSTS_ID=$(echo "$NPM_ADD_RESPONSE" | jq -r '.id')
                npm_add_err=$(jq -r '.npmplus_nginx_err // .meta.nginx_err // empty' <<< "$NPM_ADD_RESPONSE" 2>/dev/null || echo "")
                npm_add_online=$(jq -r 'if has("npmplus_nginx_online") then .npmplus_nginx_online elif (.meta? | type == "object" and has("nginx_online")) then .meta.nginx_online else true end' <<< "$NPM_ADD_RESPONSE" 2>/dev/null || echo "true")
                echo "successfully added new proxy host to NPM with domain $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID, cert ID=${NPM_CERT_ID_NUM:-0}, nginx_online=$npm_add_online)."
                if [[ -n "$npm_add_err" || "$npm_add_online" == "false" ]]; then
                    echo "warning: NPMplus reported nginx config error on new proxy host ID=$NPM_PROXYHOSTS_ID: ${npm_add_err:-offline}"
                fi
                echo "proxy-hosts $NPM_PROXYHOSTS_ID" >> "$npm_resources"
            else
                echo "failed to add new proxy host domain $custom_docker_domain. debug_check:$NPM_ADD_RESPONSE_CHECK debug_resp:$NPM_ADD_RESPONSE"
            fi
        else
            existing_fwd_host=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$NPM_PROXYHOSTS_ID" '.[] | select(.id == $id) | .forward_host // ""' | head -n1 || echo "")
            existing_fwd_port=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$NPM_PROXYHOSTS_ID" '.[] | select(.id == $id) | (.forward_port // "") | tostring' | head -n1 || echo "")
            existing_cert_id=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --argjson id "$NPM_PROXYHOSTS_ID" '.[] | select(.id == $id) | .certificate_id // 0' | head -n1 || echo "0")
            if [[ "$existing_fwd_host" == "$fwd_host" && "$existing_fwd_port" == "${web_port:-80}" ]]; then
                # Matched this instance's exact ip:port -> safe to claim in npm_resources & update cert/config!
                if [[ ! -f "$npm_resources" ]] || ! grep -qx "proxy-hosts ${NPM_PROXYHOSTS_ID}" "$npm_resources" 2>/dev/null; then
                    echo "proxy-hosts $NPM_PROXYHOSTS_ID" >> "$npm_resources"
                fi
                echo "existing proxy host ID=$NPM_PROXYHOSTS_ID matches this instance ($(mask_fwd_host "$existing_fwd_host"):${existing_fwd_port}); updating certificate_id ($existing_cert_id -> ${NPM_CERT_ID_NUM:-0})..."
                # Omit domain_names & crowdsec keys on PUT (partial patch preserves existing aliases & CrowdSec toggle across v4 & v5).
                NPM_UPD_PAYLOAD=$(jq -n \
                    --arg fh "$fwd_host" \
                    --argjson fp "${web_port:-80}" \
                    --argjson cid "${NPM_CERT_ID_NUM:-0}" \
                    --arg ac "$adv_cfg" \
                    --arg fs "$custom_docker_domain_scheme" \
                    '{forward_host:$fh,forward_port:$fp,advanced_config:$ac,forward_scheme:$fs}
                     + (if $cid > 0 then {certificate_id:$cid,ssl_forced:true} else {ssl_forced:false,hsts_enabled:false} end)')
                NPM_UPD_RESP=$(npm_api PUT "/api/nginx/proxy-hosts/${NPM_PROXYHOSTS_ID}" "$NPM_UPD_PAYLOAD" || echo '{"error":"curl_failed"}')
                if jq -e '.id != null and .error == null' <<< "$NPM_UPD_RESP" >/dev/null 2>&1; then
                    upd_cid=$(jq -r '.certificate_id // 0' <<< "$NPM_UPD_RESP" 2>/dev/null || echo "0")
                    upd_enabled=$(jq -r '.enabled // true' <<< "$NPM_UPD_RESP" 2>/dev/null || echo "true")
                    upd_online=$(jq -r 'if has("npmplus_nginx_online") then .npmplus_nginx_online elif (.meta? | type == "object" and has("nginx_online")) then .meta.nginx_online else true end' <<< "$NPM_UPD_RESP" 2>/dev/null || echo "true")
                    upd_err=$(jq -r '.npmplus_nginx_err // .meta.nginx_err // empty' <<< "$NPM_UPD_RESP" 2>/dev/null || echo "")
                    if [[ -n "$upd_err" || "$upd_online" == "false" ]]; then
                        echo "warning: NPMplus updated DB for proxy host ID=$NPM_PROXYHOSTS_ID (cert ID=$upd_cid) BUT nginx reported an error (online=$upd_online): ${upd_err:-offline}"
                    elif [[ "${NPM_CERT_ID_NUM:-0}" != "0" && "$upd_cid" != "${NPM_CERT_ID_NUM:-0}" ]]; then
                        echo "warning: NPMplus proxy host ID=$NPM_PROXYHOSTS_ID returned cert ID=$upd_cid (expected ${NPM_CERT_ID_NUM:-0}); resp: ${NPM_UPD_RESP:0:200}"
                    else
                        echo "successfully updated NPMplus proxy host ID=$NPM_PROXYHOSTS_ID for $custom_docker_domain (cert ID=$upd_cid, enabled=$upd_enabled, nginx_online=$upd_online)."
                    fi
                else
                    echo "warning: failed to update NPMplus proxy host ID=$NPM_PROXYHOSTS_ID: ${NPM_UPD_RESP:0:300}"
                fi
            else
                echo "proxy host already exists on NPMplus for $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID -> $(mask_fwd_host "$existing_fwd_host"):${existing_fwd_port}, expected $(mask_fwd_host "$fwd_host"):${web_port:-80});"
                echo "skipped proxy host modification for $custom_docker_domain (belongs to another instance or VM)."
            fi
        fi
      fi
    fi
  fi
elif [[ "$tls_type" == "letsencrypt" ]]; then
    echo "todo: add support for direct nginx"
    echo
elif [[ "$tls_type" == "" ]]; then
    echo "no supporting proxy settings to handle domain management config."
    echo
elif [[ "$tls_type" == "failed" ]]; then
    echo "custom domain checks failed."
    echo
else
    echo "no custom domain setup triggered... "
    echo
fi

if [[ -f "${sashi_meta_dir}/domain_ssl_update.log" ]] && sudo -H -u "$user" test -d "${user_dir}/${contract_dir}/tls"; then
    safe_install_tls_file "${sashi_meta_dir}/domain_ssl_update.log" "domain_ssl_update.log" "quiet" 2>/dev/null || true
fi

echo "............."
