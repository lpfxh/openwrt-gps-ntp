# OpenWrt + USB GPS 局域网 NTP 授时服务器

用一台 OpenWrt / ImmortalWrt 路由器加一个 USB GPS 接收器（例如 u-blox 7 / VK-172），给局域网提供基于卫星时间的 NTP 授时，并带网页可视化管理。

## 目录内容

| 文件 | 作用 |
|---|---|
| `install.sh` | **一键安装脚本**：上传到路由器执行即可（已内嵌网页文件） |
| `web/` | 网页页面源码（`install.sh` 已包含，单独留档方便修改） |
| `src/install.tpl.sh` + `build.ps1` | 脚本模板和生成工具；改了 `web/` 后在 Windows 运行 `build.ps1` 重新生成 `install.sh` |

---

## 一、恢复出厂后快速使用

**前提**：路由器已能上网（`ping www.baidu.com` 通）、已插上 GPS。

1. 电脑上打开 PowerShell，把脚本传到路由器（默认地址 192.168.1.1，按实际修改）：
   ```powershell
   scp -O install.sh root@192.168.1.1:/tmp/
   ```
   > OpenWrt 的 SSH 不支持新版 scp 协议，所以必须加 `-O`。也可以用 WinSCP（选 SCP 协议）拖进去。
   > 如果提示 `REMOTE HOST IDENTIFICATION HAS CHANGED`（恢复出厂后密钥变了），先执行 `ssh-keygen -R 192.168.1.1`。
2. 登录路由器并执行：
   ```powershell
   ssh root@192.168.1.1
   sh /tmp/install.sh
   ```
3. 完成后浏览器打开 `http://路由器IP/` → **服务 → GPS 授时**。

### 常用参数（写在命令前面）
```sh
# 已经校准过偏移量，直接以 GPS 为主时间源安装
GPS_OFFSET=0.085 GPS_MODE=prefer sh /tmp/install.sh

# 路由器能直连官方源时不用镜像
MIRROR=official sh /tmp/install.sh

# GPS 是 CH340 / PL2303 等串口芯片（不是 u-blox）
EXTRA_KMODS="ch341 pl2303 cp210x ftdi" sh /tmp/install.sh

# 本路由器就是局域网 DHCP 服务器时，自动把 NTP 地址下发给设备
DHCP_OPT42=1 sh /tmp/install.sh
```

| 参数 | 默认值 | 说明 |
|---|---|---|
| `MIRROR` | `https://mirror.nju.edu.cn` | 软件源镜像，`official` 表示用官方源 |
| `GPS_DEV` | `auto` | GPS 设备，自动识别 `/dev/ttyACM0` / `/dev/ttyUSB0` |
| `GPS_OFFSET` | `0.0` | NMEA 延迟补偿（秒），**建议把网页里校准好的值记下来，重装时填这里** |
| `GPS_MODE` | `noselect` | `noselect` 仅监视 / `normal` 普通 / `prefer` 主时间源 |
| `NTP_SERVERS` | 阿里、腾讯、授时中心 | 上游网络时间服务器（备份 + 校准参考） |
| `EXTRA_KMODS` | 空 | 额外 USB 串口驱动 |
| `WITH_WEB` | `1` | 是否安装网页页面 |
| `DHCP_OPT42` | `0` | 是否通过本机 DHCP 下发 NTP 地址 |

脚本可以重复执行，不会动网络、防火墙、代理（Passwall 等）设置。

---

## 二、完整运行思路（脚本做了什么）

```mermaid
flowchart LR
    SAT["GPS 卫星"] --> GPS["USB GPS 接收器<br/>u-blox 7"]
    GPS -->|"USB CDC-ACM<br/>/dev/ttyACM0"| GPSD["gpsd<br/>解析 NMEA"]
    GPSD -->|"共享内存 SHM 0"| CHRONY["chronyd<br/>NTP 服务"]
    NET["网络 NTP<br/>阿里/腾讯/授时中心"] -->|"备份+校准参考"| CHRONY
    CHRONY -->|"UDP 123"| LAN["局域网设备"]
    WEB["网页 服务→GPS 授时"] -.->|"rpcd/ubus"| GPSD
    WEB -.-> CHRONY
```

### 步骤 1：准备软件源
- 读取系统源列表，把 `downloads.immortalwrt.org` / `downloads.openwrt.org` 换成国内镜像，写入**临时文件**（不改系统配置）。
- 原因：国外域名可能被代理插件的 DNS 拦截，或者速度很慢。

### 步骤 2：安装 USB 串口驱动 `kmod-usb-acm`（cdc-acm）
- u-blox GPS 是 USB CDC-ACM 设备，必须有这个驱动才会出现 `/dev/ttyACM0`。
- 先尝试从软件源安装。
- **如果固件是自编译 / 快照版**，软件源里的内核模块对不上当前内核（你原来的路由器就是这种情况），就到镜像的 `kmods/<内核版本>-*/` 归档目录下载同内核版本的模块。**校验 vermagic 一致、试加载成功后**才写入系统，并设为开机加载。
- 驱动文件加入 `/etc/sysupgrade.conf`，升级固件时保留。

