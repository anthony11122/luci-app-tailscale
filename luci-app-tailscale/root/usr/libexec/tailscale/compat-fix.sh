#!/bin/sh
# Tailscale / OpenWrt compatibility fix (bundled with luci-app-tailscale)
#
# 1) Dynamically repair Tailscale subnet routes that are shadowed by the
#    "from all to <local-subnet> lookup main" protection rules tailscaled adds
#    for local interfaces (e.g. a /8 modem WAN on u30air/mu300).
#    Routes are discovered from table 52 at runtime -- nothing is hard-coded.
# 2) Install missing connmark xtables user-space extensions by extracting only
#    the two .so files from iptables-mod-conntrack-extra (no kmod install).
# 3) Remove a leftover empty "ip mangle OUTPUT" type-filter chain so
#    iptables-nft can recreate it as type route for tailscale's CONNMARK rules.
#
# Safe to run on any OpenWrt device: each step is conditional and idempotent.

TS_TABLE="${TS_ROUTE_TABLE:-52}"
TS_PREF="${TS_ROUTE_PREF:-5199}"
IPT_DIR="/usr/lib/iptables"

ip4_to_int() {
	local a b c d
	IFS=. read -r a b c d <<EOF
$1
EOF
	printf '%s' "$(( (a << 24) | (b << 16) | (c << 8) | d ))"
}

cidr_net() {
	local ip bits val mask
	ip="${1%/*}"
	bits="${1#*/}"
	[ "$bits" = "$1" ] && bits=32
	val="$(ip4_to_int "$ip")"
	mask=$(( (0xffffffff << (32 - bits)) & 0xffffffff ))
	printf '%s' "$(( val & mask ))"
}

cidr_contains() {
	# True when subnet $2 (or its network) lies inside $1.
	local ob ib on inn mask
	ob="${1#*/}"
	[ "$ob" = "$1" ] && ob=32
	ib="${2#*/}"
	[ "$ib" = "$2" ] && ib=32
	[ "$ob" -le "$ib" ] || return 1
	on="$(cidr_net "$1")"
	inn="$(cidr_net "$2")"
	mask=$(( (0xffffffff << (32 - ob)) & 0xffffffff ))
	[ $(( inn & mask )) -eq $(( on & mask )) ]
}

# Subnets tailscaled protects with "to <cidr> lookup main" rules.
protected_subnets() {
	ip -4 rule show 2>/dev/null | awk '
	{
		for (i = 1; i <= NF; i++) {
			if ($i == "to" && $(i + 2) == "lookup" && $(i + 3) == "main")
				print $(i + 1)
		}
	}'
}

# Currently installed rules managed by this script.
managed_rules() {
	ip -4 rule show pref "$TS_PREF" 2>/dev/null | awk -v t="$TS_TABLE" '
	{
		for (i = 1; i <= NF; i++) {
			if ($i == "to" && $(i + 2) == "lookup" && $(i + 3) == t)
				print $(i + 1)
		}
	}'
}

# Tailscale-delivered subnet routes that are shadowed by a protection rule.
desired_subnets() {
	local protected routes r p bits
	protected="$(protected_subnets)"
	[ -n "$protected" ] || return 0
	routes="$(ip -4 route show table "$TS_TABLE" 2>/dev/null | awk '
		$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/ { print $1 }
	')"
	for r in $routes; do
		bits="${r#*/}"
		[ "$bits" -gt 0 ] 2>/dev/null || continue
		# Skip Tailscale's own 100.64.0.0/10 node addresses.
		cidr_contains 100.64.0.0/10 "$r" && continue
		for p in $protected; do
			if cidr_contains "$p" "$r"; then
				printf '%s\n' "$r"
				break
			fi
		done
	done | sort -u
}

sync_routes() {
	local desired current c changed=0 added='' removed=''
	desired="$(desired_subnets | tr '\n' ' ')"
	# While tailscaled is starting, table 52 may be empty for a few seconds.
	# Never wipe existing rules in that window -- a stale rule is harmless
	# (lookup falls through), but deleting a live one breaks connectivity.
	[ -n "$desired" ] || return 0
	current="$(managed_rules | tr '\n' ' ')"
	for c in $current; do
		case " $desired " in
			*" $c "*) ;;
			*) ip -4 rule del pref "$TS_PREF" to "$c" lookup "$TS_TABLE" 2>/dev/null && {
				changed=1
				removed="$removed $c"
			} ;;
		esac
	done
	for c in $desired; do
		case " $current " in
			*" $c "*) ;;
			*) ip -4 rule add pref "$TS_PREF" to "$c" lookup "$TS_TABLE" 2>/dev/null && {
				changed=1
				added="$added $c"
			} ;;
		esac
	done
	if [ "$changed" = "1" ]; then
		logger -t tailscale-compat "subnet routes updated via table $TS_TABLE (added:${added:-none} removed:${removed:-none})" 2>/dev/null || :
	fi
}

