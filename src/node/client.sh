# Embedded in the Linux executable. Arguments are never evaluated as shell code.
set -efu
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C
export PATH LC_ALL
self=$1 action=$2 target=${3-}
unset expected CDPATH
home=/var/lib/silphroad
bin=$home/silphroad
unit=/etc/systemd/system/silphroad-client.service
service=silphroad-client.service
ssh_client_dir=/etc/ssh/ssh_config.d
ssh_client_conf=$ssh_client_dir/50-silphroad.conf
sshd_dir=/etc/ssh/sshd_config.d
sshd_conf=$sshd_dir/50-silphroad.conf
color=
if [ -t 1 ] && [ -n "${TERM-}" ] && [ "$TERM" != dumb ] && [ -z "${NO_COLOR-}" ]; then color=yes; fi
success() {
    if [ "$color" ]; then printf '\033[1;32m✓\033[0m '; fi
    printf '%s\n' "$1"
}
stage() {
    if [ "$color" ] && [ -t 2 ]; then printf '\033[1;33m[%s]\033[0m %s\n' "$1" "$2" >&2; fi
}
die() {
    if [ "$color" ] && [ -t 2 ]; then printf '\033[1;31m✗\033[0m ' >&2; fi
    echo "silphroad: $*" >&2
    exit 1
}
profile_name() {
    case $1 in ''|-*|*[!A-Za-z0-9_-]*) die 'invalid Road name';; esac
    [ "${#1}" -le 255 ] || die 'Road name exceeds filesystem component length'
}
parse_server() {
    host=${server%:*}
    port=51800
    if [ "$host" != "$server" ]; then port=${server##*:}; fi
    case $host in ''|-*|*[!a-zA-Z0-9.-]*) die 'expected a hostname or IPv4 address';; esac
    case $port in ''|*[!0-9]*) die 'invalid UDP port';; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die 'invalid UDP port'
}
resolve() {
    parse_server
    case $host in
        *[!0-9.]*)
            records=$(getent ahostsv4 "$host") || die "cannot resolve $host"
            set -- $records
            host=$1;;
    esac
    endpoint=$host:$port
}
backup_endpoint() {
    server=$1
    case $server in
        \[*\]:*)
            host=${server%:*}; port=${server##*:}
            case $host in ''|*[^a-fA-F0-9:.\[\]]*) die 'invalid backup hub address';; esac
            case $port in ''|*[!0-9]*) die 'invalid backup hub port';; esac
            [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die 'invalid backup hub port'
            endpoint=$host:$port;;
        *) resolve;;
    esac
}
ssh_client_conf_body() {
    cat <<'SSHCONF'
# Managed by Silph Road
Host *.road
    ConnectTimeout 10
    ServerAliveInterval 5
    ServerAliveCountMax 3
    GlobalKnownHostsFile /run/silphroad-client/known_hosts /etc/ssh/ssh_known_hosts
SSHCONF
}
# Keep the machine-wide Road SSH client defaults in step with the installed client.
# Voluntarily skips unwritable or absent ssh_config.d directories.
write_ssh_client_conf() {
    [ -d "$ssh_client_dir" ] && [ ! -L "$ssh_client_dir" ] || return 0
    [ -w "$ssh_client_dir" ] || return 0
    [ ! -L "$ssh_client_conf" ] || return 0
    if [ -f "$ssh_client_conf" ] && ssh_client_conf_body | cmp -s - "$ssh_client_conf"; then return 0; fi
    conf_tmp=$(mktemp "$ssh_client_conf.XXXXXXXX") || return 0
    if ! ssh_client_conf_body > "$conf_tmp" || ! chmod 644 "$conf_tmp"; then
        rm -f "$conf_tmp"
        die 'cannot install SSH client configuration'
    fi
    mv -f "$conf_tmp" "$ssh_client_conf" || { rm -f "$conf_tmp"; die 'cannot install SSH client configuration'; }
}
unit_body() {
    cat <<'UNIT'
[Unit]
Description=Silph Road client
After=network-online.target ufw.service
Wants=network-online.target

[Service]
RuntimeDirectory=silphroad-client
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=restart
WorkingDirectory=/run/silphroad-client
ExecStart=/var/lib/silphroad/silphroad resume
Restart=always
RestartSec=5
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStopPost=-/var/lib/silphroad/silphroad dns-cleanup
ExecStopPost=/var/lib/silphroad/silphroad firewall cleanup
NoNewPrivileges=yes
EnvironmentFile=-/etc/default/silphroad

[Install]
WantedBy=multi-user.target
UNIT
}
# Write the service unit when missing or stale so existing installs upgrade on `up` or `reup`.
install_unit() {
    if [ -f "$unit" ] && [ ! -L "$unit" ] && unit_body | cmp -s - "$unit"; then return 0; fi
    if [ -L "$unit" ] || [ -d "$unit" ]; then die "refusing to replace $unit"; fi
    unit_tmp=$(mktemp "$unit.XXXXXXXX") || die 'cannot create unit file'
    if ! unit_body > "$unit_tmp" || ! chmod 644 "$unit_tmp"; then
        rm -f "$unit_tmp"
        die 'cannot write unit file'
    fi
    mv -f "$unit_tmp" "$unit" || { rm -f "$unit_tmp"; die 'cannot install unit file'; }
    systemctl daemon-reload
}
install_bin() {
    if [ -f "$bin" ] && [ ! -L "$bin" ] && [ "$(stat -c '%u:%a' "$bin")" = 0:700 ] && cmp -s "$self" "$bin"; then return 0; fi
    if [ -L "$bin" ] || [ -d "$bin" ]; then die "refusing to replace $bin"; fi
    bin_tmp=$(mktemp "$home/.client.XXXXXXXX") || die 'cannot copy client executable'
    if ! cp "$self" "$bin_tmp" || ! chmod 700 "$bin_tmp"; then
        rm -f "$bin_tmp"
        die 'cannot copy client executable'
    fi
    mv -f "$bin_tmp" "$bin" || { rm -f "$bin_tmp"; die 'cannot install client executable'; }
}
reload_sshd() {
    command -v systemctl >/dev/null 2>&1 || return 0
    if systemctl is-active --quiet sshd.service 2>/dev/null; then
        systemctl reload sshd.service || die 'cannot reload sshd'
    elif systemctl is-active --quiet ssh.service 2>/dev/null; then
        systemctl reload ssh.service || die 'cannot reload sshd'
    fi
    return 0
}
sshd_conf_body() {
    cat <<EOF
# Managed by Silph Road. Remove with: silphroad ssh disable
Match Address 10.10.0.0/24 User $1
    PubkeyAuthentication yes
    AuthorizedKeysFile .ssh/authorized_keys /run/silphroad-client/authorized_keys
Match all
EOF
}
valid_origin() {
    case $1 in https://?*) ;; *) return 1;; esac
    vo_rest=${1#https://}
    case $vo_rest in *[!a-z0-9.:-]*) return 1;; esac
    vo_host=${vo_rest%%:*}
    if [ "$vo_host" != "$vo_rest" ]; then
        vo_port=${vo_rest#*:}
        case $vo_port in ''|0*|*[!0-9]*) return 1;; esac
        [ "${#vo_port}" -le 5 ] || return 1
        [ "$vo_port" -ge 1 ] && [ "$vo_port" -le 65535 ] && [ "$vo_port" -ne 443 ] || return 1
    fi
    [ "${#vo_host}" -ge 1 ] && [ "${#vo_host}" -le 253 ] || return 1
    case $vo_host in .*|*.|*..*) return 1;; esac
    vo_ifs=$IFS
    IFS=.
    set -- $vo_host
    IFS=$vo_ifs
    for vo_lbl in "$@"; do
        [ "${#vo_lbl}" -ge 1 ] && [ "${#vo_lbl}" -le 63 ] || return 1
        case $vo_lbl in -*|*-|*[!a-z0-9-]*) return 1;; esac
    done
    return 0
}
valid_ver() {
    case $1 in [0-9]*) ;; *) return 1;; esac
    case $1 in *[!0-9A-Za-z.+-]*) return 1;; esac
    [ "${#1}" -ge 1 ] && [ "${#1}" -le 40 ]
}
detect_arch() {
    case "$(uname -sm)" in
        'Linux x86_64')
            arch_key=linux_x86_64
            elf_mach=3e00
            ;;
        'Linux aarch64')
            arch_key=linux_arm64
            elf_mach=b700
            ;;
        *)
            die 'requires Linux x86-64 or ARM64'
            ;;
    esac
}
check_elf() {
    elf_hdr=$(od -An -tx1 -N20 "$1" 2>/dev/null | tr -d ' \n\r\t') || die 'cannot read candidate binary'
    [ "${#elf_hdr}" = 40 ] || die 'candidate is not a valid ELF64 executable'
    case $elf_hdr in
        7f454c46020101*) ;;
        *) die 'candidate is not a Linux ELF64 little-endian binary';;
    esac
    elf_type=$(printf '%s' "$elf_hdr" | cut -c33-36)
    case $elf_type in
        0200|0300) ;;
        *) die 'candidate is not an ELF64 executable';;
    esac
    elf_got=$(printf '%s' "$elf_hdr" | cut -c37-40)
    [ "$elf_got" = "$elf_mach" ] || die "candidate ELF architecture mismatch (expected $arch_key)"
}
parse_manifest() {
    mf_size=$(wc -c < "$1") || die 'cannot read version manifest'
    [ "$mf_size" -gt 0 ] && [ "$mf_size" -le 65536 ] || die 'version manifest size out of range'
    mf_parsed=$(awk -v arch="$arch_key" '
    function fail() { exit 1 }
    function skip_ws() {
        while (pos <= n) {
            c = substr(s, pos, 1)
            if (c == " " || c == "\t" || c == "\r" || c == "\n") pos++
            else break
        }
    }
    function read_str(   out, ch, hex, hi) {
        if (substr(s, pos, 1) != "\"") fail()
        pos++
        out = ""
        while (pos <= n) {
            ch = substr(s, pos, 1)
            if (ch == "\"") { pos++; return out }
            if (ch == "\\") {
                pos++
                if (pos > n) fail()
                ch = substr(s, pos, 1)
                if (ch == "\"" || ch == "\\" || ch == "/") { out = out ch; pos++ }
                else if (ch == "b") { out = out "\b"; pos++ }
                else if (ch == "f") { out = out "\f"; pos++ }
                else if (ch == "n") { out = out "\n"; pos++ }
                else if (ch == "r") { out = out "\r"; pos++ }
                else if (ch == "t") { out = out "\t"; pos++ }
                else if (ch == "u") {
                    if (pos + 4 > n) fail()
                    hex = substr(s, pos + 1, 4)
                    if (hex !~ /^[0-9A-Fa-f]{4}$/) fail()
                    out = out "\\u" hex
                    pos += 5
                } else fail()
            } else {
                out = out ch
                pos++
            }
        }
        fail()
    }
    function skip_val(   ch, d) {
        skip_ws()
        if (pos > n) fail()
        ch = substr(s, pos, 1)
        if (ch == "\"") { read_str(); return }
        if (ch == "{") {
            pos++; d = 1
            while (pos <= n && d > 0) {
                ch = substr(s, pos, 1)
                if (ch == "\"") read_str()
                else if (ch == "{") { d++; pos++ }
                else if (ch == "}") { d--; pos++ }
                else pos++
            }
            if (d != 0) fail()
            return
        }
        if (ch == "[") {
            pos++; d = 1
            while (pos <= n && d > 0) {
                ch = substr(s, pos, 1)
                if (ch == "\"") read_str()
                else if (ch == "[") { d++; pos++ }
                else if (ch == "]") { d--; pos++ }
                else pos++
            }
            if (d != 0) fail()
            return
        }
        while (pos <= n) {
            ch = substr(s, pos, 1)
            if (ch == "," || ch == "}" || ch == "]" || ch == " " || ch == "\t" || ch == "\r" || ch == "\n") break
            pos++
        }
    }
    function parse_arch_obj(   k, ch) {
        if (substr(s, pos, 1) != "{") fail()
        pos++
        while (1) {
            skip_ws()
            if (pos > n) fail()
            if (substr(s, pos, 1) == "}") { pos++; return }
            k = read_str()
            skip_ws()
            if (substr(s, pos, 1) != ":") fail()
            pos++
            skip_ws()
            if (k == "url") {
                if (has_url) fail()
                m_url = read_str(); has_url = 1
            } else if (k == "sha256") {
                if (has_sha) fail()
                m_sha = read_str(); has_sha = 1
            } else {
                skip_val()
            }
            skip_ws()
            ch = substr(s, pos, 1)
            if (ch == ",") pos++
            else if (ch == "}") { pos++; return }
            else fail()
        }
    }
    { s = s $0 "\n" }
    END {
        n = length(s); pos = 1
        has_ver = 0; has_arch = 0; has_url = 0; has_sha = 0
        skip_ws()
        if (substr(s, pos, 1) != "{") fail()
        pos++
        while (1) {
            skip_ws()
            if (pos > n) fail()
            if (substr(s, pos, 1) == "}") { pos++; break }
            k = read_str()
            skip_ws()
            if (substr(s, pos, 1) != ":") fail()
            pos++
            skip_ws()
            if (k == "version") {
                if (has_ver) fail()
                m_ver = read_str(); has_ver = 1
            } else if (k == arch) {
                if (has_arch) fail()
                parse_arch_obj(); has_arch = 1
            } else {
                skip_val()
            }
            skip_ws()
            ch = substr(s, pos, 1)
            if (ch == ",") pos++
            else if (ch == "}") { pos++; break }
            else fail()
        }
        skip_ws()
        if (pos <= n) fail()
        if (!has_ver || !has_arch || !has_url || !has_sha) fail()
        printf "%s\t%s\t%s\n", m_ver, m_url, m_sha
    }' "$1") || die "invalid version.json manifest (missing version or $arch_key entry)"
    mf_ifs=$IFS
    IFS=$(printf '\t')
    set -- $mf_parsed
    IFS=$mf_ifs
    [ "$#" = 3 ] || die 'invalid version.json manifest'
    manifest_ver=$1
    manifest_url=$2
    manifest_sha=$3
    valid_ver "$manifest_ver" || die "invalid version in manifest: $manifest_ver"
    case $manifest_url in /?*) ;; *) die "invalid download URL in manifest: $manifest_url";; esac
    case $manifest_url in *[!A-Za-z0-9._/-]*|*..*|*//*) die "invalid download URL in manifest: $manifest_url";; esac
    [ "${#manifest_sha}" = 64 ] || die 'invalid sha256 in manifest'
    case $manifest_sha in *[!0-9a-f]*) die 'invalid sha256 in manifest';; esac
}
release_key() {
    rk_key=${release_key_arg:-${SILPHROAD_RELEASE_KEY:-}}
    if [ -z "$rk_key" ] && { [ -e /var/lib/silphroad/release.pub ] || [ -L /var/lib/silphroad/release.pub ]; }; then rk_key=/var/lib/silphroad/release.pub; fi
    if [ -z "$rk_key" ]; then
        [ "$release_required" = 1 ] && die 'signature required but no trusted release key configured'
        return 0
    fi
    [ -f "$rk_key" ] && [ ! -L "$rk_key" ] && [ -r "$rk_key" ] || die "invalid trusted release key: $rk_key"
    if [ "$rk_key" = /var/lib/silphroad/release.pub ] && [ "$(stat -c '%u:%a' "$rk_key")" != 0:644 ] && [ "$(stat -c '%u:%a' "$rk_key")" != 0:600 ]; then die 'unsafe trusted release key'; fi
    command -v openssl >/dev/null 2>&1 || die 'missing openssl for release signature verification'
    release_required=1
}
verify_manifest() {
    vm_manifest=$1 vm_url=$2 vm_remote=$3
    parse_manifest "$vm_manifest"
    if [ "$release_required" != 1 ]; then return 0; fi
    vm_sig=$(mktemp) || die 'cannot stage manifest signature'
    if [ "$vm_remote" = 1 ]; then
        if ! curl -qfsSL --proto =https --proto-redir =https --tlsv1.2 --max-redirs 5 --connect-timeout 15 --max-time 60 "$vm_url.sig" -o "$vm_sig"; then
            if ! curl -qfsSL --proto =https --proto-redir =https --tlsv1.2 --max-redirs 5 --connect-timeout 15 --max-time 60 "$vm_url.signature" -o "$vm_sig"; then
                rm -f "$vm_sig"; die 'cannot download signed manifest signature'
            fi
        fi
    else
        [ -f "$vm_url.sig" ] && [ ! -L "$vm_url.sig" ] && cp "$vm_url.sig" "$vm_sig" || { rm -f "$vm_sig"; die 'missing manifest signature'; }
    fi
    vm_size=$(wc -c < "$vm_sig") || die 'cannot read manifest signature'
    [ "$vm_size" -gt 0 ] && [ "$vm_size" -le 4096 ] || { rm -f "$vm_sig"; die 'invalid manifest signature size'; }
    if [ "$vm_size" != 64 ] && [ "$vm_size" != 256 ] && [ "$vm_size" != 384 ] && [ "$vm_size" != 512 ]; then
        if ! openssl base64 -d -A -in "$vm_sig" -out "$vm_sig.raw" 2>/dev/null; then rm -f "$vm_sig" "$vm_sig.raw"; die 'invalid manifest signature encoding'; fi
        mv -f "$vm_sig.raw" "$vm_sig" || die 'cannot decode manifest signature'
    fi
    if openssl pkeyutl -verify -pubin -inkey "$rk_key" -rawin -in "$vm_manifest" -sigfile "$vm_sig" >/dev/null 2>&1 || openssl dgst -sha256 -verify "$rk_key" -signature "$vm_sig" "$vm_manifest" >/dev/null 2>&1; then
        rm -f "$vm_sig"; return 0
    fi
    rm -f "$vm_sig"; die 'manifest signature verification failed'
}
read_pinned_url_from() {
    rp_dir=$1
    rp_f=$rp_dir/update-url
    if [ -L "$rp_dir" ]; then die "expected a private root-owned $rp_dir"; fi
    [ -d "$rp_dir" ] || return 1
    [ "$(stat -c '%u:%a' "$rp_dir")" = 0:700 ] || die "expected a private root-owned $rp_dir"
    if [ -L "$rp_f" ]; then die "refusing to follow symlink $rp_f"; fi
    [ -e "$rp_f" ] || return 1
    [ -f "$rp_f" ] || die "invalid update-url in $rp_f"
    [ "$(stat -c '%u:%a' "$rp_f")" = 0:600 ] || die "expected root-owned mode 0600 $rp_f"
    awk 'NR > 1 { exit 1 }' "$rp_f" || die "invalid update-url in $rp_f"
    rp_url=
    IFS= read -r rp_url < "$rp_f" || true
    if [ "$rp_url" = github ]; then
        pinned_url=--github
        return 0
    fi
    valid_origin "$rp_url" || die "invalid update-url in $rp_f"
    pinned_url=$rp_url
    return 0
}
read_update_url() {
    pinned_url=
    if read_pinned_url_from "$home"; then return 0; fi
    if read_pinned_url_from /opt/silphroad; then return 0; fi
    return 1
}
read_runtime_versions() {
    rt_svc_ver=
    rt_hub_ver=
    rt_f=/run/silphroad-client/version.info
    [ -f "$rt_f" ] && [ ! -L "$rt_f" ] && [ -r "$rt_f" ] || return 0
    while IFS=' ' read -r rt_tag rt_ver rt_proto rt_extra; do
        [ -n "$rt_proto" ] && [ -z "$rt_extra" ] || continue
        valid_ver "$rt_ver" || continue
        if [ "$rt_tag" = client ] && [ -z "$rt_svc_ver" ]; then
            rt_svc_ver=$rt_ver
        elif [ "$rt_tag" = hub ] && [ -z "$rt_hub_ver" ]; then
            rt_hub_ver=$rt_ver
        fi
    done < "$rt_f"
}
do_update_check() {
    uc_is_root=$1
    uc_src=$2
    if [ "$uc_is_root" = 1 ]; then
        if [ -f /usr/local/bin/silphroad ] && [ ! -L /usr/local/bin/silphroad ] && [ -r /usr/local/bin/silphroad ] && [ -x /usr/local/bin/silphroad ]; then
            uc_bin=/usr/local/bin/silphroad
        elif [ -f /opt/silphroad/silphroad ] && [ ! -L /opt/silphroad/silphroad ] && [ -r /opt/silphroad/silphroad ] && [ -x /opt/silphroad/silphroad ]; then
            uc_bin=/opt/silphroad/silphroad
        else
            uc_bin=$self
        fi
    else
        uc_bin=$self
    fi
    uc_cli_ver=$("$uc_bin" version --short 2>/dev/null || echo unknown)
    echo "CLI: $uc_cli_ver"
    read_runtime_versions
    if [ -n "$rt_svc_ver" ]; then
        if [ "$rt_svc_ver" != "$uc_cli_ver" ]; then
            echo "Service: $rt_svc_ver (restart needed: silphroad reup)"
        else
            echo "Service: $rt_svc_ver"
        fi
    fi
    if [ -n "$rt_hub_ver" ]; then
        echo "Hub: $rt_hub_ver"
    fi
    if [ -z "$uc_src" ] && [ "$uc_is_root" = 1 ]; then
        if read_update_url; then uc_src=$pinned_url; fi
    fi
    if [ -z "$uc_src" ]; then
        [ "$uc_is_root" = 1 ] || die 'operator socket unavailable; cannot check the configured update source'
        echo 'Source: none (configure with: sudo silphroad update --set-url --github or --set-url https://...)'
        return 0
    fi
    detect_arch
    release_key
    command -v sha256sum >/dev/null || die 'missing sha256sum'
    stage '1/2' 'Checking installed client'
    uc_cur_sha=$(sha256sum "$uc_bin" | awk '{print $1}')
    if [ "$uc_src" = --github ] || case $uc_src in https://*) true;; *) false;; esac; then
        command -v curl >/dev/null || die 'missing curl'
        upd_tmp1=$(mktemp) || die 'cannot create temp file'
        stage '2/2' 'Fetching release information'
        if [ "$uc_src" = --github ]; then
            curl -qfsSL --proto =https --proto-redir =https --tlsv1.2 --max-redirs 5 --connect-timeout 15 --max-time 60 \
                'https://github.com/sharkkhq/silphroad/releases/latest/download/version.json' -o "$upd_tmp1" \
                || die 'cannot download version manifest from GitHub'
            uc_label=GitHub
        else
            valid_origin "$uc_src" || die 'invalid HTTPS origin (expected https://host[:port])'
            curl -qfsS --proto =https --tlsv1.2 --connect-timeout 15 --max-time 60 \
                "$uc_src/version.json" -o "$upd_tmp1" \
                || die "cannot download $uc_src/version.json"
            uc_label=$uc_src
        fi
        if [ "$uc_src" = --github ]; then uc_manifest_url='https://github.com/sharkkhq/silphroad/releases/latest/download/version.json'; else uc_manifest_url="$uc_src/version.json"; fi
        verify_manifest "$upd_tmp1" "$uc_manifest_url" 1
        rm -f "$upd_tmp1"
        upd_tmp1=
        echo "Available: $manifest_ver ($uc_label)"
        if [ "$uc_cur_sha" = "$manifest_sha" ]; then
            success 'Status: Up to date'
        else
            echo "Status: Update available ($uc_cli_ver -> $manifest_ver)"
        fi
    else
        die 'update --check expects an HTTPS origin or --github'
    fi
}
upd_tmp1= upd_tmp2= upd_tmp3=
bak_usr= bak_home= bak_opt= bak_unit=
swapped_usr=0 swapped_home=0 swapped_opt=0 swapped_unit=0
client_was_active=0 mesh_was_active=0
control=${4-}
operator_uid=${5-}
release_required=0
release_key_arg=
if [ "$control" = signed ] || [ "$control" = require-signature ]; then
    if [ "$control" = require-signature ]; then release_required=1; fi
    release_key_arg=${5-}
    control=
