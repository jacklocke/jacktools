#!/usr/bin/env bash
# Network backend for NetworkManager (Raspberry Pi OS, Debian, desktops), used by the step
# "network" when NetworkManager manages the chosen interface (network_backend).
#
# Only the IPv4 settings of the interface's NM profile change (nmcli connection modify):
# Wi-Fi SSID and password are never read or copied. NM stores the profile where it always
# does (on Raspberry Pi OS trixie as /etc/netplan/90-NM-<uuid>.yaml).
#
# Equivalent of `netplan try`: before activating, a transient systemd timer is armed that puts
# the previous settings back; it is stopped only when the operator confirms the connection.
# No answer, "n" or a lost SSH session -> the timer restores the previous settings by itself.
set -Eeuo pipefail

NM_ROLLBACK_UNIT="jacktools-network-rollback"
NM_TIMEOUT_DEFAULT=90
NM_CLOUD_DROPIN="/etc/cloud/cloud.cfg.d/99-jacktools-network.cfg"
# IPv4 fields JackTools manages, in the order of network_nm_render.
NM_FIELDS=(ipv4.method ipv4.addresses ipv4.gateway ipv4.dns ipv4.dns-search ipv4.ignore-auto-dns)

# ---- read-only queries (replaced in tests)

nm_running() { command_exists nmcli && systemctl is-active --quiet NetworkManager 2>/dev/null; }

nm_query() { LC_ALL=C nmcli "$@" 2>/dev/null; }

nm_device_managed() {
    local state
    state=$(nm_query -g GENERAL.STATE device show "$1") || return 1
    [[ -n "$state" && "$state" != *unmanaged* ]]
}

# ethernet, wifi, ...
nm_device_type() { nm_query -g GENERAL.TYPE device show "$1" || true; }

# UUID of the profile active on the interface (empty when none).
nm_active_uuid() {
    nm_query -g UUID,DEVICE connection show --active | awk -F: -v dev="$1" '$2 == dev { print $1; exit }'
    return 0
}

nm_ssid() { nm_query -g 802-11-wireless.ssid connection show "$1" || true; }

# nm_settings UUID: one line per NM_FIELDS entry.
nm_settings() { nm_query -g "$(IFS=,; printf '%s' "${NM_FIELDS[*]}")" connection show "$1"; }

# DNS servers the interface uses now (no resolvectl on Raspberry Pi OS).
nm_live_dns() { nm_query -g IP4.DNS device show "$1" || true; }

# ---- desired state

# network_nm_render: desired values, one line per NM_FIELDS entry.
network_nm_render() {
    local dns search
    dns=$(list_compact "${CFG[NET_DNS]:-}"); search=$(list_compact "${CFG[NET_SEARCH]:-}")
    case "${CFG[NET_MODE]}" in
        dhcp) printf 'auto\n\n\n\n\nno\n' ;;
        dhcp-dns) printf 'auto\n\n\n%s\n%s\nyes\n' "$dns" "$search" ;;
        static) printf 'manual\n%s\n%s\n%s\n%s\nno\n' "${CFG[NET_CIDR]}" "${CFG[NET_GATEWAY]}" "$dns" "$search" ;;
    esac
}

