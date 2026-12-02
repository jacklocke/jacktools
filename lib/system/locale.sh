#!/usr/bin/env bash
# Step "locale": system-wide LANG in /etc/default/locale (UTF-8 only).
# Without a UTF-8 locale tmux replaces powerline glyphs with "_".
set -Eeuo pipefail

LOCALE_CHOICES=(C.UTF-8 it_IT.UTF-8 en_US.UTF-8)
# Menu labels, same order as LOCALE_CHOICES: the operator sees what each code means.
LOCALE_CHOICE_KEYS=(locale.choice.c locale.choice.it locale.choice.en)

locale_current() {
    local file line value=''
    file=$(root_path /etc/default/locale)
    if [[ -r "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^LANG=\"?([^\"]*)\"?$ ]] && value="${BASH_REMATCH[1]}"
        done <"$file"
    fi
    printf '%s' "$value"
}

# Compare locale names the way glibc does: case-insensitive, "utf8" == "UTF-8".
locale_normalize() {
    local name="${1,,}"
    printf '%s' "${name//utf-8/utf8}"
}

locale_available() {
    local wanted name
    wanted=$(locale_normalize "$1")
    locale -a 2>/dev/null | while IFS= read -r name; do locale_normalize "$name"; printf '\n'; done |
        grep -Fxq -- "$wanted"
}

locale_collect() {
    local -a items=()
    local current choice name
    # msg-keys: locale.choice.c locale.choice.it locale.choice.en
    current=$(locale_current)
    msg locale.current "${current:-$(msg_get locale.unset)}"
    for name in "${LOCALE_CHOICE_KEYS[@]}"; do items+=("$(msg_get "$name")"); done
    items+=("$(msg_get locale.other)")
    ui_menu choice locale.menu.title items ui.menu.cancel || return 1
    if (( choice < ${#LOCALE_CHOICES[@]} )); then
        CFG[LOCALE]="${LOCALE_CHOICES[$choice]}"
        return 0
    fi
    ui_ask 'CFG[LOCALE]' valid_locale locale.invalid locale.prompt
}

locale_plan() {
    local current
    current=$(locale_current)
    if [[ "$current" == "${CFG[LOCALE]}" ]]; then
        msg steps.plan.compliant
        return 0
    fi
    msg locale.plan "${current:-$(msg_get locale.unset)}" "${CFG[LOCALE]}"
    locale_available "${CFG[LOCALE]}" || msg locale.plan_generate "${CFG[LOCALE]}"
}

# locale_render SOURCE VALUE: /etc/default/locale rendered directly (same result as
# update-locale, but testable).
locale_render() {
    awk -v value="$2" '
        /^LANG=/ { if (!done) print "LANG=" value; done = 1; next }
        { print }
        END { if (!done) print "LANG=" value }
    ' "$1"
}

# locale_gen_render SOURCE LOCALE: /etc/locale.gen with LOCALE enabled (uncommented, or
# added as "LOCALE UTF-8"). Debian's locale-gen ignores its arguments and reads this file.
locale_gen_render() {
    awk -v want="$2" '
        { line = $0; sub(/^[[:space:]]*#[[:space:]]*/, "", line); split(line, f, /[[:space:]]+/) }
        !done && f[1] == want && f[2] != "" { print line; done = 1; next }
        { print }
        END { if (!done) print want " UTF-8" }
    ' "$1"
}

# locale_generate: make CFG[LOCALE] available.
locale_generate() {
    local file
    command_exists locale-gen || { ui_error locale.no_locale_gen; return 1; }
    if os_locale_gen_by_file; then
        file=$(root_path /etc/locale.gen)
        fs_write_managed "$file" locale-gen 0644 locale_gen_render "$(fs_source "$file")" "${CFG[LOCALE]}" || return 1
        run locale-gen || { ui_error locale.generate_failed "${CFG[LOCALE]}"; return 1; }
    else
        run locale-gen "${CFG[LOCALE]}" || { ui_error locale.generate_failed "${CFG[LOCALE]}"; return 1; }
    fi
}

locale_apply() {
    local file
    [[ "$(locale_current)" == "${CFG[LOCALE]}" ]] && return 0
    if ! locale_available "${CFG[LOCALE]}"; then locale_generate || return 1; fi
    file=$(root_path /etc/default/locale)
    fs_write_managed "$file" default-locale 0644 locale_render "$(fs_source "$file")" "${CFG[LOCALE]}" || return 1
    state_flag NEW_SHELL
}

locale_verify() { [[ "$(locale_current)" == "${CFG[LOCALE]}" ]]; }

step_register locale step.locale system 1