fi
if [ "$action" = hub-ops ] && [ "${4-}" = --dir ]; then control=; fi
upd_cleanup() {
    uc_rc=$?
    for uc_f in "$upd_tmp1" "$upd_tmp2" "$upd_tmp3" "$bak_usr" "$bak_home" "$bak_opt" "$bak_unit"; do
        if [ -n "$uc_f" ]; then rm -f "$uc_f"; fi
    done
    if [ "$control" = control ]; then
        if [ "$uc_rc" = 0 ]; then printf '\002'; else printf '\003'; fi
    fi
}
set_upd_traps() {
    trap upd_cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}
# The operational commands are available without entering the operator handler.
report_sanitize() {
    awk -v redact="$1" -v names="$report_names" '
    function field(s, key,    re, m, a, out) {
        re="\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]*\""
        out=""
        while (match(s, re)) {
            m=substr(s,RSTART,RLENGTH); a=substr(s,1,RSTART-1); s=substr(s,RSTART+RLENGTH)
            sub(/:[[:space:]]*"[^"]*"/, ":\"[REDACTED]\"", m)
            out = out a m
        }
        return out s
    }
    function clean(s,    t) {
        t=s
        gsub(/(https?:\/\/)[^ "]+/, "[REDACTED]", t)
        gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/, "[REDACTED]", t)
        gsub(/[0-9A-Fa-f]*:[0-9A-Fa-f:]+/, "[REDACTED]", t)
        return t
    }
    {
        line=$0
        if (line ~ /-----BEGIN [A-Z ]*PRIVATE KEY-----/ || line ~ /[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Rr][Ii][Vv][Aa][Tt][Ee][ _-]*[Kk][Ee][Yy]/) {
            if (line ~ /"[a-z_]+"[[:space:]]*:/) {
                gsub(/"(token|secret|password|private_key|invite|invitation|key)"[[:space:]]*:[[:space:]]*"[^"]*"/, "\"[REDACTED]\":\"[REDACTED]\"", line)
                if (line ~ /[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Rr][Ii][Vv][Aa][Tt][Ee][ _-]*[Kk][Ee][Yy]/) line="[REDACTED sensitive line]"
            } else line="[REDACTED sensitive line]"
        }
        gsub(/[A-Za-z0-9+\/_-]{43}=?/, "[REDACTED]", line)
        if (redact == 1) {
            line=clean(line)
            for (i=1; i<=13; i++) line=field(line, (i==1 ? "name" : i==2 ? "hostname" : i==3 ? "host" : i==4 ? "domain" : i==5 ? "server" : i==6 ? "endpoint" : i==7 ? "interface" : i==8 ? "user" : i==9 ? "username" : i==10 ? "profile" : i==11 ? "address" : i==12 ? "ip" : "source"))
            if (match(line, /^[[:space:]]*(Peer|Host|Hostname|Device|Node|Server|Hub):[[:space:]]*[^[:space:]]+/)) {
                m=substr(line, RSTART, RLENGTH)
                sub(/:[[:space:]]*[^[:space:]]+$/, ": [REDACTED]", m)
                line=substr(line, 1, RSTART-1) m substr(line, RSTART+RLENGTH)
            }
            gsub(/[A-Za-z0-9_-]*[A-Za-z_-][A-Za-z0-9_-]*([.][A-Za-z0-9_-]+)+/, "[REDACTED]", line)
            n=split(names, known, " ")
            for (i=1; i<=n; i++) if (length(known[i])>1) gsub(known[i], "[REDACTED]", line)
        }
        print line
    }'
}
report_command() {
    printf '\n== %s ==\n' "$1"
    shift
    if "$@" 2>&1; then :; else printf 'unavailable (command failed)\n'; fi
}
completion() {
    case $1 in
        bash) cat <<'COMPLETION'
