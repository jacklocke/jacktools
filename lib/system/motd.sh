#!/usr/bin/env bash
# Step "motd": silence Ubuntu news, help text and Pro/ESM advertising at login; on Debian and
# Raspberry Pi OS empty the legal notice in /etc/motd and the uname line.
# Scripts are only made non-executable (chmod -x), so the change is easy to revert.
set -Eeuo pipefail

MOTD_NOISY_SCRIPTS=(10-help-text 50-motd-news 88-esm-announce 91-contract-ua-esm-status)
MOTD_NOISY_SCRIPTS_DEBIAN=(10-uname)

motd_noisy_scripts() {
    printf '%s\n' "${MOTD_NOISY_SCRIPTS[@]}"
    if os_motd_is_static; then printf '%s\n' "${MOTD_NOISY_SCRIPTS_DEBIAN[@]}"; fi
    return 0
}

motd_static_file() { root_path /etc/motd; }

# The static notice is noisy only where the profile says so (on Ubuntu it is the admin's).
motd_static_noisy() { os_motd_is_static && [[ -s "$(motd_static_file)" ]]; }

# Noisy scripts that exist and are still executable.
motd_active_scripts() {
    local name path
    while IFS= read -r name; do
        path="$(root_path /etc/update-motd.d)/$name"
        [[ -f "$path" && -x "$path" ]] && printf '%s\n' "$name"
    done < <(motd_noisy_scripts)
    return 0
}

motd_news_file() { root_path /etc/default/motd-news; }

motd_news_enabled() { [[ -f "$(motd_news_file)" ]] && ! grep -Eq '^ENABLED=0$' "$(motd_news_file)"; }

# motd_news_render SOURCE: news disabled (ENABLED=0 replaced or added).
motd_news_render() {
    sed -E 's/^ENABLED=.*/ENABLED=0/' "$1"
    grep -q '^ENABLED=' "$1" || printf 'ENABLED=0\n'
}

motd_compliant() { [[ -z "$(motd_active_scripts)" ]] && ! motd_news_enabled && ! motd_static_noisy; }

motd_collect() {
    ui_confirm motd.confirm || return 1
    CFG[MOTD_CLEAN]=yes
}

motd_plan() {
    local name
    if motd_compliant; then msg steps.plan.compliant; return 0; fi
    motd_news_enabled && msg motd.plan_news
    motd_static_noisy && msg motd.plan_static
    while IFS= read -r name; do [[ -n "$name" ]] && msg motd.plan_script "$name"; done < <(motd_active_scripts)
    return 0
}

motd_apply() {
    local name file
    if motd_news_enabled; then
        file=$(motd_news_file)
        fs_write_managed "$file" motd-news 0644 motd_news_render "$file" || return 1
        run systemctl disable --now motd-news.timer >/dev/null 2>&1 || ui_warn motd.timer_failed
    fi
    if motd_static_noisy; then fs_write_managed "$(motd_static_file)" motd 0644 true || return 1; fi
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        if [[ "$JACKTOOLS_DRY_RUN" != 1 ]]; then chmod a-x -- "$(root_path /etc/update-motd.d)/$name" || return 1; fi
        log_write INFO "motd script disabled: $name"
    done < <(motd_active_scripts)
    if command_exists pro; then run pro config set apt_news=false >/dev/null 2>&1 || ui_warn motd.pro_failed; fi
    return 0
}

motd_verify() { motd_compliant; }

step_register motd step.motd system 1
