# u30air / mu300 OpenWrt Tailscale 兼容修复

对应 `luci-app-tailscale` **v2.0.9-u30air**（由 GitHub Actions 编译，随 apk/ipk 一起分发，无需额外安装脚本）。

修复逻辑已集成到 `luci-app-tailscale` 包内：

- `root/usr/libexec/tailscale/compat-fix.sh`：动态修复核心
- `root/etc/hotplug.d/iface/99-tailscale-subnet-routes`：网口 up/update 时重算路由
- `root/etc/init.d/tailscale`：服务启动后延迟 3 秒执行完整修复

## 问题一：开启 Tailscale 后无法访问对端广播子网（如 10.23.5.1）

**根因**

u30air / mu300 的 5G WAN `sipa_eth0` 拿到 `/8` 地址（如 `10.115.194.197/8`），内核主表有 `10.0.0.0/8 dev sipa_eth0`。tailscaled 为保护本机接口子网，自动添加 `from all to 10.0.0.0/8 lookup main`（pref 5200），它比 `from all lookup 52`（pref 5270）优先级高，把发往对端广播子网（如 `10.23.5.0/24`）的流量劫持到 5G WAN 并丢包。

**动态修复（不写死任何网段）**

`compat-fix.sh` 在运行时：

1. 从 `ip -4 rule show` 提取所有 `to <cidr> lookup main` 的本机保护网段；
2. 从 `ip -4 route show table 52` 提取 Tailscale 实际下发的子网路由（跳过 `100.64.0.0/10` 节点地址和 `0.0.0.0/0`）；
3. 计算哪些 table 52 路由落在保护网段内（即真正被遮蔽的网段），只为这些网段添加 `pref 5199 to <cidr> lookup 52`；
4. 对比当前 5199 规则，增删同步，过期规则自动清理；幂等。

支持环境变量覆盖：`TS_ROUTE_TABLE`（默认 `52`）、`TS_ROUTE_PREF`（默认 `5199`）。

## 问题二：Tailscale health check 报 connmark 规则添加失败

**根因**

厂商定制内核 6.18.67 已加载 `xt_connmark.ko`，缺的是 iptables 用户态 `.so`；apk 源中的 `kmod-ipt-conntrack-extra` 是 6.12.112，与运行内核不匹配，不能直接 `apk add`。另外 `ip mangle OUTPUT` 残留开机时的空 `type filter` 链，导致 `iptables-nft` 报 `CHAIN_ADD failed (File exists)`。

**修复**

`compat-fix.sh` 检测缺失时，优先 `apk fetch iptables-mod-conntrack-extra` + `apk --allow-untrusted extract` 只提取 `libxt_connmark.so`、`libxt_CONNMARK.so` 到 `/usr/lib/iptables/`（不装 kmod）；离线时回退到包内 `compat-bin/` 附带的 aarch64 版 `.so.gz`（`gzip -dc` 解压后写入 `/usr/lib/iptables/`；仅当设备 `DISTRIB_ARCH` 为 `aarch64_*` 且 `uname -m = aarch64` 时使用，避免装错架构）。随后仅当 `mangle OUTPUT` 是空的 `type filter` 链时删除它，让 iptables-nft 重建 `type route`，并重启 tailscale。

## 诊断与手动触发

```sh
/usr/libexec/tailscale/compat-fix.sh --check        # 查看 protected / desired / installed
/usr/libexec/tailscale/compat-fix.sh                # 完整执行（路由 + connmark + mangle）
/usr/libexec/tailscale/compat-fix.sh --routes-only  # 只同步路由
```

在非 u30air 的普通设备上，三个步骤均为条件触发、无副作用。

## 验证

```sh
ip -4 rule show pref 5199
ip -4 route get <对端LAN地址>   # 应显示 dev tailscale0 table 52
ping -c 3 <对端LAN地址>
nft list table ip mangle | grep CONNMARK
```

## 注意事项

- 动态规则只管理 `pref 5199` 中 `lookup 52` 的条目；其他策略路由不受影响。
- tailscaled 启动瞬间 table 52 可能尚未填充，`sync_routes` 在 `desired` 为空时不删已有规则，避免重启时误断连通性。
- 若对端广播网段变化，hotplug 或下次 `compat-fix.sh` 会自动增删对应规则。
- 不要在定制内核设备上直接 `apk add iptables-mod-conntrack-extra`；`apk upgrade` 前先用 `apk info -v | grep '^kmod-'` 确认内核版本匹配。