### 步骤 3：安装软件包
- `gpsd`：读取 GPS 的 NMEA 数据，把时间写入共享内存。
- `chrony`：NTP 服务端。
- `luci-app-chrony` + 中文包：官方 chrony 网页设置。

### 步骤 4：配置
| 项目 | 配置 |
|---|---|
| 系统自带 sysntpd | 关闭，避免和 chrony 冲突 |
| gpsd | `/etc/config/gpsd`：启用，设备 `/dev/ttyACM0`，启动参数带 `-n`（不等客户端就开始读 GPS） |
| chrony 上游 | `/etc/config/chrony`：ntp.aliyun.com、ntp.tencent.com、ntp.ntsc.ac.cn |
| chrony 允许访问 | `allow` 对应 LAN 口 |
| GPS 参考时钟 | `/etc/chrony/chrony.conf` 追加：`refclock SHM 0:perm=0666 refid GPS precision 1e-1 offset 0.0 delay 0.2 poll 3 noselect` |
| 断网兜底 | `local stratum 10 orphan`：GPS 和外网都断时，继续用本机时钟授时 |
| 客户端记录 | 去掉 `noclientlog`，网页才能看到哪些设备来对时 |

### 步骤 5：网页页面（服务 → GPS 授时）
| 文件 | 作用 |
|---|---|
| `/usr/share/rpcd/ucode/gpsntp.uc` | 后端：读 gpsd 数据和 `chronyc` 状态，修改 GPS 模式/偏移，重启服务 |
| `/usr/share/rpcd/acl.d/luci-app-gpsntp.json` | 访问权限 |
| `/usr/share/luci/menu.d/luci-app-gpsntp.json` | 菜单入口 |
| `/www/luci-static/resources/view/gpsntp/status.js` | 前端页面：卫星信号柱状图、同步状态、客户端列表、校准 |

### 步骤 6：启动顺序
先启动 chronyd，它用 0666 权限创建共享内存；再启动 gpsd 接入。这样 chrony 以普通用户运行时也能读到 GPS 数据。

---

## 三、首次使用和校准

1. **GPS 天线放到窗边或室外**。冷启动首次定位需要 1~15 分钟，网页里能看到卫星信号柱逐渐出现。
2. 刚装好时 GPS 是 **"仅监视"** 模式：chrony 继续用网络时间，同时对比 GPS 的偏差。
3. 运行 **30 分钟以上**，在网页"管理"区点 **"填入建议值"** → **"保存并应用"**。
4. 模式改成 **"主时间源"** → 保存。之后"当前参考源"显示 **GPS 卫星**，就是在用卫星授时了。
5. **把校准好的偏移量记下来**，下次重装用 `GPS_OFFSET=xxx GPS_MODE=prefer sh install.sh` 一步到位。

> USB GPS 只有 NMEA、没有 PPS 秒脉冲，精度大约在 **1~10 毫秒**，适合家庭、办公、监控等场景。需要微秒级的话，要换带 PPS 输出的 GPS 模块。

---

## 四、手动检查命令（SSH 到路由器）

```sh
chronyc sources -v          # 时间源；GPS 前面出现 * 表示正在用 GPS
chronyc tracking            # 本机时钟状态
chronyc clients             # 来对时的局域网设备
ls /dev/ttyACM*             # GPS 设备是否存在
(echo '?WATCH={"enable":true,"json":true}'; sleep 3) | nc 127.0.0.1 2947   # gpsd 原始数据，mode:3 为 3D 定位
logread | grep -E 'gpsd|chrony'
```

客户端测试：
- Windows：`w32tm /stripchart /computer:路由器IP /samples:5`
- Linux：`chronyc -h 路由器IP tracking` 或 `ntpdate -q 路由器IP`

## 五、常见问题

| 现象 | 处理 |
|---|---|
| 脚本提示"无法从软件源获取软件包" | 路由器没联网或 DNS 不通；试 `MIRROR=official` |
| 提示"无法安装驱动 kmod-usb-acm" | 镜像归档里没有当前内核版本的模块，需要刷官方固件或自己编译时勾选 `kmod-usb-acm` |
| 没有 `/dev/ttyACM0` | GPS 没插好或不是 u-blox；`dmesg | tail` 看芯片型号，加 `EXTRA_KMODS` |
| GPS 一直 `?`、0 颗卫星 | 天线位置问题，移到窗边/室外 |
| GPS 被标记 `x`（错误） | 偏移没校准，按第三节操作 |
| 网页"GPS 授时"打不开或没数据 | `/etc/init.d/rpcd restart`，然后清浏览器缓存刷新 |
| 局域网设备不来对时 | 设备里手动填 NTP 地址，或在主路由 DHCP 设置选项 42 = 本机 IP |
