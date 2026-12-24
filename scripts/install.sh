#!/bin/sh
# Keep the piped installer in one function so a partial download cannot run it.
main() {
    set -efu
    LC_ALL=C
    export LC_ALL
    umask 077
    [ "$#" -le 1 ] || { echo 'Usage: install.sh [HUB]' >&2; exit 1; }
    command -v getent >/dev/null || { echo 'Missing required command: getent' >&2; exit 1; }
    hub=
    if [ "$#" -eq 1 ]; then
        hub=$1
        host=${hub%%:*}
        if [ "$host" != "$hub" ]; then
            port=${hub#*:}
            case $port in ''|0*|*[!0-9]*) echo 'Invalid hub port.' >&2; exit 1 ;; esac
            [ "${#port}" -le 5 ] && [ "$port" -le 65535 ] || { echo 'Invalid hub port.' >&2; exit 1; }
        fi
        invalid_host() { echo 'Invalid hub address.' >&2; exit 1; }
        case $host in ''|.*|*.|*..*|*[!A-Za-z0-9.-]*) invalid_host ;; esac
        [ "${#host}" -le 253 ] || invalid_host
        old_ifs=$IFS
        IFS=.
        set -- $host
        IFS=$old_ifs
        case $host in
            *[!0-9.]*)
                for label do
                    case $label in -*|*-) invalid_host ;; esac
                    [ "${#label}" -le 63 ] || invalid_host
                done ;;
            *)
                [ "$#" -eq 4 ] || invalid_host
                for octet do
                    case $octet in 0?*) invalid_host ;; esac
                    [ "${#octet}" -le 3 ] && [ "$octet" -le 255 ] || invalid_host
                done ;;
        esac
        # Stdin carries this script when piped; verification needs the terminal.
        if ! [ -t 0 ] 2>/dev/null < /dev/tty; then
            echo 'A terminal is required to verify the hub key; run from an interactive shell.' >&2
            exit 1
        fi
    fi
    case $(uname -sm) in
        'Linux x86_64') asset=silphroad-linux-x86_64 ;;
        'Linux aarch64') asset=silphroad-linux-arm64 ;;
        *) echo 'Silph Road requires Linux x86-64 or ARM64.' >&2; exit 1 ;;
    esac
    if [ "$(id -u)" = 0 ]; then
        echo 'Run as the user who will manage Silph Road, without sudo.' >&2
        exit 1
    fi
    for tool in curl sha256sum awk sudo systemctl mktemp; do
        command -v "$tool" >/dev/null || { echo "Missing required command: $tool" >&2; exit 1; }
    done

    base=https://github.com/sharkkhq/silphroad/releases/latest/download
    case ${HOME-} in /*) ;; *) echo 'Expected an absolute home directory.' >&2; exit 1 ;; esac
    dir=$(mktemp -d "$HOME/.silphroad-install.XXXXXXXX")
    trap 'cd /; rm -f "$dir/SHA256SUMS" "$dir/$asset"; rmdir "$dir"' EXIT
    trap 'exit 1' HUP INT TERM
    cd "$dir"
    echo "Downloading $asset from GitHub Releases..."
    for file in SHA256SUMS "$asset"; do
        curl -qfsSL --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 300 "$base/$file" -o "$file"
    done
    # Only check the requested asset, never other paths supplied by the manifest.
    digest=$(awk -v name="$asset" '$2 == name { print $1 }' SHA256SUMS)
    case $digest in ''|*[!0-9a-f]*) echo 'Missing or invalid release checksum.' >&2; exit 1 ;; esac
    printf '%s  %s\n' "$digest" "$asset" | sha256sum -c -
    chmod 700 "$asset"
    # Preserve the invoking user as operator; the installer resolves SUDO_USER.
    sudo "$dir/$asset" install
    if [ -z "$hub" ]; then
        echo 'Join your Road with: silphroad up <hub-name-or-ip>'
        return 0
    fi
    # The one-liner consumes stdin, so confirmation must come from the terminal.
    if ! /usr/local/bin/silphroad up "$hub" < /dev/tty; then
        echo "Silph Road is installed, but enrollment did not finish. Retry with: silphroad up $hub" >&2
        exit 1
    fi
}
main "$@"
