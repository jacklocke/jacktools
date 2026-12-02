#!/usr/bin/env bash
# Step "remove_ubuntu": delete the default account of the image ("ubuntu" on Ubuntu, "pi" on
# Raspberry Pi OS: os_default_user), only when another verified administrator can still log
# in. Runs last (phase "final"), after the security phase. The id stays "remove_ubuntu" for
# compatibility with the CLI and config files.
set -Eeuo pipefail

remove_target() { os_default_user; }

# Raspberry Pi Imager may grant the default user sudo without password.
REMOVE_PI_SUDOERS="/etc/sudoers.d/010_pi-nopasswd"
remove_sudoers_file() { [[ "$(remove_target)" == pi && -f "$(root_path "$REMOVE_PI_SUDOERS")" ]]; }

# Another account in the sudo group with a key or password, allowed by the SSH policy.
remove_safe_admin() { ssh_admin_find --exclude "$(remove_target)"; }

remove_session_is_target() { [[ "$ENV_OPERATOR" == "$(remove_target)" || "${USER:-}" == "$(remove_target)" ]]; }

remove_ubuntu_collect() {
    local admin
    if [[ -z "$(remove_target)" ]]; then ui_info remove.no_default_user; return 1; fi
    if ! user_exists "$(remove_target)"; then ui_info remove.absent "$(remove_target)"; return 1; fi
    if remove_session_is_target; then ui_error remove.own_session; return 1; fi
    # The admin created in this run is checked again at apply time, when it exists.
    if ! admin=$(remove_safe_admin) && [[ -z "${CFG[ADMIN_USER]:-}" ]]; then ui_error remove.no_admin; return 1; fi
    [[ -n "$admin" ]] && msg remove.admin_found "$admin"
    ui_warn remove.warning
    ui_confirm_exact "$(msg_get remove.phrase "$(remove_target)")" remove.confirm || return 1
    CFG[REMOVE_HOME]=no
    CFG[REMOVE_MAIL]=no
    ui_confirm remove.confirm_home "$(remove_target)" && CFG[REMOVE_HOME]=yes
    ui_confirm remove.confirm_mail "$(remove_target)" && CFG[REMOVE_MAIL]=yes
    return 0
}

remove_ubuntu_plan() {
    msg remove.plan "$(remove_target)"
    [[ "${CFG[REMOVE_HOME]}" == yes ]] && msg remove.plan_home "$(user_home "$(remove_target)")"
    [[ "${CFG[REMOVE_MAIL]}" == yes ]] && msg remove.plan_mail "$(remove_target)"
    remove_sudoers_file && msg remove.plan_sudoers "$REMOVE_PI_SUDOERS"
    return 0
}

remove_ubuntu_apply() {
    local admin external
    user_exists "$(remove_target)" || return 0
    remove_session_is_target && { ui_error remove.own_session; return 1; }
    admin=$(remove_safe_admin) || { ui_error remove.no_admin; return 1; }
    log_write INFO "removing $(remove_target), verified admin: $admin"
    external=$(find "$(root_path /)" -xdev -user "$(remove_target)" -not -path "$(user_home "$(remove_target)")" \
        -not -path "$(user_home "$(remove_target)")/*" 2>/dev/null | wc -l || true)
    (( external > 0 )) && ui_warn remove.external_files "$external"
    if [[ "${CFG[REMOVE_HOME]}" == yes ]]; then run userdel --remove "$(remove_target)" || return 1
    else run userdel "$(remove_target)" || return 1; fi
    if [[ "${CFG[REMOVE_MAIL]}" == yes && -e "$(root_path "/var/mail/$(remove_target)")" ]]; then
        run rm -f -- "$(root_path "/var/mail/$(remove_target)")" || return 1
    fi
    if remove_sudoers_file; then
        backup_file "$(root_path "$REMOVE_PI_SUDOERS")" sudoers-pi >/dev/null || return 1
        [[ "$JACKTOOLS_DRY_RUN" == 1 ]] || rm -f -- "$(root_path "$REMOVE_PI_SUDOERS")" || return 1
    fi
    return 0
}

remove_ubuntu_verify() { ! user_exists "$(remove_target)"; }

step_register remove_ubuntu step.remove_ubuntu final 0 os:debian
