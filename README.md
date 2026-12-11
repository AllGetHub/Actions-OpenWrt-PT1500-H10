# Actions-OpenWrt-PT1500-H10（AllGetHub 定制版）

面向 **Realtek RTL9617C（Taurus）10G-PON 光猫**的 ImmortalWrt 自动构建仓库。
Fork 自 [`dhxdltx/Actions-OpenWrt-RTL9617C`](https://github.com/dhxdltx/Actions-OpenWrt-RTL9617C)，
针对 **友华 PT1500-H10（2.5G）** 做定向定制：**内核级 WireGuard + OpenClash 独立包 + 网络口位预设 + 每周自动跟踪上游**。

仓库 topics：`pt1500-h10` `rtl9617c` `immortalwrt` `openwrt` `pon`

源码来自 [`crysister/rtl9617c-immortalwrt`](https://github.com/crysister/rtl9617c-immortalwrt) `@master`（ImmortalWrt 树，Linux 6.18），
硬件卸载栈来自 [`crysister/rtl9617c-packages`](https://github.com/crysister/rtl9617c-packages)。

---

## 分支策略

| 分支 | 用途 | 是否自动构建 |
|---|---|---|
| **`main`** | 主力分支。PT1500-H10 专用配置 + workflow 全部在此 | ✅ 每周一自动（有上游更新时） |
| `tianyi-lab`（预留，未创建） | 天邑 TYFZA1 系列配置预置 | ❌ 仅手动 |
| `upstream-sync`（预留，未创建） | 只做上游代码同步实验，不产出固件 | ❌ |

要点：

- **`schedule` 只对默认分支生效**，所以定时构建固定在 `main` 上。这也是主力配置必须放 `main` 的原因。
- 天逸 / PT1570 / H01 的机型定义**全部保留**在 `profile` 下拉里，随时可手动选，只是不会进入定时任务。
- 与上游同步：`git remote add upstream https://github.com/dhxdltx/Actions-OpenWrt-RTL9617C.git`，
  或直接在 GitHub 上点 **Sync fork**。同步后注意 `configs/release.config` 与 `diy-part1.sh` 可能有冲突。

---

## 自动构建策略

```
每周一 03:07 UTC（北京 11:07）
        │
        ▼
   gate job：查 crysister/rtl9617c-immortalwrt@master 的短 SHA
        │
        ├─ 与最新 release tag 末尾的 SHA 相同 → 跳过（不浪费 runner）
        └─ 不同 / 首次 → 继续构建
                │
                ▼
          build job（约 60~90 分钟，工具链命中缓存时）
                │
                ▼
        Release: rtl9617c-YYYY.MM.DD-HHMM-<7位短SHA>
```

手动触发时 `gate` 直接放行，不做检查（想编就编）。

---

## 相对上游的改动

### 1. 内核级 WireGuard（核心修复）

只写 `CONFIG_PACKAGE_kmod-wireguard=y` **不够**。实测这台机器 `ip link add type wireguard` 报
`RTNETLINK answers: Not supported`，原因是 target 内核没有 `CONFIG_WIREGUARD`，
kmod 包在 `defconfig` 阶段因依赖不满足被**静默剔除**。

修复：

```conf
CONFIG_KERNEL_WIREGUARD=y          # 先把内核选项打开（新增）
CONFIG_PACKAGE_kmod-wireguard=y
CONFIG_PACKAGE_wireguard-tools=y
CONFIG_PACKAGE_luci-proto-wireguard=y
```

同时把 `release.config` 的叠加逻辑从「仅补缺失符号」改成**强制覆盖**：
原实现用 `grep -q "^${sym}=" || echo`，只要 `.config` 里已有同名符号（哪怕 `=n`）就跳过，
导致补充配置永远不生效。

### 2. OpenClash：编包不预置

`diy-part1.sh` 里 `ADD_OPENCLASH=false` → `true` 只负责把源码 clone 进来；
`configs/release.config` 里写的是 **`CONFIG_PACKAGE_luci-app-openclash=m`**，
也就是**只编成 apk，不装进固件镜像**。

为什么不是 `=y`：

- 它的 `DEPENDS` 含 `+ruby +ruby-yaml`，这两个要为 aarch64 从源码编，
  是全机构建里最慢的一段。`=m` 与 `=y` 的**编译时间几乎一样**（依赖照样要编），
  省下来的是镜像体积和「升级要重刷固件」这件事。
- 内核侧依赖**已经全部内置**：`kmod-tun` 是硬依赖，另有 `kmod-nft-tproxy` /
  `kmod-ipt-nat` / `kmod-inet-diag` / `dnsmasq-full`。所以拆包后离线安装一定成功，
  不会像 kmod 那样「事后装不上」。
- 编出来的 apk 由 workflow 的「收集 OpenClash 离线包」步骤拷进固件目录，
  随 artifact 和 Release 一起发布。装不装、什么时候装，都由你决定；
  OpenClash 自己崩了也拖不死 LuCI。

`required-packages.txt` 用 `~luci-app-openclash` 校验（`~` 表示必须 `=m`），
clone 失败或配置被 defconfig 剔除会直接中断，不会编出一个既没插件也没包的固件。

### 3. 网络口位预设

| 项目 | 预设 |
|---|---|
| LAN 网段 | **192.168.150.0/24**（网关 `192.168.150.1`） |
| LAN 成员 | **lan1 / lan2 / lan3** |
| 主 WAN | **pon0**（PPPoE，默认） |
| 备 WAN | **lan4**（DHCP 客户端） |
| 切换 | 光纤不通 → 退避 lan4；恢复 → 回切 |

实现文件：

- `files/etc/uci-defaults/99-pt1500-net` —— 首启一次性设置（不覆盖上游整份 network，避免丢 PON/PE 设备定义）
- `files/usr/bin/wan-failover.sh` —— cron 每分钟检查，连续 3 分钟失败才切换，连续 2 分钟正常才回切

> **刷机后注意：lan1 会变成 LAN 口。** 原来若把上游线接在 lan1，刷完后它不再拨号；
> 请从 **lan2 / lan3** 进管理，或把上游线改插 **lan4**（会自动 failover 起来）。

### 4. 包清单调整

- **去掉**所有 USB 相关（`kmod-usb-storage` / `kmod-usb3` / `kmod-usb-net*` / `usbutils`）——
  PT1500-H10 / PT1500-H01 都没有 USB 口。
- **去掉**本地文件系统模块（`kmod-fs-ext4` / `ntfs3` / `vfat` / `exfat`）——
  无本地盘，走网络挂载即可。
- **保留内核级网络文件系统**：`kmod-fs-cifs`（挂 SMB）、`kmod-fs-nfs`（挂 NFS）。
  这两个是**内核模块，事后在市场装不上**，只能编译期内置；
  用户态工具（`cifs-utils` / `nfs-utils` / `davfs2` / `rclone`）不预装，需要时在市场装。
- **新增** IPv6 NAT 与隧道模块：`kmod-nf-nat6` / `kmod-ip6-tunnel` / `kmod-sit` / `kmod-gre` / `kmod-ipip` / `kmod-veth` / `kmod-macvlan`
- **新增** 运维工具：`tcpdump` / `nmap` / `bash` / `coreutils` / `ttyd` / `luci-app-commands`

> **为什么内核模块必须内置**：本 target（`rtl9617c/generic`）是第三方移植，
  下载站 `snapshots/targets/realtek/` 下没有此目录（实测 404），
  也就没有配套 kmod 源。**任何内核模块事后都装不上**，只能编进固件。

### 5. 宽带账号不进仓库

固件只预置 `proto=pppoe`，**username / password 留空**。
本仓库是 public（Actions 免费的前提），任何写进 `configs/` 的明文都会公开。
刷完在 LuCI「网络 → 接口 → WAN」里填一次即可。

---

## 手动构建

Actions → **RTL9617C OpenWrt Builder** → Run workflow：

| 参数 | 建议值 |
|---|---|
| source | `crysister/rtl9617c-immortalwrt` |
| branch | `auto`（自动取 `master`） |
| soc | `rtl9617c` |
| profile | `youhua_pt1500_h10_2p5g`（其他机型按需选） |
| config_file | `auto` |
| upload_release | `true` |
| reuse_toolchain | `true` |

产物在 **Releases** 里：`sysupgrade.itb`（升级）/ `*-recovery.itb`（救砖）。

---

## 刷入后验收

```sh
# 1) 内核级 WireGuard（最关键）
ip link add dev wgtest type wireguard && echo "WG OK" && ip link del wgtest
# 报 "Not supported" 说明内核选项没编进去，回到 configs/release.config 检查

# 2) 网口归属
uci show network | grep -E "\.ports=|\.device="
#    br-lan → lan1 lan2 lan3
#    wan4   → lan4

# 3) LAN 地址
ip -4 addr show br-lan | grep inet        # 192.168.150.1/24

# 4) 退避（拔光纤，等 3 分钟后）
ubus call network.interface.wan4 status | grep '"up"'
logread | grep wan-failover

# 5) OpenClash —— 固件里没有，需从 Release 取 apk 手动装
#    发布物里有 luci-app-openclash / ruby / ruby-yaml 三个包
apk add /tmp/luci-app-openclash-*.apk /tmp/ruby_*.apk /tmp/ruby-yaml*.apk
# 报签名错误时加 --allow-untrusted，例如：
#   apk add --allow-untrusted /tmp/luci-app-openclash-*.apk ...
apk list --installed | grep -i openclash
```

---

## 时间与配额

- 工具链命中缓存：约 60~90 分钟
- 工具链未命中（首次 / 改配置）：约 2.5~4 小时
  （OpenClash 改成 `=m` 之后时间不变——`ruby` / `ruby-yaml` 这些依赖仍然要编，
   省的只是镜像体积）
- public 仓库 Actions 分钟数不限；private 每月 2000 分钟

---

## 致谢

- [lyq1996/rtl9617c-openwrt](https://github.com/lyq1996/rtl9617c-openwrt) —— RTL9617C 原生 Linux 6.18 主树
- [crysister/rtl9617c-immortalwrt](https://github.com/crysister/rtl9617c-immortalwrt) —— ImmortalWrt 移植树
- [crysister/rtl9617c-packages](https://github.com/crysister/rtl9617c-packages) —— PON/PE/QoS-v2/FXS/WFO 全栈
- [dhxdltx/Actions-OpenWrt-RTL9617C](https://github.com/dhxdltx/Actions-OpenWrt-RTL9617C) —— 本仓库的构建模板来源
- [vernesong/OpenClash](https://github.com/vernesong/OpenClash)
- [P3TERX/Actions-OpenWrt](https://github.com/P3TERX/Actions-OpenWrt)

## License

[MIT](./LICENSE)
