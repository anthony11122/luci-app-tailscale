#!/bin/sh
# u30air / mu300 OpenWrt Tailscale 专版修复 (v2.0.7-u30air)
#
# 解决两个问题：
#   1. Tailscale 开启后无法访问对端广播的 10.23.5.0/24（如 10.23.5.1）
#      mu300 的 5G WAN (sipa_eth0) 是 10.115.194.197/8，内核主表存在
#      10.0.0.0/8 dev sipa_eth0；tailscaled 因此加了 pref 5200
#      "from all to 10.0.0.0/8 lookup main" 保护规则，盖住了 table 52 里
#      更具体的 10.23.5.0/24 子网路由。用 pref 5199 精确匹配修复。
#   2. Tailscale health check 报 connmark 规则添加失败
#      定制内核 6.18.67 已带 xt_connmark.ko，但缺 iptables 用户态扩展
#      libxt_connmark.so / libxt_CONNMARK.so；apk 源的 kmod 是 6.12.112，
#      不能 apk add 整包。只提取两个 .so 到 /usr/lib/iptables/，并修复
#      遗留的 mangle OUTPUT type filter 链，让 iptables-nft 重建为 type route。
#
# 用法：
#   sh fix-u30air-tailscale.sh            # 应用修复（幂等）
#   sh fix-u30air-tailscale.sh --check    # 只诊断，不改动
#   sh fix-u30air-tailscale.sh --uninstall# 回滚策略路由与持久化文件
#
# 环境变量可覆盖默认子网/表号：U30AIR_TS_SUBNET, U30AIR_TS_TABLE,
# U30AIR_TS_PREF, U30AIR_TS_TARGET, U30AIR_FIX_DIR
#
# 仅适用于 u30air / mu300（OpenWrt 25.12.6，厂商定制内核）等 WAN 为 /8 的设备。

VERSION="2.0.7-u30air"
SUBNET="${U30AIR_TS_SUBNET:-10.23.5.0/24}"
TABLE="${U30AIR_TS_TABLE:-52}"
PREF="${U30AIR_TS_PREF:-5199}"
TARGET="${U30AIR_TS_TARGET:-10.23.5.1}"
HOTPLUG="/etc/hotplug.d/iface/99-tailscale-subnet-rule"
RCLocal="/etc/rc.local"
IPT_DIR="/usr/lib/iptables"
MARKER="# u30air-tailscale-fix:$VERSION"
FIX_DIR="${U30AIR_FIX_DIR:-}"

MODE="apply"
case "${1:-}" in
    --check)     MODE="check" ;;
    --uninstall) MODE="uninstall" ;;
    --help|-h)
        sed -n '2,28p' "$0"
        exit 0
        ;;
    "") ;;
    *) echo "Unknown option: $1 (use --check | --uninstall | --help)" >&2; exit 2 ;;
esac

NEED_RESTART=0

log()  { echo "[u30air] $*"; }
warn() { echo "[u30air] WARN: $*" >&2; }
fail() { echo "[u30air] FAIL: $*" >&2; FAILED=$((FAILED + 1)); }

rule_spec() { echo "to $SUBNET lookup $TABLE"; }

rule_present() {
    ip -4 rule show pref "$PREF" 2>/dev/null | grep -Fq "$(rule_spec)"
}

write_hotplug() {
    tmp="$HOTPLUG.u30air-new"
    cat > "$tmp" <<EOF
#!/bin/sh
# Keep $SUBNET reachable via Tailscale (table $TABLE, pref $PREF).
# Installed by luci-app-tailscale $VERSION (u30air / mu300 edition).
# tailscaled installs "to 10.0.0.0/8 lookup main" at pref 5200 because the
# mu300 modem WAN (sipa_eth0) is a /8 network, which shadows the Tailscale
# table-$TABLE subnet route for $SUBNET. A more specific rule with higher
# priority (lower pref) wins.
[ "\$ACTION" = "ifdown" ] && exit 0
ip -4 rule show pref $PREF 2>/dev/null | grep -Fq '$(rule_spec)' || \\
    ip -4 rule add pref $PREF $(rule_spec)
EOF
    if [ -f "$HOTPLUG" ] && cmp -s "$tmp" "$HOTPLUG" 2>/dev/null; then
        rm -f "$tmp"
        log "$HOTPLUG already up to date"
    else
        chmod 755 "$tmp"
        mv -f "$tmp" "$HOTPLUG"
        log "installed $HOTPLUG"
    fi
}