install_connmark() {
	local lib tmp pkg dir src arch
	[ -s "$IPT_DIR/libxt_connmark.so" ] && [ -s "$IPT_DIR/libxt_CONNMARK.so" ] && return 0

	# 1) Prefer apk fetch + extract: exact match for the running package set.
	if [ "${TS_FORCE_OFFLINE:-0}" != "1" ] && command -v apk >/dev/null 2>&1; then
		tmp="$(mktemp -d /tmp/ts-connmark.XXXXXX)" || return 0
		if ( cd "$tmp" && apk fetch --no-cache iptables-mod-conntrack-extra >/dev/null 2>&1 ); then
			pkg="$(ls "$tmp"/iptables-mod-conntrack-extra-*.apk 2>/dev/null | head -n 1)"
			if [ -n "$pkg" ] && apk --allow-untrusted extract --destination "$tmp/extracted" "$pkg" >/dev/null 2>&1; then
				for lib in libxt_connmark.so libxt_CONNMARK.so; do
					if [ -s "$tmp/extracted/usr/lib/iptables/$lib" ]; then
						cp -f "$tmp/extracted/usr/lib/iptables/$lib" "$IPT_DIR/$lib" && chmod 755 "$IPT_DIR/$lib"
					fi
				done
			fi
		fi
		rm -rf "$tmp"
	fi

	# 2) Offline fallback: bundled aarch64 .so shipped with this package.
	#    Only use when the device itself is aarch64; never install mismatched arch.
	if [ ! -s "$IPT_DIR/libxt_connmark.so" ] || [ ! -s "$IPT_DIR/libxt_CONNMARK.so" ]; then
		arch="$( . /etc/openwrt_release 2>/dev/null; printf '%s' "${DISTRIB_ARCH:-}" )"
		case "$arch" in
			aarch64*)
				[ "$(uname -m)" = "aarch64" ] || return 0
				for dir in "$(dirname "$0")/compat-bin" "/usr/libexec/tailscale/compat-bin"; do
					for lib in libxt_connmark.so libxt_CONNMARK.so; do
						[ -s "$IPT_DIR/$lib" ] && continue
						src="$dir/$lib.gz"
						if [ -s "$src" ] && gzip -dc "$src" > "$IPT_DIR/$lib.u30air-new" 2>/dev/null; then
							mv -f "$IPT_DIR/$lib.u30air-new" "$IPT_DIR/$lib"
							chmod 755 "$IPT_DIR/$lib"
						else
							rm -f "$IPT_DIR/$lib.u30air-new"
						fi
					done
				done
				;;
		esac
	fi

	if [ -s "$IPT_DIR/libxt_connmark.so" ] && [ -s "$IPT_DIR/libxt_CONNMARK.so" ]; then
		logger -t tailscale-compat 'installed connmark xtables extensions (no kmod)' 2>/dev/null || :
		/etc/init.d/tailscale restart >/dev/null 2>&1 || :
	fi
}

fix_mangle_output() {
	local mangle body rules
	command -v nft >/dev/null 2>&1 || return 0
	mangle="$(nft list table ip mangle 2>/dev/null)" || return 0
	body="$(printf '%s\n' "$mangle" | awk '/chain OUTPUT \{/{f=1;next} f{print; if(/\}/) exit}')"
	printf '%s\n' "$body" | grep -q 'type filter' || return 0
	rules="$(printf '%s\n' "$body" | grep -vE '^[[:space:]]*(type |policy |\}|chain OUTPUT)' | grep -v '^[[:space:]]*$')"
	[ -z "$rules" ] || return 0
	nft delete chain ip mangle OUTPUT 2>/dev/null && \
		logger -t tailscale-compat 'removed empty legacy mangle OUTPUT type-filter chain' 2>/dev/null || :
}

case "${1:-}" in
	--check)
		echo "protected: $(protected_subnets | tr '\n' ' ')"
		echo "desired:   $(desired_subnets | tr '\n' ' ')"
		echo "installed: $(managed_rules | tr '\n' ' ')"
		;;
	--routes-only)
		sync_routes
		;;
	*)
		[ "$ACTION" = "ifdown" ] && exit 0
		sync_routes
		install_connmark
		fix_mangle_output
		;;
esac
