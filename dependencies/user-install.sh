#!/bin/bash
# Sashimono contract instance user installation script.
# This is intended to be called by Sashimono agent.
version=3.1

cpu=$1
memory=$2
swapmem=$3
disk=$4
contract_dir=$5
contract_uid=$6
contract_gid=$7
peer_port=$8
user_port=$9
gp_tcp_port_start=${10}
gp_udp_port_start=${11}
docker_image=${12}
docker_registry=${13}
outbound_ipv6=${14}
outbound_net_interface=${15}
owner_pubkey=${16:-}

if [ -z "$cpu" ] || [ -z "$memory" ] || [ -z "$swapmem" ] || [ -z "$disk" ] || [ -z "$contract_dir" ] ||
    [ -z "$contract_uid" ] || [ -z "$contract_gid" ] || [ -z "$peer_port" ] || [ -z "$user_port" ] || [ -z "$gp_udp_port_start" ] || [ -z "$gp_tcp_port_start" ] ||
    [ -z "$docker_image" ] || [ -z "$docker_registry" ] || [ -z "$outbound_ipv6" ] || [ -z "$outbound_net_interface" ]; then
    echo "INVALID_PARAMS,INST_ERR" && exit 1
fi

prefix="sashi"
suffix=$(date +%s%N) # Epoch nanoseconds
user="$prefix$suffix"
contract_user="$user-secuser"
group="sashiuser"
cgroupsuffix="-cg"
user_dir=/home/$user
sashi_meta_dir="/etc/sashimono/users/$user"
script_dir=$(dirname "$(realpath "$0")")
docker_bin=$script_dir/dockerbin
docker_img_dir=$docker_bin/images
docker_service="docker.service"
cleanup_dir="/etc/sashimono/cleanup"
cleanup_script="$cleanup_dir/$user.sh"
gp_udp_port_count=2
gp_tcp_port_count=2
osversion=$(grep -ioP '^VERSION_ID=\K.+' /etc/os-release | tr -d '"')

SA_CONFIG="/etc/sashimono/sa.cfg"
MBXRPL_CONFIG="/etc/sashimono/mb-xrpl/mb-xrpl.cfg"
docker_pull_timeout_secs=$(jq -r ".timeouts.docker_pull_secs // empty" "$SA_CONFIG" 2>/dev/null || true)
if [[ ! "$docker_pull_timeout_secs" =~ ^[0-9]+$ ]] || (( docker_pull_timeout_secs < 10 || docker_pull_timeout_secs > 3600 )); then
    docker_pull_timeout_secs=480 # Default 8 minutes for large Docker image pulls & loads (configurable in sa.cfg)
fi
EVERNODE_HOSTNAME=$(jq -r ".hp.host_address // empty" "$SA_CONFIG" 2>/dev/null || true)
XAHAU_URL=$(jq -r ".xrpl.rippledServer // empty" "$MBXRPL_CONFIG" 2>/dev/null || true)
XAHAU_NODE=$(sed -E 's#^[a-z]+://##; s#[/:].*##' <<< "$XAHAU_URL")
EVRPANEL_JSON=$(jq -c ".evrpanel // {}" "$MBXRPL_CONFIG" 2>/dev/null || echo "{}")
TLS_TYPE=$(jq -r ".proxy.tls_type // empty" "$MBXRPL_CONFIG" 2>/dev/null || true)
BLOCK_REP_PULL=$(jq -r ".host.blockRepPull // empty" "$MBXRPL_CONFIG" 2>/dev/null || true)
BLOCK_ALL_PULL=$(jq -r ".host.blockAllPull // empty" "$MBXRPL_CONFIG" 2>/dev/null || true)
REPUTATION_IMAGE=$(grep -o 'INSTANCE_IMAGE:"[^"]*"' /usr/bin/sashimono/reputationd/index.js 2>/dev/null | cut -d'"' -f2 || true)