install_rule() {
    if rule_present; then
        log "ip rule pref $PREF $(rule_spec) already present"
    else
        ip -4 rule show pref "$PREF" 2>/dev/null | grep -q . && \
            ip -4 rule del pref "$PREF" 2>/dev/null
        ip -4 rule add pref "$PREF" $(rule_spec) || { warn "cannot add ip rule pref $PREF"; return 1; }
        log "added ip rule pref $PREF $(rule_spec)"
    fi
    write_hotplug

    [ -f "$RCLocal" ] || { warn "$RCLocal missing"; return 1; }
    if grep -Fq "$MARKER" "$RCLocal"; then
        log "rc.local persistence already present"
    else
        # Avoid duplicating an equivalent rule already added manually on the device.
        if grep -Fq "99-tailscale-subnet-rule" "$RCLocal" 2>/dev/null || \
           grep -Fq "to $SUBNET lookup $TABLE" "$RCLocal" 2>/dev/null; then
            append_rc_local 0
            log "rc.local already has an equivalent rule; added marker only"
        else
            append_rc_local 1
            log "added persistence to $RCLocal"
        fi
    fi
}

append_rc_local() {
    awk -v marker="$MARKER" -v hp="$HOTPLUG" -v with_call="$1" '
        /^exit 0/ && !done {
            print marker
            if (with_call == "1") print "[ -x \"" hp "\" ] && \"" hp "\""
            done = 1
        }
        { print }
        END {
            if (!done) {
                print marker
                if (with_call == "1") print "[ -x \"" hp "\" ] && \"" hp "\""
            }
        }
    ' "$RCLocal" > "$RCLocal.u30air-new" && {
        chmod --reference="$RCLocal" "$RCLocal.u30air-new" 2>/dev/null || true
        mv -f "$RCLocal.u30air-new" "$RCLocal"
    }
}

install_connmark() {
    if [ -s "$IPT_DIR/libxt_connmark.so" ] && [ -s "$IPT_DIR/libxt_CONNMARK.so" ]; then
        log "connmark xtables extensions already present"
        return 0
    fi
    log "installing connmark xtables user-space extensions (without kmod)"

    # 1) Prefer fetching iptables-mod-conntrack-extra and extracting only the .so files.
    #    Never run apk add: its kmod-ipt-conntrack-extra is built for 6.12.112.
    if command -v apk >/dev/null 2>&1; then
        tmp=$(mktemp -d /tmp/u30air-connmark.XXXXXX)
        if ( cd "$tmp" && apk fetch --no-cache iptables-mod-conntrack-extra >/dev/null 2>&1 ); then
            pkg=$(ls "$tmp"/iptables-mod-conntrack-extra-*.apk 2>/dev/null | head -1)
            if [ -n "$pkg" ] && apk --allow-untrusted extract --destination "$tmp/extracted" "$pkg" >/dev/null 2>&1; then
                for lib in libxt_connmark.so libxt_CONNMARK.so; do
                    src="$tmp/extracted/usr/lib/iptables/$lib"
                    [ -s "$src" ] && cp -f "$src" "$IPT_DIR/$lib" && chmod 755 "$IPT_DIR/$lib"
                done
            fi
        fi
        rm -rf "$tmp"
    fi

    # 2) Offline fallback: bundled .so next to this script (or $U30AIR_FIX_DIR/bin).
    if [ ! -s "$IPT_DIR/libxt_connmark.so" ] || [ ! -s "$IPT_DIR/libxt_CONNMARK.so" ]; then
        for dir in "$FIX_DIR" "$(dirname "$0")/bin" "/tmp/u30air-tailscale-fix/bin"; do
            [ -n "$dir" ] || continue
            for lib in libxt_connmark.so libxt_CONNMARK.so; do
                [ -s "$IPT_DIR/$lib" ] && continue
                if [ -s "$dir/$lib" ]; then
                    cp -f "$dir/$lib" "$IPT_DIR/$lib" && chmod 755 "$IPT_DIR/$lib"
                    log "copied offline $lib from $dir"
                fi
            done
        done
    fi

    if [ -s "$IPT_DIR/libxt_connmark.so" ] && [ -s "$IPT_DIR/libxt_CONNMARK.so" ]; then
        log "connmark xtables extensions installed"
        NEED_RESTART=1
    else
        warn "connmark .so not installed (offline and no bundled copy found)"
        return 1
    fi
}

