#!/usr/bin/env bash
# Maintenance submenu.
set -Eeuo pipefail

# maint_do ACTION [ARGS...]: run one menu action; a failure is reported and the operator
# goes back to the menu instead of leaving JackTools.
maint_do() {
    "$@" && return 0
    ui_warn maint.action_failed
    return 0
}

# maint_submenu TITLE_KEY "LABEL_KEY|COMMAND [ARGS...]"...: menu of actions until "back".
# COMMAND and ARGS are split on blanks (function names and validated user names only).
maint_submenu() {
    local maint_submenu_title="$1" maint_submenu_entry maint_submenu_choice
    local -a maint_submenu_items=() maint_submenu_commands=() maint_submenu_command
    shift
    for maint_submenu_entry in "$@"; do
        maint_submenu_items+=("$(msg_get "${maint_submenu_entry%%|*}")")
        maint_submenu_commands+=("${maint_submenu_entry#*|}")
    done
    while ui_menu maint_submenu_choice "$maint_submenu_title" maint_submenu_items; do
        read -r -a maint_submenu_command <<<"${maint_submenu_commands[$maint_submenu_choice]}"
        maint_do "${maint_submenu_command[@]}"
    done
    return 0
}

maintenance_menu() {
    maint_submenu maint.menu.title \
        "maint.menu.status|status_report" "maint.menu.updates|run_single_step upgrade" \
        "maint.menu.fail2ban|maint_f2b_menu" "maint.menu.users|maint_users_menu" \
        "maint.menu.firewall|maint_fw_menu" "maint.menu.ssh|maint_ssh_menu" \
        "maint.menu.docker|maint_docker_menu" "maint.menu.export|export_run"
}
