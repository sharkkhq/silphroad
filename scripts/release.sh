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

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

[ "$#" -ge 1 ] || usage
cmd=$1
shift

case $cmd in
	artifacts)
		[ "$#" -le 1 ] || usage
		out_dir=${1:-dist}
		if [ "${SILPHROAD_SKIP_BUILD:-0}" != 1 ]; then
			make -C "$ROOT" node dashboard
		fi

		[ -f "$ROOT/build/silphroad" ] || die "missing $ROOT/build/silphroad (run make node)"
		[ -f "$ROOT/build/dashboard" ] || die "missing $ROOT/build/dashboard (run make dashboard)"
		[ -f "$ROOT/dashboard/install.sh" ] || die "missing $ROOT/dashboard/install.sh"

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

		cp "$ROOT/build/silphroad" "$stage_dir/silphroad-linux-x86_64"
		chmod 0755 "$stage_dir/silphroad-linux-x86_64"

		cp "$ROOT/build/dashboard" "$stage_dir/dashboard-linux-x86_64"
		chmod 0755 "$stage_dir/dashboard-linux-x86_64"

		cp "$ROOT/dashboard/install.sh" "$stage_dir/install.sh"
		chmod 0644 "$stage_dir/install.sh"

		client_sha=$(sha256sum "$stage_dir/silphroad-linux-x86_64" | awk '{print $1}')
		dashboard_sha=$(sha256sum "$stage_dir/dashboard-linux-x86_64" | awk '{print $1}')

		printf '{"version":"%s","semver":"%s","commit":"%s","protocol":%s,"linux_x86_64":{"url":"/silphroad-linux-x86_64","sha256":"%s"},"dashboard_linux_x86_64":{"url":"/dashboard-linux-x86_64","sha256":"%s"}}\n' \
			"$full" "$semver" "$commit" "$protocol" "$client_sha" "$dashboard_sha" \
			> "$stage_dir/version.json"
		chmod 0644 "$stage_dir/version.json"

		(
			cd "$stage_dir"
			sha256sum \
				dashboard-linux-x86_64 \
				install.sh \
				silphroad-linux-x86_64 \
				version.json
		) > "$stage_dir/SHA256SUMS"
		chmod 0644 "$stage_dir/SHA256SUMS"

		for f in silphroad-linux-x86_64 dashboard-linux-x86_64 install.sh version.json SHA256SUMS; do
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
			index($0, target) == 1 && (length($0) == length(target) || substr($0, length(target) + 1, 1) == " ") {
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
  make all test release-artifacts
  git add VERSION CHANGELOG.md && git commit -m "Release v${new_semver}"
  git tag -a v${new_semver} -m "Release v${new_semver}"
  gh release create v${new_semver} dist/*
EOF
		;;

	*)
		usage
		;;
esac