_silphroad_words() {
    case "$1" in
        peers) if [ -r /run/silphroad-client/peers ]; then awk 'NF==3 {print $3}' /run/silphroad-client/peers; fi;;
        services) if [ -r /run/silphroad-client/services ]; then awk 'NF==4 {print $2}' /run/silphroad-client/services; fi;;
        profiles) if [ -d /var/lib/silphroad/profiles ]; then for p in /var/lib/silphroad/profiles/*; do [ -d "$p" ] && printf '%s\n' "${p##*/}"; done; fi;;
    esac
}
_silphroad() {
    local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD-1]} cmd=${COMP_WORDS[1]} words=
    if [ "$COMP_CWORD" -eq 1 ]; then words='help version install up reup down status doctor ping logs logout register services firewall update ssh devices approve remove standalone genkey pubkey road discover hub join client service mesh-service check-client mesh managed dial listen create invite switch leave repair uninstall report completion events connections';
    else case "$cmd" in
        hub) words='init status restart update backup restore';;
        completion) words='bash zsh fish';;
        report) words='--unredacted';;
        status) words='--watch --json';;
        logs) words='--follow --since';;
        services|devices) words='--json';;
        events) words='--json --once';;
        update) words='--rollback --check --force --set-url --clear-url --github --release-key --require-signature';;
        ssh) words='enable disable status'; [ "$prev" = ssh ] && words="$words $(_silphroad_words peers)";;
        doctor|ping|approve|remove) words=$(_silphroad_words peers);;
        switch) words=$(_silphroad_words profiles);;
        register) words=$(_silphroad_words services);;
        firewall) words='status apply cleanup';;
        road) words='init policy version status invite enroll approve grant revoke map';;
        standalone) words='init invite export import run status devices allow deny remove';;
        leave|uninstall) words='--purge';;
    esac; fi
    if [ "$prev" = --dir ]; then COMPREPLY=($(compgen -d -- "$cur")); return; fi
    if [ "$cmd" = hub ] && [ "$prev" = init ]; then words='--dir --name'; fi
    COMPREPLY=($(compgen -W "$words" -- "$cur"))
}
complete -F _silphroad silphroad
COMPLETION
        ;;
        zsh) cat <<'COMPLETION'
