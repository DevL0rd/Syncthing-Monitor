#!/usr/bin/env bash

UPDATE_ID="syncthing-monitor"
UPDATE_TITLE="Syncthing Monitor"
UPDATE_UNIT="$UPDATE_ID-update.service"
UPDATE_LOGIN_UNIT="$UPDATE_ID-login-update.service"
UPDATE_LIB_DIR="/usr/lib/$UPDATE_ID"
UPDATE_STATE_DIR="/var/lib/$UPDATE_ID"
UPDATE_USER_STATE_DIR="$HOME/.local/state/$UPDATE_ID"
UPDATE_PENDING="$UPDATE_USER_STATE_DIR/update-pending"
UPDATE_USER_LOG="$UPDATE_USER_STATE_DIR/update.log"
UPDATE_SOURCE_COPY="${XDG_DATA_HOME:-$HOME/.local/share}/$UPDATE_ID/source"
UPDATE_GIT_ENV=(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS= GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15")
UPDATE_LEGACY_HOOK="/etc/pacman.d/hooks/$UPDATE_ID-update.hook"
declare -A UPDATE_HOOKS=(
    [pacman]="$UPDATE_ID-update.hook /usr/share/libalpm/hooks/$UPDATE_ID-update.hook 644"
    [dnf]="$UPDATE_ID-update.actions /etc/dnf/libdnf5-plugins/actions.d/$UPDATE_ID-update.actions 644"
    [zypper]="$UPDATE_ID-update.zypp /usr/lib/zypp/plugins/commit/$UPDATE_ID-update 755"
    [apt-get]="$UPDATE_ID-update.apt /etc/apt/apt.conf.d/99$UPDATE_ID-update 644"
)

declare -A UPDATE_DEPENDENCIES=(
    [pacman]="kpackage knotifications qt6-declarative glib2"
    [dnf]="kf6-kpackage kf6-knotifications qt6-qtdeclarative glib2"
    [zypper]="kf6-kpackage kf6-knotifications-imports qt6-declarative-imports glib2-tools"
    [apt-get]="kpackagetool6 qml6-module-org-kde-notifications qml6-module-qt-labs-folderlistmodel qml6-module-qtquick-shapes qml6-module-qtcore libglib2.0-bin"
)
UPDATE_DEPENDENCIES_FILE="$UPDATE_STATE_DIR/dependencies"

ATOMIC_SYSTEM=false
STEAMOS=false
if [[ $(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}") == steamos ]]; then
    ATOMIC_SYSTEM=true
    STEAMOS=true
elif [[ -e /run/ostree-booted ]]; then
    ATOMIC_SYSTEM=true
fi

update_as_root() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

package_manager() {
    local manager
    for manager in pacman dnf zypper apt-get; do
        if command -v "$manager" >/dev/null; then
            printf '%s\n' "$manager"
            return 0
        fi
    done
    return 1
}

package_owns() {
    case "$(package_manager)" in
    pacman) pacman -Qoq "$1" >/dev/null 2>&1 ;;
    dnf | zypper) rpm -qf "$1" >/dev/null 2>&1 ;;
    apt-get) dpkg -S "$1" >/dev/null 2>&1 ;;
    *) return 0 ;;
    esac
}

dependency_fingerprint() {
    local manager="$1" packages
    read -ra packages <<<"${UPDATE_DEPENDENCIES[$manager]}"
    {
        case $manager in
        pacman) pacman -Q "${packages[@]}" 2>&1 ;;
        dnf | zypper) rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}\n' "${packages[@]}" 2>&1 ;;
        apt-get) dpkg-query -W -f '${Package} ${Version}\n' "${packages[@]}" 2>&1 ;;
        esac
    } | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}

