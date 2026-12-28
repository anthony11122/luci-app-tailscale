# Release Note — v2.0.7-u30air

**发布日期**：2026-12-28（北京时间）
**专版对象**：u30air / mu300 5G 路由器（OpenWrt 25.12.6，armsr/armv8，厂商定制内核 6.18.67，5G WAN `sipa_eth0` 为 `/8` 地址）
**基础版本**：`luci-app-tailscale` v2.0.6 面板代码（本次 `PKG_VERSION` 升至 2.0.7；LuCI 面板与 rpcd 后端不变，新增设备专版修复包；本 Release 仅含专版修复资产，不含通用面板 apk/ipk）

## 本版修复

### 1. 开启 Tailscale 后无法访问 10.23.5.1 / 10.23.5.0/24

- **原因**：`sipa_eth0` 的 `10.115.194.197/8` 使内核主表存在 `10.0.0.0/8 dev sipa_eth0`；tailscaled 自动生成 pref 5200 的 `from all to 10.0.0.0/8 lookup main` 保护规则，优先级高于 5270 的 `from all lookup 52`，把发往对端广播子网 `10.23.5.0/24` 的流量劫持到 5G WAN 并丢包。
- **修复**：新增 `ip -4 rule add pref 5199 to 10.23.5.0/24 lookup 52`；通过 `/etc/hotplug.d/iface/99-tailscale-subnet-rule` 与 `/etc/rc.local` 双处幂等持久化。
- **验证**：`ip route get 10.23.5.1` → `dev tailscale0 table 52`；路由器 ping `10.23.5.1` 通（约 21 ms）；`http://10.23.5.1/` 可访问；`br-lan → tailscale0` 转发计数正常。

### 2. Tailscale health check 报 connmark 规则添加失败

- **原因**：定制内核 6.18.67 已加载 `xt_connmark.ko`，缺的是 iptables 用户态扩展 `.so`；apk 源中的 `kmod-ipt-conntrack-extra` 为 6.12.112，与运行内核不匹配，不能直接 `apk add`。另外 `ip mangle OUTPUT` 残留开机时的空 `type filter` 链，导致 `iptables-nft` 报 `CHAIN_ADD failed (File exists)`。
- **修复**：仅提取 `iptables-mod-conntrack-extra-1.8.10-r3` 中的 `libxt_connmark.so`、`libxt_CONNMARK.so` 到 `/usr/lib/iptables/`（不安装 kmod）；删除空的 `mangle OUTPUT type filter` 链让 iptables-nft 重建 `type route`；重启 tailscale。
- **验证**：health check 警告消失；`nft list table ip mangle` 中 PREROUTING（restore）+ OUTPUT（save）两条 CONNMARK 规则存在且计数器增长。

## 安装与用法

```sh
# 上传 u30air-tailscale-fix-v2.0.7-u30air.tar.gz 并解压到设备
sh /tmp/u30air-tailscale-fix/fix-u30air-tailscale.sh
sh /tmp/u30air-tailscale-fix/fix-u30air-tailscale.sh --check   # 只诊断
sh /tmp/u30air-tailscale-fix/fix-u30air-tailscale.sh --uninstall # 回滚
```

脚本幂等；在线优先 `apk fetch` + `apk extract` 提取 `.so`，离线自动回退到包内 `bin/`。

## 变更文件

- `u30air/fix-u30air-tailscale.sh`（新增）：一键幂等修复脚本，支持 apply / `--check` / `--uninstall`
- `u30air/99-tailscale-subnet-rule`（新增）：hotplug 持久化模板
- `u30air/bin/libxt_connmark.so`、`u30air/bin/libxt_CONNMARK.so`（新增）：离线用户态扩展备份
- `u30air/README.md`（新增）：完整根因、修复、验证与回滚文档
- `README.md` / `CN_README.md`：新增 u30air 专版入口
- `luci-app-tailscale/Makefile`：`PKG_VERSION` 升至 2.0.7

## 注意事项

- 本修复仅针对 u30air / mu300 等 WAN 为 `/8` 且与 Tailscale 广播子网重叠的设备；其他设备无需安装。
- 策略路由写死 `10.23.5.0/24` → `table 52`；若对端子网或路由表号变化，用 `U30AIR_TS_SUBNET` / `U30AIR_TS_TABLE` 覆盖后重跑。
- 不要执行 `apk add iptables-mod-conntrack-extra`；该设备上 `apk upgrade` 前先用 `apk info -v | grep '^kmod-'` 检查内核版本匹配。
- 持久化规则尚未经整机重启回归验证；`rc.local` 与 hotplug 两处均已配置且脚本幂等。
