#!/bin/sh
set -eu
LC_ALL=C
export LC_ALL

die() {
	printf 'release: %s\n' "$*" >&2
	exit 1
}

usage() {
	printf 'usage:\n' >&2
	printf '  sh scripts/release.sh artifacts [OUT_DIR]\n' >&2
	printf '  sh scripts/release.sh artifacts-all [OUT_DIR]\n' >&2
	printf '  sh scripts/release.sh prepare <NEW_SEMVER>\n' >&2
	exit 1
}

validate_semver() {
	v=$1
	len=${#v}
	if [ "$len" -lt 1 ] || [ "$len" -gt 24 ]; then
		die "invalid semver length (1..24 bytes required): $v"
	fi
	case $v in
		''|*[!0-9A-Za-z.-]*)
			die "invalid characters in semver: $v"
			;;
	esac

	core=${v%%-*}
	if [ "$core" != "$v" ]; then
		pre=${v#*-}
	else
		pre=
	fi

	case $core in
		.*|*.|*..*) die "semver core must be MAJOR.MINOR.PATCH: $v" ;;
	esac
	old_ifs=$IFS
	IFS=.
	set -f
	# shellcheck disable=SC2086
	set -- $core
	set +f
	IFS=$old_ifs
	[ "$#" -eq 3 ] || die "semver core must be MAJOR.MINOR.PATCH: $v"
	for part in "$1" "$2" "$3"; do
		case $part in
			0) ;;
			[1-9]*)
				case $part in
					*[!0-9]*) die "non-numeric semver component: $v" ;;
				esac
				;;
			*)
				die "invalid semver numeric component: $v"
				;;
		esac
	done

	if [ "$core" != "$v" ]; then
		[ -n "$pre" ] || die "empty prerelease in semver: $v"
		case $pre in
			.*|*.|*..*) die "empty prerelease identifier in semver: $v" ;;
		esac
		old_ifs=$IFS
		IFS=.
		set -f
		# shellcheck disable=SC2086
		set -- $pre
		set +f
		IFS=$old_ifs
		for id in "$@"; do
			case $id in
				''|*[!0-9A-Za-z-]*)
					die "invalid prerelease identifier in semver: $v"
					;;
				0[0-9]*)
					case $id in
						*[!0-9]*) ;;
						*) die "leading zero in numeric prerelease identifier: $v" ;;
					esac
					;;
			esac
		done
	fi
}

extract_asm_str() {
	label=$1
	file=$2
	awk -v lbl="${label}:" '
		$1 == lbl {
			sub(/^[^"]*"/, "")
			sub(/".*$/, "")
			print
			found = 1
			exit
		}
		END { if (!found) exit 1 }
	' "$file"
}

extract_protocol() {
	file=$1
	awk '
		/movi @val,/ {
			print $3
			found = 1
			exit
		}
		END { if (!found) exit 1 }
	' "$file"
}

normalize_arch() {
	case $1 in
		x86_64|amd64) printf 'x86_64\n' ;;
		aarch64|arm64) printf 'aarch64\n' ;;
		*) printf '%s\n' "$1" ;;
	esac
}

elf64_machine() {
	file=$1
	hdr=$(od -An -tx1 -N20 "$file" 2>/dev/null | tr -d ' \n\r\t') || return 1
	[ "${#hdr}" -eq 40 ] || return 1
	case $hdr in
		7f454c46020101*) ;;
		*) return 1 ;;
	esac
	etype=$(printf '%s' "$hdr" | cut -c33-36)
	case $etype in
		0200|0300) ;;
		*) return 1 ;;
	esac
	printf '%s\n' "$(printf '%s' "$hdr" | cut -c37-40)"
}

verify_client_version() {
	bin_path=$1
	target_arch=$2
	expected_full=$3
	host_arch=$(normalize_arch "$(uname -m)")
	if [ "$host_arch" = "$target_arch" ]; then
		got=$("$bin_path" version --short) || die "cannot query $bin_path version"
		[ "$got" = "$expected_full" ] || die "$bin_path version ($got) does not match current version ($expected_full); rebuild before packaging"
	elif [ "$target_arch" = aarch64 ] && command -v qemu-aarch64 >/dev/null 2>&1; then
		got=$(qemu-aarch64 "$bin_path" version --short) || die "cannot query $bin_path version via qemu-aarch64"
		[ "$got" = "$expected_full" ] || die "$bin_path version ($got) does not match current version ($expected_full); rebuild before packaging"
	elif [ "$target_arch" = x86_64 ] && command -v qemu-x86_64 >/dev/null 2>&1; then
		got=$(qemu-x86_64 "$bin_path" version --short) || die "cannot query $bin_path version via qemu-x86_64"
		[ "$got" = "$expected_full" ] || die "$bin_path version ($got) does not match current version ($expected_full); rebuild before packaging"
	fi
}