# network_nm_args RESULT_ARRAY < values: "field value" pairs for nmcli connection modify.
network_nm_args() {
    local -n network_nm_args_result="$1"
    local network_nm_args_value network_nm_args_i=0
    network_nm_args_result=()
    while IFS= read -r network_nm_args_value || [[ -n "$network_nm_args_value" ]]; do
        (( network_nm_args_i < ${#NM_FIELDS[@]} )) || break
        network_nm_args_result+=("${NM_FIELDS[$network_nm_args_i]}" "$network_nm_args_value")
        network_nm_args_i=$((network_nm_args_i + 1))
    done
    return 0
}

network_nm_cloud_render() {
    printf '# Managed by JackTools: the network is configured with NetworkManager, not cloud-init.\n'
    printf 'network: {config: disabled}\n'
}

network_nm_cloud_ok() {
    hostname_cloud_present || return 0
    fs_file_matches "$(root_path "$NM_CLOUD_DROPIN")" network_nm_cloud_render
}

network_nm_settings_ok() {
    local uuid
    uuid=$(nm_active_uuid "${CFG[NET_IFACE]}")
    [[ -n "$uuid" ]] || return 1
    [[ "$(nm_settings "$uuid")" == "$(network_nm_render)" ]]
}

network_nm_verify() { network_nm_settings_ok && network_nm_cloud_ok; }

# ---- collect helpers

# network_nm_collect_check: refuses an interface that cannot be configured without secrets.
network_nm_collect_check() {
    local iface="${CFG[NET_IFACE]}"
    if [[ "$(nm_device_type "$iface")" == wifi && -z "$(nm_active_uuid "$iface")" ]]; then
        ui_error network.nm_wifi_no_profile "$iface"
        return 1
    fi
    return 0
}

# ---- plan

network_nm_plan() {
    local iface="${CFG[NET_IFACE]}" uuid
    if network_nm_verify; then msg steps.plan.compliant; return 0; fi
    uuid=$(nm_active_uuid "$iface")
    if [[ -n "$uuid" ]]; then
        msg network.nm_plan_modify "$(nm_query -g connection.id connection show "$uuid" || printf '%s' "$uuid")" "$iface"
    else
        msg network.nm_plan_create "jacktools-$iface" "$iface"
    fi
    case "${CFG[NET_MODE]}" in
        dhcp) msg network.nm_plan_dhcp ;;
        dhcp-dns) msg network.nm_plan_dhcp_dns "${CFG[NET_DNS]}" ;;
        static) msg network.nm_plan_static "${CFG[NET_CIDR]}" "${CFG[NET_GATEWAY]}" "${CFG[NET_DNS]}" ;;
    esac
    [[ -z "${CFG[NET_SEARCH]:-}" ]] || msg network.nm_plan_search "${CFG[NET_SEARCH]}"
    network_nm_cloud_ok || msg network.nm_plan_cloud "$NM_CLOUD_DROPIN"
    msg network.nm_plan_try "$(network_nm_timeout)"
    env_is_ssh_session && msg network.plan_ssh_risk
    return 0
}

# ---- apply

network_nm_timeout() {
    local timeout=${JACKTOOLS_NM_TIMEOUT:-$NM_TIMEOUT_DEFAULT}
    [[ "$timeout" =~ ^[1-9][0-9]*$ ]] || timeout=$NM_TIMEOUT_DEFAULT
    printf '%s' "$timeout"
}

