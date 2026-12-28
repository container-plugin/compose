import Foundation

enum ConfigHash {
  static func volume(_ entry: Value) throws -> String {
    var fields: Object = [
      "name": entry["name"], "driver": entry["driver"].string == nil ? "local" : entry["driver"],
    ]
    for key in ["driver_opts", "labels"] where !entry[key].object.isEmpty {
      fields[key] = entry[key]
    }
    return try digest(encode(.object(fields), path: "volumeConfig"))
  }

  static func compute(_ service: Object, environment: [String: String]) throws -> String {
    var fields = service
    if fields["build"] != nil, fields["platform"] == nil,
      let platform = environment["DOCKER_DEFAULT_PLATFORM"], !platform.isEmpty
    {
      let platforms = fields["build"]?["platforms"].strings ?? []
      guard platforms.isEmpty || platforms.contains(platform) else {
        throw ComposeError("build.platforms does not support DOCKER_DEFAULT_PLATFORM \(platform)")
      }
      fields["platform"] = .string(platform)
    }
    for key in ["build", "pull_policy", "scale", "depends_on", "profiles"] { fields[key] = nil }
    if var deploy = fields["deploy"]?.object {
      deploy["replicas"] = nil
      fields["deploy"] = .object(deploy)
    }
    return try digest(encode(.object(fields), path: "service"))
  }

  // Docker freezes root key order, while nested structs still use Compose Go field order.
  private static let order: [String: [String]] = {
    let fields: [String: String] = [
      "volumeConfig": "name driver driver_opts labels",
      "service": """
      annotations attach develop blkio_config cap_add cap_drop cgroup_parent cgroup cpu_count
      cpu_percent cpu_period cpu_quota cpu_rt_period cpu_rt_runtime cpus cpuset cpu_shares command
      configs container_name credential_spec deploy device_cgroup_rules devices dns dns_opt
      dns_search dockerfile domainname entrypoint provider environment env_file expose extends
      external_links extra_hosts group_add gpus hostname healthcheck image init ipc isolation
      labels label_file links logging log_driver log_opt mem_limit mem_reservation memswap_limit
      mem_swappiness mac_address models net network_mode networks oom_kill_disable oom_score_adj
      pid pids_limit platform ports privileged read_only restart runtime secrets security_opt
      shm_size stdin_open stop_grace_period stop_signal storage_opt sysctls tmpfs tty ulimits
      use_api_socket user userns_mode uts volume_driver volumes volumes_from working_dir
      pre_start post_start pre_stop pull_refresh_after umask
      """,
      "pre_start": """
      annotations blkio_config cap_add cap_drop cgroup_parent cgroup cpu_count cpu_percent
      cpu_period cpu_quota cpu_rt_period cpu_rt_runtime cpus cpuset cpu_shares command configs
      credential_spec device_cgroup_rules devices dns dns_opt dns_search domainname entrypoint
      environment env_file extra_hosts group_add gpus hostname image init ipc isolation labels
      label_file logging log_driver log_opt mem_limit mem_reservation memswap_limit mem_swappiness
      mac_address models network_mode networks oom_kill_disable oom_score_adj pid pids_limit
      platform privileged pull_policy pull_refresh_after read_only runtime secrets security_opt
      shm_size stop_grace_period stop_signal storage_opt sysctls tmpfs ulimits umask use_api_socket
      user userns_mode uts volume_driver volumes volumes_from working_dir per_replica
      """,
      "healthcheck": "test timeout interval retries start_period start_interval disable",
      "ports": "name mode host_ip target published protocol app_protocol",
      "volumes": "type source target read_only consistency bind volume tmpfs image",
      "bind": "selinux propagation create_host_path recursive",
      "tmpfs": "size mode",
      "configs": "source target uid gid mode",
      "env_file": "path required format",
      "provider": "type options",
      "deploy": """
      mode labels update_config rollback_config resources restart_policy placement endpoint_mode
      """,
      "limits": "cpus memory pids devices generic_resources",
      "restart_policy": "condition delay max_attempts window",
      "update_config": "parallelism delay failure_action monitor max_failure_ratio order",
      "placement": "constraints preferences max_replicas_per_node",
      "devices": "source target permissions",
      "gpus": "capabilities driver count device_ids options",
      "watch": "path action target exec include ignore initial_sync",
      "exec": "command user privileged working_dir environment",
      "blkio_config": """
      weight weight_device device_read_bps device_read_iops device_write_bps device_write_iops
      """,
      "ulimit": "soft hard",
    ]
    var result = fields.mapValues { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
    result["secrets"] = result["configs"]
    result["reservations"] = result["limits"]
    result["rollback_config"] = result["update_config"]
    result["post_start"] = result["exec"]
    result["pre_stop"] = result["exec"]
    return result
  }()

  private static func encode(_ value: Value, path: String) throws -> String {
    switch value {
    case .object(let fields):
      let known = order[path] ?? []
      let extra = fields.keys.filter { !known.contains($0) }.sorted {
        $0.utf8.lexicographicallyPrecedes($1.utf8)
      }
      let keys = known.filter { fields[$0] != nil } + extra
      let elements = try keys.map { key in
        let child: String
        switch path {
        case "ulimits": child = "ulimit"
        case "limits", "reservations": child = key == "devices" ? "gpus" : key
        case "environment", "labels", "options", "driver_opts", "networks", "models", "sysctls":
          child = ""
        default: child = key
        }
        return try encode(.string(key), path: "") + ":" + encode(value[key], path: child)
      }
      return "{" + elements.joined(separator: ",") + "}"
    case .array(let items):
      return try "[" + items.map { try encode($0, path: path) }.joined(separator: ",") + "]"
    case .string:
      return try value.json()
        .replacingOccurrences(of: "<", with: #"\u003c"#)
        .replacingOccurrences(of: ">", with: #"\u003e"#)
        .replacingOccurrences(of: "&", with: #"\u0026"#)
        .replacingOccurrences(of: "\u{2028}", with: #"\u2028"#)
        .replacingOccurrences(of: "\u{2029}", with: #"\u2029"#)
    default: return try value.json()
    }
  }
}