#compdef silphroad
_silphroad() {
    local -a candidates; local cmd=${words[2]} prev=${words[CURRENT-1]}
    if (( CURRENT == 2 )); then
        candidates=(help version install up reup down status doctor ping logs logout register services firewall update ssh devices approve remove standalone genkey pubkey road discover hub join client service mesh-service check-client mesh managed dial listen create invite switch leave repair uninstall report completion events connections)
    else case "$cmd" in
        hub) candidates=(init status restart update backup restore);;
        completion) candidates=(bash zsh fish);;
        report) candidates=(--unredacted);;
        status) candidates=(--watch --json);;
        logs) candidates=(--follow --since);;
        services|devices) candidates=(--json);;
        events) candidates=(--json --once);;
        update) candidates=(--rollback --check --force --set-url --clear-url --github --release-key --require-signature);;
        ssh) candidates=(enable disable status);;
        doctor|ping|approve|remove|ssh) if [[ -r /run/silphroad-client/peers ]]; then candidates+=("${(@f)$(awk 'NF==3 {print $3}' /run/silphroad-client/peers)}"); fi;;
        register) if [[ -r /run/silphroad-client/services ]]; then candidates=("${(@f)$(awk 'NF==4 {print $2}' /run/silphroad-client/services)}"); fi;;
        switch) if [[ -d /var/lib/silphroad/profiles ]]; then candidates=(/var/lib/silphroad/profiles/*(/:t)); fi;;
        firewall) candidates=(status apply cleanup);;
        road) candidates=(init policy version status invite enroll approve grant revoke map);;
        standalone) candidates=(init invite export import run status devices allow deny remove);;
        leave|uninstall) candidates=(--purge);;
    esac; fi
    if [[ $cmd == hub && $prev == init ]]; then candidates=(--dir --name); fi
    _describe 'silphroad' candidates
}
compdef _silphroad silphroad
COMPLETION
        ;;
        fish) cat <<'COMPLETION'
function __silphroad_peers
    if test -r /run/silphroad-client/peers
        awk 'NF==3 {print $3}' /run/silphroad-client/peers
    end
end
function __silphroad_services
    if test -r /run/silphroad-client/services
        awk 'NF==4 {print $2}' /run/silphroad-client/services
    end
end
function __silphroad_profiles
    if test -d /var/lib/silphroad/profiles
        for p in /var/lib/silphroad/profiles/*
            if test -d "$p"; basename "$p"; end
        end
    end
end
complete -c silphroad -f
complete -c silphroad -n '__fish_use_subcommand' -a 'help version install up reup down status doctor ping logs logout register services firewall update ssh devices approve remove standalone genkey pubkey road discover hub join client service mesh-service check-client mesh managed dial listen create invite switch leave repair uninstall report completion events connections'
complete -c silphroad -n '__fish_seen_subcommand_from hub' -a 'init status restart update backup restore'
complete -c silphroad -n '__fish_seen_subcommand_from completion' -a 'bash zsh fish'
complete -c silphroad -n '__fish_seen_subcommand_from report' -a '--unredacted'
complete -c silphroad -n '__fish_seen_subcommand_from status services devices' -a '--json'
complete -c silphroad -n '__fish_seen_subcommand_from status' -a '--watch'
complete -c silphroad -n '__fish_seen_subcommand_from logs' -a '--follow --since'
complete -c silphroad -n '__fish_seen_subcommand_from events' -a '--json --once'
complete -c silphroad -n '__fish_seen_subcommand_from update' -a '--rollback --check --force --set-url --clear-url --github --release-key --require-signature'
complete -c silphroad -n '__fish_seen_subcommand_from doctor ping approve remove ssh' -a '(__silphroad_peers)'
complete -c silphroad -n '__fish_seen_subcommand_from ssh' -a 'enable disable status'
complete -c silphroad -n '__fish_seen_subcommand_from register' -a '(__silphroad_services)'
complete -c silphroad -n '__fish_seen_subcommand_from switch' -a '(__silphroad_profiles)'
complete -c silphroad -n '__fish_seen_subcommand_from firewall' -a 'status apply cleanup'
complete -c silphroad -n '__fish_seen_subcommand_from road' -a 'init policy version status invite enroll approve grant revoke map'
complete -c silphroad -n '__fish_seen_subcommand_from standalone' -a 'init invite export import run status devices allow deny remove'
complete -c silphroad -n '__fish_seen_subcommand_from leave uninstall' -a '--purge'
COMPLETION
        ;;
        *) die 'usage: silphroad completion bash|zsh|fish';;
    esac
}
if [ "$action" = completion ]; then completion "$target"; exit 0; fi
if [ "$action" = report ]; then
    [ -z "$target" ] || [ "$target" = --unredacted ] || die 'usage: silphroad report [--unredacted]'
    redact=1; if [ "$target" = --unredacted ]; then redact=0; fi
    report_names=
    if [ -r /run/silphroad-client/peers ]; then report_names=$(awk 'NF==3 && $3~/^[a-z0-9-]+$/ {printf "%s ",$3}' /run/silphroad-client/peers); fi
    if [ -f "$home/identity" ] && [ ! -L "$home/identity" ]; then
        read -r report_server report_pin report_name < "$home/identity" || :
        report_names="$report_names ${report_name-} ${report_server%%:*}"
    fi
    {
        report_command version "$self" version
        report_command 'OS/kernel' uname -srm
        if [ -r /etc/os-release ]; then report_command OS cat /etc/os-release; fi
        report_command 'unit status' systemctl status --no-pager -l "$service" silphroad-mesh.service silphroad-hub.service
        report_command doctor "$self" doctor
        report_command 'status JSON' "$self" status --json
        report_command 'peers JSON' "$self" status --json
        report_command 'services JSON' "$self" services --json
        if command -v journalctl >/dev/null 2>&1; then
            report_command logs journalctl --no-pager -n 100 -u "$service" -u silphroad-mesh.service -u silphroad-hub.service
        fi
    } | report_sanitize "$redact"
    exit 0
fi
hub_files='road.db hub.key invite.key hub.info silphroad-hub.service'
hub_safe() {
    [ -d "$1" ] && [ ! -L "$1" ] || die "invalid hub directory: $1"
    [ "$(stat -c %u "$1")" = "$(id -u)" ] && [ "$(stat -c %a "$1")" = 700 ] || die 'use a private hub directory (mode 0700)'
}
hub_file() {
    [ ! -L "$1" ] && [ ! -d "$1" ] || die "unsafe hub file: $1"
    [ ! -e "$1" ] || { [ -f "$1" ] && [ "$(stat -c '%u:%h' "$1")" = "$(id -u):1" ]; } || die "unsafe hub file: $1"
}
hub_backup() {
    hb_out=$1
    [ -n "$hb_out" ] || hb_out=hub-backup.tar.gz
    case $hb_out in /*) ;; *) hb_out=$PWD/$hb_out;; esac
    [ ! -e "$hb_out" ] && [ ! -L "$hb_out" ] || die "refusing to replace $hb_out"
    hb_parent=${hb_out%/*}; [ -n "$hb_parent" ] || hb_parent=/
    [ -d "$hb_parent" ] && [ ! -L "$hb_parent" ] || die "invalid backup directory: $hb_parent"
    hb_tmp=$(mktemp "$hb_parent/.silphroad-backup.XXXXXXXX") || die 'cannot create hub backup'
    hb_list=
    for hb_f in $hub_files; do hub_file "$hb_f"; if [ -e "$hb_f" ]; then hb_list="${hb_list-} $hb_f"; fi; done
    [ -f road.db ] && [ -f hub.key ] || die 'hub backup requires road.db and hub.key'
    if ! tar -czf "$hb_tmp" $hb_list || ! chmod 600 "$hb_tmp" || ! mv -T "$hb_tmp" "$hb_out"; then
        rm -f "$hb_tmp"; die 'cannot write hub backup'
    fi
    printf '%s\n' "$hb_out"
}
hub_restore() {
    hr_in=$1
    [ -f "$hr_in" ] && [ ! -L "$hr_in" ] && [ -r "$hr_in" ] || die 'cannot read hub backup'
    hr_tmp=$(mktemp -d "$PWD/.silphroad-restore.XXXXXXXX") || die 'cannot stage hub restore'
    trap 'if [ -n "${hr_tmp-}" ]; then rm -rf "$hr_tmp"; fi' EXIT
    tar -tzf "$hr_in" > "$hr_tmp/list" || die 'invalid hub backup archive'
    [ -s "$hr_tmp/list" ] || die 'empty hub backup archive'
    hr_seen=
    while IFS= read -r hr_f; do
        case $hr_f in road.db|hub.key|invite.key|hub.info|silphroad-hub.service) ;; *) die "unsafe hub backup member: $hr_f";; esac
        case " $hr_seen " in *" $hr_f "*) die "duplicate hub backup member: $hr_f";; esac
        hr_seen="${hr_seen-} $hr_f"
    done < "$hr_tmp/list"
    case $hr_seen in *road.db*) ;; *) die 'hub backup missing road.db';; esac
    case $hr_seen in *hub.key*) ;; *) die 'hub backup missing hub.key';; esac
    tar -xzf "$hr_in" -C "$hr_tmp" --no-same-owner --no-same-permissions || die 'cannot extract hub backup'
    for hr_f in $hr_seen; do
        [ -f "$hr_tmp/$hr_f" ] && [ ! -L "$hr_tmp/$hr_f" ] && [ "$(stat -c %h "$hr_tmp/$hr_f")" = 1 ] || die "unsafe hub backup member: $hr_f"
        hub_file "$hr_f"
    done
    (cd "$hr_tmp" && "$self" road status >/dev/null) || die 'invalid hub backup database'
    "$self" pubkey < "$hr_tmp/hub.key" >/dev/null || die 'invalid hub backup key'
    if [ -f road.db ] && [ -f hub.key ]; then
        hr_pre=$(mktemp "$PWD/.silphroad-pre-restore.XXXXXXXX") || die 'cannot stage pre-restore backup'
        rm -f "$hr_pre"
        hub_backup "$hr_pre" || die 'cannot back up before restore'
        echo "Pre-restore backup: $hr_pre"
    fi
    for hr_f in $hr_seen; do
        hr_stage=$(mktemp "$PWD/.$hr_f.XXXXXXXX") || die 'cannot stage restored file'
        if ! cp "$hr_tmp/$hr_f" "$hr_stage" || ! chmod 600 "$hr_stage"; then
            rm -f "$hr_stage"; die "cannot stage $hr_f (pre-restore backup: ${hr_pre-})"
        fi
        mv -T "$hr_stage" "$hr_tmp/.$hr_f.stage" || die 'cannot stage restored file'
    done
    for hr_f in $hr_seen; do
        if ! mv -T "$hr_tmp/.$hr_f.stage" "$hr_f"; then
            if [ -n "${hr_pre-}" ]; then tar -xzf "$hr_pre" -C "$PWD" --no-same-owner --no-same-permissions || die 'cannot roll back failed restore'; fi
            die "cannot restore $hr_f (pre-restore backup: ${hr_pre-})"
        fi
    done
    rm -rf "$hr_tmp"; hr_tmp=
    trap - EXIT
    echo 'Hub restored.'
}
hub_service() {
    if [ -f silphroad-hub.service ] && [ ! -L silphroad-hub.service ]; then
        if [ ! -f /etc/systemd/system/silphroad-hub.service ] && [ ! -L /etc/systemd/system/silphroad-hub.service ]; then
            systemctl link "$PWD/silphroad-hub.service" || die 'cannot link hub service'
            systemctl daemon-reload || die 'cannot reload systemd'
        fi
    fi
}
hub_ops() {
    ho=$1; ho_arg=$2
    case $ho in status|restart|update|backup|restore) ;; *) die 'usage: silphroad hub status|restart|update|backup|restore';; esac
    if [ "$ho" = status ]; then
        [ -z "$ho_arg" ] || die 'hub status takes no argument'
        "$self" road status || die 'cannot read hub status'
        if command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet silphroad-hub.service 2>/dev/null; then echo 'Hub: active'
            else echo 'Hub: inactive or not installed'; fi
        fi
        return 0
    fi
    if [ "$ho" = restart ]; then
        [ -z "$ho_arg" ] || die 'hub restart takes no argument'
        hub_service
        systemctl restart silphroad-hub.service || die 'cannot restart hub service'
        echo 'Hub restarted.'; return 0
    fi
    if [ "$ho" = backup ]; then hub_backup "$ho_arg"; return 0; fi
    if [ "$ho" = restore ]; then if [ -z "$ho_arg" ]; then ho_arg=hub-backup.tar.gz; fi; hub_restore "$ho_arg"; return 0; fi
    if [ "$ho" = update ]; then
        ho_backup=$(mktemp "$PWD/.silphroad-pre-update.XXXXXXXX") || die 'cannot stage hub backup'
        rm -f "$ho_backup"
        hub_backup "$ho_backup" || die 'cannot back up hub before update'
        echo "Pre-update backup: $ho_backup"
        if [ -n "$ho_arg" ]; then "$self" update "$ho_arg"; else "$self" update; fi || {
            echo 'Hub update failed; hub data was not changed.' >&2
            return 1
        }
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet silphroad-hub.service 2>/dev/null; then
            if ! systemctl restart silphroad-hub.service; then
                "$self" update --rollback || die 'cannot roll back hub update'
                systemctl restart silphroad-hub.service || die 'cannot restart restored hub'
                die 'hub restart failed; rolled back update'
            fi
        fi
        echo 'Hub update complete.'
    fi
}
if [ "$action" = hub-ops ]; then
    hub_safe "$PWD"
    hub_ops "$target" "${4-}"
    exit 0
fi
if [ "$action" = hub-init ]; then
    profile=$4
    profile_name "$profile"
    server=${SILPHROAD_HUB-$(uname -n):51800}
    parse_server
    if [ ! -e "$target" ]; then mkdir -m 700 -- "$target"; fi
    [ -d "$target" ] && [ ! -L "$target" ] || die 'expected a hub directory'
    cd -- "$target"
    [ "$(stat -c '%u:%a' .)" = "$(id -u):700" ] || die 'use a private hub directory (mode 0700)'
    dir=$(pwd -P)
    case $dir$self in *[!a-zA-Z0-9./_+@\ -]*) die 'unsupported character in service path';; esac
    set -C
    for file in road.db hub.key invite.key hub.info silphroad-hub.service; do
        [ ! -e "$file" ] && [ ! -L "$file" ] || die "refusing to replace $file"
    done
    road=$(od -An -N8 -tu8 /dev/urandom | tr -d ' ')
    "$self" genkey > hub.key
    head -c 32 /dev/urandom | base64 > invite.key
    "$self" road init "$road" all
    printf '%s %s:%s\n' "$profile" "$host" "$port" > hub.info
    cat > silphroad-hub.service <<EOF
[Unit]
Description=Silph Road hub ($profile)
After=network-online.target

[Service]
User=$(id -u)
WorkingDirectory=$dir
StandardInput=file:$dir/hub.key
ExecStart="$self" hub 0.0.0.0:$port
Restart=on-failure
UMask=0077
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
    echo "Created $profile (Road $road) in $dir"
    echo "Hub key: $("$self" pubkey < hub.key)"
    echo "Review and install $dir/silphroad-hub.service, or run here: silphroad hub 0.0.0.0:$port < hub.key"
    exit 0
fi
if [ "$action" = invite ]; then
    case $target in ''|0*|*[!0-9]*) die 'expected a positive TTL in seconds';; esac
    now=$(date +%s)
    [ "$target" -le "$((9223372036854775807 - now))" ] || die 'invitation expiry out of range'
    read -r profile server < hub.info || die 'run invite in the initialized hub directory'
    profile_name "$profile"
    server=${SILPHROAD_HUB-$server}
    parse_server
    status=$("$self" road status) || die 'cannot read Road ID'
    road=${status%% *}
    pin=$("$self" pubkey < hub.key) || die 'cannot read hub key'
    exec "$self" sign-invite "sr1:$profile:$host:$port:$road:$((now + target)):$pin" < invite.key
fi
if [ "$action" = join ]; then
    case $target in *[!a-zA-Z0-9.:_+/=-]*) die 'invalid invitation';; esac
    IFS=: read -r _ profile host port expected _ pin _ <<EOF
$target
EOF
    profile_name "$profile"
    server=$host:$port
    parse_server
    target=$server
fi
preflight() {
    command -v ip >/dev/null 2>&1 || die 'preflight: missing ip (iproute2)'
    [ -c /dev/net/tun ] && [ -r /dev/net/tun ] && [ -w /dev/net/tun ] || die 'preflight: /dev/net/tun unavailable; check TUN support and access'
    pf_routes=$(ip -4 route show table all 2>/dev/null) || die 'preflight: cannot check routes for 10.10.0.0/24'
    pf_list=$(printf '%s\n' "$pf_routes" | awk '
        function ip2int(s,    b) {
            if (split(s, b, ".") != 4) return -1
            return ((b[1]*256 + b[2])*256 + b[3])*256 + b[4]
        }
        function overlap(a,    p,n,bits,net,target,minbits,shift) {
            n=split(a,p,"/"); if(n==1) bits=32; else bits=p[2]+0
            if(bits==0 || bits>32) return 0
            net=ip2int(p[1]); if(net<0) return 0
            target=168427520 # 10.10.0.0
            minbits=(bits<24 ? bits : 24)
            shift=2^(32-minbits)
            return int(net/shift)==int(target/shift)
        }
        {
            kind=""
            if($1=="local" || $1=="broadcast" || $1=="throw") next
            if($1=="unicast") { for(i=1;i<NF;i++) $i=$(i+1); NF-- }
            else if($1=="blackhole" || $1=="unreachable" || $1=="prohibit") {
                kind=$1; for(i=1;i<NF;i++) $i=$(i+1); NF--
            }
            if($1 !~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+([\/][0-9]+)?$/) next
            if(overlap($1)) {
                dev=""
                for(i=2;i<NF;i++) if($i=="dev") { dev=$(i+1); break }
                if(kind != "") print $1, kind
                else print $1, dev
            }
        }') || die 'preflight: cannot parse routes'
    if [ -n "$pf_list" ]; then
        while IFS=' ' read -r pf_route pf_dev; do
            [ -n "$pf_dev" ] || die 'preflight: 10.10.0.0/24 overlaps an existing route'
            case $pf_dev in sr[0-9]*|${SILPHROAD_IFACE:-sr0}) ;; *) die "preflight: 10.10.0.0/24 overlaps an existing route ($pf_route dev $pf_dev)";; esac
            pf_link=$(ip -d -o link show dev "$pf_dev" 2>/dev/null) || die "preflight: cannot verify Road interface $pf_dev"
            case " $pf_link " in *' tun type tun '*) ;; *) die "preflight: 10.10.0.0/24 overlaps non-TUN interface $pf_dev";; esac
            pf_addr=$(ip -o -4 addr show dev "$pf_dev" 2>/dev/null) || die "preflight: cannot verify Road address on $pf_dev"
            if [ -f "$home/assignment" ] && [ ! -L "$home/assignment" ]; then
                read -r pf_road pf_version pf_slot < "$home/assignment" || die 'preflight: cannot read assignment'
                case $pf_slot in ''|*[!0-9]*) die 'preflight: invalid assignment';; esac
                case " $pf_addr " in *" 10.10.0.$((pf_slot + 1))/24 "*) ;; *) die "preflight: 10.10.0.0/24 overlaps $pf_dev with a different address";; esac
            fi
            case $pf_route in 10.10.0.0/24) ;; *) die "preflight: 10.10.0.0/24 overlaps an existing route ($pf_route dev $pf_dev)";; esac
        done <<EOF
$pf_list
EOF
    fi
}
connectivity() {
    cv_runtime=${1:-/run/silphroad-client}
    [ -f "$cv_runtime/.presence" ] && [ ! -L "$cv_runtime/.presence" ] || return 1
    cv_data=$(od -An -v -tu1 -N272 "$cv_runtime/.presence" 2>/dev/null) || return 1
    printf '%s\n' "$cv_data" | awk -v now="$(date +%s)" '
        {for(i=1;i<=NF;i++) b[n++]=$i}
        END { if(n!=272 || b[16]!=1) exit 1; for(i=7;i>=0;i--) expiry=expiry*256+b[i]; if(expiry<=now || expiry>now+12) exit 1; for(i=17;i<271;i++) if(b[i]>2) exit 1; for(i=17;i<271;i++) if(b[i]>0) active++; if(active) printf "%d peer(s) active\n",active; else print "no active peers" }'
}
post_connectivity() {
    pc_runtime=/run/silphroad-client
    pc_mode=${2:-warn}
    pc_pid=0
    if command -v systemctl >/dev/null 2>&1; then pc_pid=$(systemctl show -p MainPID --value "${1:-$service}" 2>/dev/null) || :; fi
    case $pc_pid in ''|0|*[!0-9]*) pc_pid=0;; esac
    if [ "$pc_pid" = 0 ]; then
        if [ "$pc_mode" = strict ]; then echo 'Connectivity: runtime unavailable (no running service report).' >&2; return 1; fi
        echo 'Connectivity: runtime unavailable (no running service report).'; return 0
    fi
    pc_i=0
    while [ "$pc_i" -lt 8 ]; do
        if pc_peers=$(connectivity "$pc_runtime"); then echo "Connectivity: hub connected; $pc_peers."; return 0; fi
        pc_i=$((pc_i + 1)); if [ "$pc_i" -lt 8 ]; then sleep 1; fi
    done
    if [ "$pc_mode" = warn ]; then echo 'Connectivity: hub not connected (no fresh service report).' >&2; return 0; fi
    echo 'Connectivity: hub not connected (no fresh service report).' >&2
    return 1
}
if [ "$action" = update-check-local ]; then
    set_upd_traps
    do_update_check 0 "$target"
    exit 0
fi
[ "$(id -u)" = 0 ] || die 'run this command with sudo'
if [ "$control" = control ]; then
    # The control handler must return through EXIT, not exec the final command.
    exec 2>&1
    set_upd_traps
fi
if [ "$action" = ping ]; then
    "$self" ping "$target"
    exit 0
fi
if [ "$action" = update-check ]; then
    if [ "$control" != control ]; then set_upd_traps; fi
    [ "$control" != control ] || [ -z "$target" ] || die 'administrator privileges required'
    do_update_check 1 "$target"
    exit 0
fi
if [ "$action" = update-set-url ]; then
    [ "$control" != control ] || die 'administrator privileges required'
    if [ "$target" = --github ]; then
        url_val=github
    else
        valid_origin "$target" || die 'invalid HTTPS origin (expected https://host[:port] or --github)'
        url_val=$target
    fi
    if [ -d /opt/silphroad ] && [ ! -d "$home" ]; then
        url_dir=/opt/silphroad
    else
        url_dir=$home
        if [ ! -e "$home" ]; then mkdir -m 700 "$home"; fi
    fi
    [ -d "$url_dir" ] && [ ! -L "$url_dir" ] && [ "$(stat -c '%u:%a' "$url_dir")" = 0:700 ] || die "expected a private root-owned $url_dir"
    [ ! -L "$url_dir/update-url" ] && [ ! -d "$url_dir/update-url" ] || die "refusing to replace $url_dir/update-url"
    set_upd_traps
    upd_tmp1=$(mktemp "$url_dir/.update-url.XXXXXXXX") || die 'cannot write update-url'
    printf '%s\n' "$url_val" > "$upd_tmp1" || die 'cannot write update-url'
    chmod 600 "$upd_tmp1" || die 'cannot set update-url permissions'
    mv -f "$upd_tmp1" "$url_dir/update-url" || die 'cannot install update-url'
    upd_tmp1=
    if [ "$url_val" = github ]; then
        echo 'Update source set to GitHub Releases.'
    else
        echo "Update URL set to $url_val."
    fi
    exit 0
fi
if [ "$action" = update-clear-url ]; then
    [ "$control" != control ] || die 'administrator privileges required'
    [ -z "$target" ] || die 'update --clear-url takes no argument'
    for uc_d in "$home" /opt/silphroad; do
        if [ -d "$uc_d" ] && [ ! -L "$uc_d" ] && [ "$(stat -c '%u:%a' "$uc_d")" = 0:700 ] && [ -f "$uc_d/update-url" ] && [ ! -L "$uc_d/update-url" ]; then
            rm -f "$uc_d/update-url"
        fi
    done
    if [ ! -e "$home" ] && [ ! -L "$home" ] && [ ! -e /opt/silphroad ] && [ ! -L /opt/silphroad ]; then
        mkdir -m 700 "$home" || die "cannot create $home"
    fi
    echo 'Update URL cleared.'
    exit 0
fi
if [ "$action" = update ] || [ "$action" = update-force ] || [ "$action" = update-rollback ]; then
    if [ "$control" != control ]; then set_upd_traps; fi
    if [ "$control" = control ]; then
        [ "$action" = update ] && [ -z "$target" ] || die 'administrator privileges required'
    fi
    detect_arch
    release_key
    for uc_cmd in sha256sum od mktemp stat flock; do
        command -v "$uc_cmd" >/dev/null || die "missing $uc_cmd"
    done
    # Lock state directory early so concurrent updates cannot interleave.
    if [ -L "$home" ]; then die "expected a private root-owned $home"; fi
    if [ -d "$home" ]; then
        [ "$(stat -c '%u:%a' "$home")" = 0:700 ] || die "expected a private root-owned $home"
        exec 9< "$home"
        flock -n 9 || die 'another client command is running; interrupt any pending up and retry'
    elif [ -d /opt/silphroad ] && [ ! -L /opt/silphroad ]; then
        [ "$(stat -c '%u:%a' /opt/silphroad)" = 0:700 ] || die 'expected a private root-owned /opt/silphroad'
        exec 9< /opt/silphroad
        flock -n 9 || die 'another update is already running'
    fi
    # Pick an executable target directory for staging (safe even when /tmp is mounted noexec).
    if [ -d "$home" ]; then
        upd_stage_dir=$home
    elif [ -d /opt/silphroad ] && [ ! -L /opt/silphroad ]; then
        upd_stage_dir=/opt/silphroad
    else
        if [ ! -e /usr/local/bin ]; then mkdir -m 755 /usr/local/bin || die 'cannot create /usr/local/bin'; fi
        [ -d /usr/local/bin ] && [ ! -L /usr/local/bin ] || die 'invalid /usr/local/bin'
        upd_stage_dir=/usr/local/bin
    fi
    previous=$upd_stage_dir/silphroad.prev
    upd_src=$target
    upd_remote=0
    if [ "$action" = update-rollback ]; then
        for file in "$previous" "$previous.sha256"; do
            [ -f "$file" ] && [ ! -L "$file" ] && [ "$(stat -c '%u:%a' "$file")" = 0:600 ] || die "missing or unsafe rollback file: $file"
        done
        upd_src=$previous
    fi
    if [ -z "$upd_src" ]; then
        read_update_url || die 'no update URL configured; run: sudo silphroad update --set-url https://... (or pass a URL, --github, or local binary path)'
        upd_src=$pinned_url
    fi
    stage '1/3' 'Staging client update'
    if [ "$upd_src" = --github ]; then
        upd_remote=1
        command -v curl >/dev/null || die 'missing curl'
        upd_tmp1=$(mktemp "$upd_stage_dir/.manifest.XXXXXXXX") || die 'cannot create temp file'
        curl -qfsSL --proto =https --proto-redir =https --tlsv1.2 --max-redirs 5 --connect-timeout 15 --max-time 60 \
            'https://github.com/sharkkhq/silphroad/releases/latest/download/version.json' -o "$upd_tmp1" \
            || die 'cannot download version manifest from GitHub'
        verify_manifest "$upd_tmp1" 'https://github.com/sharkkhq/silphroad/releases/latest/download/version.json' 1
        rm -f "$upd_tmp1"
        upd_tmp1=
        upd_rel=${manifest_url#/}
        case $upd_rel in ''|*/*) die "invalid download URL in manifest: $manifest_url";; esac
        upd_tmp2=$(mktemp "$upd_stage_dir/.cand.XXXXXXXX") || die 'cannot create temp file'
        curl -qfsSL --proto =https --proto-redir =https --tlsv1.2 --max-redirs 5 --connect-timeout 15 --max-time 300 \
            "https://github.com/sharkkhq/silphroad/releases/latest/download/$upd_rel" -o "$upd_tmp2" \
            || die 'cannot download binary from GitHub'
    elif case $upd_src in https://*) true;; *) false;; esac; then
        upd_remote=1
        valid_origin "$upd_src" || die 'invalid HTTPS origin (expected https://host[:port])'
        command -v curl >/dev/null || die 'missing curl'
        upd_tmp1=$(mktemp "$upd_stage_dir/.manifest.XXXXXXXX") || die 'cannot create temp file'
        curl -qfsS --proto =https --tlsv1.2 --connect-timeout 15 --max-time 60 \
            "$upd_src/version.json" -o "$upd_tmp1" \
            || die "cannot download $upd_src/version.json"
        verify_manifest "$upd_tmp1" "$upd_src/version.json" 1
        rm -f "$upd_tmp1"
        upd_tmp1=
        upd_tmp2=$(mktemp "$upd_stage_dir/.cand.XXXXXXXX") || die 'cannot create temp file'
        curl -qfsS --proto =https --tlsv1.2 --connect-timeout 15 --max-time 300 \
            "${upd_src}${manifest_url}" -o "$upd_tmp2" \
            || die "cannot download ${upd_src}${manifest_url}"
    elif [ -d "$upd_src" ]; then
        [ "$control" != control ] || die 'administrator privileges required'
        [ -f "$upd_src/version.json" ] && [ ! -L "$upd_src/version.json" ] || die 'missing local version manifest'
        detect_arch
        upd_remote=1
        upd_tmp1=$(mktemp "$upd_stage_dir/.manifest.XXXXXXXX") || die 'cannot create temp file'
        cp "$upd_src/version.json" "$upd_tmp1" || die 'cannot stage local manifest'
        verify_manifest "$upd_tmp1" "$upd_src/version.json" 0
        rm -f "$upd_tmp1"; upd_tmp1=
        upd_tmp2=$(mktemp "$upd_stage_dir/.cand.XXXXXXXX") || die 'cannot create temp file'
        case $manifest_url in /*) upd_local=$upd_src$manifest_url;; *) die 'invalid local manifest URL';; esac
        [ -f "$upd_local" ] && [ ! -L "$upd_local" ] || die 'missing local manifest binary'
        cp "$upd_local" "$upd_tmp2" || die 'cannot stage candidate binary'
    else
        [ "$control" != control ] || die 'administrator privileges required'
        if [ "$release_required" = 1 ] && [ "$action" != update-rollback ]; then die 'signed manifest required; pass a release directory or HTTPS origin'; fi
        [ -f "$upd_src" ] && [ ! -L "$upd_src" ] && [ -r "$upd_src" ] && [ -s "$upd_src" ] || die "cannot read candidate binary: $upd_src"
        upd_tmp2=$(mktemp "$upd_stage_dir/.cand.XXXXXXXX") || die 'cannot create temp file'
        cp "$upd_src" "$upd_tmp2" || die 'cannot stage candidate binary'
    fi
    stage '2/3' 'Verifying client'
    cand=$upd_tmp2
    if [ "$upd_remote" = 1 ]; then
        printf '%s  %s\n' "$manifest_sha" "$cand" | sha256sum -c - >/dev/null || die 'SHA-256 verification failed'
    fi
    if [ "$action" = update-rollback ]; then
        read -r digest < "$previous.sha256" || die 'cannot read rollback checksum'
        case $digest in ''|*[!a-f0-9]*) die 'invalid rollback checksum';; esac
        printf '%s  %s\n' "$digest" "$cand" | sha256sum -c - >/dev/null || die 'rollback SHA-256 verification failed'
    fi
    check_elf "$cand"
    chmod 700 "$cand" || die 'cannot set candidate permissions'
    new_ver=$("$cand" version --short) || die 'candidate failed version check'
    valid_ver "$new_ver" || die "candidate reported invalid version: $new_ver"
    if [ "$upd_remote" = 1 ]; then
        [ "$new_ver" = "$manifest_ver" ] || die "binary version ($new_ver) does not match manifest ($manifest_ver)"
    fi
    if [ -f /usr/local/bin/silphroad ] && [ ! -L /usr/local/bin/silphroad ]; then
        inst_bin=/usr/local/bin/silphroad
    elif [ -f /opt/silphroad/silphroad ] && [ ! -L /opt/silphroad/silphroad ]; then
        inst_bin=/opt/silphroad/silphroad
    else
        inst_bin=$self
    fi
    old_ver=$("$inst_bin" version --short 2>/dev/null || echo unknown)
    if [ "$action" != update-force ]; then
        cand_sha=$(sha256sum "$cand" | awk '{print $1}')
        inst_sha=$(sha256sum "$inst_bin" | awk '{print $1}')
        up_to_date=1
        if [ "$cand_sha" != "$inst_sha" ]; then up_to_date=0; fi
        if [ -f "$bin" ] && [ ! -L "$bin" ] && ! cmp -s "$cand" "$bin"; then up_to_date=0; fi
        if [ -f /opt/silphroad/silphroad ] && [ ! -L /opt/silphroad/silphroad ] && ! cmp -s "$cand" /opt/silphroad/silphroad; then up_to_date=0; fi
        read_runtime_versions
        if [ -n "$rt_svc_ver" ] && [ "$rt_svc_ver" != "$new_ver" ]; then up_to_date=0; fi
        if [ "$up_to_date" = 1 ]; then
            success "Already up to date ($new_ver)."
            exit 0
        fi
    fi
    rollback_update() {
        rb_msg=$1
        if [ "$swapped_unit" = 1 ]; then
            if [ -n "$bak_unit" ] && [ -f "$bak_unit" ]; then
                mv -f "$bak_unit" "$unit" 2>/dev/null || true
                bak_unit=
            else
                rm -f "$unit" 2>/dev/null || true
            fi
            systemctl daemon-reload 2>/dev/null || true
        fi
        if [ "$swapped_opt" = 1 ] && [ -n "$bak_opt" ] && [ -f "$bak_opt" ]; then
            mv -f "$bak_opt" /opt/silphroad/silphroad 2>/dev/null || true
            bak_opt=
        fi
        if [ "$swapped_home" = 1 ] && [ -n "$bak_home" ] && [ -f "$bak_home" ]; then
            mv -f "$bak_home" "$bin" 2>/dev/null || true
            bak_home=
        fi
        if [ "$swapped_usr" = 1 ] && [ -n "$bak_usr" ] && [ -f "$bak_usr" ]; then
            mv -f "$bak_usr" /usr/local/bin/silphroad 2>/dev/null || true
            bak_usr=
        fi
        if [ "$client_was_active" = 1 ]; then
            systemctl restart "$service" 2>/dev/null || true
        fi
        if [ "$mesh_was_active" = 1 ]; then
            systemctl restart silphroad-mesh.service 2>/dev/null || true
        fi
        die "$rb_msg (rolled back to previous version)"
    }
    stage_backup() {
        sb_path=$1 sb_dir=$2 sb_name=$3
        sb_bak=$(mktemp "$sb_dir/.$sb_name.bak.XXXXXXXX") || return 1
        cp -p "$sb_path" "$sb_bak" || { rm -f "$sb_bak"; return 1; }
        printf '%s' "$sb_bak"
    }
    atomic_install_bin() {
        ai_src=$1 ai_dir=$2 ai_name=$3 ai_mode=$4
        ai_dest=$ai_dir/$ai_name
        [ ! -L "$ai_dest" ] && [ ! -d "$ai_dest" ] || return 1
        upd_tmp3=$(mktemp "$ai_dir/.$ai_name.XXXXXXXX") || return 1
        cp "$ai_src" "$upd_tmp3" || return 1
        chmod "$ai_mode" "$upd_tmp3" || return 1
        mv -f "$upd_tmp3" "$ai_dest" || return 1
        upd_tmp3=
    }
    stage '3/3' 'Installing client'
    # Ignore SIGPIPE across the critical swap/restart window so client disconnect cannot abort mid-swap.
    trap '' PIPE
    update_verify=0
    if [ -f "$home/assignment" ] || [ -f /opt/silphroad/mesh.service ] || [ -f /opt/silphroad/invitation ]; then
        if connectivity /run/silphroad-client >/dev/null 2>&1; then update_verify=1; fi
        if command -v systemctl >/dev/null 2>&1; then
            update_pid=$(systemctl show -p MainPID --value "$service" 2>/dev/null) || :
            case ${update_pid:-} in ''|0|*[!0-9]*) ;; *) update_verify=1;; esac
        fi
    fi
    if [ -f /usr/local/bin/silphroad ] || [ ! -d /opt/silphroad ]; then
        if [ ! -e /usr/local/bin ]; then mkdir -m 755 /usr/local/bin || die 'cannot create /usr/local/bin'; fi
        [ -d /usr/local/bin ] && [ ! -L /usr/local/bin ] || die 'invalid /usr/local/bin'
        if [ -f /usr/local/bin/silphroad ] && [ ! -L /usr/local/bin/silphroad ]; then
            bak_usr=$(stage_backup /usr/local/bin/silphroad /usr/local/bin silphroad) || die 'cannot back up /usr/local/bin/silphroad'
        fi
        atomic_install_bin "$cand" /usr/local/bin silphroad 755 || rollback_update 'cannot install /usr/local/bin/silphroad'
        swapped_usr=1
    fi
    if [ -d "$home" ] && { [ -f "$home/assignment" ] || [ -f "$bin" ]; }; then
        if [ -f "$bin" ] && [ ! -L "$bin" ]; then
            bak_home=$(stage_backup "$bin" "$home" silphroad) || rollback_update "cannot back up $bin"
        fi
        atomic_install_bin "$cand" "$home" silphroad 700 || rollback_update "cannot install $bin"
        swapped_home=1
        write_ssh_client_conf || rollback_update 'cannot update SSH client configuration'
        if command -v systemctl >/dev/null 2>&1 && systemctl list-units --no-pager >/dev/null 2>&1; then
            if [ -f "$unit" ] && [ ! -L "$unit" ]; then
                bak_unit=$(stage_backup "$unit" /etc/systemd/system silphroad-client.service) || rollback_update "cannot back up $unit"
            fi
            if ! (install_unit); then rollback_update "cannot install $unit"; fi
            swapped_unit=1
            if systemctl is-active --quiet "$service"; then
                client_was_active=1
                systemctl restart "$service" || rollback_update "cannot restart $service"
            fi
        fi
    fi
    if [ -f /opt/silphroad/silphroad ] && [ ! -L /opt/silphroad/silphroad ]; then
        [ -d /opt/silphroad ] && [ ! -L /opt/silphroad ] && [ "$(stat -c '%u:%a' /opt/silphroad)" = 0:700 ] || rollback_update 'expected a private root-owned /opt/silphroad'
        bak_opt=$(stage_backup /opt/silphroad/silphroad /opt/silphroad silphroad) || rollback_update 'cannot back up /opt/silphroad/silphroad'
        atomic_install_bin "$cand" /opt/silphroad silphroad 700 || rollback_update 'cannot install /opt/silphroad/silphroad'
        swapped_opt=1
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet silphroad-mesh.service 2>/dev/null; then
            mesh_was_active=1
            systemctl restart silphroad-mesh.service || rollback_update 'cannot restart silphroad-mesh.service'
        fi
    fi
    if [ "$update_verify" = 1 ]; then
        if [ "$client_was_active" = 1 ]; then post_connectivity "$service" strict || rollback_update 'post-restart connectivity verification failed'; fi
        if [ "$mesh_was_active" = 1 ]; then post_connectivity silphroad-mesh.service strict || rollback_update 'post-restart connectivity verification failed'; fi
    fi
    # Only publish a recovery point after every active service restarted.
    backup=${bak_usr:-${bak_opt:-$bak_home}}
    if [ -n "$backup" ] && valid_ver "$old_ver" && ! cmp -s "$backup" "$cand"; then
        upd_tmp3=$(mktemp "$upd_stage_dir/.prev.XXXXXXXX") || rollback_update 'cannot stage rollback binary'
        cp "$backup" "$upd_tmp3" || rollback_update 'cannot retain rollback binary'
        digest=$(sha256sum "$upd_tmp3") || rollback_update 'cannot checksum rollback binary'
        if [ -n "$upd_tmp1" ]; then rm -f "$upd_tmp1"; fi
        upd_tmp1=$(mktemp "$upd_stage_dir/.sha.XXXXXXXX") || rollback_update 'cannot stage rollback checksum'
        printf '%s\n' "${digest%% *}" > "$upd_tmp1" || rollback_update 'cannot retain rollback checksum'
        mv -fT "$upd_tmp3" "$previous" && mv -fT "$upd_tmp1" "$previous.sha256" || rollback_update 'cannot publish rollback files'
        upd_tmp1= upd_tmp3=
    fi
    trap - PIPE
    if (
        set +f
        tab=$(printf '\t')
        for cmdf in /proc/[0-9]*/cmdline; do
            [ -r "$cmdf" ] || continue
            cmd=$(tr '\0' '\t' < "$cmdf" 2>/dev/null || true)
            IFS=$tab read -r arg0 arg1 _rest <<EOF
