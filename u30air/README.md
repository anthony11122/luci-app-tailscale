# u30air / mu300 OpenWrt Tailscale 专版修复

对应 `luci-app-tailscale` **v2.0.7-u30air**。针对 u30air / mu300（OpenWrt 25.12.6，厂商定制内核 6.18.67，5G 模组 WAN `sipa_eth0` 为 `/8` 地址）上开启 Tailscale 后的两个顽疾。

## 问题一：开启 Tailscale 后无法访问 10.23.5.1（对端广播子网）

**根因**

- 对端 `hermes`（100.109.94.50）通过 Tailscale 广播子网 `10.23.5.0/24`，路由进入 table 52。
- mu300 的 5G WAN `sipa_eth0` 拿到 `10.115.194.197/8`，内核主表生成 `10.0.0.0/8 dev sipa_eth0 proto kernel`。
- tailscaled 为避免本机接口 subnet 被绕进隧道，添加了 pref 5200 的保护规则：`from all to 10.0.0.0/8 lookup main`。
- `10.23.5.1` 落在 `10.0.0.0/8` 内，5200 比 5270（`from all lookup 52`）优先级更高，流量被先匹配进主表、从 `sipa_eth0` 出去并丢包。

**修复**

增加一条更精确、优先级更高的策略路由：

```
ip -4 rule add pref 5199 to 10.23.5.0/24 lookup 52
```

持久化两处（幂等）：
- `/etc/hotplug.d/iface/99-tailscale-subnet-rule`：网口 `ifup`/`update` 时自动补规则，`ifdown` 跳过。
- `/etc/rc.local`：开机补一次。

## 问题二：Tailscale health check 报 connmark 规则添加失败

**根因**

- 运行内核是厂商定制 `6.18.67`，`xt_connmark.ko` 已存在且已加载；缺的是 iptables 用户态扩展 `.so`。
- apk 源里的 `kmod-ipt-conntrack-extra` 是 `6.12.112`，与 `6.18.67` 不匹配，直接 `apk add iptables-mod-conntrack-extra` 会拉入不兼容 kmod。
- 此外 `ip mangle OUTPUT` 存在开机遗留的 `type filter` 链，导致 `iptables-nft` 报 `CHAIN_ADD failed (File exists)`，无法重建 Tailscale 需要的 `type route` 链。

**修复**

1. `apk fetch iptables-mod-conntrack-extra` + `apk --allow-untrusted extract` 解包，只把以下两个 `.so` 拷到 `/usr/lib/iptables/`（离线时从本目录 `bin/` 拷贝）：
   - `libxt_connmark.so`（4442 B，sha256 `5c61311d4be8ff8e5f495573343c86a21b8b15b1e95e32af7f1937da49f168fe`）
   - `libxt_CONNMARK.so`（17138 B，sha256 `f397a5524fceee61d30bb3e6e6005401d765b4218d5569a4f01034e1e7bb2785`）
   来源：`iptables-mod-conntrack-extra-1.8.10-r3`。
2. 仅当 `ip mangle OUTPUT` 是 `type filter` 且**为空链**时删除它，让 `iptables-nft` 重建为 `type route`；非空则跳过并告警，避免破坏已有规则。
3. 重启 tailscale，由 health check 重新下装 `CONNMARK` 规则。

## 使用

### 一键修复（在线 / 离线均可）

把 `fix-u30air-tailscale.sh` 和 `bin/` 放到设备同一目录（例如 `/tmp/u30air-tailscale-fix/`），执行：

```sh
sh /tmp/u30air-tailscale-fix/fix-u30air-tailscale.sh
```

脚本幂等，可重复执行；默认只调整 u30air 需要的项，已修复时不会重启 tailscale。

```sh
sh fix-u30air-tailscale.sh --check       # 只诊断，不改动
sh fix-u30air-tailscale.sh --uninstall   # 回滚策略路由和持久化文件
```

可覆盖变量：`U30AIR_TS_SUBNET`（默认 `10.23.5.0/24`）、`U30AIR_TS_TABLE`（`52`）、`U30AIR_TS_PREF`（`5199`）、`U30AIR_TS_TARGET`（`10.23.5.1`）、`U30AIR_FIX_DIR`（离线 `.so` 目录）。

### 手动等效命令

```sh
ip -4 rule add pref 5199 to 10.23.5.0/24 lookup 52
# 把 99-tailscale-subnet-rule 放到 /etc/hotplug.d/iface/ 并 chmod 755
# 在 /etc/rc.local 的 exit 0 前加一行调用该 hotplug 脚本
# 提取两个 connmark .so 到 /usr/lib/iptables/，删除空的 mangle OUTPUT type filter 链
/etc/init.d/tailscale restart
```

## 验证

```sh
ip -4 rule show pref 5199
# 5199: from all to 10.23.5.0/24 lookup 52

ip -4 route get 10.23.5.1
# 10.23.5.1 dev tailscale0 table 52 src 100.119.94.17

ping -c 3 10.23.5.1
nft list table ip mangle | grep CONNMARK
```

`--check` 模式会自动跑完上述检查并给出 PASS/FAIL 汇总。

## 已知限制与注意事项

- 规则写死了 `10.23.5.0/24` 和 `table 52`；如果对端广播子网或 Tailscale 路由表号变更，需同步修改 `U30AIR_TS_SUBNET` / `U30AIR_TS_TABLE` 重装。
- 不要直接 `apk add iptables-mod-conntrack-extra`；定制内核设备上 `apk upgrade` 前先 `apk info -v | grep '^kmod-'` 确认内核版本匹配。
- `--uninstall` 只删除策略路由、hotplug 和 rc.local 持久化；`.so` 与 nft 链不回滚，避免破坏系统状态。
- 修复脚本适用于 `/8` WAN 与 Tailscale 广播子网重叠的场景，其他设备无需安装。

## 文件清单

- `fix-u30air-tailscale.sh`：幂等修复脚本（apply / `--check` / `--uninstall`）
- `99-tailscale-subnet-rule`：hotplug 持久化脚本模板
- `bin/libxt_connmark.so`、`bin/libxt_CONNMARK.so`：离线用户态扩展备份
- `README.md`：本文档
