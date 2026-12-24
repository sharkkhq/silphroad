#!/bin/sh
set -eu
LC_ALL=C
export LC_ALL

die() {
	printf 'gen_version: %s\n' "$*" >&2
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

	# Validate MAJOR.MINOR.PATCH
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

	# Validate optional prerelease identifiers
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
						*[!0-9]*) ;; # alphanumeric identifier starting with 0 is valid
						*) die "leading zero in numeric prerelease identifier: $v" ;;
					esac
					;;
			esac
		done
	fi
}

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-build/version.asm}
PROTOCOL=1

if [ "$#" -gt 1 ]; then
	die "usage: sh scripts/gen_version.sh [OUTPUT_PATH]"
fi

if [ "${SILPHROAD_VERSION+set}" = set ]; then
	semver=$SILPHROAD_VERSION
else
	[ -f "$ROOT/VERSION" ] || die "missing $ROOT/VERSION"
	semver=$(cat "$ROOT/VERSION")
fi
validate_semver "$semver"

dirty=0
if [ "${SILPHROAD_COMMIT+set}" = set ]; then
	commit=$SILPHROAD_COMMIT
	if [ "${SILPHROAD_DIRTY+set}" = set ]; then
		case $SILPHROAD_DIRTY in
			0) dirty=0 ;;
			1) dirty=1 ;;
			*) die "SILPHROAD_DIRTY must be 0 or 1" ;;
		esac
	fi
else
	commit=$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)
	if [ "${SILPHROAD_DIRTY+set}" = set ]; then
		case $SILPHROAD_DIRTY in
			0) dirty=0 ;;
			1) dirty=1 ;;
			*) die "SILPHROAD_DIRTY must be 0 or 1" ;;
		esac
	elif [ "$commit" != unknown ]; then
		if ! git -C "$ROOT" diff-index --quiet HEAD -- 2>/dev/null; then
			dirty=1
		fi
	fi
fi

case $commit in
	''|*[!0-9A-Za-z.-]*)
		die "invalid commit string: $commit"
		;;
esac

if [ "$dirty" -eq 1 ] && [ "$commit" != unknown ]; then
	case $commit in
		*-dirty) ;;
		*) commit="${commit}-dirty" ;;
	esac
fi

if [ "$commit" = unknown ]; then
	full=$semver
else
	full="${semver}+${commit}"
fi

full_len=${#full}
if [ "$full_len" -lt 1 ] || [ "$full_len" -gt 40 ]; then
	die "full version exceeds 40-byte wire limit ($full_len bytes): $full"
fi
case $full in
	''|*[!A-Za-z0-9.+-]*)
		die "invalid characters in full version: $full"
		;;
esac

out_dir=$(dirname -- "$OUT")
mkdir -p "$out_dir"
tmp="${OUT}.tmp.$$"
cleanup() {
	rm -f "$tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$tmp" <<EOF
module_version 0, 1, 0

// hydro: function semver(): *const u8
contract semver
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function commit(): *const u8
contract commit
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function full(): *const u8
contract full
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function protocol(): u64
contract protocol
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

region text, align=16
semver:
	do
		let ptr @ abi.ret0
		addr @ptr, semver_str
		ret
	end
commit:
	do
		let ptr @ abi.ret0
		addr @ptr, commit_str
		ret
	end
full:
	do
		let ptr @ abi.ret0
		addr @ptr, full_str
		ret
	end
protocol:
	do
		let val @ abi.ret0
		movi @val, ${PROTOCOL}
		ret
	end
semver_str: byte "${semver}", 0
commit_str: byte "${commit}", 0
full_str: byte "${full}", 0
end
EOF

if [ -f "$OUT" ] && cmp -s "$tmp" "$OUT"; then
	rm -f "$tmp"
else
	mv "$tmp" "$OUT"
fi
