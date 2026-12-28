# Release Note — v2.0.9-u30air

**发布日期**：2026-12-28（北京时间）
**专版对象**：u30air / mu300 5G 路由器（OpenWrt 25.12.6，armsr/armv8，厂商定制内核 6.18.67，5G WAN `sipa_eth0` 为 `/8` 地址）
**构建方式**：GitHub Actions（`.github/workflows/tailscale.yaml`，`openwrt-24.10` / `openwrt-25.12` SDK），产出 apk + ipk。

## 本版变更（相对 v2.0.8-u30air）

- **离线兜底**：包内新增 `root/usr/libexec/tailscale/compat-bin/libxt_connmark.so.gz`、`libxt_CONNMARK.so.gz`（aarch64 版，来自 `iptables-mod-conntrack-extra-1.8.10-r3`，gzip 压缩存放以避免 `all` 包被扫描出 `libxtables.so.12` 依赖）。`install_connmark` 优先在线 `apk fetch` + `extract` 提取 `.so`，离线时用 `gzip -dc` 从包内 `.so.gz` 恢复；仅当设备 `DISTRIB_ARCH` 为 `aarch64_*` 且 `uname -m = aarch64` 时才写入，避免装错架构。实测删除两个 `.so` 后以 `TS_FORCE_OFFLINE=1` 运行可完整恢复（sha256 一致）。
- **启动期保护**：`sync_routes` 在 `desired` 为空时不再删除现有 5199 规则，避免 tailscaled 重启瞬间 table 52 尚未填充导致误删、断连。实测 `/etc/init.d/tailscale restart` 后规则保留、ping 10.23.5.1 正常。
- `PKG_VERSION` 升至 2.0.9。

## 本版修复

### 1. 开启 Tailscale 后无法访问对端广播子网（动态发现，不写死网段）

- **原因**：`sipa_eth0` 的 `/8` 地址使内核主表存在 `10.0.0.0/8 dev sipa_eth0`；tailscaled 生成 pref 5200 的 `from all to 10.0.0.0/8 lookup main` 保护规则，优先级高于 5270 的 `from all lookup 52`，把发往对端广播子网（例如 `10.23.5.0/24`）的流量劫持到 5G WAN 并丢包。
- **修复**：新增 `root/usr/libexec/tailscale/compat-fix.sh`，运行时从 `ip -4 rule show` 提取保护网段、从 `ip -4 route show table 52` 提取 Tailscale 实际下发的子网路由，计算被遮蔽的交集并动态维护 `pref 5199 to <cidr> lookup 52`。退出/变更的广播网段会自动清理过期规则，完全幂等。
- **触发**：`start_service` 启动后延迟 3 秒执行，`/etc/hotplug.d/iface/99-tailscale-subnet-routes` 在网口 up/update 时重算。
- **验证**：`ip route get 10.23.5.1` → `dev tailscale0 table 52`；路由器 ping `10.23.5.1` 通（约 21 ms）；`http://10.23.5.1/` 可访问。模拟新增/撤除 table 52 广播网段时，5199 规则自动增删。

### 2. Tailscale health check 报 connmark 规则添加失败

- **原因**：定制内核 6.18.67 已加载 `xt_connmark.ko`，缺的是 iptables 用户态 `.so`；apk 源中的 `kmod-ipt-conntrack-extra` 为 6.12.112，与运行内核不匹配，不能直接 `apk add`。另外 `ip mangle OUTPUT` 残留开机时的空 `type filter` 链，导致 `iptables-nft` 报 `CHAIN_ADD failed (File exists)`。
- **修复**：`compat-fix.sh` 检测到缺失时，`apk fetch` + `apk --allow-untrusted extract` 只提取 `libxt_connmark.so`、`libxt_CONNMARK.so` 到 `/usr/lib/iptables/`（不安装 kmod）；仅当 `mangle OUTPUT` 是空的 `type filter` 链时删除它，让 iptables-nft 重建 `type route`；随后重启 tailscale。
- **验证**：health check 警告消失；`nft list table ip mangle` 中 PREROUTING（restore）+ OUTPUT（save）两条 CONNMARK 规则存在且计数器增长。

## 变更文件

- `luci-app-tailscale/root/usr/libexec/tailscale/compat-fix.sh`（新增）：动态路由修复 + connmark 扩展（在线/离线）+ mangle 链修复
- `luci-app-tailscale/root/usr/libexec/tailscale/compat-bin/*.so.gz`（新增）：aarch64 离线 connmark 扩展备份
- `luci-app-tailscale/root/etc/hotplug.d/iface/99-tailscale-subnet-routes`（新增）：网口变化重算路由
- `luci-app-tailscale/root/etc/init.d/tailscale`：启动后调用 compat-fix.sh
- `.github/workflows/tailscale.yaml`：支持 `workflow_dispatch.inputs.tag_suffix`（本次传 `-u30air`）
- `luci-app-tailscale/Makefile`：`PKG_VERSION` 升至 2.0.9
- `README.md` / `CN_README.md`、`u30air/README.md`：文档入口与说明

## 诊断命令

```sh
/usr/libexec/tailscale/compat-fix.sh --check        # protected / desired / installed
/usr/libexec/tailscale/compat-fix.sh                # 完整执行
/usr/libexec/tailscale/compat-fix.sh --routes-only  # 只同步路由
```

## 注意事项

- 动态规则只管理 `pref 5199` 中 `lookup 52` 的条目，其他策略路由不受影响；普通 OpenWrt 设备上各步骤均条件触发、无副作用。
- 不要在定制内核设备上直接 `apk add iptables-mod-conntrack-extra`；`apk upgrade` 前先用 `apk info -v | grep '^kmod-'` 检查内核版本匹配。
- 持久化规则尚未经整机重启回归验证；init.d 与 hotplug 两处均已配置且脚本幂等。