$cmd
EOF
            case $arg0 in
                silphroad|*/silphroad)
                    if [ "$arg1" = hub ]; then exit 0; fi
                    ;;
            esac
        done
        exit 1
    ); then
        echo "Note: a silphroad hub process is running; restart your hub service to use $new_ver."
    fi
    if [ -n "$old_ver" ] && [ "$old_ver" != unknown ]; then
        success "Updated Silph Road: $old_ver -> $new_ver"
    else
        success "Updated Silph Road to $new_ver"
    fi
    exit 0
fi
if [ "$action" = resume ]; then
    read -r server pin name < "$home/identity"
    read -r road version slot < "$home/assignment"
    resolve
    set -- service "$endpoint" "$pin" "$road" "$version" "$slot"
    if [ -n "${BACKUP_HUB:-${SILPHROAD_BACKUP_HUB-}}" ]; then
        backup_endpoint "${BACKUP_HUB:-${SILPHROAD_BACKUP_HUB-}}"
        set -- "$@" --backup-hub "$endpoint"
    fi
    if [ -n "${BACKUP_TCP_HUB:-${SILPHROAD_BACKUP_TCP_HUB-}}" ]; then
        backup_endpoint "${BACKUP_TCP_HUB:-${SILPHROAD_BACKUP_TCP_HUB-}}"
        set -- "$@" --backup-tcp-hub "$endpoint"
    fi
    # Runtime files are read by ssh, sshd and unprivileged status queries.
    umask 022
    "$bin" firewall watch </dev/null &
    exec "$bin" "$@" < "$home/node.key"