remove_empty_directory() {
    [[ -d $1 && -z $(ls -A "$1") ]] || return 0
    if [[ $1 == "$HOME"/* ]]; then
        rmdir "$1"
    elif ! package_owns "$1"; then
        update_as_root rmdir "$1"
    fi
}

install_update_hook() {
    local checkout="$1" manager="$2" source target mode
    read -r source target mode <<<"${UPDATE_HOOKS[$manager]}"
    update_as_root install -Dm644 "$checkout/packaging/lib.sh" "$UPDATE_LIB_DIR/lib.sh"
    update_as_root install -Dm"$mode" "$checkout/packaging/$source" "$target"
    if [[ $manager == pacman ]] && grep -qa 'NetworkAccess' /usr/lib/libalpm.so.* 2>/dev/null; then
        update_as_root sed -i '/^Exec = /a NetworkAccess = allowed' "$target"
    fi
    if [[ -e $UPDATE_LEGACY_HOOK ]]; then
        update_as_root rm -f "$UPDATE_LEGACY_HOOK"
    fi
}

enable_update_unit() {
    local checkout="$1" installer="$2" unit="$3"
    local units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    mkdir -p "$units"
    sed -e "s|@CHECKOUT@|$UPDATE_SOURCE_COPY|g" \
        -e "s|@INSTALLER@|$installer/install.sh|g" \
        -e "s|@INSTALL_SUPPORT@|$installer/packaging|g" \
        "$checkout/packaging/$unit.in" >"$units/$unit"
    systemctl --user daemon-reload
    systemctl --user enable "$unit" >/dev/null 2>&1
}

disable_update_unit() {
    local unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$1"
    [[ -e $unit ]] || return 1
    systemctl --user disable "$1" >/dev/null 2>&1 || true
    rm -f "$unit"
}

update_source_url() {
    local url rest
    url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
    case $url in
    git@*:*)
        rest=${url#git@}
        url="https://${rest/://}"
        ;;
    ssh://git@*) url="https://${url#ssh://git@}" ;;
    esac
    printf '%s\n' "$url"
}

prepare_update_source() {
    local checkout="$1" url branch
    [[ $checkout -ef $UPDATE_SOURCE_COPY ]] && return 0
    if ! url=$(update_source_url "$checkout"); then
        echo "Error: $checkout has no origin remote to keep an update copy of $UPDATE_TITLE from." >&2
        exit 1
    fi
    echo "Keeping a copy of $UPDATE_TITLE in $UPDATE_SOURCE_COPY for updates..."
    if ! git -C "$UPDATE_SOURCE_COPY" rev-parse --git-dir >/dev/null 2>&1; then
        rm -rf "$UPDATE_SOURCE_COPY"
        mkdir -p "$(dirname "$UPDATE_SOURCE_COPY")"
        if ! env "${UPDATE_GIT_ENV[@]}" git clone --quiet --recurse-submodules "$url" "$UPDATE_SOURCE_COPY"; then
            echo "Error: could not clone $url into $UPDATE_SOURCE_COPY." >&2
            exit 1
        fi
        return 0
    fi
    checkout_git "$UPDATE_SOURCE_COPY" remote set-url origin "$url"
    branch=$(checkout_git "$UPDATE_SOURCE_COPY" symbolic-ref --short HEAD)
    if ! checkout_git "$UPDATE_SOURCE_COPY" fetch --quiet origin; then
        echo "Error: could not fetch $url into $UPDATE_SOURCE_COPY." >&2
        exit 1
    fi
    checkout_git "$UPDATE_SOURCE_COPY" checkout --quiet --force -B "$branch" "origin/$branch"
    checkout_git "$UPDATE_SOURCE_COPY" submodule update --init --recursive --quiet
}

register_system_updates() {
    local checkout="$1" aur="$2" installer="$3" manager
    if [[ $aur == true ]] || ! git -C "$checkout" rev-parse --git-dir >/dev/null 2>&1; then
        unregister_system_updates
        return 0
    fi
    echo "Registering $UPDATE_TITLE with system updates..."
    if $ATOMIC_SYSTEM; then
        prepare_update_source "$checkout"
        enable_update_unit "$checkout" "$installer" "$UPDATE_LOGIN_UNIT"
        return 0
    fi
    if ! manager=$(package_manager); then
        echo "No supported package manager found, so update with: git pull && ./install.sh"
        unregister_system_updates
        return 0
    fi
    prepare_update_source "$checkout"
    update_as_root install -Dm755 "$checkout/packaging/system-update" "$UPDATE_LIB_DIR/system-update"
    install_update_hook "$checkout" "$manager"
    printf '%s\n%s\n%s\n' "$UPDATE_SOURCE_COPY" "$(id -un)" "$installer" | update_as_root install -Dm644 /dev/stdin "$UPDATE_STATE_DIR/source"
    dependency_fingerprint "$manager" | update_as_root install -Dm644 /dev/stdin "$UPDATE_DEPENDENCIES_FILE"
    update_as_root rm -f "$UPDATE_STATE_DIR/update-failed"
    enable_update_unit "$checkout" "$installer" "$UPDATE_UNIT"
}

remove_system_update_files() {
    local entry source target mode
    for entry in "${UPDATE_HOOKS[@]}" "- $UPDATE_LEGACY_HOOK -"; do
        read -r source target mode <<<"$entry"
        if [[ -e $target ]]; then
            update_as_root rm -f "$target"
            remove_empty_directory "$(dirname "$target")"
        fi
    done
    if [[ -e $UPDATE_STATE_DIR || -e $UPDATE_LIB_DIR ]]; then
        update_as_root rm -rf "$UPDATE_STATE_DIR" "$UPDATE_LIB_DIR"
    fi
}

unregister_system_updates() {
    local reload=false
    remove_system_update_files
    disable_update_unit "$UPDATE_UNIT" && reload=true
    disable_update_unit "$UPDATE_LOGIN_UNIT" && reload=true
    if $reload; then
        systemctl --user daemon-reload
    fi
    rm -f "$UPDATE_PENDING" "$UPDATE_USER_LOG"
    rm -rf "${XDG_DATA_HOME:-$HOME/.local/share}/syncthing-monitor/installer" "$UPDATE_SOURCE_COPY"
    remove_empty_directory "${XDG_DATA_HOME:-$HOME/.local/share}/syncthing-monitor"
}

checkout_git() {
    env "${UPDATE_GIT_ENV[@]}" git -C "$1" "${@:2}"
}

pull_checkout() {
    local checkout="$1"
    checkout_git "$checkout" rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1 || return 1
    if ! checkout_git "$checkout" fetch --quiet; then
        echo "Could not fetch updates for $checkout."
        return 1
    fi
    [[ $(checkout_git "$checkout" rev-list --count 'HEAD..@{upstream}') -gt 0 ]] || return 1
    [[ -z $(checkout_git "$checkout" status --porcelain --untracked-files=no) ]] || return 1
    [[ $(checkout_git "$checkout" rev-list --count '@{upstream}..HEAD') -eq 0 ]] || return 1
    checkout_git "$checkout" merge --ff-only --quiet '@{upstream}' \
        && checkout_git "$checkout" submodule update --init --recursive --quiet
}

notification_runner() {
    "$@"
}

send_notification() {
    local title=$1 body=$2 icon=$3 hints=$4 timeout=$5 error
    if ! error=$(notification_runner gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications \
        --method org.freedesktop.Notifications.Notify "$UPDATE_TITLE" 0 "$icon" "$title" "$body" '[]' "$hints" "$timeout" 2>&1 >/dev/null); then
        printf '%s: could not send the "%s" desktop notification: %s\n' "$UPDATE_ID" "$title" "$error" >&2
    fi
    return 0
}

notify_updated() {
    rm -f "$UPDATE_PENDING"
    send_notification "$UPDATE_TITLE updated" "$1" system-software-update '{}' 10000
}

notify_update_failed() {
    send_notification "$UPDATE_TITLE update failed" \
        "The automatic update after a system update failed, so $UPDATE_TITLE may be broken. Read the log in $2, then run ./install.sh in $1 to retry." \
        dialog-error "{'urgency': <byte 2>}" 0
}

notify_update_skipped() {
    send_notification "$UPDATE_TITLE update skipped" \
        "The last automatic update failed for the current system and sources, so it was not tried again and $UPDATE_TITLE may be broken. Read the log in $2, then run ./install.sh in $1 to retry." \
        dialog-error "{'urgency': <byte 2>}" 0
}