verify_dashboard_version() {
	bin_path=$1
	expected_full=$2
	expected_proto=$3
	host_arch=$(normalize_arch "$(uname -m)")
	got=
	if [ "$host_arch" = x86_64 ]; then
		got=$("$bin_path" --version) || die "cannot query $bin_path version"
	elif command -v qemu-x86_64 >/dev/null 2>&1; then
		got=$(qemu-x86_64 "$bin_path" --version) || die "cannot query $bin_path version via qemu-x86_64"
	else
		return 0
	fi
	case $got in
		"silphroad-dashboard $expected_full (protocol $expected_proto)") ;;
		*) die "$bin_path version ($got) does not match current version ($expected_full); rebuild before packaging" ;;
	esac
}

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

[ "$#" -ge 1 ] || usage
cmd=$1
shift

case $cmd in
	artifacts)
		[ "$#" -le 1 ] || usage
		out_dir=${1:-dist}
		arch=$(normalize_arch "${ARCH:-$(uname -m)}")
		if [ "${SILPHROAD_SKIP_BUILD:-0}" != 1 ]; then
			if [ "$arch" = x86_64 ]; then
				make -C "$ROOT" ARCH="$arch" node dashboard
			else
				make -C "$ROOT" ARCH="$arch" node
			fi
		fi

		[ -f "$ROOT/build/silphroad" ] || die "missing $ROOT/build/silphroad (run make node)"
		elf_mach=$(elf64_machine "$ROOT/build/silphroad") || die "invalid Linux ELF64 executable: $ROOT/build/silphroad"
		case $elf_mach in
			3e00)
				bin_arch=x86_64
				bin_name=silphroad-linux-x86_64
				arch_key=linux_x86_64
				;;
			b700)
				bin_arch=aarch64
				bin_name=silphroad-linux-arm64
				arch_key=linux_arm64
				;;
			*)
				die "unsupported ELF architecture in $ROOT/build/silphroad"
				;;
		esac
		if [ "$bin_arch" = x86_64 ]; then
			[ -f "$ROOT/build/dashboard" ] || die "missing $ROOT/build/dashboard (run make dashboard)"
			dash_mach=$(elf64_machine "$ROOT/build/dashboard") || die "invalid Linux ELF64 executable: $ROOT/build/dashboard"
			[ "$dash_mach" = 3e00 ] || die "expected x86_64 ELF (3e00) in $ROOT/build/dashboard, got $dash_mach"
			[ -f "$ROOT/dashboard/install.sh" ] || die "missing $ROOT/dashboard/install.sh"
		fi

		mkdir -p "$out_dir"
		stage_dir=$(mktemp -d "${out_dir}/.stage.XXXXXX")
		tmp_asm="${stage_dir}/.version.asm"
		cleanup() {
			rm -rf "$stage_dir"
		}
		trap cleanup EXIT
		trap 'exit 129' HUP
		trap 'exit 130' INT
		trap 'exit 143' TERM

		sh "$ROOT/scripts/gen_version.sh" "$tmp_asm"
		semver=$(extract_asm_str semver_str "$tmp_asm") || die "failed to read semver"
		commit=$(extract_asm_str commit_str "$tmp_asm") || die "failed to read commit"
		full=$(extract_asm_str full_str "$tmp_asm") || die "failed to read full version"
		protocol=$(extract_protocol "$tmp_asm") || die "failed to read protocol"
		rm -f "$tmp_asm"

		verify_client_version "$ROOT/build/silphroad" "$bin_arch" "$full"
		if [ "$bin_arch" = x86_64 ]; then
			verify_dashboard_version "$ROOT/build/dashboard" "$full" "$protocol"
		fi

		cp "$ROOT/build/silphroad" "$stage_dir/$bin_name"
		chmod 0755 "$stage_dir/$bin_name"
		client_sha=$(sha256sum "$stage_dir/$bin_name" | awk '{print $1}')

		if [ "$bin_arch" = x86_64 ]; then
			cp "$ROOT/build/dashboard" "$stage_dir/dashboard-linux-x86_64"
			chmod 0755 "$stage_dir/dashboard-linux-x86_64"
			cp "$ROOT/dashboard/install.sh" "$stage_dir/install.sh"
			chmod 0644 "$stage_dir/install.sh"
			dashboard_sha=$(sha256sum "$stage_dir/dashboard-linux-x86_64" | awk '{print $1}')
			printf '{"version":"%s","semver":"%s","commit":"%s","protocol":%s,"%s":{"url":"/%s","sha256":"%s"},"dashboard_linux_x86_64":{"url":"/dashboard-linux-x86_64","sha256":"%s"}}\n' \
				"$full" "$semver" "$commit" "$protocol" "$arch_key" "$bin_name" "$client_sha" "$dashboard_sha" \
				> "$stage_dir/version.json"
			chmod 0644 "$stage_dir/version.json"
			(
				cd "$stage_dir"
				sha256sum \
					dashboard-linux-x86_64 \
					install.sh \
					"$bin_name" \
					version.json
			) > "$stage_dir/SHA256SUMS"
			chmod 0644 "$stage_dir/SHA256SUMS"
			rm -f "$out_dir/silphroad-linux-arm64"
			for f in "$bin_name" dashboard-linux-x86_64 install.sh version.json SHA256SUMS; do
				mv -f "$stage_dir/$f" "$out_dir/$f"
			done
		else
			printf '{"version":"%s","semver":"%s","commit":"%s","protocol":%s,"%s":{"url":"/%s","sha256":"%s"}}\n' \
				"$full" "$semver" "$commit" "$protocol" "$arch_key" "$bin_name" "$client_sha" \
				> "$stage_dir/version.json"
			chmod 0644 "$stage_dir/version.json"
			(
				cd "$stage_dir"
				sha256sum \
					"$bin_name" \
					version.json
			) > "$stage_dir/SHA256SUMS"
			chmod 0644 "$stage_dir/SHA256SUMS"
			rm -f "$out_dir/silphroad-linux-x86_64" "$out_dir/dashboard-linux-x86_64" "$out_dir/install.sh"
			for f in "$bin_name" version.json SHA256SUMS; do
				mv -f "$stage_dir/$f" "$out_dir/$f"
			done
		fi
		rm -rf "$stage_dir"
		;;

	artifacts-all)
		[ "$#" -le 1 ] || usage
		out_dir=${1:-dist}

		mkdir -p "$out_dir"
		stage_dir=$(mktemp -d "${out_dir}/.stage.XXXXXX")
		tmp_asm="${stage_dir}/.version.asm"
		cleanup() {
			rm -rf "$stage_dir"
		}
		trap cleanup EXIT
		trap 'exit 129' HUP
		trap 'exit 130' INT
		trap 'exit 143' TERM

		# Build aarch64 first, then x86_64 second so build/silphroad and build/dashboard remain x86_64.
		make -C "$ROOT" ARCH=aarch64 node
		[ -f "$ROOT/build/silphroad" ] || die "missing $ROOT/build/silphroad after aarch64 build"
		arm64_mach=$(elf64_machine "$ROOT/build/silphroad") || die "invalid Linux ELF64 executable after aarch64 build"
		[ "$arm64_mach" = b700 ] || die "expected aarch64 ELF (b700) in $ROOT/build/silphroad, got ${arm64_mach:-unknown}"
		cp "$ROOT/build/silphroad" "$stage_dir/silphroad-linux-arm64"
		chmod 0755 "$stage_dir/silphroad-linux-arm64"

		make -C "$ROOT" ARCH=x86_64 node dashboard
		[ -f "$ROOT/build/silphroad" ] || die "missing $ROOT/build/silphroad after x86_64 build"
		[ -f "$ROOT/build/dashboard" ] || die "missing $ROOT/build/dashboard after x86_64 build"
		[ -f "$ROOT/dashboard/install.sh" ] || die "missing $ROOT/dashboard/install.sh"
		x64_mach=$(elf64_machine "$ROOT/build/silphroad") || die "invalid Linux ELF64 executable after x86_64 build"
		[ "$x64_mach" = 3e00 ] || die "expected x86_64 ELF (3e00) in $ROOT/build/silphroad, got ${x64_mach:-unknown}"
		dash_mach=$(elf64_machine "$ROOT/build/dashboard") || die "invalid Linux ELF64 executable for dashboard"
		[ "$dash_mach" = 3e00 ] || die "expected x86_64 ELF (3e00) in $ROOT/build/dashboard, got ${dash_mach:-unknown}"
		cp "$ROOT/build/silphroad" "$stage_dir/silphroad-linux-x86_64"
		chmod 0755 "$stage_dir/silphroad-linux-x86_64"
		cp "$ROOT/build/dashboard" "$stage_dir/dashboard-linux-x86_64"
		chmod 0755 "$stage_dir/dashboard-linux-x86_64"
		cp "$ROOT/dashboard/install.sh" "$stage_dir/install.sh"
		chmod 0644 "$stage_dir/install.sh"

		sh "$ROOT/scripts/gen_version.sh" "$tmp_asm"
		semver=$(extract_asm_str semver_str "$tmp_asm") || die "failed to read semver"
		commit=$(extract_asm_str commit_str "$tmp_asm") || die "failed to read commit"
		full=$(extract_asm_str full_str "$tmp_asm") || die "failed to read full version"
		protocol=$(extract_protocol "$tmp_asm") || die "failed to read protocol"
		rm -f "$tmp_asm"

		verify_client_version "$stage_dir/silphroad-linux-x86_64" x86_64 "$full"
		verify_dashboard_version "$stage_dir/dashboard-linux-x86_64" "$full" "$protocol"
		verify_client_version "$stage_dir/silphroad-linux-arm64" aarch64 "$full"

		x64_sha=$(sha256sum "$stage_dir/silphroad-linux-x86_64" | awk '{print $1}')
		arm64_sha=$(sha256sum "$stage_dir/silphroad-linux-arm64" | awk '{print $1}')
		dashboard_sha=$(sha256sum "$stage_dir/dashboard-linux-x86_64" | awk '{print $1}')

		printf '{"version":"%s","semver":"%s","commit":"%s","protocol":%s,"linux_x86_64":{"url":"/silphroad-linux-x86_64","sha256":"%s"},"linux_arm64":{"url":"/silphroad-linux-arm64","sha256":"%s"},"dashboard_linux_x86_64":{"url":"/dashboard-linux-x86_64","sha256":"%s"}}\n' \
			"$full" "$semver" "$commit" "$protocol" "$x64_sha" "$arm64_sha" "$dashboard_sha" \
			> "$stage_dir/version.json"
		chmod 0644 "$stage_dir/version.json"

		(
			cd "$stage_dir"
			sha256sum \
				dashboard-linux-x86_64 \
				install.sh \
				silphroad-linux-arm64 \
				silphroad-linux-x86_64 \
				version.json
		) > "$stage_dir/SHA256SUMS"
		chmod 0644 "$stage_dir/SHA256SUMS"

		for f in dashboard-linux-x86_64 install.sh silphroad-linux-arm64 silphroad-linux-x86_64 version.json SHA256SUMS; do
			mv -f "$stage_dir/$f" "$out_dir/$f"
		done
		rm -rf "$stage_dir"
		;;

	prepare)
		[ "$#" -eq 1 ] || usage
		new_semver=$1
		validate_semver "$new_semver"

		changelog="$ROOT/CHANGELOG.md"
		[ -f "$changelog" ] || die "missing $changelog"
		heading="## [${new_semver}]"
		if ! awk -v target="$heading" '
			index($0, target) == 1 && (length($0) == length(target) || substr($0, length(target) + 1, 1) ~ /^[ \t-]/) {
				found = 1
				exit
			}
			END { if (!found) exit 1 }
		' "$changelog"; then
			die "CHANGELOG.md is missing heading: $heading"
		fi

		tmp_ver="${ROOT}/VERSION.tmp.$$"
		cleanup() {
			rm -f "$tmp_ver"
		}
		trap cleanup EXIT
		trap 'exit 129' HUP
		trap 'exit 130' INT
		trap 'exit 143' TERM
		printf '%s\n' "$new_semver" > "$tmp_ver"
		mv "$tmp_ver" "$ROOT/VERSION"

		cat <<EOF
Updated VERSION to ${new_semver}.

Next steps:
  git diff
  make all test check release-artifacts-all
  git add VERSION CHANGELOG.md && git commit -m "Release v${new_semver}"
  git tag -a v${new_semver} -m "Release v${new_semver}"
  git push origin main v${new_semver}   # triggers CI to build & publish the release
  # Or publish locally: python3 scripts/publish_release.py --tag v${new_semver} --changelog CHANGELOG.md dist/*
EOF
		;;

	*)
		usage
		;;
esac
