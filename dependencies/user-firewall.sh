#!/bin/bash
# Apply the nftables firewall rules for the given Sashimono user, or for all Sashimono users if no user is given.
# Blocks the instance's traffic to the host, the LAN, private networks, cloud metadata and multicast (for IPv4 and IPv6).
# Replies to inbound connections, DNS, and the instance/web ports on the host's own addresses are allowed.
# Proxy / NPMplus hardening:
#   - Blocks NPMplus admin port (:81) and SSH (:22) on proxy_ip (domain_ssl_update.sh runs as root)
#   - Allows only HTTP/HTTPS (80, 443 TCP + 443 UDP) to proxy_ip (for xahau.local / xrpl.local / proxied web services)
#   - Applies dscp_steer / dscp_ct egress steering to proxy_mac when behind a LAN proxy

datadir="${1:-}"
target_user="${2:-}"
if [ -z "$datadir" ]; then
    echo "Invalid arguments."
    echo "Expected: user-firewall.sh <sashimono data dir> [user]"
    exit 1
fi

saconfig="$datadir/sa.cfg"
if [ ! -f "$saconfig" ]; then
    echo "Config file does not exist: $saconfig"
    echo "Run \"sagent new $datadir\" command."
    exit 1
fi
mbxrplconfig="$datadir/mb-xrpl/mb-xrpl.cfg"

# Read config values
max_instance_count=$(jq -r '.system.max_instance_count // empty' "$saconfig")
init_peer_port=$(jq -r '.hp.init_peer_port // empty' "$saconfig")
init_user_port=$(jq -r '.hp.init_user_port // empty' "$saconfig")
init_gp_tcp_port=$(jq -r '.hp.init_gp_tcp_port // empty' "$saconfig")
init_gp_udp_port=$(jq -r '.hp.init_gp_udp_port // empty' "$saconfig")
evernode_hostname=$(jq -r '.hp.host_address // empty' "$saconfig")
gp_tcp_port_count=2
gp_udp_port_count=2

if [ -z "$max_instance_count" ] || ! [[ "$max_instance_count" =~ ^[0-9]+$ ]] || [ "$max_instance_count" -le 0 ]; then
    echo "max_instance_count cannot be empty or invalid."
    exit 1
fi