DNS_RESOLVER=$(jq -r ".proxy.dns_resolver | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null || true)
if [[ -n "$DNS_RESOLVER" ]] && [[ ! "$DNS_RESOLVER" =~ ^[A-Za-z0-9.:-]+$ ]]; then
    echo "Ignoring invalid proxy.dns_resolver value '$DNS_RESOLVER', using the default."
    DNS_RESOLVER=""
fi
NAMESERVER_OVERRIDE=${DNS_RESOLVER:-8.8.8.8}

# Configured URLs (fallback only if pre-installed binaries in $script_dir are missing; ALL primary & fallback downloads are SHA-256 verified)
DOCKER_AUTH_URL="https://auth.docker.io/token?service=registry.docker.io&scope=repository:"
DOCKER_REGISTRY_URL="https://registry-1.docker.io/v2/"
CRANE_TAR_URL="https://evrpanel.net/go-containerregistry_Linux_x86_64.tar.gz"
CRANE_TAR_FALLBACK_URL="https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Linux_x86_64.tar.gz"
CRANE_TAR_SHA256="0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0"
ACME_SH_URL="https://evrpanel.net/acme.sh"
ACME_SH_SHA256="9024570bec8766dba2d9994683d2c4e687ca8bd6e7ad90f39d11d49584e7c49f"
ACME_SH_FALLBACK_URL="https://raw.githubusercontent.com/acmesh-official/acme.sh/3.1.6/acme.sh"
ACME_SH_FALLBACK_SHA256="c7d68b021cfd6380ea83a82962abde5b484779fee0b97d38681dfa1396bbc8d7"
ACME_DNS_PLUGIN_URL="https://evrpanel.net/dns_evernode.sh"
ACME_DNS_PLUGIN_SHA256="f5d48d5c2c48b4abe780bb2da52af3c4f59a2ea5e5dae9d2d90369d6873bf5b1"
ACME_DNS_PLUGIN_FALLBACK_URL="https://raw.githubusercontent.com/evrpanel/sashimono/pr442-best-of-both-v1/dependencies/dns_evernode.sh"
ACME_DNS_PLUGIN_FALLBACK_SHA256="a2a8b0741097232b15a3c9d9829c6f52f75722a2beea099a22aa04ec0c7db58b"

# Check if user already exists and nftables is available.
[ "$(id -u "$user" 2>/dev/null || echo -1)" -ge 0 ] && echo "HAS_USER,INST_ERR" && exit 1
! command -v nft &>/dev/null && echo "NO_NFTABLES,INST_ERR" && exit 1

# Catch errors
set -Eeu
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap EXIT
function error_handler() {
    local exit_code="$?"
    local line_number="$1"
    local command="$2"
    echo "Rolling back user installation (exit_code=$exit_code)."
    "$script_dir"/user-uninstall.sh "$user" && echo "Rolled back the installation." || echo "failed to rollback $user"
    [[ -n "${user_id:-}" ]] && nft delete table inet "docker_filter_${user_id}" 2>/dev/null || true
    rm -f "/etc/cron.d/sashi-$user" "/etc/systemd/system/sashi-setup-$user.service" "$cleanup_script" 2>/dev/null || true
    [[ -n "$user" ]] && rm -rf "$sashi_meta_dir" 2>/dev/null || true
    local error_message="ERROR SETTING UP DOCKER while executing command \"$command\" at line number $line_number, CAUGHT_ERR"
    echo -e "\n$error_message\n" | jq -Rs . && exit 1
}

function rollback() {
    echo "Rolling back user installation. $1"
    "$script_dir"/user-uninstall.sh "$user" || true
    [[ -n "${user_id:-}" ]] && nft delete table inet "docker_filter_${user_id}" 2>/dev/null || true
    rm -f "/etc/cron.d/sashi-$user" "/etc/systemd/system/sashi-setup-$user.service" "$cleanup_script" 2>/dev/null || true
    [[ -n "$user" ]] && rm -rf "$sashi_meta_dir" 2>/dev/null || true
    echo "Rolled back the installation."
    echo "$1,INST_ERR" && exit 1
}

# Waits until a service becomes ready up to 3 seconds.
function service_ready() {
    local svcstat=""
    for ((i = 0; i < 30; i++)); do
        sleep 0.1
        svcstat=$(sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user is-active "$1" 2>/dev/null || true)
        if [ "$svcstat" == "active" ]; then
            return 0 # Success
        fi
    done
    return 1 # Error
}

# Wait until daemon ready
function wait_for_dockerd() {
    local i=0
    while true; do
        DOCKER_HOST=$dockerd_socket "$docker_bin"/docker version >/dev/null 2>&1 && return 0 # Success
        i=$((i + 1))
        echo "Docker daemon isn't available. Retrying $i..."
        [[ $i -ge 10 ]] && return 1 # Error
        sleep 1
    done
}

function is_cgroup_v2() {
    # cgroup v2 (unified hierarchy) is mounted as cgroup2fs. Hybrid setups are treated as cgroup v1.
    [ "$(stat -fc %T /sys/fs/cgroup/)" == "cgroup2fs" ]
}

function v1_cgroup_limited() {
    local cg_name="$user$cgroupsuffix"
    local cpu_quota_file="/sys/fs/cgroup/cpu/$cg_name/cpu.cfs_quota_us"
    local mem_limit_file="/sys/fs/cgroup/memory/$cg_name/memory.limit_in_bytes"
    [ -r "$cpu_quota_file" ] && [ -r "$mem_limit_file" ] || return 1

    local cur_quota cur_mem expected_mem_bytes
    cur_quota=$(cat "$cpu_quota_file" 2>/dev/null || true)
    cur_mem=$(cat "$mem_limit_file" 2>/dev/null || true)
    expected_mem_bytes=$((memory * 1024))

    [[ "$cur_quota" =~ ^[0-9]+$ ]] && [ "$cur_quota" -gt 0 ] || return 1
    [[ "$cur_mem" =~ ^[0-9]+$ ]] && [ "$cur_mem" -gt 0 ] && [ "$cur_mem" -le "$expected_mem_bytes" ] || return 1
    return 0
}

function dockerd_in_user_slice() {
    local pid
    pid=$(pgrep -u "$user" -x dockerd | head -1 || true)
    [ -z "$pid" ] && echo "Could not find the dockerd process of $user." && return 1
    local cgroups
    cgroups=$(cat "/proc/$pid/cgroup") || return 1

    local slice_path="/user.slice/user-$user_id.slice"
    local v1_cg_path="/$user$cgroupsuffix"
    local is_v2=false
    is_cgroup_v2 && is_v2=true

    local controller path
    for controller in cpu memory; do
        path=$(awk -F: -v c="$controller" '{ n = split($2, ctrls, ","); for (i = 1; i <= n; i++) if (ctrls[i] == c) { print $3; exit } }' <<<"$cgroups")
        [ -z "$path" ] && path=$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' <<<"$cgroups")
        if [[ "$path" == "$slice_path" || "$path" == "$slice_path/"* ]]; then
            continue
        fi
        if [[ "$is_v2" == "false" && ( "$path" == "$v1_cg_path" || "$path" == "$v1_cg_path/"* ) ]]; then
            if v1_cgroup_limited; then
                continue
            fi
            echo "dockerd of $user is in cgroup v1 '$path', but $v1_cg_path does not have active CPU/memory limits."
            return 1
        fi
        echo "dockerd of $user is in the $controller cgroup '$path', which is outside $slice_path."
        return 1
    done
    return 0
}

# Stops installation because of an invalid setting before creating any user or host state.
function image_settings_error() {
    echo "Invalid image settings in '$docker_image'. $1"
    echo "INVALID_IMAGE_SETTINGS,INST_ERR" && exit 1
}

# Check if image is within host's blocklist (before creating user).
mapfile -t IMAGE_BLOCK_LIST < <(jq -r '.host.imageBlockList // [] | .[] | select(length > 0)' "$MBXRPL_CONFIG" 2>/dev/null || true)
for pattern in ${IMAGE_BLOCK_LIST[@]+"${IMAGE_BLOCK_LIST[@]}"}; do
    [[ -z "$pattern" ]] && continue
    if [[ "$docker_image" == "$pattern"* ]]; then
        echo "Image is blocklisted: $pattern"
        echo "IMAGE_IS_BLOCKLISTED,INST_ERR" && exit 1
    fi
done

# Parse image reference & custom "--" settings cleanly BEFORE user creation.
# Supports arbitrarily long settings (>128 chars) on both tagged ("repo:v1--...") and tagless ("repo--...") images,
# matching strip_image_settings() in hp_manager.cpp while only enforcing Docker's 128-char limit on the actual tag.
docker_pull_image="$docker_image"
docker_image_version="latest"
settings_part=""
last_component="${docker_image##*/}"
if [[ "$last_component" == *:* ]]; then
    raw_tag="${docker_image##*:}"
    repo_base="${docker_image%:*}"
    if [[ "$raw_tag" == *--* ]]; then
        docker_image_version="${raw_tag%%--*}"
        docker_image_version="${docker_image_version:-latest}"
        settings_part="${raw_tag#*--}"
    else
        docker_image_version="$raw_tag"
    fi
    docker_pull_image="${repo_base}:${docker_image_version}"
else
    if [[ "$last_component" == *--* ]]; then
        clean_name="${last_component%%--*}"
        settings_part="${last_component#*--}"
        if [[ "$docker_image" == */* ]]; then
            docker_pull_image="${docker_image%/*}/${clean_name}:latest"
        else
            docker_pull_image="${clean_name}:latest"
        fi
    else
        docker_pull_image="${docker_image}:latest"
    fi
fi

OCI_IMAGE_REGEX='^[a-zA-Z0-9][a-zA-Z0-9._/:@-]{0,255}$'
TAG_REGEX='^[A-Za-z0-9_.-]{1,128}$'
if [[ ! "$docker_image_version" =~ $TAG_REGEX ]]; then
    image_settings_error "Docker tag '$docker_image_version' must match $TAG_REGEX."
fi
if [[ ! "$docker_pull_image" =~ $OCI_IMAGE_REGEX || "$docker_pull_image" == *..* || "$docker_pull_image" == -* ]]; then
    image_settings_error "Invalid Docker image reference: '$docker_pull_image'."
fi

image_array=()
if [[ -n "$settings_part" ]]; then
    readarray -t image_array <<<"${settings_part//--/$'\n'}"
fi
echo "Parsed image settings: pull_image=$docker_pull_image, tag=$docker_image_version, settings_tokens=${#image_array[@]}"

has_custom_flags="false"
[[ ${#image_array[@]} -gt 0 ]] && has_custom_flags="true"
swarm_disabled="false"
custom_docker_domain=""
custom_docker_subdomain=""
custom_docker_domain_ssl="true"
custom_docker_domain_scheme="https"
custom_docker_domain_dns="dns"
internal_peer_port="$peer_port"
internal_user_port="$user_port"
internal_gptcp1_port="$gp_tcp_port_start"
internal_gpudp1_port="$gp_udp_port_start"
internal_gptcp2_port=$((gp_tcp_port_start + 1))
internal_gpudp2_port=$((gp_udp_port_start + 1))
internal_run_contract=""
internal_env_count=0
internal_dev_count=0
internal_dev_values=()
internal_sec_count=4
internal_sec_values=("user" "pass" "url" "key")
internal_vol_count=0
internal_vol_values=()
internal_readonly="false"
internal_block_exploits="1"
internal_security="low"
internal_security_api="http://127.0.0.1:3000/api-swarmunlock"
PORT_REGEX='^[0-9]{1,5}$'
DOMAIN_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$'
SUBDOMAIN_REGEX='^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'
ENV_KEY_REGEX='^[A-Za-z_][A-Za-z0-9_]*$'
SEC_NAME_REGEX='^[a-zA-Z0-9._-]{1,64}$'
VOL_PATH_REGEX='^[a-zA-Z0-9._/-]{1,64}$'

# Parse key/value setting pairs from image_array
for ((i = 0; i < ${#image_array[@]}; i += 2)); do
    image_array_name="${image_array[i]}"
    [[ $((i + 1)) -lt ${#image_array[@]} ]] && image_array_value="${image_array[i + 1]}" || image_array_value=""
    echo "found additional setting, name: \"$image_array_name\"    value: \"$image_array_value\""
    if [[ -n "$image_array_name" ]]; then
        if [[ "$image_array_name" == "domain" ]]; then
            if [[ "$image_array_value" =~ $DOMAIN_REGEX ]]; then
                custom_docker_domain="$image_array_value"
            else
                echo "Ignoring invalid custom domain: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "subdomain" ]]; then
            if [[ "$image_array_value" =~ $SUBDOMAIN_REGEX ]]; then
                custom_docker_subdomain="$image_array_value"
            else
                echo "Ignoring invalid custom subdomain: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "ssl" ]]; then
            if [[ "$image_array_value" == "false" ]]; then custom_docker_domain_ssl="false"; fi
        fi
        if [[ "$image_array_name" == "proxyssl" ]]; then
            if [[ "$image_array_value" == "false" ]]; then custom_docker_domain_scheme="http"; fi
        fi
        if [[ "$image_array_name" == "dns" ]]; then
            custom_docker_domain_dns="$image_array_value"
        fi
        if [[ "$image_array_name" == "peer" ]]; then
            if [[ "$image_array_value" =~ $PORT_REGEX ]] && ((10#$image_array_value >= 1 && 10#$image_array_value <= 65535)); then
                internal_peer_port=$((10#$image_array_value))
            else
                echo "Ignoring invalid peer port: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "user" ]]; then
            if [[ "$image_array_value" =~ $PORT_REGEX ]] && ((10#$image_array_value >= 1 && 10#$image_array_value <= 65535)); then
                internal_user_port=$((10#$image_array_value))
            else
                echo "Ignoring invalid user port: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "gptcp1" ]]; then
            if [[ "$image_array_value" =~ $PORT_REGEX ]] && ((10#$image_array_value >= 1 && 10#$image_array_value <= 65535)); then
                internal_gptcp1_port=$((10#$image_array_value))
            else
                echo "Ignoring invalid gptcp1 port: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "gpudp1" ]]; then
            if [[ "$image_array_value" =~ $PORT_REGEX ]] && ((10#$image_array_value >= 1 && 10#$image_array_value <= 65535)); then
                internal_gpudp1_port=$((10#$image_array_value))
            else
                echo "Ignoring invalid gpudp1 port: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "gptcp2" ]]; then
            if [[ "$image_array_value" =~ $PORT_REGEX ]] && ((10#$image_array_value >= 1 && 10#$image_array_value <= 65535)); then
                internal_gptcp2_port=$((10#$image_array_value))
            else
                echo "Ignoring invalid gptcp2 port: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "gpudp2" ]]; then
            if [[ "$image_array_value" =~ $PORT_REGEX ]] && ((10#$image_array_value >= 1 && 10#$image_array_value <= 65535)); then
                internal_gpudp2_port=$((10#$image_array_value))
            else
                echo "Ignoring invalid gpudp2 port: $image_array_value"
            fi
        fi
        if [[ "$image_array_name" == "contract" ]]; then
            if [ "$image_array_value" == "true" ]; then
                internal_run_contract="run /contract"
                echo "found contract command, enabling \"run /contract\""
            else
                processed_contract_value=$(echo "${image_array_value#*-}" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;')
                internal_run_contract="${processed_contract_value}"
                echo "found contract command, setting run command as ${internal_run_contract}"
            fi
        fi
        if [[ "$image_array_name" == "swarm" ]]; then
            if [[ "$image_array_value" == "false" ]]; then
                swarm_disabled="true"
                echo "found swarm setting, disabling docker swarm mode."
            fi
        fi
        if [[ "$image_array_name" == "readonly" ]]; then
            if [ "$image_array_value" == "true" ]; then
                internal_readonly="true"
                echo "found read only setting, setting docker image to read only"
            fi
        fi
        if [[ "$image_array_name" == "crowdsec" ]]; then
            if [ "$image_array_value" == "false" ]; then
                internal_block_exploits="0"
                echo "found block_exploits setting, switching off proxy host block-exploits(mod-security)"
            fi
        fi
        if [[ "$image_array_name" == "security" ]] || [[ "$image_array_name" == "sec" ]]; then
            if [[ "$image_array_value" =~ ^(none|low|mid|high)$ ]]; then
                internal_security="$image_array_value"
            else
                internal_security="mid"
            fi
        fi
        if [[ "$image_array_name" == "securityapi" ]]; then
            processed_api_value=$(echo "${image_array_value#*-}" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;')
            if [[ -n "$processed_api_value" ]] && [[ $(echo "$processed_api_value" | tr -cd '.' | wc -c) -gt 1 ]]; then
                if [[ "$processed_api_value" != http* ]]; then processed_api_value="https://$processed_api_value"; fi
                internal_security_api="$processed_api_value"
                if curl -f -k -s -m 25 "$internal_security_api" | jq -r '.' 2>&1 | openssl pkey -pubin -noout >/dev/null 2>&1; then
                    internal_security="mid"
                else
                    internal_security="low"
                fi
            fi
        fi
        if [[ "$image_array_name" == "env"[0-9]* ]]; then
            raw_env_key=$(echo "$image_array_value" | cut -d'-' -f1)
            if [[ "$raw_env_key" =~ $ENV_KEY_REGEX ]]; then
                internal_env_count=$((internal_env_count + 1))
                env_key_name_set="internal_env${internal_env_count}_key"
                printf -v "$env_key_name_set" '%s' "$raw_env_key"
                env_value_name_set="internal_env${internal_env_count}_value"
                processed_env_value=$(echo "${image_array_value#*-}" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;')
                printf -v "$env_value_name_set" '%s' "$processed_env_value"
                echo "found environment entry, number $internal_env_count, key>${!env_key_name_set}"
            else
                echo "Ignoring invalid env key: $raw_env_key"
            fi
        fi
        if [[ "$image_array_name" == "dev"[0-9]* ]]; then
            internal_dev_count=$((internal_dev_count + 1))
            processed_dev_value=$(echo "$image_array_value" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;')
            internal_dev_values+=("$processed_dev_value")
            echo "found device entry, number $internal_dev_count, value>${processed_dev_value}"
        fi
        if [[ "$image_array_name" == "sec"[0-9]* ]]; then
            processed_sec_value=$(echo "$image_array_value" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;')
            if [[ "$processed_sec_value" =~ $SEC_NAME_REGEX ]]; then
                internal_sec_count=$((internal_sec_count + 1))
                internal_sec_values+=("$processed_sec_value")
                echo "found secret entry, number $internal_sec_count, value>${processed_sec_value}"
            else
                echo "Ignoring invalid secret name: $processed_sec_value"
            fi
        fi
        if [[ "$image_array_name" =~ ^vol[0-9]*$ ]]; then
            processed_vol_value=$(echo "$image_array_value" | sed 's|\.\.\.|\$|g; s|\.\.|-|g; s|___|\/|g; s|__| |g;')
            if [[ "$processed_vol_value" =~ $VOL_PATH_REGEX && "$processed_vol_value" != *..* && "$processed_vol_value" != /* ]]; then
                internal_vol_count=$((internal_vol_count + 1))
                internal_vol_values+=("$processed_vol_value")
                echo "found volume entry, number $internal_vol_count, value>${processed_vol_value}"
            else
                echo "Ignoring invalid volume target: $processed_vol_value"
            fi
        fi
    fi
done

# Validate no duplicate internal container ports (peer is published for both TCP & UDP).
duplicate_port=$(printf '%s\n' "$internal_peer_port" "$internal_user_port" "$internal_gptcp1_port" "$internal_gptcp2_port" | sort | uniq -d | head -1)
[[ -z "$duplicate_port" ]] || image_settings_error "Container TCP port $duplicate_port is duplicated."
duplicate_port=$(printf '%s\n' "$internal_peer_port" "$internal_gpudp1_port" "$internal_gpudp2_port" | sort | uniq -d | head -1)
[[ -z "$duplicate_port" ]] || image_settings_error "Container UDP port $duplicate_port is duplicated."

is_reputation_image="false"
if [[ -n "$REPUTATION_IMAGE" ]] && [[ "$docker_image" == "$REPUTATION_IMAGE" || "$docker_pull_image" == "$REPUTATION_IMAGE" || "$docker_pull_image" == "${REPUTATION_IMAGE}:latest" ]]; then
    is_reputation_image="true"
fi
if [[ "$is_reputation_image" == "true" || "$swarm_disabled" == "true" ]]; then
    custom_docker_settings="false"
    echo "Docker swarm mode disabled (reputation=$is_reputation_image, swarm_disabled=$swarm_disabled)."
else
    custom_docker_settings="true"
fi

# Determine run_contract boolean for container.cfg (read by hp_manager.cpp).
run_contract_bool="true"
if [[ "$internal_run_contract" == "run /contract" ]]; then
    run_contract_bool="true"
elif [[ -n "$internal_run_contract" ]]; then
    run_contract_bool="false"
elif [[ "$has_custom_flags" == "true" && "$is_reputation_image" != "true" ]]; then
    run_contract_bool="false"
fi

nofile_soft_limit=$(ulimit -n -S)
if [ "$nofile_soft_limit" -lt 250000 ]; then
    ulimit -n 250000
    nofile_soft_limit=250000
fi
max_instance_count=$(jq -r ".system.max_instance_count | select( . != null )" "$SA_CONFIG" 2>/dev/null || true)
if [ -n "$max_instance_count" ] && [ "$max_instance_count" -gt 0 ]; then
    nofile_soft_limit=$((nofile_soft_limit / (max_instance_count + 1)))
    echo "setting ulimit -n to $nofile_soft_limit"
else
    echo "Error: max_instance_count is not valid or not found in $SA_CONFIG, defaulting ulimit to 55000"
    nofile_soft_limit=55000
fi

# If evrpanel.reserveEmptyRepSlot is enabled, ensure at least 1 slot remains free for $REPUTATION_IMAGE
RESERVE_EMPTY_REP_SLOT=$(jq -r '(.evrpanel.reserveEmptyRepSlot // false) | tostring | ascii_downcase' "$MBXRPL_CONFIG" 2>/dev/null || echo "false")
if [[ "$RESERVE_EMPTY_REP_SLOT" == "true" ]]; then
    if [[ -n "$REPUTATION_IMAGE" ]] && [[ -n "${max_instance_count:-}" ]] && [[ "$max_instance_count" =~ ^[0-9]+$ ]] && [ "$max_instance_count" -gt 0 ]; then
        SA_DB_PATH="$(dirname "$SA_CONFIG")/sa.sqlite"
        rep_check_out=$(python3 - "$SA_DB_PATH" "$REPUTATION_IMAGE" "$docker_image" "$max_instance_count" <<'PYEOF'
import os, sqlite3, sys

db_path, rep_img, new_img, max_cnt = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])

def norm_img(s):
    s = (s or '').strip().split('--', 1)[0].strip().lower()
    if s and ':' not in s.rsplit('/', 1)[-1]:
        s += ':latest'
    return s

rep_norm = norm_img(rep_img)
new_norm = norm_img(new_img)

# Always allow the reputation contract itself to deploy into its reserved slot
if new_norm == rep_norm:
    print(f"ALLOW|incoming_is_reputation|0|{max_cnt}")
    sys.exit(0)

active_count = 0
rep_running = False
if os.path.exists(db_path):
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=3.0)
    try:
        has_tbl = conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='instances'").fetchone()
        if has_tbl:
            cur = conn.execute("SELECT image_name FROM instances WHERE LOWER(COALESCE(status, '')) != 'destroyed'")
            for (img,) in cur.fetchall():
                active_count += 1
                if norm_img(img) == rep_norm:
                    rep_running = True
    finally:
        conn.close()

# Single-slot hosts cannot reserve a slot without blocking all normal tenant leases.
if max_cnt <= 1:
    print(f"ALLOW|single_slot_host|{active_count}|{max_cnt}")
elif rep_running:
    print(f"ALLOW|reputation_already_running|{active_count}|{max_cnt}")
elif (active_count + 1) < max_cnt:
    print(f"ALLOW|slot_available_after_deploy|{active_count}|{max_cnt}")
else:
    print(f"REJECT|reserved_for_reputation|{active_count}|{max_cnt}")
PYEOF
        )
        IFS='|' read -r rep_decision rep_reason rep_active rep_max <<< "$rep_check_out"
        echo "reserveEmptyRepSlot check: decision=$rep_decision reason=$rep_reason active=$rep_active max=$rep_max rep_image=$REPUTATION_IMAGE"
        if [[ "$rep_decision" == "REJECT" ]]; then
            echo "Rejecting instance creation: last remaining slot ($rep_active/$rep_max active) is reserved for reputation image ($REPUTATION_IMAGE)."
            echo "REP_SLOT_RESERVED,INST_ERR" && exit 1
        fi
    else
        echo "Warning: reserveEmptyRepSlot is enabled, but REPUTATION_IMAGE ('$REPUTATION_IMAGE') or max_instance_count ('${max_instance_count:-}') could not be determined; skipping check."
    fi
fi

nproc_soft_limit=$(ulimit -u -S)

# Adding process and file descriptor limitations for the user before user creation
echo "$user hard nofile $nofile_soft_limit" | tee -a /etc/security/limits.conf
echo "$user soft nofile $nofile_soft_limit" | tee -a /etc/security/limits.conf
echo "$user hard nproc $nproc_soft_limit" | tee -a /etc/security/limits.conf

# Setup user and root-owned per-instance metadata directory
useradd --shell /usr/sbin/nologin -m "$user"
usermod --lock "$user"
usermod -a -G "$group" "$user"
user_id=$(id -u "$user")
user_runtime_dir="/run/user/$user_id"
dockerd_socket="unix://$user_runtime_dir/docker.sock"
mkdir -p "$sashi_meta_dir/docker" "$cleanup_dir"
chmod 0755 /etc/sashimono/users "$sashi_meta_dir"
chmod 0700 "$sashi_meta_dir/docker" "$cleanup_dir"

# Record owner_pubkey passed directly from sagent (no fragile hp.cfg scraping needed)
if [[ -n "$owner_pubkey" && "$owner_pubkey" != "-" ]]; then
    printf '%s\n' "$owner_pubkey" > "$sashi_meta_dir/instance_publickey"
    chmod 0644 "$sashi_meta_dir/instance_publickey"
fi

# NOTE: user-uninstall.sh cleans up npm_resources BEFORE running cleanup_script and removes sashi_meta_dir AFTER.
cat > "$cleanup_script" <<EOF_CLEAN_HDR
#!/bin/bash
EOF_CLEAN_HDR
chmod 0700 "$cleanup_script"

# Resource limiting for the unprivileged user, supporting both cgroup v1 and cgroup v2.
echo "Setting up user slice resources."
cores=$(grep -c ^processor /proc/cpuinfo)
cpu_period=1000000
cpu_quota=$((cores * cpu * 100 / cpu_period))
[ "$cpu_quota" -lt 1 ] && cpu_quota=1

swap_only_mem=$((swapmem - memory))
[ "$swap_only_mem" -lt 0 ] && swap_only_mem=0

mkdir -p "/etc/systemd/system/user-$user_id.slice.d"
cat > "/etc/systemd/system/user-$user_id.slice.d/override.conf" <<EOF_SLICE
[Slice]
MemoryAccounting=true
CPUAccounting=true
MemoryMax=${memory}K
CPUQuota=${cpu_quota}%
MemorySwapMax=${swap_only_mem}K
EOF_SLICE
systemctl daemon-reload || rollback "SLICE_ERR"

if ! is_cgroup_v2; then
    v1_cpu_quota=$((cores * cpu / 10))
    [ "$v1_cpu_quota" -lt 1000 ] && v1_cpu_quota=1000
    v1_memsw=$swapmem
    [ "$v1_memsw" -lt "$memory" ] && v1_memsw=$memory
    if [ -d /sys/fs/cgroup/cpu ] && [ -d /sys/fs/cgroup/memory ]; then
        if command -v cgcreate &>/dev/null; then
            cgcreate -g "cpu:$user$cgroupsuffix" || rollback "CGROUP_CPU_CREAT"
            cgcreate -g "memory:$user$cgroupsuffix" || rollback "CGROUP_MEM_CREAT"
        else
            mkdir -p "/sys/fs/cgroup/cpu/$user$cgroupsuffix" || rollback "CGROUP_CPU_CREAT"
            mkdir -p "/sys/fs/cgroup/memory/$user$cgroupsuffix" || rollback "CGROUP_MEM_CREAT"
        fi
        echo "100000" >"/sys/fs/cgroup/cpu/$user$cgroupsuffix/cpu.cfs_period_us" &&
            echo "$v1_cpu_quota" >"/sys/fs/cgroup/cpu/$user$cgroupsuffix/cpu.cfs_quota_us" || rollback "CGROUP_CPU_CREAT"
        echo "${memory}K" >"/sys/fs/cgroup/memory/$user$cgroupsuffix/memory.limit_in_bytes" || rollback "CGROUP_MEM_CREAT"
        if [ -f "/sys/fs/cgroup/memory/$user$cgroupsuffix/memory.memsw.limit_in_bytes" ]; then
            echo "${v1_memsw}K" >"/sys/fs/cgroup/memory/$user$cgroupsuffix/memory.memsw.limit_in_bytes" || rollback "CGROUP_MEM_CREAT"
        fi
    fi
fi

loginctl enable-linger "$user" # Enable lingering to support rootless dockerd service installation.
chmod o-rwx "$user_dir"
echo "Created '$user' user."

# Creating a secondary user for the contract.
uoffset=$(grep "^$user:[0-9]\+:[0-9]\+$" /etc/subuid | cut -d: -f2)
[ -z "$uoffset" ] && rollback "SUBUID_ERR"
contract_host_uid=$((uoffset + contract_uid - 1))

if [ ! "$contract_gid" -eq 0 ]; then
    goffset=$(grep "^$user:[0-9]\+:[0-9]\+$" /etc/subgid | cut -d: -f2)
    [ -z "$goffset" ] && rollback "SUBGID_ERR"
    contract_host_gid=$((goffset + contract_gid - 1))
    groupadd -g "$contract_host_gid" "$contract_user"
    useradd --shell /usr/sbin/nologin -M -g "$contract_host_gid" -G "$user" -u "$contract_host_uid" "$contract_user"
else
    contract_host_gid=$(id -g "$user")
    useradd --shell /usr/sbin/nologin -M -g "$contract_host_gid" -u "$contract_host_uid" "$contract_user"
fi

usermod --lock "$contract_user"
echo "Created '$contract_user' contract user."

# Configure disk quota safely (supports both upstream grpquota and legacy usrquota without mutating /etc/fstab).
echo "Configuring disk quota of $disk KB for $user."
if quotaon -pg / 2>/dev/null | grep -q "is on"; then
    setquota -g -F vfsv0 "$user" "$disk" "$disk" 0 0 / && echo "Configured group disk quota of $disk for $user" || echo "Warning: Configuring group disk quota failed"
elif quotaon -pu / 2>/dev/null | grep -q "is on"; then
    setquota -u "$user" "$disk" "$disk" 0 0 / && echo "Configured user disk quota of $disk for $user" || echo "Warning: Configuring user disk quota failed"
else
    echo "Warning: Disk quota is not enabled on /; skipping setquota."
fi

# Create hardened Docker AuthZ plugin (1-shot create/swarm locks + service update spec-diff validator).
sudo -u "$user" mkdir -p "$user_dir/.local/lib/docker/plugins/authz"
sudo -u "$user" cat > $user_dir/.local/lib/docker/plugins/authz/authz.py <<EOF
#!/usr/bin/env python3
#authz.py

import base64
import datetime
import json
import os
import threading
from socket import socket, AF_UNIX, SOCK_STREAM
from socketserver import ThreadingMixIn
from socketserver import UnixStreamServer
from http.server import BaseHTTPRequestHandler
from http.client import HTTPConnection

SOCKET_PATH = '${user_dir}/.local/lib/docker/plugins/authz.sock'
DOCKER_SOCK = '${user_runtime_dir}/docker.sock'
count_lock = threading.Lock()
container_create_count = 0
service_create_count = 0
swarm_init_count = 0
swarm_unlockkey_count = 0
swarm_read_count = 0
swarm_unlock_count = 0

if os.path.exists(SOCKET_PATH):
    os.remove(SOCKET_PATH)

class ThreadedUnixStreamServer(ThreadingMixIn, UnixStreamServer):
    daemon_threads = True

class AuthZHandler(BaseHTTPRequestHandler):
    def address_string(self): return "local"
    def log_message(self, f, *a): pass

    @staticmethod
    def _docker_get(path):
        conn = None
        try:
            conn = HTTPConnection('localhost')
            conn.sock = socket(AF_UNIX, SOCK_STREAM)
            conn.sock.settimeout(5)
            conn.sock.connect(DOCKER_SOCK)
            conn.request('GET', path)
            resp = conn.getresponse()
            raw = resp.read().decode()
            return resp.status, json.loads(raw) if resp.status == 200 and raw else None
        except Exception as e:
            print(f"[conn failed] {path} {type(e).__name__}: {e}", flush=True)
            return 0, None
        finally:
            if conn:
                try: conn.close()
                except Exception: pass

    @staticmethod
    def _norm_image_repo(img):
        if not isinstance(img, str):
            return ''
        s = img.strip()
        if '@' in s:
            s = s.split('@', 1)[0]
        last_slash = s.rfind('/')
        last_colon = s.rfind(':')
        if last_colon > last_slash:
            s = s[:last_colon]
        for prefix in ('index.docker.io/', 'docker.io/', 'library/'):
            if s.startswith(prefix):
                s = s[len(prefix):]
        return s.lower()

    @staticmethod
    def _norm_spec_val(v):
        if v is None or v == [] or v == {}:
            return None
        return v

    @classmethod
    def validate_service_update(cls, svc_id, req_body_b64):
        # Fail closed if RequestBody is absent/invalid or live service cannot be inspected
        if not svc_id or not req_body_b64:
            return False, 'missing service id or RequestBody'
        try:
            raw_bytes = base64.b64decode(req_body_b64)
            new_spec = json.loads(raw_bytes.decode('utf-8'))
            if not isinstance(new_spec, dict):
                return False, 'RequestBody is not a JSON object'
        except Exception as e:
            return False, f'invalid RequestBody: {type(e).__name__}'

        status, cur_obj = cls._docker_get(f'/services/{svc_id}')
        if status != 200 or not isinstance(cur_obj, dict):
            return False, f'cannot inspect current service ({status})'
        cur_spec = cur_obj.get('Spec') or {}
        cur_tt = cur_spec.get('TaskTemplate') or {}
        new_tt = new_spec.get('TaskTemplate') or {}
        cur_cs = cur_tt.get('ContainerSpec') or {}
        new_cs = new_tt.get('ContainerSpec') or {}

        # Only allow image digest/tag updates within the exact same image repository
        cur_repo = cls._norm_image_repo(cur_cs.get('Image', ''))
        new_repo = cls._norm_image_repo(new_cs.get('Image', ''))
        if not cur_repo or cur_repo != new_repo:
            return False, f'image repo change blocked ({cur_repo} -> {new_repo})'

        # Restrict replica scaling strictly to 0 or 1 (for sagent start/stop; prevents spawning extra replicas)
        new_mode = new_spec.get('Mode') or {}
        if 'Global' in new_mode or 'GlobalJob' in new_mode or 'ReplicatedJob' in new_mode:
            return False, 'unsupported service mode change blocked'
        rep_cfg = new_mode.get('Replicated')
        if isinstance(rep_cfg, dict) and 'Replicas' in rep_cfg:
            replicas = rep_cfg.get('Replicas')
            if not isinstance(replicas, int) or isinstance(replicas, bool) or replicas < 0 or replicas > 1:
                return False, f'Mode.Replicated.Replicas out of bounds ({replicas})'

        # Block changing command/entrypoint/args/env/mounts/user/privileges/caps/hosts/configs/etc.
        immutable_cs_fields = (
            'Command', 'Args', 'Env', 'Dir', 'User', 'Groups', 'Privileges',
            'Mounts', 'Configs', 'Hosts', 'DNSConfig', 'Healthcheck',
            'CapabilityAdd', 'CapabilityDrop', 'Sysctls', 'Isolation', 'Ulimits'
        )
        for field in immutable_cs_fields:
            if cls._norm_spec_val(cur_cs.get(field)) != cls._norm_spec_val(new_cs.get(field)):
                return False, f'ContainerSpec.{field} modification blocked'

        for bool_field in ('TTY', 'OpenStdin', 'ReadOnly', 'Init'):
            if bool(cur_cs.get(bool_field, False)) != bool(new_cs.get(bool_field, False)):
                return False, f'ContainerSpec.{bool_field} modification blocked'

        # Validate secret target filenames (no path traversal)
        for sec in (new_cs.get('Secrets') or []):
            if not isinstance(sec, dict):
                return False, 'invalid secret entry'
            fname = ((sec.get('File') or {}).get('Name') or '')
            if not fname or '/' in fname or '..' in fname:
                return False, f'invalid secret target filename ({fname})'

        # Block TaskTemplate network/placement/logdriver tampering and port exposure changes
        for tt_field in ('Networks', 'Placement', 'LogDriver'):
            if cls._norm_spec_val(cur_tt.get(tt_field)) != cls._norm_spec_val(new_tt.get(tt_field)):
                return False, f'TaskTemplate.{tt_field} modification blocked'

        cur_ports = cls._norm_spec_val((cur_spec.get('EndpointSpec') or {}).get('Ports'))
        new_ports = cls._norm_spec_val((new_spec.get('EndpointSpec') or {}).get('Ports'))
        if cur_ports != new_ports:
            return False, 'EndpointSpec.Ports modification blocked'

        return True, 'allowed (secrets/image-digest/force-update/scale-0-1 only)'

    @classmethod
    def get_docker_state(cls):
        # Always called OUTSIDE count_lock (GET /info and GET /services loop back through AuthZReq)
        status, info = cls._docker_get('/info')
        if status != 200 or not isinstance(info, dict):
            return None
        containers = info.get('Containers', -1)
        swarm_state = (info.get('Swarm') or {}).get('LocalNodeState', '')
        if swarm_state == 'active':
            svc_status, svcs = cls._docker_get('/services')
            services = len(svcs) if svc_status == 200 and isinstance(svcs, list) else -1
        elif swarm_state == 'inactive':
            services = 0
        else:
            # 'locked' or transitional: fail closed so no new creates can slip in across restarts
            services = -1
        return {'containers': containers, 'swarm_state': swarm_state, 'services': services}

    def do_POST(self):
        global container_create_count, service_create_count, swarm_init_count, swarm_unlockkey_count, swarm_read_count, swarm_unlock_count
        ts = datetime.datetime.now().isoformat()
        if self.path == '/Plugin.Activate':
            print(f"🟢 [ALLOW] [{ts}] [PLUGIN] Active checkup", flush=True)
            return self._json(200, {"Implements": ["authz"]})
        if self.path == '/AuthZPlugin.AuthZRes':
            return self._json(200, {"Allow": True})
        if self.path != '/AuthZPlugin.AuthZReq':
            self.send_response(404); self.end_headers(); return

        length = int(self.headers.get('Content-Length', 0))
        body = json.loads(self.rfile.read(length)) if length else {}
        m = body.get('RequestMethod', '')
        u = body.get('RequestUri', '')
        u_path = u.split('?', 1)[0]

        # 1. One-shot container creation lock (standalone mode only; restart-proof via Docker /info state)
        if m == 'POST' and '/containers/create' in u_path:
            state = self.get_docker_state()
            with count_lock:
                allow = (
                    container_create_count < 1
                    and state is not None
                    and state['containers'] == 0
                    and state['swarm_state'] == 'inactive'
                )
                if allow:
                    container_create_count += 1
                    cur = container_create_count
            if allow:
                print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Container Create {cur} of 1] {m} {u}", flush=True)
                return self._json(200, {"Allow": True})
            print(f"❌ [DENY] [{ts}] [Container Create Blocked: count={container_create_count}, state={state}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 2. One-shot service creation lock (1st-boot sagent service only; restart-proof via /services count)
        if m == 'POST' and '/services/create' in u_path:
            state = self.get_docker_state()
            with count_lock:
                allow = (
                    service_create_count < 1
                    and state is not None
                    and state['swarm_state'] == 'active'
                    and state['services'] == 0
                )
                if allow:
                    service_create_count += 1
                    cur = service_create_count
            if allow:
                print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Service Create {cur} of 1] {m} {u}", flush=True)
                return self._json(200, {"Allow": True})
            print(f"❌ [DENY] [{ts}] [Service Create Blocked: count={service_create_count}, state={state}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 2b. Service update guard: allow only secret rotation, same-repo image update, force-restart, and 0/1 scaling
        if m == 'POST' and '/services/' in u_path and u_path.endswith('/update'):
            svc_part = u_path.split('/services/', 1)[1]
            svc_id = svc_part[:-len('/update')].strip('/')
            ok, reason = self.validate_service_update(svc_id, body.get('RequestBody', ''))
            if ok:
                print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Service Update Verified: {reason}] {m} {u}", flush=True)
                return self._json(200, {"Allow": True})
            print(f"❌ [DENY] [{ts}] [Service Update Blocked: {reason}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 3. Swarm lifecycle controls (init & unlockkey strictly 1-shot during initial boot; unlock allowed on reboot)
        if '/swarm' in u_path:
            if m == 'POST' and u_path.endswith('/swarm/init'):
                state = self.get_docker_state()
                with count_lock:
                    allow = (swarm_init_count < 1 and state is not None and state['swarm_state'] == 'inactive')
                    if allow:
                        swarm_init_count += 1
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm Init 1 of 1] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})
                print(f"❌ [DENY] [{ts}] [Swarm Init Blocked: count={swarm_init_count}, state={state}] {m} {u}", flush=True)
                return self._json(200, {"Allow": False, "Msg": "permission denied"})

            if m == 'GET' and u_path.endswith('/swarm/unlockkey'):
                # Only allowed ONCE immediately after swarm init before the service exists (never after reboot)
                state = self.get_docker_state()
                with count_lock:
                    allow = (
                        swarm_init_count == 1
                        and swarm_unlockkey_count < 1
                        and state is not None
                        and state['swarm_state'] == 'active'
                        and state['services'] == 0
                    )
                    if allow:
                        swarm_unlockkey_count += 1
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm UnlockKey 1 of 1] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})
                print(f"❌ [DENY] [{ts}] [Swarm UnlockKey Blocked: init={swarm_init_count}, reads={swarm_unlockkey_count}, state={state}] {m} {u}", flush=True)
                return self._json(200, {"Allow": False, "Msg": "permission denied"})

            if m == 'POST' and u_path.endswith('/swarm/unlock'):
                with count_lock:
                    allow = swarm_unlock_count < 5
                    if allow:
                        swarm_unlock_count += 1
                        cur = swarm_unlock_count
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm Unlock {cur} of 5] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})
                print(f"❌ [DENY] [{ts}] [Swarm Unlock Limit Reached] {m} {u}", flush=True)
                return self._json(200, {"Allow": False, "Msg": "permission denied"})

            if m == 'GET' and u_path.endswith('/swarm'):
                with count_lock:
                    allow = swarm_read_count < 3
                    if allow:
                        swarm_read_count += 1
                        cur = swarm_read_count
                if allow:
                    print(f"🟢 [ALLOW] [{ts}] [PLUGIN] [Swarm Read {cur} of 3] {m} {u}", flush=True)
                    return self._json(200, {"Allow": True})

            print(f"❌ [DENY] [{ts}] {m} {u}", flush=True)
            return self._json(200, {"Allow": False, "Msg": "permission denied"})

        # 4. Block destructive service removal (prevents resetting service count to 0) + container inspection escapes
        deny = (
            (m == 'DELETE' and '/services/' in u_path)
            or any(x in u_path for x in ['/exec', '/attach', '/archive', '/commit', '/services/create', '/containers/create'])
        )

        print(f"{'❌ [DENY]' if deny else '🟢 [ALLOW]'} [{ts}] {m} {u}", flush=True)
        return self._json(200, {"Allow": not deny, "Msg": "permission denied" if deny else None})

    def _json(self, code, data):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())

if __name__ == '__main__':
    server = ThreadedUnixStreamServer(SOCKET_PATH, AuthZHandler)
    os.chmod(SOCKET_PATH, 0o666)
    print(f"✅ [{datetime.datetime.now().isoformat()}] AuthZ plugin running (listening on {SOCKET_PATH})", flush=True)
    server.serve_forever()
EOF
chmod a-w,+x "$user_dir/.local/lib/docker/plugins/authz/authz.py"
echo "unix://$user_dir/.local/lib/docker/plugins/authz.sock" | sudo -u "$user" tee "$user_dir/.local/lib/docker/plugins/authz.spec" >/dev/null
sudo -u "$user" touch "$user_dir/.local/lib/docker/plugins/authz/authz.log"

if [[ "$internal_security" = "low" ]]; then
    if (curl -f -k -s -m 25 "$internal_security_api" | jq -r '.' 2>&1 | openssl pkey -pubin -noout >/dev/null 2>&1); then
        internal_security="mid"
        echo "✅ [INFO] auto security level setting is on $internal_security as default API endpoint test passed, endpoint $internal_security_api" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
    else
        echo "✅ [INFO] auto security level setting is on $internal_security, due to no working API at $internal_security_api" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
    fi
fi

# Setup env variables for the user.
echo "
export XDG_RUNTIME_DIR=$user_runtime_dir
export PATH=$docker_bin:\$PATH
export DOCKER_HOST=$dockerd_socket
[ -f \"/contract/env.vars\" ] && source /contract/env.vars
[ -f \"$user_dir/$contract_dir/env.vars\" ] && source $user_dir/$contract_dir/env.vars" >>"$user_dir"/.bashrc
cat > "$sashi_meta_dir/docker.env" <<EOF
export XDG_RUNTIME_DIR=$user_runtime_dir
export PATH=$docker_bin:\$PATH
export DOCKER_HOST=$dockerd_socket
EOF
chmod 0644 "$sashi_meta_dir/docker.env"
echo "Updated user .bashrc and saved $sashi_meta_dir/docker.env."

# Wait until user systemd is functioning.
user_systemd=""
for ((i = 0; i < 30; i++)); do
    sleep 0.1
    user_systemd=$(sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user is-system-running 2>/dev/null) || true
    [ "$user_systemd" == "running" ] && break
done
[ "$user_systemd" != "running" ] && rollback "NO_SYSTEMD"

# Allow user, peer, and general-purpose ports in UFW firewall.
echo "Allowing user and peer ports in ufw firewall"
rule_list=$(sudo ufw status 2>/dev/null || true)
comment=$prefix-$contract_dir

sudo ufw allow "${user_port}" comment "${comment}-user" || echo "WARNING: failed to add firewall rule for port ${user_port}"
sudo ufw allow "${peer_port}" comment "${comment}-peer" || echo "WARNING: failed to add firewall rule for port ${peer_port}"

for ((i = 0; i < gp_udp_port_count; i++)); do
    gp_udp_port=$((gp_udp_port_start + i))
    if grep -qE "^${gp_udp_port}/udp[[:space:]]+ALLOW" <<< "$rule_list"; then
        echo "General purpose UDP port ${gp_udp_port} rule already exists. Skipping."
    else
        gp_udp_port_comment="${comment}-gp-udp-${i}"
        echo "Adding new rule to allow general purpose UDP port ${gp_udp_port} from firewall."
        sudo ufw allow "${gp_udp_port}/udp" comment "${gp_udp_port_comment}" || echo "WARNING: failed to add firewall rule for port ${gp_udp_port}"
    fi
done

for ((i = 0; i < gp_tcp_port_count; i++)); do
    gp_tcp_port=$((gp_tcp_port_start + i))
    if grep -qE "^${gp_tcp_port}/tcp[[:space:]]+ALLOW" <<< "$rule_list"; then
        echo "General purpose TCP port ${gp_tcp_port} rule already exists. Skipping."
    else
        gp_tcp_port_comment="${comment}-gp-tcp-${i}"
        echo "Adding new rule to allow general purpose TCP port ${gp_tcp_port} from firewall."
        sudo ufw allow "${gp_tcp_port}/tcp" comment "${gp_tcp_port_comment}" || echo "WARNING: failed to add firewall rule for port ${gp_tcp_port}"
    fi
done

# Ensure root-owned AppArmor profile allows unprivileged userns for Sashimono's rootlesskit on Ubuntu 24.04.
if [ "$osversion" == "24.04" ]; then
    rk_profile="/etc/apparmor.d/usr.bin.sashimono.dockerbin.rootlesskit"
    if [ ! -f "$rk_profile" ]; then
        cat <<EOF_AA > "$rk_profile"
abi <abi/4.0>,
include <tunables/global>

"${docker_bin}/rootlesskit" flags=(unconfined) {
  userns,

  include if exists <local/usr.bin.sashimono.dockerbin.rootlesskit>
}
EOF_AA
        chmod 0644 "$rk_profile"
        apparmor_parser -r "$rk_profile" 2>/dev/null || systemctl reload apparmor.service 2>/dev/null || true
    fi
fi

# Install rootless docker
echo "Installing rootless dockerd for user."
sudo -H -u "$user" PATH="$docker_bin":"$PATH" XDG_RUNTIME_DIR="$user_runtime_dir" "$docker_bin"/dockerd-rootless-setuptool.sh install

# Add environment variables as an override to docker service unit file.
echo "Applying $docker_service env overrides."
docker_service_override_conf="$user_dir/.config/systemd/user/$docker_service.d/override.conf"
sudo -H -u "$user" mkdir -p "$user_dir/.config/systemd/user/$docker_service.d"
sudo -H -u "$user" touch "$docker_service_override_conf"
echo "[Service]
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=slirp4netns
" >"$docker_service_override_conf"

# Resolve proxy_ip (used for xahau.local / xrpl.local extra_hosts mappings)
proxy_ip=$(jq -r ".proxy.ip | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null || true)
if [ -z "$proxy_ip" ]; then
    proxy_ip=$(jq -r ".proxy.npm_url | select( . != null )" "$MBXRPL_CONFIG" 2>/dev/null | awk -F[/:] '{print $4}' || true)
fi

# Enable ipv6 configurations if outbound ipv6 address is specified.
if [ "$outbound_ipv6" != "-" ] && [ "$outbound_net_interface" != "-" ]; then
    echo "ipv6 detected, adding dedicated settings to environment..."
    echo "
    Environment=\"DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--ipv6 --outbound-addr6=$outbound_ipv6\"
    ExecStartPost=/bin/bash -c 'nsenter -U --preserve-credentials -n -t $""(pgrep -u $user dockerd) /bin/bash -c \"ip addr add fd00::100/64 dev tap0 && ip route add default via fd00::2 dev tap0\"'
    " >>"$docker_service_override_conf"

    mkdir -p "$user_dir/.config/docker"
    echo "{
        \"experimental\": true,
        \"ipv6\": true,
        \"fixed-cidr-v6\": \"2001:db8:1::/64\",
        \"ip6tables\": true,
        \"mtu\": 65520
    }" >"$user_dir/.config/docker/daemon.json"

    ip addr add "$outbound_ipv6" dev "$outbound_net_interface"
    echo "ip addr del $outbound_ipv6 dev $outbound_net_interface" >>"$cleanup_script"
fi

# Apply the nftables firewall rules of the instance via shared user-firewall.sh
# (installed alongside user-install.sh and persisted across reboots by sashimono-firewall.service).
echo "Applying nftables firewall rules."
"$script_dir"/user-firewall.sh "$(dirname "$SA_CONFIG")" "$user" || rollback "NFT_ERR"
"$script_dir"/user-firewall.sh "$(dirname "$SA_CONFIG")" || echo "Warning: Refreshing the nftables firewall rules of other instances failed."

# Overwrite docker-rootless cli args on the docker service unit file (ExecStart is not supported by override.conf).
docker_service_file="$user_dir/.config/systemd/user/$docker_service"
if [[ "$internal_security" == "mid" ]] || [[ "$internal_security" == "high" ]]; then
    post_script='ExecStartPost=/bin/bash -c '\'' \
        log_file="'"${user_dir}"'/.local/lib/docker/plugins/authz/authz.log"; api_address=$(cat "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_apiAddress.txt" 2>/dev/null); api_encrypted_key=$(cat "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_apiKey.txt" 2>/dev/null); api_container=$(cat "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_apiContainer.txt" 2>/dev/null); json_data=$(printf "{\134\134\042encrypted_key\134\134\042:\134\134\042%%s\134\134\042,\134\134\042container_name\134\134\042:\134\134\042%%s\134\134\042}" "$api_encrypted_key" "$api_container"); \
        [[ ! -f "'"${user_dir}"'/.local/share/docker/swarm/certificates/swmkey_instanceKey.txt" ]] && { echo -e "\\U0001F7E2 [INFO] swarm unlock not needed on 1st setup/boot" | tee -a "$log_file" >&2; exit 0; }; \
        [[ -z "$api_address" ]] && [[ -z "$api_encrypted_key" ]] && { echo -e "\\U0000274C [ERROR] no API settings to unlock swarm. manual unlock needed." | tee -a "$log_file" >&2; exit 0; }; \
        sleep 5; decrypted_key=$(curl -s -f -X POST -H "Content-Type: application/json" -d "$json_data" "$api_address" 2>>"$log_file") || { echo -e "\\U0000274C [ERROR] API call to $api_address failed" | tee -a "$log_file" >&2; exit 0; }; \
        [[ -z "$decrypted_key" || ! "$decrypted_key" =~ ^SWMKEY-1 ]] && { echo -e "\\U0000274C [ERROR] Invalid key ( $decrypted_key ) ( $json_data )" | tee -a "$log_file" >&2; exit 0; }; \
        export DOCKER_HOST="unix://'"${user_runtime_dir}"'/docker.sock"; echo "$decrypted_key" | '"$docker_bin"'/docker swarm unlock 2>>"$log_file" || { echo -e "\\U0000274C [ERROR] Unlock failed using key ( key=${decrypted_key:0:12}*** )" | tee -a "$log_file" >&2; exit 0; }; \
        echo -e "\\U00002705 [INFO] Docker Unlock Success via API route $api_address" | tee -a "$log_file" >&2; exit 0; '\'' '
    awk -v post="$post_script" '/^ExecStart=/ {print; print post; next} 1' "$docker_service_file" > "${docker_service_file}.tmp" && mv "${docker_service_file}.tmp" "${docker_service_file}"
fi
auth_flag="" && [[ "${internal_security:-low}" != "none" ]] && auth_flag="--authorization-plugin=authz"
private_dock_flag=""
new_exec='ExecStart=/bin/bash -c '\''python3 -u '"$user_dir"'/.local/lib/docker/plugins/authz/authz.py >> '"$user_dir"'/.local/lib/docker/plugins/authz/authz.log 2>&1 & sleep 5 && exec '"$docker_bin"'/dockerd-rootless.sh --max-concurrent-downloads 1 --experimental '"$private_dock_flag"' '"$auth_flag"' '\'' '
awk -v exec="$new_exec" '/^ExecStart=/ {print exec; next} {print}' "${docker_service_file}" > "${docker_service_file}.tmp" && mv "${docker_service_file}.tmp" "${docker_service_file}"
chmod a-w "${docker_service_file}"

# Reload the docker daemon and service.
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user daemon-reload
sudo -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" systemctl --user restart "$docker_service"
service_ready "$docker_service" || rollback "NO_DOCKERSVC"
! wait_for_dockerd && rollback "NO_DOCKERD"
dockerd_in_user_slice || rollback "CGROUP_ERR"
echo "Finished installing rootless dockerd."
echo
echo "_______________________________________"

registry_filter() {
    local full_image="$1"
    local first_segment="${full_image%%/*}"

    if [[ "$first_segment" == *"."* ]] || [[ "$first_segment" == *":"* ]]; then
        echo "repo.local/${full_image#*/}"
    else
        echo "repo.local/$full_image"
    fi
}

image_layer_filter() {
    local IMAGE_TAR="$1"
    local WORKDIR
    WORKDIR=$(mktemp -d)
    local CLEAN_TAR="${IMAGE_TAR%.tar}-clean.tar"
    local filtered=false

    echo "extracting image tar for filtering..."
    tar -xf "$IMAGE_TAR" -C "$WORKDIR"
    local CONFIG_FILE
    CONFIG_FILE=$(jq -r '.[0].Config' "$WORKDIR/manifest.json") || { echo "failed to find layer config file!"; true; }
    echo "found config file: $CONFIG_FILE"

    mapfile -t LAYERS < <(find "$WORKDIR" -name "*.tar.gz")
    echo "found ${#LAYERS[@]} layer(s) to process"

    for layer in "${LAYERS[@]}"; do
        if file "$layer" | grep -q "gzip"; then
            IS_GZIP=true
            LIST_CMD="tar -tzf"
            EXTRACT_CMD="tar -xzf"
            REPACK_CMD="tar -czf"
        else
            IS_GZIP=false
            LIST_CMD="tar -tf"
            EXTRACT_CMD="tar -xf"
            REPACK_CMD="tar -cf"
        fi

        DEV_ENTRIES=$($LIST_CMD "$layer" 2>/dev/null | grep "^./dev/.\|^dev/." || true)
        if [ -n "$DEV_ENTRIES" ]; then
            echo "  found device entries in layer $(basename "$layer") (compressed=$IS_GZIP)"
            filtered=true
            local OLD_FILENAME OLD_HASH CONFIG_PATH LAYER_INDEX OLD_DIFFID LAYER_DIR NEW_HASH NEW_FILENAME NEW_DIFFID
            OLD_FILENAME=$(basename "$layer")
            OLD_HASH=$(basename "$layer" .tar.gz)
            CONFIG_PATH="$WORKDIR/$CONFIG_FILE"

            LAYER_INDEX=$(jq -r --arg filename "$OLD_FILENAME" \
                '[.[0].Layers | to_entries[] | select(.value == $filename) | .key] | first' \
                "$WORKDIR/manifest.json")
            OLD_DIFFID=$(jq -r --argjson idx "$LAYER_INDEX" \
                '.rootfs.diff_ids[$idx]' "$CONFIG_PATH" | sed 's/sha256://')
            echo "   Old DiffID (config pos $LAYER_INDEX): ${OLD_DIFFID:0:12}..."

            LAYER_DIR=$(mktemp -d)
            $EXTRACT_CMD "$layer" -C "$LAYER_DIR" \
                --exclude="./dev/*" \
                --exclude="dev/*" \
                --no-same-owner \
                2>/dev/null || true

            mkdir -p "$LAYER_DIR/dev"
            $REPACK_CMD "$layer" -C "$LAYER_DIR" .
            rm -rf "$LAYER_DIR"

            NEW_HASH=$(sha256sum "$layer" | cut -d' ' -f1)
            NEW_FILENAME="${NEW_HASH}.tar.gz"

            if [ "$IS_GZIP" = true ]; then
                NEW_DIFFID=$(gunzip -c "$layer" | sha256sum | cut -d' ' -f1)
            else
                NEW_DIFFID=$(sha256sum < "$layer" | cut -d' ' -f1)
            fi

            echo "   Compressed: ${OLD_HASH:0:12}... -> ${NEW_HASH:0:12}..."
            echo "   DiffID:     ${OLD_DIFFID:0:12}... -> ${NEW_DIFFID:0:12}..."

            mv "$layer" "$(dirname "$layer")/$NEW_FILENAME"

            jq --arg old "$OLD_FILENAME" --arg new "$NEW_FILENAME" '(.[0].Layers) |= map(if . == $old then $new else . end)' "$WORKDIR/manifest.json" > "$WORKDIR/manifest.json.tmp" && mv "$WORKDIR/manifest.json.tmp" "$WORKDIR/manifest.json"

            if [[ "$CONFIG_FILE" != /* && "$CONFIG_FILE" != *..* && -f "$CONFIG_PATH" ]]; then
                jq --arg old "sha256:$OLD_DIFFID" --arg new "sha256:$NEW_DIFFID" '.rootfs.diff_ids |= map(if . == $old then $new else . end)' "$CONFIG_PATH" > "$CONFIG_PATH.tmp" && mv "$CONFIG_PATH.tmp" "$CONFIG_PATH"
                echo "   Config updated: $CONFIG_FILE"
            else
                echo "   WARNING: Config file not found or invalid: $CONFIG_FILE"
            fi
        else
            echo " No /dev/console entries in $(basename "$layer"), skipping"
        fi
    done

    if [[ "$filtered" == true ]]; then
        echo "repacking filtered image..."
        sed -i "s/^/layerfiltered/" "${img_local_tar_path}.image_digest"
        tar -cf "$CLEAN_TAR" -C "$WORKDIR" . \
            && rm -f "$img_local_tar_path" \
            && mv "$CLEAN_TAR" "$img_local_tar_path" \
            && echo "Image successfully filtered and replaced." \
            || { echo "image filtering/packing failed"; rm -rf "$WORKDIR"; return 1; }
    else
        echo "no /dev/console layers found."
    fi
    rm -rf "$WORKDIR"
    echo "Finished filtering layers."
}

# Setup paths for working with image cache
img_local_path="$docker_img_dir/$(echo "$docker_pull_image" | tr : -)"
mkdir -p "$(dirname "$img_local_path")" "$img_local_path"
img_local_tar_path="${img_local_path}.tar"

# Ensure crane is available (for size check, multi-registry digest checks, and rootless /dev/console layer filtering).
if [[ ! -f "$docker_bin/crane" ]]; then
    crane_tmp=$(mktemp)
    if curl -fsSL -m 60 "$CRANE_TAR_URL" -o "$crane_tmp" && echo "$CRANE_TAR_SHA256  $crane_tmp" | sha256sum -c - >/dev/null 2>&1; then
        tar xzf "$crane_tmp" -C "$docker_bin" crane && echo "downloaded & verified crane binary from evrpanel.net"
    else
        echo "WARNING: evrpanel.net crane download/SHA256 check failed, falling back to pinned upstream v0.22.1..."
        if curl -fsSL -m 60 "$CRANE_TAR_FALLBACK_URL" -o "$crane_tmp" && echo "$CRANE_TAR_SHA256  $crane_tmp" | sha256sum -c - >/dev/null 2>&1; then
            tar xzf "$crane_tmp" -C "$docker_bin" crane && echo "downloaded & verified crane v0.22.1 binary from fallback URL"
        else
            echo "WARNING: failed to obtain verified crane binary; will fall back to docker pull"
        fi
    fi
    rm -f "$crane_tmp"
fi

# Check for presence of registry auth login
echo "checking for docker auth against pull image, $docker_pull_image"
if [[ -f "${img_local_tar_path}.auth" ]]; then
    if [[ "$(cat "${img_local_tar_path}.auth")" == "true" ]]; then
        echo "image requires authenticating"
        rollback "IMAGE_AUTH_NEEDED"
    else
        mv "${img_local_tar_path}.auth" "$sashi_meta_dir/docker/config.json"
        chmod 0600 "$sashi_meta_dir/docker/config.json"
        echo "true" > "${img_local_tar_path}.auth"
        echo "docker auth found and moved into place for repo \"${docker_pull_image%%/*}\""
    fi
else
    echo "no auth found or needed."
    echo "{}" > "$sashi_meta_dir/docker/config.json"
    chmod 0600 "$sashi_meta_dir/docker/config.json"
fi

# Pull / load image using timeout configured in sa.cfg (.timeouts.docker_pull_secs, default 480s / 8 mins)
if [[ ! -x "$docker_bin/crane" ]]; then
    if [[ "$BLOCK_ALL_PULL" == "true" ]] || [[ "$is_reputation_image" == "true" && "$BLOCK_REP_PULL" == "true" ]]; then
        echo "Image pull has been blocked by host settings" && rollback "IMAGE_PULL_BLOCKED"
    fi
    echo "Pulling $docker_pull_image via docker pull (timeout=${docker_pull_timeout_secs}s)..."
    DOCKER_CONFIG="$sashi_meta_dir/docker" DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker pull "$docker_pull_image" || rollback "DOCKER_PULL"
elif [[ ! -f "$img_local_tar_path" ]] || [[ ! -f "${img_local_tar_path}.image_digest" ]]; then
    echo "Image $docker_pull_image or image digest hash not found locally..."
    if [[ "$BLOCK_ALL_PULL" == "true" ]] || [[ "$is_reputation_image" == "true" && "$BLOCK_REP_PULL" == "true" ]]; then
        echo "Image pull has been blocked by host settings" && rollback "IMAGE_PULL_BLOCKED"
    fi

    echo "querying image size and digest hash..."
    if IMAGE_MANIFEST=$(DOCKER_CONFIG="$sashi_meta_dir/docker" timeout -s SIGINT 60s "$docker_bin/crane" manifest --platform linux/amd64 "$docker_pull_image") \
        && echo -n "$IMAGE_MANIFEST" | sha256sum | awk '{print "@sha256:" $1}' > "${img_local_tar_path}.image_digest" \
        && IMAGE_SIZE=$(echo "$IMAGE_MANIFEST" | jq -c '([.config.size // 0] + [(.layers // [])[].size // 0]) | add'); then
        if (( IMAGE_SIZE / 1024 < disk )); then
            image_gb=$(awk -v s="$IMAGE_SIZE" 'BEGIN { printf "%.2f", s / 1073741824 }')
            echo "pulling image (${image_gb}GB, timeout=${docker_pull_timeout_secs}s)..."
            DOCKER_CONFIG="$sashi_meta_dir/docker" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin/crane" pull --platform linux/amd64 "$docker_pull_image" "$img_local_tar_path" || { echo "Failed to pull ${docker_pull_image}, aborting"; rollback "DOCKER_PULL"; }
        else
            image_gb=$(awk -v s="$IMAGE_SIZE" 'BEGIN { printf "%.2f", s / 1073741824 }')
            disk_gb=$(awk -v d="$disk" 'BEGIN { printf "%.2f", d / 1048576 }')
            echo "requested docker image of ${image_gb}GB exceeds allowed instance disk ${disk_gb}GB, exiting."
            rollback "DOCKER_SIZE"
        fi
    else
        echo "Failed to get image manifest/digest/size; does $docker_pull_image exist on remote registry or need auth?"
        rollback "DOCKER_MANIFEST"
    fi

    echo "checking image for /dev/console layers..."
    image_layer_filter "$img_local_tar_path" || rollback "DOCKER_STRIP_DEV"

    echo "loading image tarball into docker (timeout=${docker_pull_timeout_secs}s)..."
    DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"

elif [[ "$BLOCK_ALL_PULL" == "true" ]] || [[ "$is_reputation_image" == "true" && "$BLOCK_REP_PULL" == "true" ]]; then
    echo "**** Image pull has been blocked by host settings ****"
    echo "Loading existing cached docker image $img_local_tar_path."
    DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
    echo "Docker image $img_local_tar_path load complete."

else
    echo "Image $docker_pull_image already exists locally, checking if remote hash matches..."
    IMAGE_DIGEST=""
    RATE_LIMIT_REMAINING=0
    docker_pull_image_first_segment="${docker_pull_image%%/*}"
    if [[ "$docker_pull_image_first_segment" == *"."* ]] || [[ "$docker_pull_image_first_segment" == *":"* ]]; then
        echo "image detected as from an external registry..."
        IMAGE_DIGEST=$(DOCKER_CONFIG="$sashi_meta_dir/docker" timeout -s SIGINT 30s "$docker_bin/crane" digest --platform linux/amd64 "$docker_pull_image") \
            && RATE_LIMIT_REMAINING=100 \
            || { echo "warning: could not fetch remote digest (rate limited or auth error)"; RATE_LIMIT_REMAINING=0; }
    else
        docker_hub_repo_path="${docker_pull_image%:*}"
        [[ "$docker_hub_repo_path" != */* ]] && docker_hub_repo_path="library/${docker_hub_repo_path}"
        TOKEN=$(curl -s -m 15 "${DOCKER_AUTH_URL}${docker_hub_repo_path}:pull" | jq -r '.token // empty' || echo "") \
            && IMAGE_DIGEST=$(curl -s -m 15 --head -H "Authorization: Bearer $TOKEN" "${DOCKER_REGISTRY_URL}${docker_hub_repo_path}/manifests/${docker_image_version}" | sed -n 's/.*[Dd]ocker-[Cc]ontent-[Dd]igest: \(sha256:[a-f0-9]*\).*/\1/p' || echo "") \
            && RATE_LIMIT_REMAINING=$(curl -s -m 15 --head -H "Authorization: Bearer $TOKEN" "${DOCKER_REGISTRY_URL}ratelimitpreview/test/manifests/latest" | sed -n 's/.*[Rr]atelimit-remaining: \([0-9]*\).*/\1/p' | tr -d '\r' | tail -1 || echo 0) \
            || { echo "warning: failed fetching Docker Hub token/digest/rate limit"; RATE_LIMIT_REMAINING=0; }
    fi

    local_digest=$(cut -d'@' -f2 "${img_local_tar_path}.image_digest" 2>/dev/null || true)
    if [[ -n "$IMAGE_DIGEST" && "$IMAGE_DIGEST" != "$local_digest" ]]; then
        echo "local hash ($local_digest) differs from remote hash ($IMAGE_DIGEST)"
        if [[ "${RATE_LIMIT_REMAINING:-0}" =~ ^[0-9]+$ ]] && [[ "${RATE_LIMIT_REMAINING:-0}" -gt 40 ]]; then
            echo "rate limit remaining = ${RATE_LIMIT_REMAINING}; re-pulling image (timeout=${docker_pull_timeout_secs}s)..."
            DOCKER_CONFIG="$sashi_meta_dir/docker" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin/crane" pull --platform linux/amd64 "$docker_pull_image" "$img_local_tar_path" || rollback "DOCKER_PULL"
            echo "@$IMAGE_DIGEST" > "${img_local_tar_path}.image_digest"
            echo "checking image for /dev/console layers..."
            image_layer_filter "$img_local_tar_path" || rollback "DOCKER_LAYER_FILTER"
            echo "loading refreshed image into docker..."
            DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
        else
            echo "rate limited (remaining=${RATE_LIMIT_REMAINING:-0}); loading existing cached image $img_local_tar_path..."
            DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
        fi
    else
        echo "Using cached image $img_local_tar_path (local=${local_digest}, remote=${IMAGE_DIGEST:-skipped})."
        DOCKER_HOST="$dockerd_socket" timeout --foreground -v -s SIGINT "${docker_pull_timeout_secs}s" "$docker_bin"/docker load -i "$img_local_tar_path" || rollback "DOCKER_LOAD"
        echo "Docker image $img_local_tar_path load complete."
    fi
fi

# NOTE: We intentionally DO NOT run "docker tag $docker_pull_image $docker_image", because tenant settings
# in $docker_image frequently exceed Docker's 128-character tag limit. Instead, hp_manager.cpp strips settings
# and reads the effective image reference from root-owned /etc/sashimono/users/<user>/container.cfg.
saved_digest_raw=$(cat "${img_local_tar_path}.image_digest" 2>/dev/null || true)
echo "$saved_digest_raw" > "$sashi_meta_dir/image_digest"
chmod 0644 "$sashi_meta_dir/image_digest"
if [[ "$saved_digest_raw" == "layerfiltered"* ]]; then
    filtered_ref=$(registry_filter "$docker_pull_image")
    DOCKER_HOST="$dockerd_socket" "$docker_bin"/docker tag "$docker_pull_image" "$filtered_ref" || rollback "DOCKER_TAG"
    docker_pull_image="$filtered_ref"
    echo "Image was layer-filtered; effective container image set to $docker_pull_image"
else
    echo "Effective container image set to $docker_pull_image (full tenant image: $docker_image)"
fi

echo
echo "Adding hpfs mounts..."

echo "[Unit]
Description=Running and monitoring contract fs.
StartLimitIntervalSec=0
[Service]
Type=simple
ExecStartPre=/bin/bash -c '( ! /bin/grep -qs $user_dir/$contract_dir/contract_fs/mnt /proc/mounts ) || /bin/fusermount -u $user_dir/$contract_dir/contract_fs/mnt'
EnvironmentFile=-$user_dir/.serviceconf
ExecStart=/bin/bash -c '$script_dir/hpfs fs -f $user_dir/$contract_dir/contract_fs -m $user_dir/$contract_dir/contract_fs/mnt -u $contract_host_uid:$contract_host_gid -t \${HPFS_TRACE}\$([ \$HPFS_MERGE = \"true\" ] && echo \" -g\")'
Restart=on-failure
RestartSec=5
[Install]
WantedBy=default.target" >"$user_dir"/.config/systemd/user/contract_fs.service

echo "[Unit]
Description=Running and monitoring ledger fs.
StartLimitIntervalSec=0
[Service]
Type=simple
ExecStartPre=/bin/bash -c '( ! /bin/grep -qs $user_dir/$contract_dir/ledger_fs/mnt /proc/mounts ) || /bin/fusermount -u $user_dir/$contract_dir/ledger_fs/mnt'
EnvironmentFile=-$user_dir/.serviceconf
ExecStart=$script_dir/hpfs fs -f $user_dir/$contract_dir/ledger_fs -m $user_dir/$contract_dir/ledger_fs/mnt -t \${HPFS_TRACE} -g
Restart=on-failure
RestartSec=5
[Install]
WantedBy=default.target" >"$user_dir"/.config/systemd/user/ledger_fs.service

# Setup NPMplus root-owned domain & SSL management if host has NPMplus configured
if [[ "$TLS_TYPE" == "NPMplus" ]]; then
    echo "NPMplus install detected"

    if [[ -n "$custom_docker_domain" ]]; then
        if [[ ! -f "$script_dir/acme.sh" ]]; then
            echo "base acme.sh missing, installing..."
            acme_tmp=$(mktemp)
            if curl -fsSL -m 60 "$ACME_SH_URL" -o "$acme_tmp" && echo "$ACME_SH_SHA256  $acme_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$acme_tmp" "$script_dir/acme.sh" && echo "downloaded & verified acme.sh"
            elif curl -fsSL -m 60 "$ACME_SH_FALLBACK_URL" -o "$acme_tmp" && echo "$ACME_SH_FALLBACK_SHA256  $acme_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$acme_tmp" "$script_dir/acme.sh" && echo "downloaded & verified acme.sh from pinned upstream fallback"
            else
                echo "WARNING: acme.sh download/SHA256 verification failed from both primary and fallback URLs."
            fi
            rm -f "$acme_tmp"
        fi
        if [[ ! -f "$script_dir/dns_evernode.sh" ]]; then
            echo "base evernode dns plugin for acme.sh missing, installing..."
            dns_tmp=$(mktemp)
            if curl -fsSL -m 60 "$ACME_DNS_PLUGIN_URL" -o "$dns_tmp" && echo "$ACME_DNS_PLUGIN_SHA256  $dns_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$dns_tmp" "$script_dir/dns_evernode.sh" && echo "downloaded & verified dns_evernode.sh"
            elif curl -fsSL -m 60 "$ACME_DNS_PLUGIN_FALLBACK_URL" -o "$dns_tmp" && echo "$ACME_DNS_PLUGIN_FALLBACK_SHA256  $dns_tmp" | sha256sum -c - >/dev/null 2>&1; then
                install -m 0755 "$dns_tmp" "$script_dir/dns_evernode.sh" && echo "downloaded & verified dns_evernode.sh from GitHub fallback"
            else
                echo "WARNING: dns_evernode.sh download/SHA256 verification failed from both primary and fallback URLs."
            fi
            rm -f "$dns_tmp"
        fi
        mkdir -p /root/.acme.sh/dnsapi
        if [[ -f "$script_dir/dns_evernode.sh" ]]; then
            cp "$script_dir/dns_evernode.sh" /root/.acme.sh/dns_evernode.sh
            cp "$script_dir/dns_evernode.sh" /root/.acme.sh/dnsapi/dns_evernode.sh
        fi
    fi

    # Write per-instance root-only ssl.env (no NPM_TOKEN or host SSL private key exposed to tenant user)
    cat > "$sashi_meta_dir/ssl.env" <<EOF_SSL_ENV
user=$(printf '%q' "$user")
user_dir=$(printf '%q' "$user_dir")
contract_dir=$(printf '%q' "$contract_dir")
script_dir=$(printf '%q' "$script_dir")
MBXRPL_CONFIG=$(printf '%q' "$MBXRPL_CONFIG")
NAMESERVER_OVERRIDE=$(printf '%q' "$NAMESERVER_OVERRIDE")
custom_docker_domain_ssl=$(printf '%q' "$custom_docker_domain_ssl")
custom_docker_domain_dns=$(printf '%q' "$custom_docker_domain_dns")
custom_docker_domain_scheme=$(printf '%q' "$custom_docker_domain_scheme")
custom_docker_domain=$(printf '%q' "$custom_docker_domain")
custom_docker_subdomain=$(printf '%q' "$custom_docker_subdomain")
internal_block_exploits=$(printf '%q' "${internal_block_exploits:-1}")
tls_type=$(printf '%q' "$TLS_TYPE")
instance_slot=$(printf '%q' "${user_port: -1}")
web_port=$(printf '%q' "$gp_tcp_port_start")
EVERNODE_HOSTNAME=$(printf '%q' "$EVERNODE_HOSTNAME")
cleanup_script=$(printf '%q' "$cleanup_script")
npm_resources=$(printf '%q' "$sashi_meta_dir/npm_resources")
EOF_SSL_ENV
    chmod 0600 "$sashi_meta_dir/ssl.env"

    # Write/update the single shared root-owned domain_ssl_update.sh script only if missing or version differs
    ssl_script_ver=$(sed -n '3p' /etc/sashimono/domain_ssl_update.sh 2>/dev/null | cut -d'"' -f2 || true)
    if [[ ! -x "/etc/sashimono/domain_ssl_update.sh" || "$ssl_script_ver" != "$version" ]]; then
        echo "Creating/updating /etc/sashimono/domain_ssl_update.sh (current=${ssl_script_ver:-missing}, target=$version)..."
        cat > /etc/sashimono/domain_ssl_update.sh <<'EOF_SSL_SCRIPT'
#!/bin/bash
# Shared root-owned domain SSL & NPMplus proxy-host manager (Usage: /etc/sashimono/domain_ssl_update.sh <sashi_user>)
version="3.1"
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

display_domain="$custom_docker_domain"
if [[ -z "$display_domain" && -n "$custom_docker_subdomain" ]]; then
    display_domain="${custom_docker_subdomain}.${EVERNODE_HOSTNAME#*.}"
elif [[ -z "$display_domain" ]]; then
    display_domain="${EVERNODE_HOSTNAME%%.*}-${instance_slot}.${EVERNODE_HOSTNAME#*.}"
fi
echo "##########################################################" && echo "#" && echo "## script running version: $version at date: $(date) for domain: $display_domain" && echo

NPM_URL="$(jq -r '.proxy.npm_url | select( . != null )' "$MBXRPL_CONFIG")"
NPM_TOKEN_PATH="$(jq -r '.proxy.npm_tokenPath | select( . != null )' "$MBXRPL_CONFIG")"
NPM_TOKEN="$(jq -r '.npm.token | select( . != null )' "$NPM_TOKEN_PATH")"
instance_publickey="$(cat "${sashi_meta_dir}/instance_publickey" 2>/dev/null || echo "")"
SSL_PRIVATE_KEY="/home/sashimbxrpl/.evernode-host/.host-ssl-private.key"

# Safely install TLS files into container's /contract/tls without following symlinks
safe_install_tls_file() {
    local src_file="$1"
    local dst_name="$2"
    local dst_dir="${user_dir}/${contract_dir}/tls"
    if [[ -L "${user_dir}/${contract_dir}" || -L "$dst_dir" ]]; then
        echo "SECURITY: refusing to write into symlinked TLS directory $dst_dir" >&2
        return 1
    fi
    mkdir -p "$dst_dir"
    chown "${user}:${user}" "$dst_dir"
    rm -f "${dst_dir}/${dst_name}"
    install -m 0640 -o "$user" -g "$user" "$src_file" "${dst_dir}/${dst_name}"
}

# 1st check for blacklisted domain, and null if present.
if [[ -n "$custom_docker_domain" ]]; then
    blacklist_domains=$(jq -r '.proxy.blacklist[] | select( . != null )' "$MBXRPL_CONFIG" 2>/dev/null || true)
    for blacklist_domain_check in $blacklist_domains; do
        if [[ "$custom_docker_domain" == *"$blacklist_domain_check"* ]]; then
            echo "blacklisted domain used in domain request :$blacklist_domain_check NOT adding domain!."
            tls_type="failed"
            break
        fi
    done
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

  if [[ -z "$NPM_URL" || -z "$NPM_TOKEN" ]]; then
    echo "NPMplus URL or Token not set... url=\"$NPM_URL\" token=(empty)"
  else
    NPM_CHECK_EMAIL_RESPONSE=$(curl -k -s -m 10 -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/users/me" | jq -r '.email // "no user response"' || echo "no json output")
    if ! [[ $NPM_CHECK_EMAIL_RESPONSE =~ .+@.+ ]]; then
         echo "NPMplus URL incorrect... url=\"$NPM_URL\" url_response=\"$NPM_CHECK_EMAIL_RESPONSE\""
    else
        default_slot_domain="${EVERNODE_HOSTNAME%%.*}-${instance_slot}.${EVERNODE_HOSTNAME#*.}"
        if [[ -n "$custom_docker_subdomain" ]]; then
            custom_docker_domain="$custom_docker_subdomain.${EVERNODE_HOSTNAME#*.}"
            echo "subdomain request detected, assigning domain as $custom_docker_domain"
        fi
        if [[ -z "$custom_docker_domain" ]]; then
            custom_docker_domain="$default_slot_domain"
            custom_docker_subdomain="${custom_docker_domain%%.*}"
            echo "no custom domain settings found, setting up a default route of, $custom_docker_domain"
        fi

        # Fetch existing NPMplus proxy hosts up front so we NEVER overwrite an existing domain/subdomain
        # (which may belong to another instance or another Evernode VM on the network).
        NPM_PROXYHOSTS_LIST=$(curl -k -sS -m 100 -X GET -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/proxy-hosts" || { echo "something went wrong getting NPM list of proxy hosts" >&2; echo "[]"; })
        if ! echo "$NPM_PROXYHOSTS_LIST" | jq -e 'type == "array"' >/dev/null 2>&1; then
            echo "ERROR: failed to retrieve valid proxy-hosts array from NPMplus ($NPM_URL): ${NPM_PROXYHOSTS_LIST:0:200}"
            NPM_PROXYHOSTS_LIST="[]"
        fi
        NPM_PROXYHOSTS_ID=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --arg d "$custom_docker_domain" '.[] | select(.domain_names[]? == $d) | .id' | head -n1 || echo "")
        if [[ -n "$NPM_PROXYHOSTS_ID" ]]; then
            if [[ -f "$npm_resources" ]] && grep -qx "proxy-hosts ${NPM_PROXYHOSTS_ID}" "$npm_resources" 2>/dev/null; then
                echo "proxy host for $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID) is already owned by this instance."
            elif [[ -n "$custom_docker_subdomain" && "$custom_docker_domain" != "$default_slot_domain" ]]; then
                echo "proxy host already exists on NPMplus for $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID);"
                echo "subdomain $custom_docker_domain unavailable; falling back to default slot route: $default_slot_domain"
                custom_docker_domain="$default_slot_domain"
                custom_docker_subdomain="${custom_docker_domain%%.*}"
                NPM_PROXYHOSTS_ID=$(echo "$NPM_PROXYHOSTS_LIST" | jq -r --arg d "$custom_docker_domain" '.[] | select(.domain_names[]? == $d) | .id' | head -n1 || echo "")
                if [[ -f "${sashi_meta_dir}/env.vars" ]]; then
                    sed -i "s|^CUSTOM_DOMAIN_ADDRESS=.*|CUSTOM_DOMAIN_ADDRESS=${custom_docker_domain}|" "${sashi_meta_dir}/env.vars" 2>/dev/null || true
                    [[ -x "${sashi_meta_dir}/env_vars_update.sh" ]] && /bin/bash "${sashi_meta_dir}/env_vars_update.sh" || true
                fi
            fi
        fi

        # Root-owned staging dir for SSL downloads/decrypts (prevents container symlink races)
        TLS_STAGE_DIR="${sashi_meta_dir}/tls_stage"
        rm -rf "$TLS_STAGE_DIR" && mkdir -p "$TLS_STAGE_DIR" && chmod 0700 "$TLS_STAGE_DIR"
        trap 'rm -rf "$TLS_STAGE_DIR"' EXIT

        # Do we need SSL files?
        if [[ "$custom_docker_domain_ssl" == "true" ]]; then
            echo "checking for local domain TLS files... "
            # FIRST check NPM+
            NPM_CERT_EMAIL=$(jq -r '.host.emailAddress | select( . != null )' "$MBXRPL_CONFIG")
            NPM_CERT_LIST=$(curl -k -s -m 100 -X GET -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates" || echo "")
            NPM_CERT_JSON=$(echo "$NPM_CERT_LIST" | jq -r --arg d "$custom_docker_domain" '[ .[] | select(any(.domain_names[]?; . == $d)) ] | if length == 0 then "" else (sort_by(.expires_on) | last | .) end' || echo "")

            # Check for wildcard domain too (mainly needed for subdomain/defaulted domain)
            if [[ -z "$NPM_CERT_JSON" ]]; then
                NPM_CERT_JSON=$(echo "$NPM_CERT_LIST" | jq -r --arg d "*.${custom_docker_domain#*.}" '[ .[] | select(any(.domain_names[]?; . == $d)) ] | if length == 0 then "" else (sort_by(.expires_on) | last | .) end' || echo "")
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

                                        SSL_REQ_BODY=$(jq -n --arg d "$custom_docker_domain" --arg kd "$EVERNODE_HOSTNAME" '{type:"ssl_request",domain:$d,keyDomain:$kd}')
                                        API_RESPONSE=$(curl -s -m 200 -w "\n%{http_code}" -X POST -H "Content-Type: application/json; charset=UTF-8" -d "$SSL_REQ_BODY" --output "$ENCRYPTED_FILE" "https://$ns_record/api-ssl")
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

                                                mkdir -p "${TLS_STAGE_DIR}/unzipped"
                                                if unzip -o -j "$DECRYPTED_TLS_ZIP" -d "${TLS_STAGE_DIR}/unzipped"; then
                                                    for pf in "${TLS_STAGE_DIR}/unzipped/"*.pem; do
                                                        [[ -f "$pf" ]] && safe_install_tls_file "$pf" "$(basename "$pf")"
                                                    done
                                                    if [ "$NPM_CERT_UPDATE" == "false" ]; then
                                                        NPM_CERT_PAYLOAD=$(jq -n --arg d "$custom_docker_domain" '{provider:"other",nice_name:$d}')
                                                        NPM_CERT_ADD=$(curl -k -sS -m 100 -X POST -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" -d "$NPM_CERT_PAYLOAD" "$NPM_URL/api/nginx/certificates") &&
                                                        NPM_CERT_ID=$(jq -r '.id' <<< "$NPM_CERT_ADD") &&
                                                        echo "obtained new certificate, for domain $custom_docker_domain, ID is $NPM_CERT_ID, now uploading to NPM+..."
                                                    else
                                                        echo "obtained new certificate, for domain $custom_docker_domain, updating existing NPM+ ID $NPM_CERT_ID, now uploading to NPM+ for future..."
                                                    fi &&
                                                    NPM_CERT_UPLOAD=$(curl -k -sS -m 100 -X POST "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID/upload" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" -F "certificate=@${TLS_STAGE_DIR}/unzipped/cert.pem" -F "certificate_key=@${TLS_STAGE_DIR}/unzipped/privkey.pem") &&
                                                    NPM_CERT_ID_NUM="$NPM_CERT_ID" &&
                                                    NPM_SSL_FORCED=1 &&
                                                    NPM_CERT_UPDATE="false" &&
                                                    echo "certificates $NPM_CERT_ID" >> "$npm_resources" &&
                                                    echo "sleeping for 5 seconds to allow NPM+ processing time" && sleep 5 && break 4 \
                                                        || {
                                                            echo "failed to fetch, add certificate ID, or upload file to local NPM. debug_ADD:$NPM_CERT_ADD debug_ID:$NPM_CERT_ID debug_UPLOAD:$NPM_CERT_UPLOAD"
                                                            echo "flushing any entries from NPMplus for domain $custom_docker_domain..."
                                                            curl -k -sS -m 100 -X DELETE -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID"
                                                            NPM_CERT_ID=""
                                                        }
                                                fi
                                            else
                                                echo "error occured: no response from API call"
                                            fi
                                        else
                                            echo "error occured calling $ns_record, API response status was :$API_STATUS"
                                            echo "message of :$(cat "$ENCRYPTED_FILE" 2>/dev/null)"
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
                    "$script_dir/acme.sh" --home /root/.acme.sh --issue \
                        --server letsencrypt \
                        --dns dns_evernode \
                        --domain "$custom_docker_domain" --force \
                        --accountemail "$NPM_CERT_EMAIL" \
                        --nocron \
                        --noprofile \
                        --useragent "evernode-domain-system" \
                        --cert-file "${TLS_STAGE_DIR}/acme/cert.pem" \
                        --key-file "${TLS_STAGE_DIR}/acme/privkey.pem" \
                        --ca-file "${TLS_STAGE_DIR}/acme/chain.pem" \
                        --fullchain-file "${TLS_STAGE_DIR}/acme/fullchain.pem" \
                        && for pf in "${TLS_STAGE_DIR}/acme/"*.pem; do [[ -f "$pf" ]] && safe_install_tls_file "$pf" "$(basename "$pf")"; done \
                        && if [ "$NPM_CERT_UPDATE" == "false" ]; then
                            NPM_CERT_PAYLOAD=$(jq -n --arg d "$custom_docker_domain" '{provider:"other",nice_name:$d}')
                            NPM_CERT_ADD=$(curl -k -sS -m 100 -X POST -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" -d "$NPM_CERT_PAYLOAD" "$NPM_URL/api/nginx/certificates") \
                            && NPM_CERT_ID=$(jq -r '.id' <<< "$NPM_CERT_ADD") \
                            && echo "created new certificate, and entry for host domain $custom_docker_domain, ID is $NPM_CERT_ID, now uploading to NPM+..."
                        else
                            echo "created new certificate, for host domain $custom_docker_domain, updating existing NPM+ ID $NPM_CERT_ID, now uploading..."
                        fi \
                        && NPM_CERT_UPLOAD=$(curl -k -sS -m 100 -X POST "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID/upload" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" -F "certificate=@${TLS_STAGE_DIR}/acme/fullchain.pem" -F "certificate_key=@${TLS_STAGE_DIR}/acme/privkey.pem") \
                        && NPM_CERT_ID_NUM="$NPM_CERT_ID" \
                        && NPM_SSL_FORCED=1 \
                        && NPM_CERT_UPDATE="false" \
                        && echo "certificates $NPM_CERT_ID" >> "$npm_resources" \
                            || {
                                echo "failed to create, add certificate ID, or upload file. debug_ADD:$NPM_CERT_ADD debug_ID:$NPM_CERT_ID debug_UPLOAD:$NPM_CERT_UPLOAD"
                                echo "flushing any entries from NPMplus for domain $custom_docker_domain..."
                                curl -k -m 100 -X DELETE -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID"
                                NPM_CERT_ID=""
                            }
                fi

                # FOURTH fallback to HTTP-01 method via NPMplus
                if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" || "$NPM_CERT_UPDATE" == "true" ]] && [[ -z "$custom_docker_subdomain" ]] && [[ "$custom_docker_domain_dns" == "dns" ]]; then
                    echo "certificate creation via DNS-01 method failed, and wasn't found on other authorized evernodes."
                    echo
                    echo "trying via NPM+ with a more standard HTTP-01 method..."
                    NPM_CERT_PAYLOAD=$(jq -n --arg d "$custom_docker_domain" '{provider:"letsencrypt",nice_name:$d}')
                    NPM_CERT_ADD=$(curl -k -s -m 100 -X POST -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" -d "$NPM_CERT_PAYLOAD" "$NPM_URL/api/nginx/certificates") || echo "failed to create certificate for this evernode. ERROR; debug: $NPM_CERT_ADD"
                    NPM_CERT_ID=$(jq -r '.id' <<< "$NPM_CERT_ADD") && echo "created new certificate for host domain $custom_docker_domain, ID is $NPM_CERT_ID" || echo "failed to find certificate ID. debug1: $NPM_CERT_ADD debug2: $NPM_CERT_ID"
                    if [[ -z "$NPM_CERT_ID" || "$NPM_CERT_ID" == "null" ]]; then
                        echo "certificate add failed via http-01 method, setting up domain with no SSL. debug_ADD:$NPM_CERT_ADD debug_ID:$NPM_CERT_ID"
                        echo "flushing any broken ssl entries in NPMplus for domain $custom_docker_domain"
                        NPM_CERT_LIST=$(curl -k -s -m 100 -X GET -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates" || echo "")
                        NPM_CERT_ID=$(echo "$NPM_CERT_LIST" | jq -r --arg d "$custom_docker_domain" '[ .[] | select(any(.domain_names[]?; . == $d)) ] | if length == 0 then "" else (sort_by(.expires_on) | last | .id) end' || echo "")
                        NPM_CERT_DELETE=$(curl -k -m 100 -X DELETE -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID")
                        echo "flushed? debug_ID:$NPM_CERT_ID debug_DELETE:$NPM_CERT_DELETE"
                        NPM_CERT_ID_NUM=0
                        NPM_SSL_FORCED=0
                    else
                        echo "certificate added, for host domain $custom_docker_domain, with ID:$NPM_CERT_ID WILDCARD:$NPM_CERT_ID_WILD"
                        mkdir -p "${TLS_STAGE_DIR}/http01"
                        if {
                            curl -k --output "${TLS_STAGE_DIR}/tls_files.zip" -m 10 -X GET -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID/download" &&
                            unzip -o -j "${TLS_STAGE_DIR}/tls_files.zip" -d "${TLS_STAGE_DIR}/http01" &&
                            echo "downloaded certificate ID $NPM_CERT_ID for evernode"
                        }; then
                            for tls_file in "${TLS_STAGE_DIR}/http01/"*.pem; do
                                [[ -f "$tls_file" ]] || continue
                                tls_newname=$(basename "$tls_file" | sed 's/[0-9]*//g')
                                safe_install_tls_file "$tls_file" "$tls_newname"
                            done
                            NPM_CERT_ID_NUM="$NPM_CERT_ID"
                            NPM_SSL_FORCED=1
                            NPM_CERT_UPDATE="false"
                            echo "certificates $NPM_CERT_ID" >> "$npm_resources"
                        else
                            echo "failed to download and unzip certificate ID $NPM_CERT_ID, setting up domain with no SSL."
                            echo "flushing broken ssl certificate with ID $NPM_CERT_ID from NPMplus."
                            curl -k -m 100 -X DELETE -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID"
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
                        safe_install_tls_file "${TLS_STAGE_DIR}/privkey.pem" "privkey.pem"
                    }; then
                        echo "extracted certificate ID $NPM_CERT_ID into /tls path"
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
                    mkdir -p "${TLS_STAGE_DIR}/existing"
                    if {
                        curl -k -s --output "${TLS_STAGE_DIR}/tls_files.zip" -m 10 -X GET -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" "$NPM_URL/api/nginx/certificates/$NPM_CERT_ID/download" &&
                        unzip -o -j "${TLS_STAGE_DIR}/tls_files.zip" -d "${TLS_STAGE_DIR}/existing"
                    }; then
                        echo "downloaded certificate ID $NPM_CERT_ID for evernode"
                        for tls_file in "${TLS_STAGE_DIR}/existing/"*.pem; do
                            [[ -f "$tls_file" ]] || continue
                            tls_newname=$(basename "$tls_file" | sed 's/[0-9]*//g')
                            safe_install_tls_file "$tls_file" "$tls_newname"
                        done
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

        # ADD proxy host on NPMplus — NEVER overwrite an existing domain/subdomain (it may belong to another VM on the network).
        fwd_host="$(hostname -I | xargs | cut -d' ' -f1)"
        base_dom="${custom_docker_domain#www.}"
        if [[ -z "$NPM_PROXYHOSTS_ID" ]]; then
            echo "adding new proxy host domain $custom_docker_domain to NPMplus."
            adv_cfg=$'proxy_intercept_errors on;\nreset_timedout_connection on;\nerror_page 500 501 502 503 504 505 506 507 508 @drop;\nlocation @drop { return 444; }\nadd_header X-Served-By '"${EVERNODE_HOSTNAME}"';'
            NPM_PROXY_PAYLOAD=$(jq -n \
                --arg d1 "$base_dom" \
                --arg d2 "www.${base_dom}" \
                --arg fh "$fwd_host" \
                --argjson fp "${web_port:-80}" \
                --argjson cid "${NPM_CERT_ID_NUM:-0}" \
                --argjson sf "${NPM_SSL_FORCED:-0}" \
                --argjson cs "${internal_block_exploits:-1}" \
                --arg ac "$adv_cfg" \
                --arg fs "$custom_docker_domain_scheme" \
                '{domain_names:[$d1,$d2],forward_host:$fh,forward_port:$fp,certificate_id:$cid,ssl_forced:$sf,npmplus_crowdsec_appsec:$cs,advanced_config:$ac,forward_scheme:$fs}')
            NPM_ADD_RESPONSE=$(curl -k -sS -m 100 -X POST -H "Content-Type: application/json; charset=UTF-8" -H "Authorization: Bearer $NPM_TOKEN" -H "cookie: __Host-Http-token=$NPM_TOKEN" -d "$NPM_PROXY_PAYLOAD" "$NPM_URL/api/nginx/proxy-hosts" || { echo "something went wrong when adding $custom_docker_domain proxy host" >&2; echo '{"error":"curl_failed"}'; })
            NPM_ADD_RESPONSE_CHECK=$(jq -r '.enabled // "no enabled entry"' <<< "$NPM_ADD_RESPONSE" || echo "jq error")
            if [[ "$NPM_ADD_RESPONSE_CHECK" == "1" || "$NPM_ADD_RESPONSE_CHECK" == "true" ]]; then
                NPM_PROXYHOSTS_ID=$(echo "$NPM_ADD_RESPONSE" | jq -r '.id')
                echo "successfully added new proxy host to NPM with domain $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID)."
                echo "proxy-hosts $NPM_PROXYHOSTS_ID" >> "$npm_resources"
            else
                echo "failed to add new proxy host domain $custom_docker_domain. debug_check:$NPM_ADD_RESPONSE_CHECK debug_resp:$NPM_ADD_RESPONSE"
            fi
        else
            echo "proxy host already exists on NPMplus for $custom_docker_domain (ID=$NPM_PROXYHOSTS_ID);"
            echo "skipped proxy host modification for $custom_docker_domain (existing NPM_proxyhost_ID=$NPM_PROXYHOSTS_ID)."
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

if [[ -f "${sashi_meta_dir}/domain_ssl_update.log" && -d "${user_dir}/${contract_dir}/tls" && ! -L "${user_dir}/${contract_dir}" && ! -L "${user_dir}/${contract_dir}/tls" ]]; then
    rm -f "${user_dir}/${contract_dir}/tls/domain_ssl_update.log"
    install -m 0640 -o "$user" -g "$user" "${sashi_meta_dir}/domain_ssl_update.log" "${user_dir}/${contract_dir}/tls/domain_ssl_update.log" 2>/dev/null || true
fi

echo "............."
EOF_SSL_SCRIPT
        sed -i "3s|^version=.*|version=\"${version}\"|" /etc/sashimono/domain_ssl_update.sh
        chmod 0700 /etc/sashimono/domain_ssl_update.sh
    fi

    if [[ -n "$custom_docker_subdomain" ]]; then
        custom_docker_domain="$custom_docker_subdomain.${EVERNODE_HOSTNAME#*.}"
        echo "subdomain request detected, assigning domain as $custom_docker_domain"
    fi
    if [[ -z "$custom_docker_domain" ]]; then
        instance_slot=${user_port: -1}
        custom_docker_domain="${EVERNODE_HOSTNAME%%.*}-${instance_slot}.${EVERNODE_HOSTNAME#*.}"
        custom_docker_subdomain="${custom_docker_domain%%.*}"
        echo "no custom domain settings found, setting up a default route of, $custom_docker_domain"
    fi
else
    echo "this evernode does not have NPMplus/proxy functions."
    custom_docker_domain="not.available.on.this.node"
fi

# Write root-owned env.vars (passed to docker --env-file by hp_manager.cpp).
# Note: docker --env-file reads literal KEY=VALUE without shell quote stripping or expansion.
cat > "$sashi_meta_dir/env.vars" <<EOF
IMAGE_DIGEST=$(cut -d'@' -f2 "${img_local_tar_path}.image_digest" 2>/dev/null || true)
HOST_DOMAIN_ADDRESS=$EVERNODE_HOSTNAME
XAHAU_NODE=https://xahau.local
CUSTOM_DOMAIN_ADDRESS=$custom_docker_domain
INSTANCE_PUBKEY=$owner_pubkey
RAM_QUOTA=$((memory / 1024 / 1024))GB
RAM_QUOTA_BYTES=$((memory * 1024))
DISK_QUOTA=$((disk / 1024 / 1024))GB
DISK_QUOTA_BYTES=$((disk * 1024))
EXTERNAL_PEER_PORT=$peer_port
INTERNAL_PEER_PORT=$internal_peer_port
EXTERNAL_USER_PORT=$user_port
INTERNAL_USER_PORT=$internal_user_port
EXTERNAL_GPTCP1_PORT=$gp_tcp_port_start
INTERNAL_GPTCP1_PORT=$internal_gptcp1_port
EXTERNAL_GPUDP1_PORT=$gp_udp_port_start
INTERNAL_GPUDP1_PORT=$internal_gpudp1_port
EXTERNAL_GPTCP2_PORT=$((gp_tcp_port_start + 1))
INTERNAL_GPTCP2_PORT=$internal_gptcp2_port
EXTERNAL_GPUDP2_PORT=$((gp_udp_port_start + 1))
INTERNAL_GPUDP2_PORT=$internal_gpudp2_port
PROXY_BLOCK_EXPLOITS=$internal_block_exploits
INTERNAL_SECURITY_LEVEL=$internal_security
INTERNAL_SWARMUNLOCK_API=$internal_security_api
EOF
if [[ "$internal_env_count" -ge 1 ]]; then
    for ((env_count = 1; env_count <= internal_env_count; env_count++)); do
        env_key_name="internal_env${env_count}_key"
        if [ -n "${!env_key_name:-}" ]; then
            env_value_name="internal_env${env_count}_value"
            echo "${!env_key_name}=${!env_value_name}" >> "$sashi_meta_dir/env.vars"
        fi
    done
fi
chmod 0644 "$sashi_meta_dir/env.vars"

# Root-owned atomic quota updater for /contract/env.vars (symlink-safe; supports both grpquota and usrquota).
cat > "$sashi_meta_dir/env_vars_update.sh" <<EOF_ENV_UPD
#!/bin/bash
disk_used_kb=\$(quota -g -w "$user" 2>/dev/null | awk 'NR == 3 {sub(/\*\$/, "", \$2); print \$2}')
if [[ ! "\$disk_used_kb" =~ ^[0-9]+\$ ]] || [ "\$disk_used_kb" -eq 0 ]; then
    u_kb=\$(quota -u -w "$user" 2>/dev/null | awk 'NR == 3 {sub(/\*\$/, "", \$2); print \$2}')
    [[ "\$u_kb" =~ ^[0-9]+\$ ]] && disk_used_kb="\$u_kb"
fi
[[ "\$disk_used_kb" =~ ^[0-9]+\$ ]] || disk_used_kb=0
[ -L "$user_dir/$contract_dir" ] && exit 1
[ -L "$user_dir/$contract_dir/env.vars" ] && exit 1
[ -d "$user_dir/$contract_dir" ] || exit 0
tmp_file=\$(mktemp "$sashi_meta_dir/env.vars.XXXXXX") || exit 1
{
    cat "$sashi_meta_dir/env.vars" &&
        echo "DISK_USED_BYTES=\$((disk_used_kb * 1024))" &&
        echo "DISK_FREE_BYTES=\$((($disk - disk_used_kb) * 1024))"
} >"\$tmp_file" && chmod 0644 "\$tmp_file" && chown "$user:$user" "\$tmp_file" && mv -fT "\$tmp_file" "$user_dir/$contract_dir/env.vars"
rm -f "\$tmp_file"
EOF_ENV_UPD
chmod 0700 "$sashi_meta_dir/env_vars_update.sh"

# Initialize Docker Swarm, seal --autolock unlock key, and create placeholder secrets BEFORE sagent creates the service
# (direct 1st-boot Swarm creation via container.cfg — eliminates throwaway container & docker_recreate.sh!).
container_mode="container"
cap_add_arr=()
secrets_arr=()
volumes_arr=()
devices_arr=()
extra_hosts_arr=()
cmd_args_arr=()

# Host mappings (shared local nodes + blocking direct access to host's Xahau node)
if [[ "$(echo "$EVRPANEL_JSON" | jq -r '.shareXahauNode // empty' 2>/dev/null)" == "true" && -n "$proxy_ip" ]]; then
    extra_hosts_arr+=("xahau.local:${proxy_ip#*//}")
fi
if [[ "$(echo "$EVRPANEL_JSON" | jq -r '.shareXRPLNode // empty' 2>/dev/null)" == "true" && -n "$proxy_ip" ]]; then
    extra_hosts_arr+=("xrpl.local:${proxy_ip#*//}")
fi
custom_host_dom=$(echo "$EVRPANEL_JSON" | jq -r '.customHostDomain // empty' 2>/dev/null || true)
if [[ "$(echo "$EVRPANEL_JSON" | jq -r '.shareCustomHost // empty' 2>/dev/null)" == "true" && -n "$custom_host_dom" && -n "$proxy_ip" ]]; then
    extra_hosts_arr+=("${custom_host_dom}:${proxy_ip#*//}")
fi
if [[ -n "$XAHAU_NODE" && ! "$XAHAU_NODE" =~ ^([0-9]+\.){3}[0-9]+$ ]]; then
    extra_hosts_arr+=("${XAHAU_NODE}:0.0.0.0")
fi

# Custom command array (when --contract--<custom> was passed, other than "true"/"false")
if [[ -n "$internal_run_contract" && "$internal_run_contract" != "run /contract" && "$internal_run_contract" != "false" ]]; then
    read -r -a cmd_args_arr <<< "$internal_run_contract"
fi

if [[ "$custom_docker_settings" == "true" ]]; then
    container_mode="swarm"
    cap_add_arr+=("NET_ADMIN")
    volumes_arr+=("home:/home")
    if [[ "$internal_vol_count" -ge 1 ]]; then
        vol_idx=1
        for vol in ${internal_vol_values[@]+"${internal_vol_values[@]}"}; do
            if [[ "$vol" != "home" && "$vol" != "contract" ]]; then
                volumes_arr+=("vol${vol_idx}:/${vol}")
            fi
            vol_idx=$((vol_idx + 1))
        done
    fi

    echo "Docker Swarm mode enabled: initializing Swarm and secrets for direct 1st-boot service creation..."

    if [[ "$internal_security" == "mid" || "$internal_security" == "high" ]]; then
        if ! python3 -c "import nacl" 2>/dev/null; then
            echo "missing dependency python3-nacl, installing..."
            DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall python3-nacl && echo "python3 nacl dependency installed" || echo "failed to install nacl dependency"
        fi
        if ! python3 -c "import cryptography" 2>/dev/null; then
            echo "missing dependency python3-cryptography, installing..."
            DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall python3-cryptography && echo "python3 cryptography dependency installed" || echo "failed to install cryptography dependency"
        fi

        _api_enabled="false"
        _api_pubkey=""
        _api_url=""
        _api_container=""
        if [[ "$internal_security" == "mid" ]]; then
            _api_pubkey=$(curl -s -m 25 "$internal_security_api" | jq -r '.' 2>/dev/null || true)
            if [[ "$_api_pubkey" == *"BEGIN PUBLIC KEY"* ]]; then
                _api_enabled="true"
                _api_url="$internal_security_api"
                _api_container="$contract_dir"
                echo "✅ [INFO] fetched API public key from $_api_url" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
            else
                echo "❌ [ERROR] could not fetch valid public key from $internal_security_api" | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
            fi
        else
            echo "❌ [INFO] not setting up API unlocking, as security set to $internal_security." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
        fi

        # Capture swarm --autolock key inside hardened python process (mlockall + PR_SET_DUMPABLE=0) as $user
        sudo -H -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" DOCKER_HOST="$dockerd_socket" python3 - \
            "${owner_pubkey:2}" \
            "$_api_enabled" \
            "$_api_pubkey" \
            "$_api_url" \
            "$_api_container" \
            "${user_dir}/.local/share/docker/swarm/certificates" \
            "$docker_bin" \
            "$user_dir" \
        <<'PYEOF' || rollback "SWARM_INIT_ERR"
import sys, os, re, base64, subprocess, ctypes
from nacl.bindings import crypto_sign_ed25519_pk_to_curve25519, crypto_box_seal

instance_pub_hex, api_enabled, api_pubkey_pem, api_url, api_container, cert_dir, docker_bin, user_dir = sys.argv[1:9]
log_path = f"{user_dir}/.local/lib/docker/plugins/authz/authz.log"
def log(msg):
    print(msg, file=sys.stderr)
    open(log_path, "a").write(msg + "\n")
def zero(ba):
    ctypes.memset((ctypes.c_char * len(ba)).from_buffer(ba), 0, len(ba))

def security_precheck():
    try:
        status = open("/proc/self/status").read()
        tracer_pid = next((line.split(":")[1].strip() for line in status.splitlines() if line.startswith("TracerPid:")), "0")
        if tracer_pid != "0":
            log(f"❌ [SECURITY] process is being traced (TracerPid={tracer_pid}); aborting"); return False
    except Exception as e: log(f"❌ [SECURITY] could not read /proc/self/status: {e}"); return False

    if os.environ.get("LD_PRELOAD"):
        log(f"❌ [SECURITY] LD_PRELOAD is set ({os.environ['LD_PRELOAD']}); aborting"); return False

    if os.path.exists("/etc/ld.so.preload") and os.path.getsize("/etc/ld.so.preload") > 0:
        log("❌ [SECURITY] /etc/ld.so.preload is non-empty; aborting"); return False

    dumpable = libc.prctl(3, 0, 0, 0, 0)
    if dumpable != 0:
        log(f"❌ [SECURITY] process is still dumpable (prctl returned {dumpable}); aborting"); return False

    return True

libc = ctypes.CDLL("libc.so.6")
libc.mlockall(3)
ret = libc.prctl(4, 0, 0, 0, 0)
if ret != 0:
    log("❌ [SECURITY] failed to set PR_SET_DUMPABLE"); sys.exit(1)
if not security_precheck():
    log("❌ [SECURITY] failed security pre-checks"); sys.exit(1)

try:
    docker_init = bytearray(subprocess.run([f"{docker_bin}/docker", "swarm", "init", "--autolock"], capture_output=True).stdout)
except Exception:
    log("❌ [ERROR] failed to execute docker swarm init."); sys.exit(1)
match = re.search(rb'(SWMKEY-1-\S+)', docker_init)
if not match:
    log("❌ [ERROR] could not parse swarm key"); sys.exit(1)
swm_key = bytearray(match.group(1))
zero(docker_init); del docker_init, match

try:
    if len(instance_pub_hex) == 64:
        ct = crypto_box_seal(bytes(swm_key), crypto_sign_ed25519_pk_to_curve25519(bytes.fromhex(instance_pub_hex)))
        open(f"{cert_dir}/swmkey_instanceKey.txt", "w").write(base64.b64encode(ct).decode())
        log("✅ [INFO] swarm key encrypted with instance public key, ready for manual unlock.")
    else:
        log(f"❌ [ERROR] invalid instance_pub_hex length ({len(instance_pub_hex)})")
except Exception:
    log("❌ [ERROR] instance key encryption failed.")

if api_enabled == "true":
    try:
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import padding
        ct2 = serialization.load_pem_public_key(api_pubkey_pem.encode()).encrypt(bytes(swm_key), padding.OAEP(mgf=padding.MGF1(hashes.SHA256()), algorithm=hashes.SHA256(), label=None))
        open(f"{cert_dir}/swmkey_apiKey.txt",       "w").write(base64.b64encode(ct2).decode())
        open(f"{cert_dir}/swmkey_apiAddress.txt",   "w").write(api_url)
        open(f"{cert_dir}/swmkey_apiContainer.txt", "w").write(api_container)
        log(f"✅ [INFO] swarm key encrypted with API public key from {api_url}, ready to auto unlock.")
    except Exception:
        log("❌ [ERROR] API key encryption failed.")
zero(swm_key)
PYEOF
        if [[ ! -f "${user_dir}/.local/share/docker/swarm/certificates/swmkey_instanceKey.txt" ]]; then
            echo "❌ [ERROR] swarm key encryption failed, instance key file missing." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
        fi
    else
        echo "❌ [INFO] starting docker swarm (enables secrets), --autolock disabled on low security." | tee -a "$user_dir/.local/lib/docker/plugins/authz/authz.log" >&2
        sudo -H -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" DOCKER_HOST="$dockerd_socket" "$docker_bin/docker" swarm init || rollback "SWARM_INIT_ERR"
    fi

    # Create placeholder Swarm secrets before sagent creates the service
    for sec_name in ${internal_sec_values[@]+"${internal_sec_values[@]}"}; do
        if [[ -n "$sec_name" ]]; then
            secrets_arr+=("$sec_name")
            printf "%s" "placeholder-only" | sudo -H -u "$user" XDG_RUNTIME_DIR="$user_runtime_dir" DOCKER_HOST="$dockerd_socket" "$docker_bin/docker" secret create "$sec_name" - || true
            echo "secret ${sec_name} created and placeholder added."
        fi
    done
else
    # Standalone container mode (--swarm--false or reputation image)
    if [[ "$internal_dev_count" -ge 1 ]]; then
        for dev in ${internal_dev_values[@]+"${internal_dev_values[@]}"}; do
            [[ -n "$dev" ]] && devices_arr+=("/dev/${dev#/dev/}")
        done
    fi
    if [[ "$internal_vol_count" -ge 1 ]]; then
        vol_idx=1
        for vol in ${internal_vol_values[@]+"${internal_vol_values[@]}"}; do
            if [[ "$vol" != "home" && "$vol" != "contract" ]]; then
                volumes_arr+=("vol${vol_idx}:/${vol}")
            fi
            vol_idx=$((vol_idx + 1))
        done
    fi
fi

# Build JSON arrays safely for root-owned /etc/sashimono/users/<user>/container.cfg
to_json_array() {
    if [ "$#" -eq 0 ]; then
        echo "[]"
    else
        printf '%s\n' "$@" | jq -R . | jq -s .
    fi
}

cap_add_json=$(to_json_array ${cap_add_arr[@]+"${cap_add_arr[@]}"})
extra_hosts_json=$(to_json_array ${extra_hosts_arr[@]+"${extra_hosts_arr[@]}"})
devices_json=$(to_json_array ${devices_arr[@]+"${devices_arr[@]}"})
secrets_json=$(to_json_array ${secrets_arr[@]+"${secrets_arr[@]}"})
volumes_json=$(to_json_array ${volumes_arr[@]+"${volumes_arr[@]}"})
command_json=$(to_json_array ${cmd_args_arr[@]+"${cmd_args_arr[@]}"})

# Write complete root-owned container.cfg so hp_manager.cpp boots the final container/Swarm service on the 1st try.
jq -n \
    --arg mode "$container_mode" \
    --arg image "$docker_pull_image" \
    --argjson peer_port "$internal_peer_port" \
    --argjson user_port "$internal_user_port" \
    --argjson gp_tcp_port_1 "$internal_gptcp1_port" \
    --argjson gp_tcp_port_2 "$internal_gptcp2_port" \
    --argjson gp_udp_port_1 "$internal_gpudp1_port" \
    --argjson gp_udp_port_2 "$internal_gpudp2_port" \
    --argjson run_contract "$run_contract_bool" \
    --argjson read_only "$internal_readonly" \
    --argjson cap_add "$cap_add_json" \
    --argjson extra_hosts "$extra_hosts_json" \
    --argjson devices "$devices_json" \
    --argjson secrets "$secrets_json" \
    --argjson volumes "$volumes_json" \
    --argjson command "$command_json" \
    '{mode:$mode,image:$image,peer_port:$peer_port,user_port:$user_port,gp_tcp_port_1:$gp_tcp_port_1,gp_tcp_port_2:$gp_tcp_port_2,gp_udp_port_1:$gp_udp_port_1,gp_udp_port_2:$gp_udp_port_2,run_contract:$run_contract,read_only:$read_only,cap_add:$cap_add,extra_hosts:$extra_hosts,devices:$devices,secrets:$secrets,volumes:$volumes,entrypoint:"",command:$command}' \
    > "$sashi_meta_dir/container.cfg"
chmod 0644 "$sashi_meta_dir/container.cfg"
echo "Wrote complete 1st-boot container.cfg (mode=$container_mode, image=$docker_pull_image)."

# Root-owned instance setup script started once by hp_manager.cpp (start_instance_setup) after create_container succeeds.
# Only writes /contract/env.vars, installs /etc/cron.d/sashi-<user>, and runs domain_ssl_update.sh (zero container recreate!).
cat > "$sashi_meta_dir/setup_on_create.sh" <<EOF_SETUP
#!/bin/bash
# Fallback only if owner_pubkey was not passed on CLI
if [[ ! -s "${sashi_meta_dir}/instance_publickey" ]]; then
    jq -r '.contract.bin_args | select( . != null )' "${user_dir}/${contract_dir}/cfg/hp.cfg" > "${sashi_meta_dir}/instance_publickey" 2>/dev/null || true
    chmod 0644 "${sashi_meta_dir}/instance_publickey"
fi
/bin/bash "${sashi_meta_dir}/env_vars_update.sh" || true

# Install root-owned /etc/cron.d/sashi-${user} (15-min quota updater + 4-day root SSL renewal).
cat > "/etc/cron.d/sashi-${user}" <<'EOF_CRON'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
*/15 * * * * root /bin/bash ${sashi_meta_dir}/env_vars_update.sh >/dev/null 2>&1
EOF_CRON
if [[ "${TLS_TYPE}" == "NPMplus" ]] && [[ "${is_reputation_image}" != "true" ]]; then
    echo '0 0 */4 * * root sleep \$((RANDOM \% 3600)); /etc/sashimono/domain_ssl_update.sh ${user} >> ${sashi_meta_dir}/domain_ssl_update.log 2>&1' >> "/etc/cron.d/sashi-${user}"
fi
chmod 0644 "/etc/cron.d/sashi-${user}"

# Configure custom domain / SSL via root-owned domain_ssl_update.sh (if NPMplus enabled and not reputation).
if [[ "${TLS_TYPE}" == "NPMplus" ]] && [[ "${is_reputation_image}" != "true" ]]; then
    /etc/sashimono/domain_ssl_update.sh "${user}" >> "${sashi_meta_dir}/domain_ssl_update.log" 2>&1 || true
fi
EOF_SETUP
chmod 0700 "$sashi_meta_dir/setup_on_create.sh"

# Install root-owned oneshot unit; started by hp_manager.cpp (start_instance_setup) after create_container succeeds.
# Not enabled, so it does not re-run at boot.
cat > "/etc/systemd/system/sashi-setup-${user}.service" <<EOF_UNIT
[Unit]
Description=Sashimono Root Instance Setup for ${user}

[Service]
Type=oneshot
ExecStart=/bin/bash ${sashi_meta_dir}/setup_on_create.sh
SuccessExitStatus=0 143
EOF_UNIT
systemctl daemon-reload

cat >> "$cleanup_script" <<EOF_CLEANUP_TAIL
systemctl stop "sashi-setup-${user}.service" 2>/dev/null || true
rm -f "/etc/systemd/system/sashi-setup-${user}.service"
systemctl daemon-reload
rm -f "/etc/cron.d/sashi-${user}"
crontab -u "${user}" -r 2>/dev/null || true
nft delete table inet "docker_filter_${user_id}" 2>/dev/null || true
nft delete table ip "docker_filter_${user_id}" 2>/dev/null || true
nft delete table ip6 "docker_filter_${user_id}" 2>/dev/null || true
cat "${sashi_meta_dir}/domain_ssl_update.log" >> /root/domain_ssl_update.log 2>/dev/null || true
sed -i "/^${user} /d" /etc/security/limits.conf
EOF_CLEANUP_TAIL
chmod 0700 "$cleanup_script"

echo "$user_id,$user,$dockerd_socket,INST_SUC"
exit 0
