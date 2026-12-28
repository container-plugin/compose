#!/bin/sh
set -eu

binary=${1-}
token=$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-8)
project="cc-netopts-$token"
network="${project}_lan"
subnet="10.$((0x$(printf '%s' "$token" | cut -c1-2))).$((0x$(printf '%s' "$token" | cut -c3-4)))"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

compose() {
    if [ -n "$binary" ]; then
        "$binary" -p "$project" -f "$work/compose.yaml" "$@"
    else
        container compose -p "$project" -f "$work/compose.yaml" "$@"
    fi
}
cleanup() {
    compose down --remove-orphans --timeout 2 || :
    rm -rf "$work"
}
fail() { printf '%s\n' "$*" >&2; exit 1; }

cat >"$work/compose.yaml" <<YAML
services:
  app:
    image: alpine:3.23
    hostname: $project-app-1
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    ports: ['80']
    mac_address: '02-42-AC-11-00-02'
    sysctls:
      net.core.somaxconn: 1408
      net.ipv4.conf.all.rp_filter: 2
      net.ipv4.conf.all.src_valid_mark: 1
      net.ipv4.conf.default.rp_filter: 2
      net.ipv4.conf.default.src_valid_mark: 1
      net.ipv4.ip_default_ttl: 60
      net.ipv4.ip_forward: 1
      net.ipv4.tcp_abort_on_overflow: 1
      net.ipv4.tcp_dsack: 0
      net.ipv4.tcp_early_retrans: 2
      net.ipv4.tcp_ecn: 1
      net.ipv4.tcp_ecn_fallback: 0
      net.ipv4.tcp_fastopen: 3
      net.ipv4.tcp_frto: 1
      net.ipv4.tcp_max_orphans: 4096
      net.ipv4.tcp_max_reordering: 256
      net.ipv4.tcp_moderate_rcvbuf: 0
      net.ipv4.tcp_no_metrics_save: 1
      net.ipv4.tcp_orphan_retries: 7
      net.ipv4.tcp_reordering: 4
      net.ipv4.tcp_retries1: 4
      net.ipv4.tcp_rfc1337: 1
      net.ipv4.tcp_sack: 0
      net.ipv4.tcp_syncookies: 2
      net.ipv4.tcp_timestamps: 2
      net.ipv4.tcp_window_scaling: 0
      net.ipv4.tcp_keepalive_time: 3666
      net.ipv4.tcp_keepalive_intvl: 38
      net.ipv4.tcp_keepalive_probes: 6
      net.ipv4.tcp_fin_timeout: 48
      net.ipv4.tcp_max_syn_backlog: 2048
      net.ipv4.tcp_syn_retries: 5
      net.ipv4.tcp_synack_retries: 4
      net.ipv4.tcp_retries2: 12
      net.ipv4.tcp_slow_start_after_idle: 0
      net.ipv4.tcp_tw_reuse: 1
      net.ipv4.tcp_notsent_lowat: 65536
      net.ipv4.tcp_mtu_probing: 1
      net.ipv4.tcp_base_mss: 1400
      net.ipv4.tcp_max_tw_buckets: 16384
      net.ipv4.udp_rmem_min: 8192
      net.ipv4.udp_wmem_min: 8192
      net.ipv4.ip_unprivileged_port_start: 0
      net.ipv4.ip_local_port_range: '512 61999'
      fs.mqueue.msg_default: 8
      fs.mqueue.msg_max: 20
      fs.mqueue.msgsize_default: 4096
      fs.mqueue.msgsize_max: 16384
      fs.mqueue.queues_max: 512
      kernel.msgmax: 16384
      kernel.msgmnb: 32768
      kernel.msgmni: 2048
      kernel.sem: '250 32000 32 128'
      kernel.shm_rmid_forced: 1
      kernel.shmall: 524288
      kernel.shmmax: 268435456
      kernel.shmmni: 2048
      net.core.optmem_max: 65536
      net.core.tstamp_allow_data: 0
      net.core.txrehash: 0
      net.ipv4.ip_nonlocal_bind: 1
      net.ipv4.tcp_congestion_control: reno
      net.ipv4.tcp_rmem: '4096 131072 4194304'
      net.ipv4.tcp_wmem: '4096 16384 2097152'
      net.ipv6.bindv6only: 1
      net.ipv6.conf.all.accept_dad: 2
      net.ipv6.conf.all.disable_ipv6: 0
      net.ipv6.conf.all.forwarding: 1
      net.ipv6.conf.default.accept_dad: 2
      net.ipv6.conf.default.accept_ra: 2
      net.ipv6.conf.default.accept_redirects: 0
      net.ipv6.conf.default.autoconf: 0
      net.ipv6.conf.default.disable_ipv6: 0
      net.ipv6.conf.default.forwarding: 1
      net.ipv6.conf.default.hop_limit: 48
      net.ipv6.ip_nonlocal_bind: 1
    networks:
      lan:
        mac_address: '02:42:ac:11:00:02'
        priority: 10
      admin:
        driver_opts:
          com.docker.network.endpoint.ifname: eth2
      data:
        interface_name: eth1
  disconnected:
    image: alpine:3.23
    mem_limit: 256m
    network_mode: none
    sysctls: [net.core.somaxconn=8192]
    dns: [127.0.0.1]
    dns_opt: ['ndots:1']
    dns_search: [example.test]
