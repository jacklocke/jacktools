#!/usr/bin/env bash
# System profiles: every difference between the supported systems lives here.
# Modules ask the profile (os_* functions, OS_* variables) instead of testing ENV_OS_ID.
#
#   ubuntu   ID=ubuntu                                  >= 22.04  supported
#   raspios  ID=debian, /etc/rpi-issue, arm64           >= 13     supported
#   debian   ID=debian without /etc/rpi-issue           >= 13     experimental
set -Eeuo pipefail

OS_PROFILE=""
OS_ARCH=""
declare -gA OS_MIN_VERSION=([ubuntu]=22.04 [raspios]=13 [debian]=13)
# Architectures accepted per profile (empty = any): 32-bit ARM is not supported.
declare -gA OS_ARCHES=([ubuntu]="" [raspios]="arm64" [debian]="amd64 arm64")

# dpkg architecture (overridable in tests).
os_detect_arch() {
    if [[ -n ${JACKTOOLS_TEST_ARCH:-} ]]; then
        OS_ARCH="$JACKTOOLS_TEST_ARCH"
    elif [[ "$JACKTOOLS_TEST_MODE" == 1 ]]; then
        OS_ARCH=amd64
    elif command_exists dpkg; then
        OS_ARCH=$(dpkg --print-architecture 2>/dev/null || true)
    fi
    return 0
}

# os_detect: profile from os-release (already parsed by env_read_os_release) and the filesystem.
os_detect() {
    OS_PROFILE=""
    os_detect_arch
    case "$ENV_OS_ID" in
        ubuntu) OS_PROFILE=ubuntu ;;
        debian)
            if [[ -e "$(root_path /etc/rpi-issue)" ]]; then OS_PROFILE=raspios; else OS_PROFILE=debian; fi
            ;;
    esac
    return 0
}

os_is() { [[ "$OS_PROFILE" == "$1" ]]; }

# os_label: readable name of the profile.
# msg-keys: os.name.ubuntu os.name.raspios os.name.debian
os_label() { msg_get "os.name.$OS_PROFILE"; }

# os_check: 0 when this system can run JackTools; otherwise reports why and returns 1.
os_check() {
    local name="${ENV_OS_PRETTY:-$ENV_OS_ID}" min
    if [[ -z "$OS_PROFILE" ]]; then ui_error env.unsupported_os "$name"; return 1; fi
    min="${OS_MIN_VERSION[$OS_PROFILE]}"
    if ! version_ge "$ENV_OS_VERSION_ID" "$min"; then
        ui_error os.too_old "$name" "$(os_label)" "$min"
        return 1
    fi
    if [[ -n "${OS_ARCHES[$OS_PROFILE]}" ]] && ! words_has "${OS_ARCHES[$OS_PROFILE]}" "$OS_ARCH"; then
        ui_error os.unsupported_arch "$(os_label)" "${OS_ARCH:-?}" "${OS_ARCHES[$OS_PROFILE]}"
        return 1
    fi
    os_is debian && ui_warn os.experimental
    return 0
}

# ---- per-profile differences --------------------------------------------------------------

# Default account created by the image, proposed for removal ("" = none).
os_default_user() {
    case "$OS_PROFILE" in
        ubuntu) printf ubuntu ;;
        raspios) printf pi ;;
    esac
    return 0
}

# Distribution path of the official Docker repository.
os_docker_distro() { if os_is ubuntu; then printf ubuntu; else printf debian; fi; }

# Debian's locale-gen ignores its arguments: locales are enabled in /etc/locale.gen.
os_locale_gen_by_file() { ! os_is ubuntu; }

# Ubuntu has noisy update-motd.d scripts; Debian prints a legal notice from /etc/motd.
os_motd_is_static() { ! os_is ubuntu; }

# Raspberry Pi archive (kernel, firmware) to add to unattended-upgrades.
os_rpi_origin() { os_is raspios; }

# The Raspberry Pi has no real-time clock: without NTP the time is wrong at boot.
os_rtc_missing() { os_is raspios && [[ ! -e "$(root_path /dev/rtc0)" ]]; }

# Media wear: lower journald limits help SD cards.
os_sd_storage() { os_is raspios; }

# Token that step_register accepts to skip a step on this profile.
os_skip_token() { printf 'os:%s' "$OS_PROFILE"; }
