#!/usr/bin/env bash
# scripts/lib/topology.sh  -  SOURCED by other scripts, not run directly.
# Bash twin of Read-Topology in scripts/lib/lab-config.ps1: same file format, same checks.
#
# read_topology FILE   fills the arrays TOPO_NAME, TOPO_ROLE, TOPO_IP (one entry per node, file order)
# File format: one node per line:  name  role(master|worker)  ip  [cpu]  [mem_gb]
#              empty lines and lines starting with # are ignored.

read_topology() {
  local file="$1" line name role ip i j
  TOPO_NAME=() TOPO_ROLE=() TOPO_IP=()
  [ -f "$file" ] || { echo "ERROR: topology file not found: $file" >&2; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    read -r name role ip _ <<< "$line"
    [ -n "${ip:-}" ] || { echo "ERROR: bad topology line (need: name role ip [cpu] [mem_gb]): $line" >&2; return 1; }
    [[ $name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || { echo "ERROR: bad node name '$name' (lowercase letters, digits, dash)" >&2; return 1; }
    [[ $role == master || $role == worker ]] || { echo "ERROR: bad role '$role' for $name (master or worker)" >&2; return 1; }
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "ERROR: bad IP '$ip' for $name" >&2; return 1; }
    TOPO_NAME+=("$name") TOPO_ROLE+=("$role") TOPO_IP+=("$ip")
  done < "$file"
  [ "${#TOPO_NAME[@]}" -gt 0 ] || { echo "ERROR: no nodes in $file" >&2; return 1; }
  for ((i = 0; i < ${#TOPO_NAME[@]}; i++)); do
    for ((j = i + 1; j < ${#TOPO_NAME[@]}; j++)); do
      [ "${TOPO_NAME[i]}" != "${TOPO_NAME[j]}" ] || { echo "ERROR: duplicate node name in $file: ${TOPO_NAME[i]}" >&2; return 1; }
      [ "${TOPO_IP[i]}" != "${TOPO_IP[j]}" ] || { echo "ERROR: duplicate IP in $file: ${TOPO_IP[i]}" >&2; return 1; }
    done
  done
}