fix_mangle_output() {
    command -v nft >/dev/null 2>&1 || { warn "nft not found"; return 1; }
    mangle=$(nft list table ip mangle 2>/dev/null) || { warn "ip mangle table missing"; return 1; }
    body=$(printf '%s\n' "$mangle" | awk '/chain OUTPUT \{/{f=1;next} f{print; if(/\}/) exit}')
    [ -n "$body" ] || return 0
    if printf '%s\n' "$body" | grep -q 'type filter'; then
        # Tailscale expects OUTPUT to be a base route chain; iptables-nft cannot
        # recreate it while an empty legacy type-filter chain occupies the name.
        rules=$(printf '%s\n' "$body" | grep -vE '^[[:space:]]*(type |policy |\}|chain OUTPUT)' | grep -v '^[[:space:]]*$')
        if [ -n "$rules" ]; then
            warn "mangle OUTPUT is type filter but not empty; skipping deletion to avoid data loss"
            return 1
        fi
        nft delete chain ip mangle OUTPUT 2>/dev/null && {
            log "removed legacy empty mangle OUTPUT (type filter); tailscale will recreate it as type route"
            NEED_RESTART=1
        }
    else
        log "mangle OUTPUT chain type OK"
    fi
}

restart_tailscale() {
    if [ -x /etc/init.d/tailscale ]; then
        /etc/init.d/tailscale restart >/dev/null 2>&1 && log "restarted tailscale" || \
            warn "tailscale restart failed"
    else
        warn "/etc/init.d/tailscale not found"
    fi
}

do_check() {
    FAILED=0
    log "check mode (no changes)"
    log "device: $(cat /etc/openwrt_release 2>/dev/null | grep DISTRIB_DESCRIPTION | head -1)"
    if rule_present; then
        log "OK   ip rule pref $PREF $(rule_spec)"
    else
        fail "missing ip rule pref $PREF $(rule_spec)"
    fi
    route=$(ip -4 route get "$TARGET" 2>/dev/null | head -1)
    case "$route" in
        *"table $TABLE"*) log "OK   ip route get $TARGET -> $route" ;;
        *) fail "ip route get $TARGET does not use table $TABLE: $route" ;;
    esac
    [ -f "$HOTPLUG" ] && log "OK   $HOTPLUG" || fail "missing $HOTPLUG"
    grep -Fq "$MARKER" "$RCLocal" 2>/dev/null && log "OK   rc.local persistence" || fail "missing rc.local persistence"
    for lib in libxt_connmark.so libxt_CONNMARK.so; do
        [ -s "$IPT_DIR/$lib" ] && log "OK   $IPT_DIR/$lib" || fail "missing $IPT_DIR/$lib"
    done
    nft list table ip mangle 2>/dev/null | grep -q 'CONNMARK' && \
        log "OK   mangle CONNMARK rules present" || fail "mangle CONNMARK rules missing"
    if command -v ping >/dev/null 2>&1; then
        ping -c 2 -W 2 "$TARGET" >/dev/null 2>&1 && log "OK   ping $TARGET" || fail "ping $TARGET failed"
    fi
    [ "$FAILED" -eq 0 ] && log "ALL CHECKS PASSED" || log "$FAILED check(s) failed"
    return "$FAILED"
}

do_uninstall() {
    log "uninstall mode"
    ip -4 rule show pref "$PREF" 2>/dev/null | grep -Fq "$(rule_spec)" && \
        ip -4 rule del pref "$PREF" && log "removed ip rule pref $PREF"
    [ -f "$HOTPLUG" ] && rm -f "$HOTPLUG" && log "removed $HOTPLUG"
    if [ -f "$RCLocal" ] && grep -Fq "$MARKER" "$RCLocal"; then
        sed -i "/$(printf '%s' "$MARKER" | sed 's/[#\\]/\\&/g')/d" "$RCLocal"
        sed -i "/$(printf '%s' "$HOTPLUG" | sed 's/[\/.]/\\&/g')/d" "$RCLocal"
        log "removed rc.local persistence"
    fi
    log "connmark .so and nft mangle chain are kept intentionally (no destructive rollback)"
}

case "$MODE" in
    check)
        do_check
        ;;
    uninstall)
        do_uninstall
        ;;
    apply)
        log "applying u30air Tailscale fix $VERSION"
        install_rule || warn "ip rule / persistence step had errors"
        install_connmark || warn "connmark step had errors"
        fix_mangle_output || warn "mangle OUTPUT check had warnings"
        if [ "$NEED_RESTART" = "1" ]; then
            restart_tailscale
        else
            log "no connmark/mangle change, skip tailscale restart"
        fi
        do_check
        ;;
esac