fi
if [ "$action" = register ]; then
    case $target in ''|*[!a-z0-9-]*) die 'invalid service name';; esac
    cd /run/silphroad-client || die 'start the client first'
    [ -f profiles ] || die 'service registration is unavailable'
    awk -v name="$target" -v uid="$operator_uid" '$1 == name && (uid == "" || $4 == uid) { found=1 } END { exit !found }' profiles ||
        die 'no service profile for this user and name'
    "$self" firewall apply
    awk -v name="$target" '$1 == name { print "Registered:", $1, $2 ":" $3; found=1; exit } END { exit !found }' offers ||
        die 'no matching listener on the Road address'
    exit 0
fi
if [ "$action" = status ]; then
    if [ "$color" ]; then printf '\033[1;33m◆ Silph Road\033[0m\n'; fi
    if [ ! -f "$home/identity" ]; then
        echo "Version: $("$self" version --short)"
        echo 'Not registered'
        exit 0
    fi
    read -r server pin name < "$home/identity"
    echo "$name on $server"
    if [ ! -f "$home/assignment" ]; then
        echo "Version: $("$self" version --short)"
        echo 'Registration incomplete; run silphroad up'
        exit 0
    fi
    read -r road version slot < "$home/assignment"
    echo "Address: 10.10.0.$((slot + 1))"
    if ! systemctl is-active --quiet "$service"; then
        echo "Version: $("$self" version --short)"
        echo 'Disconnected'
        exit 0
    fi
    cd /run/silphroad-client || die 'service starting'
    "$self" firewall status
    "$self" connections
    exit 0
