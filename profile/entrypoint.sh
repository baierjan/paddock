#!/bin/bash
set -eo pipefail

# Drop privileges from root (UID 0) to ai (UID 1000) if running inside VM/microVM (e.g. krun)
if [ "$(id -u)" = "0" ] && id ai >/dev/null 2>&1; then
    _uid="$(id -u ai)"
    _gid="$(id -g ai)"
    _home="/home/ai"
    export HOME="$_home"
    export USER="ai"
    export LOGNAME="ai"
    export TERM="${TERM:-xterm-256color}"
    # The guest's /tmp lacks the --tmpfs noexec,nosuid,nodev flags; reapply them.
    mount -o remount,bind,noexec,nosuid,nodev /tmp
    _caps=(--inh-caps=-all --bounding-set=-all)
    if [ "${PADDOCK_NESTED:-}" = "1" ]; then
        # Ambient setuid/setgid let the stock newuidmap/newgidmap work under --nnp.
        [[ "${PADDOCK_CTR_SIZE:-8g}" =~ ^[0-9]+[kKmMgG]?$ ]]
        mount -t tmpfs -o "size=${PADDOCK_CTR_SIZE:-8g}" tmpfs /var/lib/paddock/containers
        chown "${_uid}:${_gid}" /var/lib/paddock/containers
        # /run is a virtiofs share where even guest root cannot create directories.
        mount -t tmpfs -o mode=755 tmpfs /run
        touch /run/.containerenv
        install -d -m 700 -o "${_uid}" -g "${_gid}" "/run/user/${_uid}"
        chmod 666 /dev/net/tun
        export XDG_RUNTIME_DIR="/run/user/${_uid}"
        _caps=("--inh-caps=+setuid,+setgid" "--ambient-caps=+setuid,+setgid" "--bounding-set=-all,+setuid,+setgid")
    fi
    exec setpriv --reuid="${_uid}" --regid="${_gid}" --init-groups \
        "${_caps[@]}" --nnp \
        "$0" "$@"
fi

# Sourcing /etc/profile and dotfiles requires a login shell for both default and custom commands.
# shellcheck disable=SC2016
exec bash --login -c 'exec "$@"' paddock "$@"
