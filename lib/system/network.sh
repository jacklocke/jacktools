#!/usr/bin/env bash
# Step "network": DHCP / DHCP with custom DNS / static IPv4 on one interface.
# Two backends, chosen from the real state of the interface (network_backend):
#   netplan  file 99-jacktools-<if>.yaml, applied with `netplan try` (automatic rollback on
#            timeout), a connectivity check and, on any failure, restoration of /etc/netplan;
#   nm       NetworkManager manages the interface: lib/system/network_nm.sh.
set -Eeuo pipefail

NETWORK_MODES=(dhcp dhcp-dns static)
NETWORK_PING_DEFAULT="8.8.8.8"

# Interfaces that can carry the server address: physical ones first; when there is none
# (main interface is a bridge or bond, unusual virtual NIC) the remaining non-loopback
# interfaces, except those created by Docker, libvirt, veth pairs and tunnels.
network_iface_ignored() {
    case "$1" in lo|docker*|br-*|veth*|virbr*|tap*|tun*|wg*|bonding_masters) return 0 ;; esac
    return 1
}

network_iface_is_physical() { [[ -e "$(root_path /sys/class/net)/$1/device" ]]; }

network_interfaces() {
    local path name
    local -a all=() physical=()
    for path in "$(root_path /sys/class/net)"/*; do
        [[ -d "$path" ]] || continue
        name=${path##*/}
        network_iface_ignored "$name" && continue
        all+=("$name")
        if network_iface_is_physical "$name"; then physical+=("$name"); fi
    done
    if (( ${#physical[@]} > 0 )); then
        printf '%s\n' "${physical[@]}"
    elif (( ${#all[@]} > 0 )); then
        printf '%s\n' "${all[@]}"
    fi
    return 0
}

# Everything in /sys/class/net, for the error message.
network_all_interfaces() {
    local path
    for path in "$(root_path /sys/class/net)"/*; do [[ -d "$path" ]] && printf '%s ' "${path##*/}"; done
    return 0
}

network_iface_is_wireless() { [[ -d "$(root_path /sys/class/net)/$1/wireless" ]]; }

# network_backend: "nm" when NetworkManager is running and manages the chosen interface
# (read once per run and interface: it does not change while JackTools runs).
network_backend_detect() {
    if nm_running && nm_device_managed "$1"; then printf nm; else printf netplan; fi
}
network_backend() { cache_get "net-backend-${CFG[NET_IFACE]}" network_backend_detect "${CFG[NET_IFACE]}"; }

# network_iface_check: the chosen interface can be configured by its backend (also for
# --config, where no question is asked).
network_iface_check() {
    if [[ "$(network_backend)" == nm ]]; then
        msg network.backend_nm
        network_nm_collect_check
    elif network_iface_is_wireless "${CFG[NET_IFACE]}"; then
        ui_error network.wifi_netplan "${CFG[NET_IFACE]}"
        return 1
    fi
}

network_config_prepare() { network_iface_check; }

# network_iface_label IF: interface with its kind (cable or Wi-Fi, with the network name).
network_iface_label() {
    local uuid ssid=''
    if ! network_iface_is_physical "$1"; then printf '%s' "$1"; return 0; fi
    if ! network_iface_is_wireless "$1"; then msg_get network.iface_cable "$1"; return 0; fi
    if nm_running; then
        uuid=$(nm_active_uuid "$1")
        [[ -z "$uuid" ]] || ssid=$(nm_ssid "$uuid")
    fi
    if [[ -n "$ssid" ]]; then msg_get network.iface_wifi_ssid "$1" "$ssid"; else msg_get network.iface_wifi "$1"; fi
}

network_managed_file() { printf '%s' "$(root_path /etc/netplan)/99-jacktools-${CFG[NET_IFACE]}.yaml"; }

# network_yaml_list "a, b": ["a", "b"]
network_yaml_list() {
    local item first=1
    local -a items
    IFS=, read -r -a items <<<"$(list_compact "$1")"
    printf '['
    for item in "${items[@]}"; do
        (( first )) || printf ', '
        printf '"%s"' "$item"
        first=0
    done
    printf ']'
}

network_render() {
    printf 'network:\n  version: 2\n  ethernets:\n    "%s":\n' "${CFG[NET_IFACE]}"
    case "${CFG[NET_MODE]}" in
        dhcp) printf '      dhcp4: true\n' ;;
        dhcp-dns) printf '      dhcp4: true\n      dhcp4-overrides:\n        use-dns: false\n' ;;
        static)
            printf '      dhcp4: false\n      addresses:\n        - "%s"\n' "${CFG[NET_CIDR]}"
            printf '      routes:\n        - to: default\n          via: "%s"\n' "${CFG[NET_GATEWAY]}"
            ;;
    esac
    if [[ "${CFG[NET_MODE]}" != dhcp ]]; then
        printf '      nameservers:\n        addresses: %s\n' "$(network_yaml_list "${CFG[NET_DNS]}")"
        [[ -z "${CFG[NET_SEARCH]:-}" ]] || printf '        search: %s\n' "$(network_yaml_list "${CFG[NET_SEARCH]}")"
    fi
    return 0
}

network_collect() {
    local -a interfaces modes labels=()
    local choice name
    mapfile -t interfaces < <(network_interfaces)
    if (( ${#interfaces[@]} == 0 )); then ui_error network.no_interfaces "$(network_all_interfaces)"; return 1; fi
    network_iface_is_physical "${interfaces[0]}" || ui_warn network.virtual_interfaces
    if (( ${#interfaces[@]} == 1 )); then
        CFG[NET_IFACE]="${interfaces[0]}"
        msg network.single_interface "${CFG[NET_IFACE]}"
    else
        for name in "${interfaces[@]}"; do labels+=("$(network_iface_label "$name")"); done
        ui_menu choice network.interface.title labels ui.menu.cancel || return 1
        CFG[NET_IFACE]="${interfaces[$choice]}"
    fi
    network_iface_check || return 1
    modes=("$(msg_get network.mode.dhcp)" "$(msg_get network.mode.dhcp_dns)" "$(msg_get network.mode.static)")
    ui_menu choice network.mode.title modes ui.menu.cancel || return 1
    CFG[NET_MODE]="${NETWORK_MODES[$choice]}"
    CFG[NET_CIDR]=''; CFG[NET_GATEWAY]=''; CFG[NET_DNS]=''; CFG[NET_SEARCH]=''
    if [[ "${CFG[NET_MODE]}" == static ]]; then
        ui_ask 'CFG[NET_CIDR]' valid_cidr network.invalid_value network.prompt.cidr || return 1
        ui_ask 'CFG[NET_GATEWAY]' valid_ipv4 network.invalid_value network.prompt.gateway || return 1
    fi
    if [[ "${CFG[NET_MODE]}" != dhcp ]]; then
        ui_ask 'CFG[NET_DNS]' valid_ipv4_list network.invalid_value network.prompt.dns || return 1
        ui_ask 'CFG[NET_SEARCH]' --optional valid_domain_list network.invalid_value network.prompt.search || return 1
    fi
    return 0
}

network_plan() {
    if [[ "$(network_backend)" == nm ]]; then network_nm_plan; return; fi
    if network_verify; then
        msg steps.plan.compliant
        return 0
    fi
    msg network.plan_file "$(network_managed_file)"
    network_render | sed 's/^/  /'
    msg network.plan_try "${JACKTOOLS_NETPLAN_TIMEOUT:-30}"
    env_is_ssh_session && msg network.plan_ssh_risk
    return 0
}

# Restore every YAML file from the backup directory, then regenerate and apply.
network_restore() {
    local backup_dir="$1" netplan_dir
    netplan_dir=$(root_path /etc/netplan)
    find "$netplan_dir" -mindepth 1 -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) -delete
    if compgen -G "$backup_dir/*" >/dev/null; then cp -a -- "$backup_dir"/. "$netplan_dir"/; fi
    if run netplan generate && run netplan apply; then
        state_flag NETWORK_RESTORED
        ui_warn network.restored "$backup_dir"
        return "$STEP_RC_RESTORED"
    fi
    ui_error network.restore_failed "$backup_dir"
    return "$STEP_RC_FAILED"
}

network_ping() {
    local target="$1"
    msg network.ping "$target"
    if run ping -c 3 -W 3 -- "$target"; then ui_info network.ping_ok "$target"; return 0; fi
    ui_warn network.ping_failed "$target"
    return 1
}

# Interactive confirmation after `netplan try`: y keeps, n/empty restores, check pings more.
network_confirm_connectivity() {
    local answer target
    network_ping "$NETWORK_PING_DEFAULT" || true
    while true; do
        ui_prompt answer network.connectivity_prompt || return 1
        case "$answer" in
            y|Y) return 0 ;;
            n|N|'') return 1 ;;
            check|CHECK)
                while true; do
                    ui_prompt target network.check_prompt || break
                    [[ -n "$target" ]] || break
                    if valid_host_target "$target"; then network_ping "$target" || true; break; fi
                    ui_warn network.invalid_value
                done
                ;;
            *) ui_warn network.connectivity_invalid ;;
        esac
    done
}

network_apply() {
    local netplan_dir backup_dir file candidate timeout
    if [[ "$(network_backend)" == nm ]]; then network_nm_apply; return; fi
    netplan_dir=$(root_path /etc/netplan)
    file=$(network_managed_file)
    fs_mktemp candidate
    network_render >"$candidate" || return 1
    [[ -f "$file" ]] && cmp -s "$candidate" "$file" && return 0
    timeout=${JACKTOOLS_NETPLAN_TIMEOUT:-30}
    [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || timeout=30

    mkdir -p -- "$netplan_dir" || return 1
    backup_dir=$(backup_file "$netplan_dir" netplan) || { ui_error network.backup_failed; return 1; }
    atomic_install "$candidate" "$file" 0600 || return 1
    run netplan generate || { network_restore "$backup_dir"; return; }
    if [[ "$JT_CONFIG_MODE" == 1 ]]; then
        # Nobody to answer netplan try: apply, then keep it only if the gateway world answers.
        run netplan apply || { network_restore "$backup_dir"; return; }
        network_ping "$NETWORK_PING_DEFAULT" || { network_restore "$backup_dir"; return; }
    else
        msg network.try_notice "$timeout"
        run netplan try --timeout "$timeout" || { network_restore "$backup_dir"; return; }
        network_confirm_connectivity || { network_restore "$backup_dir"; return; }
        run netplan apply || { network_restore "$backup_dir"; return; }
    fi
    if [[ "$JACKTOOLS_TEST_MODE" != 1 ]] && ! network_verify_live; then
        ui_error network.verify_failed
        network_restore "$backup_dir"
        return
    fi
    return 0
}

# Live state check: address, default route and resolver settings on the interface.
network_verify_live() {
    local iface="${CFG[NET_IFACE]}" item
    local -a items
    ip link show dev "$iface" >/dev/null 2>&1 || return 1
    if [[ "${CFG[NET_MODE]}" == static ]]; then
        ip -4 -o addr show dev "$iface" | awk '{print $4}' | grep -Fxq -- "${CFG[NET_CIDR]}" || return 1
        ip -4 route show default dev "$iface" | grep -Fq -- "via ${CFG[NET_GATEWAY]}" || return 1
    else
        ip -4 -o addr show dev "$iface" | grep -q 'inet ' || return 1
        ip -4 route show default dev "$iface" | grep -q '^default' || return 1
    fi
    [[ "${CFG[NET_MODE]}" == dhcp ]] && return 0
    IFS=, read -r -a items <<<"${CFG[NET_DNS]}"
    if [[ "$(network_backend)" == nm ]]; then
        for item in "${items[@]}"; do nm_live_dns "$iface" | grep -Fwq -- "${item//[[:space:]]/}" || return 1; done
        return 0
    fi
    command_exists resolvectl || return 0
    for item in "${items[@]}"; do resolvectl dns "$iface" | grep -Fwq -- "${item//[[:space:]]/}" || return 1; done
    return 0
}

network_verify() {
    if [[ "$(network_backend)" == nm ]]; then network_nm_verify; return; fi
    fs_file_matches "$(network_managed_file)" network_render
}

step_register network step.network system 0 container