fi
refresh_ssh_firewall() {
    if [ -f /run/silphroad-client/firewall.link ]; then
        "$self" firewall apply || die 'SSH configuration changed but firewall refresh failed; check silphroad firewall status'
    fi
}
if [ "$action" = ssh-disable ]; then
    [ -z "$target" ] || die 'ssh disable takes no argument'
    if [ -d "$sshd_conf" ]; then die "refusing to remove directory $sshd_conf"; fi
    sshd_backup=
    if [ -e "$sshd_conf" ] || [ -L "$sshd_conf" ]; then
        if [ -f "$sshd_conf" ] && [ ! -L "$sshd_conf" ]; then
            sshd_backup=$(mktemp "$sshd_conf.prev.XXXXXXXX") || die 'cannot back up sshd configuration'
            if ! cp -p "$sshd_conf" "$sshd_backup"; then
                rm -f "$sshd_backup"
                die 'cannot back up sshd configuration'
            fi
        fi
        rm -f "$sshd_conf" || { if [ -n "$sshd_backup" ]; then rm -f "$sshd_backup"; fi; die 'cannot remove sshd configuration'; }
    fi
    if command -v sshd >/dev/null 2>&1; then
        if ! sshd -t; then
            if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"; fi
            die 'sshd configuration check failed after disable; restored previous configuration'
        fi
        if command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet sshd.service 2>/dev/null; then
                if ! systemctl reload sshd.service; then
                    if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"; fi
                    die 'cannot reload sshd; restored previous configuration'
                fi
            elif systemctl is-active --quiet ssh.service 2>/dev/null; then
                if ! systemctl reload ssh.service; then
                    if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"; fi
                    die 'cannot reload sshd; restored previous configuration'
                fi
            fi
        fi
    fi
    if [ -n "$sshd_backup" ]; then rm -f "$sshd_backup"; fi
    refresh_ssh_firewall
    echo 'Road SSH disabled.'
    exit 0
fi
if [ "$action" = ssh-enable ]; then
    if [ "$control" = control ]; then
        # A remote operator may only enable Road SSH for their own account.
        [ -z "$target" ] || die 'ssh enable takes no user argument'
        case $operator_uid in ''|0|0*|*[!0-9]*) die 'ssh enable requires a local operator user';; esac
        ssh_user=$(getent passwd "$operator_uid" | cut -d: -f1)
        [ -n "$ssh_user" ] || die 'ssh enable requires a local operator user'
        [ "$ssh_user" != root ] || die 'root cannot enable Road SSH'
        id -u -- "$ssh_user" >/dev/null 2>&1 || die 'ssh enable requires a local operator user'
        [ "$(id -u -- "$ssh_user")" = "$operator_uid" ] || die 'not the operator user'
    else
        ssh_user=${target-}
        if [ -z "$ssh_user" ]; then
            ssh_user=${SUDO_USER-}
            [ "$ssh_user" != root ] || die 'pass the user explicitly to enable Road SSH for root'
        fi
        [ -n "$ssh_user" ] || die 'usage: silphroad ssh enable [USER]'
        if [ "$ssh_user" = root ] && [ "${target-}" != root ]; then
            die 'pass the user explicitly to enable Road SSH for root'
        fi
        id -u -- "$ssh_user" >/dev/null 2>&1 || die "unknown user: $ssh_user"
    fi
    # Keep the name safe to embed in Match User.
    case $ssh_user in ''|[!a-z_]*|*[!a-z0-9_.-]*) die 'invalid user name';; esac
    command -v sshd >/dev/null 2>&1 || die 'openssh server (sshd) is not installed'
    [ -d "$sshd_dir" ] && [ ! -L "$sshd_dir" ] || die "/etc/ssh/sshd_config.d not found"
    [ -w "$sshd_dir" ] || die '/etc/ssh/sshd_config.d is not writable'
    [ ! -d "$sshd_conf" ] || die "refusing to replace directory $sshd_conf"
    if [ ! -f /etc/ssh/ssh_host_ed25519_key.pub ]; then
        command -v ssh-keygen >/dev/null 2>&1 || die 'missing SSH host key and ssh-keygen'
        if [ -f /etc/ssh/ssh_host_ed25519_key ]; then
            pub_tmp=$(mktemp /etc/ssh/ssh_host_ed25519_key.pub.XXXXXXXX) || die 'cannot derive SSH host public key'
            if ! ssh-keygen -y -f /etc/ssh/ssh_host_ed25519_key > "$pub_tmp" || ! chmod 644 "$pub_tmp"; then
                rm -f "$pub_tmp"
                die 'cannot derive SSH host public key'
            fi
            mv -f "$pub_tmp" /etc/ssh/ssh_host_ed25519_key.pub || { rm -f "$pub_tmp"; die 'cannot install SSH host public key'; }
        else
            ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key || die 'cannot generate SSH host key'
            chmod 644 /etc/ssh/ssh_host_ed25519_key.pub || true
        fi
    fi
    write_ssh_client_conf
    sshd_tmp=$(mktemp "$sshd_conf.XXXXXXXX") || die 'cannot create sshd configuration'
    if ! sshd_conf_body "$ssh_user" > "$sshd_tmp" || ! chmod 644 "$sshd_tmp"; then
        rm -f "$sshd_tmp"
        die 'cannot write sshd configuration'
    fi
    sshd_backup=
    if [ -e "$sshd_conf" ] && [ ! -L "$sshd_conf" ]; then
        sshd_backup=$(mktemp "$sshd_conf.prev.XXXXXXXX") || { rm -f "$sshd_tmp"; die 'cannot back up sshd configuration'; }
        if ! cp -p "$sshd_conf" "$sshd_backup"; then
            rm -f "$sshd_tmp" "$sshd_backup"
            die 'cannot back up sshd configuration'
        fi
    fi
    restore_sshd_conf() {
        if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"
        else rm -f "$sshd_conf"
        fi
    }
    if ! mv -f "$sshd_tmp" "$sshd_conf"; then
        rm -f "$sshd_tmp" "$sshd_backup"
        die 'cannot install sshd configuration'
    fi
    if ! sshd -t; then
        restore_sshd_conf
        die 'sshd configuration check failed'
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet sshd.service 2>/dev/null; then
            if ! systemctl reload sshd.service; then restore_sshd_conf; die 'cannot reload sshd'; fi
        elif systemctl is-active --quiet ssh.service 2>/dev/null; then
            if ! systemctl reload ssh.service; then restore_sshd_conf; die 'cannot reload sshd'; fi
        elif systemctl list-unit-files sshd.service 2>/dev/null | grep -q '^sshd\.service'; then
            if ! systemctl enable --now sshd.service; then restore_sshd_conf; die 'cannot start sshd'; fi
        elif systemctl list-unit-files ssh.service 2>/dev/null | grep -q '^ssh\.service'; then
            if ! systemctl enable --now ssh.service; then restore_sshd_conf; die 'cannot start sshd'; fi
        else
            echo 'Configured sshd; start sshd manually if not using systemd'
        fi
    else
        echo 'Configured sshd; start sshd manually if not using systemd'
    fi
    if [ -n "$sshd_backup" ]; then rm -f "$sshd_backup"; fi
    refresh_ssh_firewall
    echo "Road SSH enabled for $ssh_user (10.10.0.0/24 only)."
    exit 0
fi
runtime=/run/silphroad-client
mesh_unit=/etc/systemd/system/silphroad-mesh.service
if [ "$action" = up ] || [ "$action" = repair ] || [ "$action" = reup ] || [ "$action" = join ]; then preflight; fi
if [ "$action" = repair ]; then
    "$self" doctor
    if [ -d "$home" ]; then
        [ ! -L "$home" ] && [ "$(stat -c %u "$home")" = 0 ] || die "unsafe state directory: $home"
        chmod 700 "$home"
    else
        echo 'No interactive client state; nothing to repair.'
        exit 0
    fi
fi
if [ ! -d "$home" ]; then
    if [ "$action" = ssh-key ]; then die 'not registered; run silphroad up first'; fi
    if [ "$action" != uninstall ] && [ "$action" != down ]; then
        { [ "$action" = up ] || [ "$action" = join ]; } && [ -n "$target" ] || die 'not registered; use silphroad up HOST'
    fi
    if [ "$action" = down ] && [ ! -f "$mesh_unit" ]; then die 'not registered; use silphroad up HOST'; fi
    mkdir -m 700 "$home"
fi
[ "$(stat -c '%u:%a' "$home")" = 0:700 ] && [ ! -L "$home" ] || die "expected a private root-owned $home"
cd "$home"
exec 9< .
flock -n 9 || die 'another client command is running; interrupt any pending up and retry'
profile_files='node.key identity profile assignment ssh_user.pub'
private_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u:%a' "$1")" = 0:700 ] || die "expected a private root-owned $1"
}
mesh_unit_slot() {
    [ -f "$mesh_unit" ] && [ ! -L "$mesh_unit" ] || return 0
    exec_line=$(sed -n 's/^ExecStart=//p' "$mesh_unit" | head -n 1)
    [ -n "$exec_line" ] || return 0
    set -- $exec_line
    [ "$#" -ge 7 ] || return 0
    shift
    case "$1" in
        mesh-service|service|client) shift;;
        *) return 0;;
    esac
    pos=0
    skip=
    for arg in "$@"; do
        if [ -n "$skip" ]; then skip=; continue; fi
        case "$arg" in
            --tcp-hub|--backup-hub|--backup-tcp-hub) skip=1;;
            --persist-tun|--no-persist-tun) ;;
            *)
                pos=$((pos + 1))
                if [ "$pos" -eq 5 ]; then
                    case "$arg" in
                        ''|*[!0-9]*) return 0;;
                        *) printf '%s\n' "$arg"; return 0;;
                    esac
                fi
                ;;
        esac
    done
}
capture_tun() {
    tun_name=
    tun_slot=
    if [ -f "$runtime/local.info" ] && [ ! -L "$runtime/local.info" ]; then
        read -r tun_slot tun_road tun_name < "$runtime/local.info" || :
    fi
    if [ -z "$tun_name" ]; then tun_name=${SILPHROAD_IFACE-}; fi
    if [ -z "$tun_slot" ] && [ -f assignment ] && [ ! -L assignment ]; then
        read -r tun_road tun_version tun_slot < assignment || :
    fi
    if [ -z "$tun_slot" ]; then tun_slot=$(mesh_unit_slot); fi
}
remove_tun() {
    if [ -z "${tun_name-}" ] && [ -z "${tun_slot-}" ]; then capture_tun; fi
    if [ -n "${tun_name-}" ] && [ -n "${tun_slot-}" ]; then
        "$self" tun-cleanup "$tun_name" --slot "$tun_slot" || die 'cannot remove persistent tunnel'
    elif [ -n "${tun_name-}" ]; then
        "$self" tun-cleanup "$tun_name" || die 'cannot remove persistent tunnel'
    elif [ -n "${tun_slot-}" ]; then
        "$self" tun-cleanup --slot "$tun_slot" || die 'cannot remove persistent tunnel'
    fi
}
clear_runtime() {
    [ ! -L "$runtime" ] || die 'unsafe runtime directory'
    [ -d "$runtime" ] || return 0
    [ "$(stat -c %u "$runtime")" = 0 ] || die 'unexpected runtime owner'
    if [ -f "$runtime/firewall.link" ]; then "$self" firewall cleanup; fi
    (cd "$runtime" && rm -f .presence peers services local.info dns.info version.info ssh.info ping.sock firewall.link profiles offers known_hosts authorized_keys)
    echo 'Cleared stale client runtime files.'
}
if [ "$action" = repair ]; then
    for file in $profile_files update-url; do
        [ ! -L "$file" ] || die "unsafe symlink: $file"
        [ -e "$file" ] || continue
        [ -f "$file" ] && [ "$(stat -c '%u:%h' "$file")" = 0:1 ] || die "unsafe state file: $file"
        chmod 600 "$file"
    done
    echo 'Checked private state permissions.'
    if [ -f identity ]; then
        [ -f node.key ] && "$self" pubkey < node.key >/dev/null || die 'missing or invalid device key; restore from backup'
    fi
    if [ -e "$mesh_unit" ]; then echo 'Dashboard mesh installed; leaving its runtime untouched.'; exit 0; fi
    if [ -f "$unit" ] || [ -f assignment ]; then
        systemctl list-units --no-pager >/dev/null || die 'cannot verify service state'
        [ -f identity ] && [ -f assignment ] || die 'incomplete client state; run silphroad up'
        install_bin
        install_unit
        write_ssh_client_conf
    fi
    if [ -d "$runtime" ] || [ -f "$unit" ]; then
        if systemctl is-active --quiet "$service"; then post_connectivity "$service" warn; echo 'Client active; runtime unchanged.'; exit 0; fi
        case $(systemctl show -p ActiveState --value "$service") in
            inactive|failed) ;;
            *) die 'service state uncertain; leaving runtime untouched';;
        esac
    fi
    clear_runtime
    if [ -f "$unit" ] && systemctl is-enabled --quiet "$service"; then
        systemctl restart "$service"
        post_connectivity "$service" warn
        echo 'Restarted enabled client.'
    else
        echo 'Client not enabled; left disconnected.'
    fi
    exit 0
