# Input: `docker compose config --format json` for one app.
# Args: $app, $port (registry port or "-"), $dir (/srv/<app>).
# Output: one line per broken rule. No output means the file passes.
# Run config without -p, so .name is the file's own name and manual commands in /srv/<app> match.

def under_dir($path): ($path == $dir) or ($path | startswith($dir + "/"));
def host_mode($v): ($v // "" | tostring) as $s | ($s == "host" or ($s | startswith("container:")));

[
  (if (.name // $app) != $app then "project name must be \($app), not \(.name)" else empty end),

  (.services // {} | to_entries[] | .key as $svc | .value as $s | (
    (if ($s.mem_limit // $s.deploy.resources.limits.memory // null) == null
      then "\($svc): set mem_limit" else empty end),
    (if ($s.logging.driver // "") != "json-file"
      then "\($svc): use the json-file logging driver" else empty end),
    (if ($s.logging.options["max-size"] // null) == null or ($s.logging.options["max-file"] // null) == null
      then "\($svc): set logging max-size and max-file" else empty end),
    (if $s.build != null then "\($svc): build is not allowed, images come from the registry" else empty end),
    (if $s.privileged == true then "\($svc): privileged is not allowed" else empty end),
    (if ($s.cap_add // []) != [] then "\($svc): cap_add is not allowed" else empty end),
    (if ($s.devices // []) != [] then "\($svc): devices are not allowed" else empty end),
    (if ($s.security_opt // []) != [] then "\($svc): security_opt is not allowed" else empty end),
    (if ($s.external_links // []) != [] then "\($svc): external_links are not allowed" else empty end),
    (if ($s.volumes_from // []) != [] then "\($svc): volumes_from is not allowed" else empty end),
    (["network_mode", "pid", "ipc", "uts", "userns_mode", "cgroup"][] as $k
      | if host_mode($s[$k]) then "\($svc): \($k) \($s[$k]) is not allowed" else empty end),
    ($s.volumes // [] | .[]
      | if .type == "bind" and (under_dir(.source) | not)
          then "\($svc): bind mount \(.source) is outside \($dir)"
        elif .type != "bind" and .type != "volume" and .type != "tmpfs"
          then "\($svc): \(.type) mounts are not allowed"
        else empty end)
  )),

  ([.services // {} | .[] | .ports // [] | .[] | select((.published // "") != "")] as $published
    | if ($published | length) > 1
        then "only the web entry point publishes a port, found \($published | length)"
      else empty end,
      ($published[] | (.published | tostring) as $p
        | if $p != $port then "port \($p) is not \($app)'s registry port (\($port))" else empty end)),

  (.volumes // {} | to_entries[] | .key as $v | .value as $vol | (
    (if $vol.external == true then "volume \($v): external volumes are not allowed" else empty end),
    (if ($vol.driver_opts.device // null) != null and (under_dir($vol.driver_opts.device) | not)
      then "volume \($v): device \($vol.driver_opts.device) is outside \($dir)" else empty end)
  )),

  (.networks // {} | to_entries[]
    | select(.value.external == true)
    | "network \(.key): external networks are not allowed"),

  ((.secrets // {}), (.configs // {}) | to_entries[]
    | select((.value.file // null) != null and (under_dir(.value.file) | not))
    | "\(.key): file \(.value.file) is outside \($dir)")
] | .[]
