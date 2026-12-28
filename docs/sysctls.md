# Linux guest sysctls

Use a service's `sysctls` mapping to set kernel parameters before the service starts.
The plugin supports the keys below with Apple Container 1.8.0's Linux runtime.
The guest kernel must also support the requested value.
These settings affect the service VM.

```yaml
services:
  app:
    image: alpine:3.23
    sysctls:
      net.core.somaxconn: 2048
      net.ipv4.ip_local_port_range: "20000 60999"
      net.ipv4.tcp_keepalive_time: 600
```

Use decimal integers without signs or leading zeros.
Ranges include both endpoints.
Separate multiple values with spaces.
Read a setting with `container compose exec -T app cat /proc/sys/net/core/somaxconn`.

## Message queues and shared memory

| Key | Accepted value |
| --- | --- |
| `fs.mqueue.msg_default`, `fs.mqueue.msg_max` | 1 to 65536 |
| `fs.mqueue.msgsize_default`, `fs.mqueue.msgsize_max` | 128 to 16777216 |
| `fs.mqueue.queues_max`, `kernel.msgmax`, `kernel.msgmnb` | 0 to 2147483647 |
| `kernel.msgmni`, `kernel.shmmni` | 0 to 32768 |
| `kernel.sem` | Four integers, each of the first three from 0 to 2147483647 and the last from 0 to 32768 |
| `kernel.shm_rmid_forced` | 0 or 1 |
| `kernel.shmall`, `kernel.shmmax` | 0 to 18446744073709551615 |

## Sockets and IPv4

| Key | Accepted value |
| --- | --- |
| `net.core.optmem_max`, `net.core.somaxconn` | 0 to 2147483647 |
| `net.core.tstamp_allow_data`, `net.core.txrehash` | 0 or 1 |
| `net.ipv4.conf.all.rp_filter`, `net.ipv4.conf.default.rp_filter` | 0 to 2 |
| `net.ipv4.conf.all.src_valid_mark`, `net.ipv4.conf.default.src_valid_mark` | 0 or 1 |
| `net.ipv4.ip_default_ttl` | 1 to 255 |
| `net.ipv4.ip_forward`, `net.ipv4.ip_nonlocal_bind` | 0 or 1 |
| `net.ipv4.ip_local_port_range` | Two ports in ascending order from 1 to 65535 |
| `net.ipv4.ip_unprivileged_port_start` | 0 to 65535 |
| `net.ipv4.tcp_abort_on_overflow`, `net.ipv4.tcp_dsack`, `net.ipv4.tcp_ecn_fallback` | 0 or 1 |
| `net.ipv4.tcp_base_mss` | 1 to 65535 |
| `net.ipv4.tcp_congestion_control` | Kernel algorithm name of 1 to 15 ASCII letters, digits, or underscores |
| `net.ipv4.tcp_early_retrans` | 0 to 4 |
| `net.ipv4.tcp_ecn`, `net.ipv4.tcp_frto`, `net.ipv4.tcp_mtu_probing` | 0 to 2 |
| `net.ipv4.tcp_fastopen` | 0 to 3 |
| `net.ipv4.tcp_fin_timeout` | 0 to 32767 |
| `net.ipv4.tcp_keepalive_intvl`, `net.ipv4.tcp_keepalive_time` | 1 to 32767 |
| `net.ipv4.tcp_keepalive_probes`, `net.ipv4.tcp_syn_retries` | 1 to 127 |
| `net.ipv4.tcp_max_orphans`, `net.ipv4.tcp_max_syn_backlog`, `net.ipv4.tcp_max_tw_buckets` | 0 to 2147483647 |
| `net.ipv4.tcp_max_reordering` | 1 to 5000 |
| `net.ipv4.tcp_moderate_rcvbuf`, `net.ipv4.tcp_no_metrics_save`, `net.ipv4.tcp_rfc1337` | 0 or 1 |
| `net.ipv4.tcp_notsent_lowat` | 0 to 4294967295 |
| `net.ipv4.tcp_orphan_retries`, `net.ipv4.tcp_retries1`, `net.ipv4.tcp_retries2` | 0 to 255 |
| `net.ipv4.tcp_reordering` | 1 to 100 |
| `net.ipv4.tcp_rmem` | Three integers in ascending order from 4096 to 2147483647 |
| `net.ipv4.tcp_sack`, `net.ipv4.tcp_slow_start_after_idle`, `net.ipv4.tcp_window_scaling` | 0 or 1 |
| `net.ipv4.tcp_synack_retries` | 0 to 127 |
| `net.ipv4.tcp_syncookies`, `net.ipv4.tcp_timestamps`, `net.ipv4.tcp_tw_reuse` | 0 to 2 |
| `net.ipv4.tcp_wmem` | Three integers in ascending order from 1 to 2147483647 |
| `net.ipv4.udp_rmem_min`, `net.ipv4.udp_wmem_min` | 1 to 2147483647 |

The unprivileged port threshold must be at most the first local port.
When either value is absent, the plugin checks against a threshold of 1024 or a first local port of 32768.

## IPv6

| Key | Accepted value |
| --- | --- |
| `net.ipv6.bindv6only`, `net.ipv6.ip_nonlocal_bind` | 0 or 1 |
| `net.ipv6.conf.all.accept_dad`, `net.ipv6.conf.default.accept_dad`, `net.ipv6.conf.default.accept_ra` | 0 to 2 |
| `net.ipv6.conf.all.disable_ipv6`, `net.ipv6.conf.default.disable_ipv6` | 0 or 1 |
| `net.ipv6.conf.all.forwarding`, `net.ipv6.conf.default.forwarding` | 0 or 1 |
| `net.ipv6.conf.default.accept_redirects`, `net.ipv6.conf.default.autoconf` | 0 or 1 |
| `net.ipv6.conf.default.hop_limit` | 1 to 255 |

For `disable_ipv6` and `forwarding`, set `all` and `default` to the same value if you supply both.
These controls do not provide [routed IPv6 on Apple Container 1.8.0](compatibility.md#networks-and-storage).