# network_nm_rollback_command UUID OLD_ARGS...: shell command run by the rollback timer.
network_nm_rollback_command() {
    local uuid="$1" arg command
    shift
    if (( $# == 0 )); then
        printf 'nmcli connection delete %q' "$uuid"
        return 0
    fi
    command="nmcli connection modify $(printf '%q' "$uuid")"
    for arg in "$@"; do command+=" $(printf '%q' "$arg")"; done
    printf '%s && nmcli connection up %q' "$command" "$uuid"
}

# A previous rollback unit (finished or failed) would block the name: clear it first.
# --collect unloads the transient unit even when the restore command fails.
network_nm_arm_rollback() {
    run systemctl stop "$NM_ROLLBACK_UNIT.timer" "$NM_ROLLBACK_UNIT.service" >/dev/null 2>&1 || true
    run systemctl reset-failed "$NM_ROLLBACK_UNIT.timer" "$NM_ROLLBACK_UNIT.service" >/dev/null 2>&1 || true
    run systemd-run --quiet --collect --unit="$NM_ROLLBACK_UNIT" --on-active="$(network_nm_timeout)s" \
        --timer-property=AccuracySec=1s /bin/bash -c "$1"
}

network_nm_disarm_rollback() { run systemctl stop "$NM_ROLLBACK_UNIT.timer" >/dev/null 2>&1 || true; }

# network_nm_restore UUID OLD_ARGS...: put the previous settings back now.
network_nm_restore() {
    local uuid="$1"
    shift
    network_nm_disarm_rollback
    if (( $# == 0 )); then
        run nmcli connection delete "$uuid" >/dev/null 2>&1 || true
    elif ! { run nmcli connection modify "$uuid" "$@" && run nmcli connection up "$uuid"; }; then
        ui_error network.nm_restore_failed
        return "$STEP_RC_FAILED"
    fi
    state_flag NETWORK_RESTORED
    ui_warn network.nm_restored
    return "$STEP_RC_RESTORED"
}

# network_nm_profile RESULT_VAR: active profile of the interface, created for an ethernet
# interface without one (a Wi-Fi interface is refused in collect).
network_nm_profile() {
    local -n network_nm_profile_uuid="$1"
    local network_nm_profile_iface="${CFG[NET_IFACE]}"
    network_nm_profile_uuid=$(nm_active_uuid "$network_nm_profile_iface")
    [[ -z "$network_nm_profile_uuid" ]] || return 0
    run nmcli connection add type ethernet con-name "jacktools-$network_nm_profile_iface" \
        ifname "$network_nm_profile_iface" >/dev/null || return 1
    network_nm_profile_uuid=$(nm_query -g connection.uuid connection show "jacktools-$network_nm_profile_iface" || true)
    [[ -n "$network_nm_profile_uuid" ]] || network_nm_profile_uuid="jacktools-$network_nm_profile_iface"
    NM_PROFILE_CREATED=1
}

network_nm_apply() {
    local uuid old_values="" backup
    local -a old_args=() new_args=()
    NM_PROFILE_CREATED=0
    if network_nm_settings_ok; then
        network_nm_cloud_apply || return 1
        return 0
    fi
    # Persistent NM storage, for manual recovery.
    for backup in /etc/netplan /etc/NetworkManager/system-connections; do
        [[ -e "$(root_path "$backup")" ]] || continue
        backup_file "$(root_path "$backup")" "nm-${backup##*/}" >/dev/null || { ui_error network.backup_failed; return 1; }
    done
    network_nm_profile uuid || { ui_error network.nm_failed; return 1; }
    if (( ! NM_PROFILE_CREATED )); then
        old_values=$(nm_settings "$uuid") || { ui_error network.nm_failed; return 1; }
        network_nm_args old_args <<<"$old_values"
    fi
    network_nm_args new_args < <(network_nm_render)
    log_write INFO "network (NetworkManager): $uuid on ${CFG[NET_IFACE]}: ${old_values//$'\n'/ } -> ${CFG[NET_MODE]}"

    network_nm_arm_rollback "$(network_nm_rollback_command "$uuid" "${old_args[@]}")" ||
        { ui_error network.nm_timer_failed; network_nm_restore "$uuid" "${old_args[@]}"; return; }
    msg network.nm_try_notice "$(network_nm_timeout)"
    if ! { run nmcli connection modify "$uuid" "${new_args[@]}" && run nmcli connection up "$uuid"; }; then
        ui_error network.nm_failed
        network_nm_restore "$uuid" "${old_args[@]}"
        return
    fi
    if [[ "$JT_CONFIG_MODE" == 1 ]]; then
        network_ping "$NETWORK_PING_DEFAULT" || { network_nm_restore "$uuid" "${old_args[@]}"; return; }
    else
        network_confirm_connectivity || { network_nm_restore "$uuid" "${old_args[@]}"; return; }
    fi
    if [[ "$JACKTOOLS_TEST_MODE" != 1 ]] && ! network_verify_live; then
        ui_error network.verify_failed
        network_nm_restore "$uuid" "${old_args[@]}"
        return
    fi
    network_nm_disarm_rollback
    network_nm_cloud_apply
}

network_nm_cloud_apply() {
    network_nm_cloud_ok && return 0
    fs_write_managed "$(root_path "$NM_CLOUD_DROPIN")" cloud-network 0644 network_nm_cloud_render ||
        { ui_error network.nm_cloud_failed; return 1; }
}

# ---- export

# network_nm_export IFACE: CFG from the profile active on IFACE.
network_nm_export() {
    local uuid method addresses gateway dns search ignore
    uuid=$(nm_active_uuid "$1")
    [[ -n "$uuid" ]] || return 1
    { IFS= read -r method; IFS= read -r addresses; IFS= read -r gateway; IFS= read -r dns
      IFS= read -r search; IFS= read -r ignore; } < <(nm_settings "$uuid") || true
    CFG[NET_IFACE]="$1"
    if [[ "$method" == manual ]]; then
        CFG[NET_MODE]=static; CFG[NET_CIDR]="${addresses%%,*}"; CFG[NET_GATEWAY]="$gateway"
    elif [[ "$ignore" == yes ]]; then
        CFG[NET_MODE]=dhcp-dns
    else
        CFG[NET_MODE]=dhcp
    fi
    [[ "${CFG[NET_MODE]}" == dhcp ]] && return 0
    [[ -z "$dns" ]] || CFG[NET_DNS]="$dns"
    [[ -z "$search" ]] || CFG[NET_SEARCH]="$search"
    return 0
}