prefix="sashi"
users=${target_user:-$(cut -d: -f1 /etc/passwd | grep "^$prefix" | sort)}
readarray -t userarr <<<"$users"
validusers=()
for u in "${userarr[@]}"; do
    [ -z "$u" ] && continue
    [ ${#u} -lt 10 ] || [ ${#u} -gt 32 ] || [[ ! "$u" =~ ^${prefix}[0-9]+$ ]] && continue
    validusers+=("$u")
done
if [ -n "$target_user" ] && [ ${#validusers[@]} -eq 0 ]; then
    echo "Invalid user '$target_user'."
    exit 1
fi

# Prints a port range of the given start port and port count.
function port_range() {
    [ "$2" -gt 1 ] && echo "$1-$(($1 + $2 - 1))" || echo "$1"
}

# Prints the nft set elements statement of the given comma separated elements (nothing if empty).
function nft_set_elements() {
    [ -n "$1" ] && echo "elements = { $1 };"
}

host_ipv4s=$(ip -o -4 addr show scope global | awk '{sub(/\/.*/, "", $4); print $4}' | sort -u | paste -sd, -)
host_ipv6s=$(ip -o -6 addr show scope global | awk '{sub(/\/.*/, "", $4); print $4}' | sort -u | paste -sd, -)
onlink_ipv6_subnets=$(ip -6 route show | awk '$1 ~ /\// && $1 !~ /^fe80:/ && $2 == "dev" {print $1}' | sort -u | paste -sd, -)
dns_ips=$(cat /etc/resolv.conf /run/systemd/resolve/resolv.conf 2>/dev/null | awk '$1 == "nameserver" {sub(/%.*/, "", $2); print $2}' | sort -u)
dns_ipv4s=$(echo "$dns_ips" | grep -v ':' | grep -E '^[0-9.]+$' | paste -sd, -)
dns_ipv6s=$(echo "$dns_ips" | grep ':' | paste -sd, -)

host_tcp_ports="80, 443, $(port_range "$init_user_port" "$max_instance_count"), $(port_range "$init_peer_port" "$max_instance_count"), $(port_range "$init_gp_tcp_port" $((max_instance_count * gp_tcp_port_count)))"
host_udp_ports="$(port_range "$init_peer_port" "$max_instance_count"), $(port_range "$init_gp_udp_port" $((max_instance_count * gp_udp_port_count)))"

# Resolve proxy IP (only ports 80/443 allowed to tenant UIDs; NPMplus admin :81 stays blocked!)
proxy_raw=""
if [ -f "$mbxrplconfig" ]; then
    proxy_raw=$(jq -r '.proxy.ip // empty' "$mbxrplconfig" 2>/dev/null)
    if [ -z "$proxy_raw" ]; then
        npm_url=$(jq -r '.proxy.npm_url // empty' "$mbxrplconfig" 2>/dev/null)
        [ -n "$npm_url" ] && proxy_raw=$(echo "$npm_url" | awk -F[/:] '{print $4}')
    fi
fi
proxy_ipv4s=""
proxy_ipv6s=""
proxy_v4_primary=""
if [ -n "$proxy_raw" ]; then
    if [[ "$proxy_raw" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        proxy_ipv4s="$proxy_raw"
        proxy_v4_primary="$proxy_raw"
    elif [[ "$proxy_raw" == *:* ]]; then
        proxy_ipv6s="$proxy_raw"
    else
        proxy_ipv4s=$(getent ahostsv4 "$proxy_raw" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, -)
        proxy_ipv6s=$(getent ahostsv6 "$proxy_raw" 2>/dev/null | awk '$1 !~ /^::ffff:/ {print $1}' | sort -u | paste -sd, -)
        proxy_v4_primary=$(echo "$proxy_ipv4s" | cut -d',' -f1)
    fi
fi

# Apply dscp_steer / dscp_ct egress steering to proxy MAC when behind a LAN proxy (non-fatal if unreachable)
function setup_dscp_steer() {
    [ -z "$proxy_v4_primary" ] && return 0
    local local_ip public_hostname_ip iface proxy_mac nft_table dscp_mark nft_rules
    local_ip=$(hostname -I | awk '{print $1}' | xargs)
    public_hostname_ip=""
    [ -n "$evernode_hostname" ] && public_hostname_ip=$(dig +short +time=3 +tries=1 "$evernode_hostname" 2>/dev/null | head -n 1 | xargs || true)
    if [ -n "$public_hostname_ip" ] && [ "$local_ip" == "$public_hostname_ip" ]; then
        return 0
    fi

    iface=$(ip -4 route get "$proxy_v4_primary" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [ -z "$iface" ] && echo "Warning: could not resolve interface for proxy $proxy_v4_primary; dscp_steer left unchanged." && return 0

    ip neigh flush to "$proxy_v4_primary" 2>/dev/null || true
    ping -c1 -W1 "$proxy_v4_primary" >/dev/null 2>&1 || true
    proxy_mac=$(ip neigh show "$proxy_v4_primary" dev "$iface" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="lladdr"){print $(i+1); exit}}')
    if [ -z "$proxy_mac" ]; then
        echo "Warning: could not resolve MAC for proxy $proxy_v4_primary on $iface; dscp_steer left unchanged."
        return 0
    fi

    nft_table=$(nft list table netdev dscp_steer 2>/dev/null || true)
    if [[ "$nft_table" == *"$iface"* && "$nft_table" == *"$proxy_mac"* ]] && nft list table ip dscp_ct &>/dev/null; then
        return 0
    fi

    dscp_mark="7"
    nft_rules="
        add table netdev dscp_steer
        delete table netdev dscp_steer
        table netdev dscp_steer {
            chain out {
                type filter hook egress device $iface priority 0; policy accept;
                ether type ip ip dscp $dscp_mark counter ether daddr set $proxy_mac
            }
        }
        add table ip dscp_ct
        delete table ip dscp_ct
        table ip dscp_ct {
            chain pre {
                type filter hook prerouting priority mangle; policy accept;
                ip dscp $dscp_mark ct mark set $dscp_mark
            }
            chain post {
                type filter hook postrouting priority mangle; policy accept;
                ct mark $dscp_mark ip dscp set $dscp_mark
            }
        }
    "
    nft -f - <<< "$nft_rules" && echo "Applied dscp_steer ($iface -> $proxy_mac)" || echo "Warning: failed to apply dscp_steer"
}

# Replace the nftables table of the given user in a single atomic transaction.
function setup_user_firewall() {
    local user_id
    user_id=$(id -u "$1" 2>/dev/null)
    [ -z "$user_id" ] && return 1

    # Clean up any legacy separate ip/ip6 tables from pre-PR#442 installs
    nft delete table ip "docker_filter_$user_id" 2>/dev/null || true
    nft delete table ip6 "docker_filter_$user_id" 2>/dev/null || true

    nft -f - <<EOF
table inet docker_filter_$user_id
delete table inet docker_filter_$user_id
table inet docker_filter_$user_id {
    set host_ipv4 { type ipv4_addr; $(nft_set_elements "$host_ipv4s") }
    set host_ipv6 { type ipv6_addr; $(nft_set_elements "$host_ipv6s") }
    set onlink_ipv6 { type ipv6_addr; flags interval; auto-merge; $(nft_set_elements "$onlink_ipv6_subnets") }
    set dns_ipv4 { type ipv4_addr; $(nft_set_elements "$dns_ipv4s") }
    set dns_ipv6 { type ipv6_addr; $(nft_set_elements "$dns_ipv6s") }
    set proxy_ipv4 { type ipv4_addr; $(nft_set_elements "$proxy_ipv4s") }
    set proxy_ipv6 { type ipv6_addr; $(nft_set_elements "$proxy_ipv6s") }

    chain OUTPUT {
        type filter hook output priority 0; policy accept;
        meta skuid $user_id jump instance
    }

    chain instance {
        ct state established,related accept
        ip daddr @dns_ipv4 udp dport 53 accept
        ip daddr @dns_ipv4 tcp dport 53 accept
        ip6 daddr @dns_ipv6 udp dport 53 accept
        ip6 daddr @dns_ipv6 tcp dport 53 accept
        ip daddr @host_ipv4 tcp dport { $host_tcp_ports } accept
        ip daddr @host_ipv4 udp dport { $host_udp_ports } accept
        ip6 daddr @host_ipv6 tcp dport { $host_tcp_ports } accept
        ip6 daddr @host_ipv6 udp dport { $host_udp_ports } accept
        ip daddr @proxy_ipv4 tcp dport { 80, 443 } accept
        ip daddr @proxy_ipv4 udp dport 443 accept
        ip6 daddr @proxy_ipv6 tcp dport { 80, 443 } accept
        ip6 daddr @proxy_ipv6 udp dport 443 accept
        ip daddr @host_ipv4 counter reject with icmpx type admin-prohibited
        ip6 daddr @host_ipv6 counter reject with icmpx type admin-prohibited
        ip daddr { 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 255.255.255.255 } counter reject with icmpx type admin-prohibited
        ip6 daddr { fc00::/7, fe80::/10, ff00::/8 } counter reject with icmpx type admin-prohibited
        ip6 daddr @onlink_ipv6 counter reject with icmpx type admin-prohibited
    }
}
EOF
}

setup_dscp_steer || true

has_err=0
for u in "${validusers[@]}"; do
    if ! setup_user_firewall "$u"; then
        echo "Firewall configuration for $u failed."
        has_err=1
    fi
done

[ $has_err -eq 1 ] && exit 1
exit 0
