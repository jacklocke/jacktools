#!/usr/bin/env bash
# Step "hostname": static hostname and the 127.0.1.1 entry in /etc/hosts.
set -Eeuo pipefail

hostname_current() {
    local file name=''
    file=$(root_path /etc/hostname)
    [[ -r "$file" ]] && IFS= read -r name <"$file"
    [[ -n "$name" ]] || name=$(hostname 2>/dev/null || true)
    printf '%s' "${name%%.*}"
}

# hosts_render SOURCE NAME: SOURCE with 127.0.1.1 pointing to NAME (added when missing).
hosts_render() {
    awk -v name="$2" '
        /^[[:space:]]*#/ || NF == 0 { print; next }
        $1 == "127.0.1.1" { if (!done) printf "127.0.1.1\t%s\n", name; done = 1; next }
        { print }
        END { if (!done) printf "127.0.1.1\t%s\n", name }
    ' "$1"
}

# cloud-init (Ubuntu cloud images, Raspberry Pi Imager) can reset the hostname and rewrite
# /etc/hosts at every boot: a drop-in keeps what JackTools wrote.
HOSTNAME_CLOUD_DROPIN="/etc/cloud/cloud.cfg.d/99-jacktools-hostname.cfg"

hostname_cloud_present() { [[ -d "$(root_path /etc/cloud/cloud.cfg.d)" ]]; }

hostname_cloud_render() {
    printf '# Managed by JackTools: keep the hostname and /etc/hosts written by JackTools.\n'
    printf 'preserve_hostname: true\nmanage_etc_hosts: false\n'
}

hostname_cloud_ok() {
    hostname_cloud_present || return 0
    fs_file_matches "$(root_path "$HOSTNAME_CLOUD_DROPIN")" hostname_cloud_render
}

hostname_collect() {
    msg hostname.current "$(hostname_current)"
    [[ "$ENV_VIRT_KIND" == container ]] && ui_warn hostname.container_warning
    ui_ask 'CFG[HOSTNAME]' valid_hostname hostname.invalid hostname.prompt
}

hostname_plan() {
    local current
    current=$(hostname_current)
    if [[ "$current" == "${CFG[HOSTNAME]}" ]] && hostname_hosts_ok && hostname_cloud_ok; then
        msg steps.plan.compliant
        return 0
    fi
    msg hostname.plan "$current" "${CFG[HOSTNAME]}"
    hostname_cloud_ok || msg hostname.plan_cloud "$HOSTNAME_CLOUD_DROPIN"
    return 0
}

hostname_hosts_ok() {
    awk -v name="${CFG[HOSTNAME]}" '$1 == "127.0.1.1" && $2 == name { found = 1 } END { exit !found }' \
        "$(root_path /etc/hosts)" 2>/dev/null
}

# /etc/hostname is written directly (what hostnamectl does for the static name), then
# hostnamectl updates the running hostname.
# hostname_write NAME: /etc/hostname (with backup) and the running hostname.
hostname_write() {
    fs_write_managed "$(root_path /etc/hostname)" hostname 0644 printf '%s\n' "$1" || return 1
    run hostnamectl set-hostname "$1"
}

hostname_apply() {
    local hosts old
    old=$(hostname_current)
    hosts=$(root_path /etc/hosts)
    if [[ "$old" != "${CFG[HOSTNAME]}" ]]; then
        hostname_write "${CFG[HOSTNAME]}" || return 1
    fi
    # atomic_install leaves /etc/hosts untouched on failure: only the hostname is put back.
    if ! fs_write_managed "$hosts" hosts 0644 hosts_render "$(fs_source "$hosts")" "${CFG[HOSTNAME]}"; then
        ui_error hostname.hosts_failed
        [[ "$old" != "${CFG[HOSTNAME]}" ]] || return 1
        hostname_write "$old" || true
        return "$STEP_RC_RESTORED"
    fi
    if ! hostname_cloud_ok; then
        fs_write_managed "$(root_path "$HOSTNAME_CLOUD_DROPIN")" cloud-hostname 0644 hostname_cloud_render ||
            { ui_error hostname.cloud_failed; return 1; }
    fi
    return 0
}

hostname_verify() { [[ "$(hostname_current)" == "${CFG[HOSTNAME]}" ]] && hostname_hosts_ok && hostname_cloud_ok; }

step_register hostname step.hostname system 1
