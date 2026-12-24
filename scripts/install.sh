#!/bin/sh
# Keep the piped installer in one function so a partial download cannot run it.
main() {
    set -eu
    umask 077
    case $(uname -sm) in
        'Linux x86_64') asset=silphroad-linux-x86_64 ;;
        'Linux aarch64') asset=silphroad-linux-arm64 ;;
        *) echo 'Silph Road requires Linux x86-64 or ARM64.' >&2; exit 1 ;;
    esac
    if [ "$(id -u)" = 0 ]; then
        echo 'Run as the user who will manage Silph Road, without sudo.' >&2
        exit 1
    fi
    for tool in curl sha256sum awk sudo systemctl; do
        command -v "$tool" >/dev/null || { echo "Missing required command: $tool" >&2; exit 1; }
    done

    base=https://github.com/sharkkhq/silphroad/releases/latest/download
    dir=$(mktemp -d "$HOME/.silphroad-install.XXXXXXXX")
    trap 'rm -f "$dir/SHA256SUMS" "$dir/$asset"; rmdir "$dir"' EXIT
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
    sudo "$dir/$asset" install
    echo 'Join your Road with: silphroad up <hub-name-or-ip>'
}
main