fi
remove_ssh() {
    rm -f "$ssh_client_conf"
    if [ -e "$sshd_conf" ] && [ ! -d "$sshd_conf" ]; then
        rm -f "$sshd_conf"
        if command -v sshd >/dev/null 2>&1 && sshd -t 2>/dev/null; then reload_sshd; fi
    fi
}
copy_profile() {
    for file in $profile_files; do
        [ ! -L "$1/$file" ] || die "unsafe profile file: $file"
        if [ -f "$1/$file" ]; then install -m600 "$1/$file" "$2/$file"; fi
    done
}
remove_profile() {
    private_dir "$1"
    (cd "$1" && rm -f $profile_files)
    rmdir "$1"
}
if [ "$action" = down ] && [ -f "$mesh_unit" ]; then
    capture_tun
    systemctl disable --now silphroad-mesh.service
    remove_tun
    echo 'Disconnected'
    exit 0
fi
if [ "$action" = leave ] || [ "$action" = switch ] || [ "$action" = uninstall ]; then
    if [ -e profiles ] || [ -L profiles ]; then private_dir profiles; fi
    if [ "$action" = switch ]; then
        profile_name "$target"
        next=profiles/$target
        private_dir "$next"
        [ -f "$next/identity" ] && [ -f "$next/node.key" ] && [ ! -L "$next/node.key" ] && "$self" pubkey < "$next/node.key" >/dev/null || die 'invalid saved identity'
    fi
    if [ "$action" != uninstall ] && [ "$target" != --purge ] && { [ -e identity ] || [ -e node.key ]; }; then
        current=default
        if [ -f profile ]; then read -r current road < profile; fi
        profile_name "$current"
        [ ! -e "profiles/$current" ] || die "profile $current already exists; refusing to overwrite"
        [ -f identity ] && [ -f node.key ] || die 'incomplete identity; restore from backup before switching'
    fi
    capture_tun
    if [ "$action" = uninstall ]; then
        if [ -f /etc/systemd/system/silphroad-control.socket ]; then
            systemctl disable --now silphroad-control.socket
            systemctl stop 'silphroad-control@*.service'
        fi
        if [ -f "$mesh_unit" ]; then
            systemctl disable --now silphroad-mesh.service
            rm -f "$mesh_unit"
        fi
    elif [ -e "$mesh_unit" ]; then
        die 'dashboard mesh installed; use uninstall to remove it'
    fi
    if [ -f "$unit" ]; then systemctl disable --now "$service"; fi
    remove_tun
    "$self" dns-cleanup
    clear_runtime
    remove_ssh
    rm -f "$unit"
    if [ "$action" = uninstall ]; then
        rm -f /etc/systemd/system/silphroad-control.socket /etc/systemd/system/silphroad-control@.service /run/silphroad-control.sock
        systemctl daemon-reload
        if [ "$target" = --purge ]; then
            rm -f $profile_files .key .identity .profile .assignment update-url
            if [ -d profiles ]; then
                (set +f; for dir in profiles/*; do if [ -d "$dir" ]; then remove_profile "$dir"; fi; done)
                rmdir profiles
            fi
        fi
        if [ -f /opt/silphroad/mesh.service ]; then
            private_dir /opt/silphroad
            (cd /opt/silphroad && rm -f silphroad silphroad.prev silphroad.prev.sha256)
            if [ "$target" = --purge ]; then (cd /opt/silphroad && rm -f mesh.service node.key invitation update-url); fi
        fi
        rm -f silphroad silphroad.prev silphroad.prev.sha256 /usr/local/bin/silphroad /usr/local/bin/silphroad.prev /usr/local/bin/silphroad.prev.sha256
        if [ "$target" = --purge ]; then echo 'Uninstalled and purged device profiles.'; else echo 'Uninstalled; device identities preserved.'; fi
        exit 0
    fi
    systemctl daemon-reload
    if [ -e identity ] || [ -e node.key ]; then
        if [ "$target" != --purge ]; then
            mkdir -p -m700 profiles
            staging=$(mktemp -d profiles/.save.XXXXXXXX)
            copy_profile . "$staging"
            mv -T "$staging" "profiles/$current"
            echo "Saved profile $current."
        fi
        rm -f $profile_files .key .identity .profile .assignment
    fi
    if [ "$action" = leave ]; then
        echo 'Left locally. Remove the device on the hub to revoke membership.'
        exit 0
    fi
    copy_profile "$next" .
    remove_profile "$next"
    echo "Selected profile $target."
    if [ ! -f assignment ]; then echo 'Registration incomplete; run silphroad up'; exit 0; fi
    action=reup target=
fi
if [ "$action" = down ] || [ "$action" = logout ]; then
    if [ ! -f identity ] && [ ! -f node.key ] && [ ! -f assignment ] && [ ! -f "$unit" ]; then
        die 'not registered; use silphroad up HOST'
    fi
    capture_tun
    if [ -f "$unit" ]; then systemctl disable --now "$service"; fi
    remove_tun
    "$self" dns-cleanup || true
    if [ "$action" = logout ]; then
        rm -f "$unit" node.key identity assignment profile .profile silphroad .key .identity .assignment .client ssh_user.pub
        systemctl daemon-reload
        remove_ssh
        echo 'Local identity removed. Also remove this device on the hub.'
    else
        echo 'Disconnected'
    fi
    exit 0
fi
if [ "$action" = reup ]; then
    [ -z "$target" ] || die 'reup takes no argument'
    systemctl list-units --no-pager >/dev/null || die 'systemd is not running'
    [ ! -e /etc/systemd/system/silphroad-mesh.service ] || die 'an invitation-based client is already installed'
    [ -f identity ] || die 'not registered; use silphroad up HOST'
    [ -f node.key ] || die 'identity key missing; refusing to replace it'
    [ -f assignment ] || die 'registration incomplete; run silphroad up'
    server= pin= name=
    read -r server pin name < identity || true
    [ -n "$server" ] && [ -n "$pin" ] && [ -n "$name" ] || die 'invalid identity'
    road= version= slot=
    read -r road version slot < assignment || true
    [ -n "$road" ] && [ -n "$version" ] && [ -n "$slot" ] || die 'invalid assignment'
    case $road$version$slot in *[!0-9]*) die 'invalid assignment';; esac
    [ "$slot" -le 253 ] || die 'invalid assignment'
    install_bin
    write_ssh_client_conf
    install_unit
    systemctl enable "$service"
    systemctl restart "$service"
    post_connectivity "$service" warn
    success "Client restarted (10.10.0.$((slot + 1))). Use silphroad status to check connectivity."
    exit 0
fi
if [ "$action" = ssh-key ]; then
    [ -f identity ] || die 'not registered; run silphroad up first'
    [ -n "$target" ] || die 'invalid SSH public key'
    [ "${#target}" = 68 ] || die 'invalid SSH public key'
    case $target in *[!A-Za-z0-9+/]*) die 'invalid SSH public key';; esac
    key_tmp=$(mktemp ssh_user.pub.XXXXXXXX) || die 'cannot write SSH public key'
    if ! printf 'ssh-ed25519 %s\n' "$target" > "$key_tmp"; then
        rm -f "$key_tmp"
        die 'cannot write SSH public key'
    fi
    mv -f "$key_tmp" ssh_user.pub || { rm -f "$key_tmp"; die 'cannot install SSH public key'; }
    exit 0
fi
systemctl list-units --no-pager >/dev/null || die 'systemd is not running'
[ ! -e /etc/systemd/system/silphroad-mesh.service ] || die 'an invitation-based client is already installed'
if [ "$action" = join ]; then
    [ ! -e identity ] || die 'already registered; use leave or switch first'
    [ ! -e "profiles/$profile" ] || die 'profile already saved; use switch'
elif [ ! -f identity ] && [ -e profiles/default ]; then
    die 'default profile already saved; use switch default'
fi
write_ssh_client_conf
if [ -f identity ]; then
    read -r server pin name < identity
    [ -z "$target" ] || [ "$target" = "$server" ] || die 'already pinned to another server; use logout before switching'
    [ -f node.key ] || die 'identity key missing; refusing to replace it'
    if systemctl is-active --quiet "$service"; then "$self" status; exit 0; fi
    stage '1/3' 'Resolving hub'
    resolve
else
    [ -n "$target" ] || die 'use silphroad up HOST'
    [ ! -e "$unit" ] && [ ! -e assignment ] || die 'existing service or assignment without identity'
    server=$target
    resolve
    stage '1/3' 'Contacting hub'
    if [ "$action" != join ]; then
        pin=$("$self" hub-key "$endpoint")
        printf 'Hub key for %s: %s\nCompare with the hub administrator. Type yes if it matches: ' "$server" "$pin"
        if [ "$control" = control ]; then
            printf '\001'
            [ "$(head -c 1)" = y ] || die 'hub not trusted'
        else
            read -r answer && [ "$answer" = yes ] || die 'hub not trusted'
        fi
    fi
    name=$(uname -n | cut -d. -f1 | tr 'A-Z' 'a-z')
    case $name in ''|-*|*-|*[!a-z0-9-]*) die 'invalid device hostname';; esac
    [ "${#name}" -le 63 ] || die 'hostname exceeds 63 characters'
    if [ ! -e node.key ]; then
        "$self" genkey > .key
        mv .key node.key
    fi
    if [ "$action" = join ]; then
        printf '%s %s\n' "$profile" "$expected" > .profile
        mv .profile profile
    fi
    printf '%s %s %s\n' "$server" "$pin" "$name" > .identity
    mv .identity identity
fi
if [ -f profile ]; then read -r profile expected < profile || die 'invalid Road profile'; fi
"$self" check-client "$endpoint" "$pin" "${expected-1}" 1 0 < node.key
printf 'Verify this device key when approving %s: ' "$name"
"$self" pubkey < node.key
stage '2/3' 'Checking registration'
op=request
if [ -f assignment ]; then op=lookup; fi
while :; do
    reply=$("$self" "$op" "$endpoint" "$pin" "$name" < node.key) || die 'registration failed; check the hub and retry up with the same identity'
    set -- $reply
    [ "$#" = 4 ] || die 'invalid assignment'
    [ -z "${expected-}" ] || [ "$expected" = "$2" ] || die 'invitation Road ID mismatch'
    if [ -f assignment ]; then
        read -r road version slot < assignment
        [ "$1" = 1 ] && [ "$road" = "$2" ] && [ "$slot" = "$4" ] || die 'registration changed or removed'
        [ "$3" -ge "$version" ] || die 'Road version went backwards'
    fi
    if [ "$1" = 1 ]; then break; fi
    if [ "$op" = request ]; then echo "Waiting for the administrator to run: silphroad approve $name"; fi
    op=lookup
    sleep 3
    # Release the operation lock if the waiting CLI was interrupted.
    if [ "$control" = control ]; then printf '\004' || exit 1; fi
done
# Do not start a tunnel for an operator who disconnected during lookup.
if [ "$control" = control ]; then
    printf '\005'
    [ "$(head -c 1)" = y ] || die 'registration cancelled'
fi
printf '%s %s %s\n' "$2" "$3" "$4" > .assignment
mv .assignment assignment
stage '3/3' 'Starting client'
install_bin
install_unit
systemctl daemon-reload
systemctl enable --now "$service"
post_connectivity "$service" warn
success "Approved: 10.10.0.$(($4 + 1)). Client started; use silphroad status to check connectivity."