networks:
  admin:
    driver_opts:
      com.docker.network.driver.mtu: '1350'
  data:
    internal: true
    driver_opts:
      com.docker.network.driver.mtu: '1450'
  lan:
    enable_ipv6: false
    driver_opts:
      com.docker.network.driver.mtu: '1400'
      com.docker.network.bridge.host_binding_ipv4: '127.0.0.1'
    ipam:
      config:
        - subnet: $subnet.0/24
          gateway: $subnet.1
YAML

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
compose up -d app
[ "$(compose exec -T app hostname)" = "$project-app-1" ] || fail "Incorrect guest hostname"
container inspect "$project-app-1" | jq -e '
    .[0].configuration.publishedPorts
    | length == 1 and .[0].hostAddress == "127.0.0.1" and .[0].hostPort > 0
' >/dev/null
container network inspect "$network" | jq -e --arg subnet "$subnet.0/24" --arg gateway "$subnet.1" '
    .[0].status | .ipv4Subnet == $subnet and .ipv4Gateway == $gateway
' >/dev/null
[ "$(compose exec -T app cat /sys/class/net/eth0/mtu)" = 1400 ] || fail "Incorrect guest MTU"
[ "$(compose exec -T app cat /sys/class/net/eth1/mtu)" = 1450 ] || fail "Incorrect data interface"
[ "$(compose exec -T app cat /sys/class/net/eth2/mtu)" = 1350 ] || fail "Incorrect admin interface"
[ "$(compose exec -T app cat /sys/class/net/eth0/address)" = "02:42:ac:11:00:02" ] ||
    fail "Incorrect guest MAC address"
[ "$(compose exec -T app ip route show default | awk '$1 == "default" { print $3; exit }')" = "$subnet.1" ] ||
    fail "Incorrect guest gateway"
compose config --format json | jq -r '.services.app.sysctls | to_entries | sort_by(.key)[] | "\(.key) \(.value)"' >"$work/sysctls"
test "$(wc -l <"$work/sysctls")" -eq 76
compose exec -T app sh -ec '
    while read -r key value; do
        actual=$(tr "\t" " " <"/proc/sys/$(echo "$key" | tr . /)")
        test "$actual" = "$value" || { echo "$key expected $value, got $actual" >&2; exit 1; }
    done
' <"$work/sysctls"

compose run --rm -T --no-deps disconnected sh -ec '
    test "$(cat /proc/sys/net/core/somaxconn)" = 8192
    test "$(ls /sys/class/net)" = lo
    grep -Fx "nameserver 127.0.0.1" /etc/resolv.conf
    grep -Fx "options ndots:1" /etc/resolv.conf
    grep -Fx "search example.test" /etc/resolv.conf
'
printf 'Native networking option checks passed for %s\n' "$project"
