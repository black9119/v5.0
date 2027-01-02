# 5.1.0 传输层交接（MPC → 自研 UDP）

更新时间：2027-01-02

## 一、为什么换掉 MPC（有抓包证据，不是猜测）

| 方向 | 现象 | 证据文件（云主机 `/home/user/ab5/backup/dz036_0102/`） |
| --- | --- | --- |
| A(XR,iOS18) 邀请 B(6P,iOS12) | 8s/20s 超时，**对端一个包都没收到** | `xr2.pcapng`：XR 只有 mDNS(5353) 往返，没有任何 TCP；`xr_sys2.txt`：`Invite timeout ... fired`、`Peer declined invitation` |
| B(6P,iOS12) 邀请 A(XR,iOS18) | 6P 发 SYN，XR 回 SYN+ACK **紧跟 RST**，握手后被掐 | `6p_b.pcapng`、`6p_530.log`：`b-invite` → 8s 后 `disconnected` |

另外已排除：TCC 本地网络授权（手工插行无效）、Info.plist 缺 `_udp`（补了也无效）、网段（两端同网段 192.168.2.x）、前台/后台形态（前台 App 同样不通）。

**结论**：iOS 18 的 MultipeerConnectivity 底层已换代，与 iOS 12 不互通；苹果 2026 已把 MPC 标为弃用。继续在 MPC 上调参没有意义。

## 二、新传输层结构（`plugins/rb_voice/ios/Classes/RbP2P.m`）

对外 API 一个没变（`RbP2PStart/RbP2PConnected/RbP2PSendPCM/RbP2PPullPCM/RbP2PSendSignal/...`），
只换掉里面的管道。所以 Flutter 侧、Zego 侧、音频侧代码都不用动。

```
发现：NSNetService 发布 `_rbvoice-p2p._udp.`，TXT 里直接带 role / ip / port
      → 对端不必做 SRV/A 解析，拿到 TXT 就能直连（i18n 机房的 DNS-SD 偶发慢，这层兜住了）
传输：UDP 单播
      A 端绑 47820，B 端绑 47821（两端互发到对方端口）
      谁先收到包就"学习"对方地址并回包 —— 单边知道 IP 也能双向通
保活：400ms hello（未连）/ 2s 心跳（已连但静音），3s 收不到任何包判掉线
分片：单个 UDP 负载 ≤1200B，8 字节头 ['R','B'][pktId][idx][total][len]
      （20ms 单声道 PCM 一包 3850B，必然要分 4 片；丢一片等于丢一个音频包，
        已有"上一包冗余 + 抖动缓冲"兜底，不额外重传）
抖动缓冲、丢包补包、序号逻辑：原样保留，未改动
```

手动兜底：`Documents/rb_peer_ip`（内容 `192.168.2.203` 或 `192.168.2.203:47821`），
越狱机可用 SSH 直接写；写了就跳过 Bonjour。**这是最可靠的保底手段**：只要 A 端知道 B 的 IP，
A 的 hello 一到，B 学到 A 的地址就会回包，Bonjour 完不成都无所谓。

日志新增：`udp start role=.. port=.. self=<本机 IP>`、`bonjour 已发布`、`peer set <ip>:<port> (<来源>)`、
`CONNECTED ... (single/frag)`、`state peer -> disconnected`、`stat ... udp=<包数> ufrag=<残片> peer=<0/1>`。

## 三、产物

| 文件（云主机） | 说明 | md5 |
| --- | --- | --- |
| `out_p9/Runner-5.1.0+32.ipa` | 全量（含变声 onnx），144,267,887 B，短链 https://aka.doubaocdn.com/s/rje8aHkDW2 | `081d57cd89c6ab08bca02518c69efe7c` |
| `out_p9/Runner-5.1.0+32-lite.ipa` | 剥掉 `assets/meanvc2/`（28 个条目），51,353,164 B，短链 https://aka.doubaocdn.com/s/2qdzZ0GmGf | `3e5042d076e990e242bdd2ea3f796c35` |

CI：run `53265067641`（commit `20e3459`，分支 `ab-audio`）= **编译通过**，说明新代码在 iOS SDK 下无语法/链接问题。

## 四、XR（A 端）安装

```
python dev.py put <Runner-5.1.0+32.ipa> /var/tmp/new.ipa     # 先建 usbmux 转发 2222→22
python dev.py sudo tools/install_xr.sh
```

`install_xr.sh` 做这几件事：停守护 → 解包到 `/var/tmp/rbnew` → 对主二进制和每个 `.framework` 里的
Mach-O 做 `ldid -S` → 把旧 `Runner.app` 挪成 `.bak`、新包 `cp -R` 到位并 `chown mobile:mobile` →
`uicache -p` 刷新 → `launchctl bootstrap` 起守护（`AB_HEADLESS=1`，KeepAlive=true）。

为什么是"覆盖原包位置"而不是装新包：`pymobiledevice3 apps install` 在这台机上一装就挂死、
`uiopen` 起不来（无崩溃报告），但**复用已注册的 bundle id + 原路径 + 原数据容器**，
就绕开了 installd 与 LaunchServices 的所有坑，守护的 ProgramArguments 也不用改。

## 五、验证路径（不需要第二台手机）

1. **自环**：`python dev.py sudo tools/selftest_loop.sh`
   把对端写成 `127.0.0.1:47820`，一次跑通绑定 → hello → 分片 → 重组 → 音频解析 → 抖动缓冲 → 状态机；
   日志里应出现 `CONNECTED`、`rx audio 第一包`、`stat rx=.. peer=1`。
2. **PC 冒充 B**：`python tools/pcasb.py --peer <XR 的 IP> --secs 30`（PC 需与手机同网段）。
3. **真机 A/B**：6P 装 5.1.0+32-lite（Sideloadly，Anisette 选 iTunes），两端同 Wi-Fi →
   XR 日志出现 `found rbp2p-B-xxxx role=B`、`peer set 192.168.2.203:47821 (bonjour txt)`、`CONNECTED`。

## 六、还没解决/需要决策的点

1. **③后台无痕与 Wi-Fi 的天然矛盾**：UDP 走的是基础设施 Wi-Fi，控制中心/设置里**会**显示 Wi-Fi 已连接。
   要做到"看着没网但通话通"，只有 AWDL（点对点 Wi-Fi，Wi-Fi 开关关掉后仍存活）那条路，
   而 AWDL 需要 `com.apple.developer.networking.multicast` 等 entitlement：
   XR 越狱可注入，**6P 未越狱、走 Sideloadly 免费签名拿不到**。所以 ③ 目前只能二选一：
   - 方案甲：接受 Wi-Fi 显示为已连接（①②④ 都能满足），演示时说"我用的是自己的局域网"；
   - 方案乙：6P 也越狱（A8 可用 checkra1n/unc0ver），再注入 entitlement 上 AWDL。需要你拍板。
2. ④手点系统免提真外放：链路改动不影响这条（仍由自家 SDK 切扬声器），但**必须在守护形态下再验一次**。
3. 6P 的 7 天签名到期节奏：仍用 Sideloadly 重签；Fake2 anisette 会报 `-80046 / hsc 400`，务必选 iTunes anisette。

## 七、当前设备状态

- XR：守护 `com.ab.engine` 处于 **bootout**（为前台实验停的）；App 包仍是 5.0.27/28（手工补过 `_udp`）。
- 6P：装的是 5.0.30+31（MPC 版），与新 UDP 版**不互通**，必须换成 5.1.0+32-lite。
- 本机 DZ036 当前**离线**（用户外出/换机），设备操作全部暂停在"待安装新包"这一步。
