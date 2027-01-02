# XR 项目交接（2026-12-31 13:15 存档）

## 一、这次的目标（用户口径）
在 iPhone XR（iPhone11,8 / iOS 18.1.1 22B91 / Dopamine 3.0.13 rootless）上，把自家变声语音嫁接到系统电话 App，做"界面全原生、不真拨运营商"的演示。四条硬口径：

1. 彻底不要 PC；
2. 自家 App 后台保活；
3. 后台完全无痕——上划应用切换器只能看到系统电话 App，不能出现第二张卡；
4. 手点系统「免提」真的外放。

两条待办：A＝通话记录不再显示「未接/已取消」；B＝伪造通话不自动点亮「免提」。

**新增约束（12-31 下午确定）**：演示时控制中心和设置里要"看不到网络还在连"，且不能露出蓝牙/以太网图标、不做界面伪装 → 走 **两台手机 AWDL 点对点传音频**（MultipeerConnectivity，AirDrop 同一条链路），彻底不需要登录 Zego 房间。

## 二、已经完成 / 已证实的
| 事项 | 状态 | 证据 |
|---|---|---|
| A：通话记录不显示未接/已取消 | ✅ 完成，PC-free 自动运行 | 设备 `/var/jb/usr/bin/abfix.sh` + LaunchDaemon `com.ab.abfix.plist`，日志 `/var/tmp/abfix.log`；用户已肉眼验收"不带红色标记" |
| ② 后台保活 | ✅ 实测 195 秒存活 | `keepalive.py`：pid 不变，静音循环 + `UIBackgroundModes audio` |
| 无界面形态（不产生切换器卡片） | ✅ 代码已就绪并出包 | `AppDelegate.swift` 的 `AB_HEADLESS=1` 分支 + Dart `abHeadless()`，5.0.19+20 起可编译 |
| B（免提不自动点亮）App 侧路线 | ❌ 已证伪 | 通话中 App 侧 `holdReceiver route=Receiver`，界面仍白底高亮（截图 `53_live_1/2.png`）；按钮属 InCallService 自身 |
| ④ 音频路由 API 正确做法 | ✅ 已定 | 不是 `overrideOutputAudioPort`（此机 no-op），而是 `setCategory(.playAndRecord, mode:.voiceChat, options:.defaultToSpeaker)` |
| P2P 桥（RbP2P）代码 | ✅ 已入库 | `plugins/rb_voice/ios/Classes/RbP2P.{h,m}`，serviceType `rbvoice-p2p`，A 端邀请 / B 端等邀，音频 `MCSessionSendDataUnreliable` |
| 5.0.22+23 包 | ✅ 已出（ab-p2p-3） | 云主机 `xr-handoff/ipa/Runner-5.0.22+23-ab-p2p-3.ipa` |

## 三、今天踩的三个坑（下次别再踩）
1. **`main.dart` 漏 import** → `'ZegoService' isn't a type`，CI 直接失败。改代码后先本地 grep 一遍导入。
2. **`NSBonjourServices` 必须声明**（`_rbvoice-p2p._tcp`），否则 iOS 14+ 发现不到对端；`NSLocalNetworkUsageDescription` 也要有。
3. **App 是沙盒进程，读写 `/var/tmp` 会被拦**——开关和日志必须放 App 容器 Documents：
   - 开关：`/var/mobile/Containers/Data/Application/<容器UUID>/Documents/rb_p2p`，内容 `A` 或 `B`；
   - 日志：同目录 `rbp2p.log`；
   - 判断与取值都在原生侧 `RbP2PRoleInFile()`，Swift 侧不要再自己读文件（第一版就是这么错的，服务没起）。
   - 本机 com.example.iosVoiceCall 的容器 UUID 是 `F1C6F9F1-AE03-4744-8755-8F749FEA7E23`（换包重装后会复用）。

## 四、当前卡点
1. **6 Plus 还没接入这台电脑**，P2P 两台互连还没验。它是否越狱未知：
   - 有越狱 → 直接用 `inst_p2p.py` 装同一个包（ldid + uicache），我这边全自动；
   - 没越狱 → 只能用用户自己的 Apple ID 签（Sideloadly/AltStore），7 天有效、包名会被改。
2. **本地网络权限（iOS 14+）** 未验证。首次起 MCS 可能弹一次授权框；若弹，可用 root 预写 `TCC.db` 的 `kTCCServiceLocalNetwork` 行（`access` 表 schema 已确认：service/client/client_type/auth_value/auth_reason/auth_version/...）。
3. **音频还没搬到 P2P**（M2），信令还在 Zego 房间附加信息里（M3）。

## 五、下一步执行顺序（照这个做）
### M1 链路连通（半天内可出结论）
1. `python -m pymobiledevice3 usbmux list` 确认两台都在；
2. XR 已有 `/var/tmp/p2pipa` 与装机脚本 `inst_p2p.py <ipa路径>`（会新建 UUID 目录、ldid 重签、uicache 注册）；6 Plus 同流程，只是 SSH 端口不同；
3. 两台容器 Documents 各写 `rb_p2p`（A/B），启动 App；
4. 读 `Documents/rbp2p.log`，看到 `found` → `invite` → `CONNECTED peers=1` 即通过；
5. **关键验收**：控制中心把 Wi-Fi、蜂窝都点灰（不是飞行模式，飞行模式会关蓝牙/AWDL），再让 App 重启，仍 `CONNECTED` → AWDL 方案成立。若不成立，整条点对点路线要重新评估。

### M2 音频搬到 P2P（1–2 天）
接缝已定位在 `plugins/rb_voice/ios/Classes/RbVoicePlugin.m`：
- 采集上行：`vpioHandleCapture` 里的 `sendCustomAudioCapturePCMData:dataLength:param:[channel:]`（约 1223 行附近）→ 换成 `RbP2PSendRaw(1, _vpioCap16, frames*2)`；
- 渲染下行：`vpioHandleRender` 里的 `fetchCustomAudioRenderPCMData:dataLength:param:`（约 1271 行）→ 换成从 MCS 接收环形缓冲取帧；不足补静音；
- 采样：VR 侧 VPIO 480 帧 @48k；6 Plus 用 AVAudioEngine 也设 48k（`setPreferredSampleRate:48000`），注意老机型重采样；
- 变声、VPIO、AEC 一律不动；B 端不需要变声。
- 抖动缓冲建议 3–6 帧（30–60ms），丢帧用淡出补，避免爆音。

### M3 信令搬到 P2P（半天）
`ZegoService.send()` 现在用 `setRoomExtraInfo`；改成 `RbP2PSendRaw(2, json)`，接收侧解析后走同一个 `onSignalReceived` 分发（invite/accept/hangup/command/timer）。
保留 Zego 作为"有网时"的可选传输，用开关切换。

### M4 收口（半天到 1 天）
- A 端：LaunchDaemon `/var/jb/Library/LaunchDaemons/com.ab.headless.plist`（`AB_HEADLESS=1`、mobile 身份、KeepAlive），开机自启 → 上划无卡；
- B 端：保持现有 UI（用户明确要求保留"真实电话 / Zego"选择）；
- 全套在"控制中心全灰"状态下跑一通完整演示：系统电话 App 拨号 → 接通 → 变声互听 → 挂断 → 记录不带红色。

## 六、常用命令与路径速查
- 仓库：`https://github.com/black9119/v5.0.git`，云主机 worktree `/home/user/ab5`，分支 `ab-audio`，HEAD `c476e07`（5.0.22+23）
- 出包：改代码 → `git push origin ab-audio` → `gh workflow run build-ios.yml --ref ab-audio` → `gh run download <run_id> -D out`
- 中转：GitHub 在 Windows 上不可达 → 云主机 `FileBatchUpload` 拿 `aka.doubaocdn.com` 短链 → Windows `curl.exe -sL` 下载
- 设备通道（只在 USB）：`python -m pymobiledevice3 usbmux forward 2223 22`（本轮用的 2223，避开他人占用的 2222）；frida 用 27042
- SSH：`mobile` / `black963147`，脚本 `C:\Users\Administrator\ph\xr\xr.py`（`XR_PORT` 环境变量选端口）
- 装机：`python inst_p2p.py <ipa路径>`（自动建容器、ldid、uicache）
- 启 App：`uiopen -b com.example.iosVoiceCall`；读 P2P 日志：容器 `Documents/rbp2p.log`
- 关网验收：控制中心点灰 Wi-Fi + 蜂窝（**不要**用飞行模式）
- Zego 侧老接口（M3 要替换）：`ZegoService.send()` 的 `setRoomExtraInfo`

## 七、文件中转与备份位置
- 云主机备份目录：`/home/user/Doubao/chats/38462731366750210/xr-handoff/`
  - `ipa/Runner-5.0.22+23-ab-p2p-3.ipa`（最新包，144MB）
  - `win-scripts/`（Windows 侧全部 py/js/log，254 个文件，52MB）
- 仓库与产物：`/home/user/ab5`（含 `out_p2p`/`out_p2p2`/`out_p3` 三次产物）
- PC 本地：`C:\Users\Administrator\ph\xr\`（脚本）、`C:\Users\Administrator\ph\ipa\`（包）

## 八、待用户确认
1. 6 Plus 是否越狱（决定是我装还是用户自己签）；
2. B 端界面保留"真实电话 / Zego"选择 → 用户已答复"留着"；
3. 方案取舍已定：**点对点**，不再考虑蓝牙共享与界面伪装。

## 2026-12-31 14:00 云主机自测与修复（5.0.23+24 / ab-bugfix-1）
云主机装了 Flutter 3.19.6（`/home/user/fl/flutter/bin`），可离线跑 `flutter analyze` 与 `flutter test`。

自测结论：
- `flutter analyze`：0 error / 0 warning（仅 2 条 info：ZegoScenario.Communication 弃用、web1.0 多余 import）。
- `flutter test`：7 个功能测试全过（拨号页 414x736/375x667/320x568 布局、归属地、layout_check）。
- 2 个 golden 像素测试失败（11~12% diff）：Linux 无 SF 字体、渲染与生成基线时的机器不同，属环境差异，非代码 bug。

修掉的 4 个真 bug：
1. `rb_flog`（voice.log）无上限 + 每行新建 NSDateFormatter —— 后台长跑会把容器写满、拖慢音频线程。改为 >2MB 滚动成 `.1`，formatter 静态复用。
2. `rb_p2p_append`（rbp2p.log）同样无上限 → 同样加 2MB 滚动。
3. `RbP2P` 掉线后不重启发现/不重邀 —— AWDL 一断（切飞行、Wi-Fi 灰、走远）演示就永久哑。新增 `scheduleReconnect`：断线 2s 后重启广播+浏览，再过 2s 由 A 端重邀 lastPeer；同角色（A↔A / B↔B）直接跳过，避免互抢邀请。
4. `abHeadless` 房间名写死 `A_User` + 失败即放弃 —— B 端无界面会进错房；麦克风授权/会话未就绪时 init 抛异常后永不重试。改为按 `Globals.currentRole` 取 `A_User`/`B_User`，最多 10 次、每次隔 3s 重试。

产物：CI run 52909168226 success，包 `Runner-5.0.23+24-ab-bugfix-1.ipa`（138MB，云 `xr-handoff/ipa/`，短链 https://aka.doubaocdn.com/s/FlaJN4aRVj ）。Info.plist 校验通过（显示名「电话」、UIBackgroundModes voip+audio、NSBonjourServices `_rbvoice-p2p._tcp`）。尚未装到 XR：Windows 客户端当前离线。

## 2027-01-02 5.0.24+25 音频+信令搬到 AWDL（M2 / M3）

### 为什么必须换
Zego 的音频与信令都要房间、要服务器。演示的硬口径是「下拉菜单/设置里看不到网络还在连」，
只要 `loginRoom` 一跑就会建长连接。所以整条链路换成两台机之间的 AWDL（MultipeerConnectivity）。

### M2 音频（原生，Dart 不参与）
- 采集：VPIO（系统 AEC/NS/AGC 已做）float → int16 → `RbP2PSendPCM`。
- 合包：20ms（960 采样）一包，每包携带**上一包**做冗余 → 丢 1 包可无损补回；
  单声道 48k/16bit，≈1.5Mbps，AWDL 几十 Mbps 无压力，**不压缩、不降采样**（客观音质零损失）。
- 发送模式 `MCSessionSendDataUnreliable`：宁可丢一包也不让重传把延迟顶起来。
- 接收：无锁 SPSC 环形缓冲（65536 帧≈1.36s，2 的幂、掩码取模）。
- 抖动缓冲：目标深度 60ms 起播，每断流一次 +20ms，120ms 封顶；积压 >500ms 直接掐到 120ms 重同步。
- 丢包隐藏：取不到帧就给全零，走既有的 5ms 余弦淡出 / 重复上一帧衰减（PLC），听感是"音量掉了"不是"啪"。
- 统计：每 5s 一行 `stat rx/lost/tx/under/bad/old/depth/target/peers` 进 `rbp2p.log`。

### M3 信令
- 原生收 `type=2` → `NSNotification(RbP2PSignalNotification)` → MethodChannel `p2pSignal` → Dart。
- Dart `P2PService.send()` → 原生 `RbP2PSendSignal`；`ZegoService.handleIncomingSignalJson`
  复用原来的 `onSignalReceived` / `onCommandReceived` 分发，**界面层一行没改**。

### P2P 模式（`ZegoService.p2pMode`）
角色文件存在即生效：`init()` 直接返回（不 createEngine）、`loginRoom` 不登录、
`startPublish` 只起 VPIO、`_play/_stopPlay` 空转、`send` 走 P2P、静音改成清零采集帧
（新增原生 `vpioSetMute`）、免提跳过 `setAudioRouteToSpeaker` 只改 AVAudioSession 路由 + 渲染增益。

### 开关（B 端未越狱也能用）
设置页新增「点对点通道」三选一：关闭 / A 端主动 / B 端待连。写的是 App 自己容器的
`Documents/rb_p2p`（原生 `p2pSetRole`），写完立刻 `RbP2PStart`，不用重启 App。

### 验收标准
1. 两端都设好角色后 `rbp2p.log` 出现 `found → invite → CONNECTED peers=1`；
2. A 端拨号 → B 端界面振铃 → 接听 → 双向能听到人声（不是哒哒声）；
3. `stat` 行里 `lost` 接近 0、`under` 少、`depth` 稳在 60~120ms；
4. 下拉控制中心/设置里看不到 Wi-Fi/蜂窝处于"已连接"，通话照样能通。

## 2027-01-02 10:30 5.0.25+26 与真机现状（XR 已装）

### 5.0.25+26 修的两个问题
1. **无界面形态启动即崩**：`AB_HEADLESS=1` 直跑二进制，`GeneratedPluginRegistrant.register`
   在 `engine.run` 之前就 `setMethodCallHandler`，Flutter 断言"引擎必须先 run"，
   抛 `NSInternalInconsistencyException` 把进程带走。顺序改成先 run 再注册。
   这是「后台保活 + 上划看不到自家 App」的地基，现在真机已验证能起来。
2. **P2P 状态误判**：无界面形态下 Dart 可能比 MethodChannel 先跑，`p2pStatus` 拿不到就当成
   "未启用"，接着去 `createEngineWithProfile` —— 白白留一条联网痕迹。改成 10 次×150ms 重试。

### 真机验证（XR，v5025+26-p2p-hl）
```
headless 启动 构建=v5025+26-p2p-hl role= 用户=A_User
P2P 模式：跳过 Zego 初始化（角色=A）
P2P 模式：跳过 loginRoom，身份=A_User 链路=未连
vpioStart ok 采样率=48000 增益=1.00 AGC=1 路由=Receiver 诊断档=1 IO=10ms
P2P 模式：VPIO 启动=成功 增益=1.0 免提=false 链路=未连 抖动目标=60ms
VPIO 健康 采集回调=911 渲染回调=911 渲染静音=911   ← 10ms 一帧，采集侧正常
```
结论：M2 的接缝通了——采集回调在跑、渲染从（空的）抖动缓冲取帧所以 100% 静音，
有对端时才会出声。**双向人声仍需 6 Plus 接入才能验收。**

### 顺手清掉的历史包袱
容器 `Documents/ab_mode` 原来是 `hold`，`ABKeeper` 会一直把会话压回听筒，
和「手点免提真外放」直接冲突 —— 已删除，以后不要再写这个文件。

### 已知小瑕疵（下次改动顺手改）
- `main.dart` 的 `abHeadless` 成功日志仍写「Zego 已进房并开始推流」，P2P 模式下其实没碰 Zego，
  读日志时别被它误导。

### 产物
- CI run 53231004310 success，`Runner-5.0.25+26-p2p-unsigned.ipa`（138MB）
- 桌面：`C:\Users\Administrator\Desktop\Runner-5.0.25+26-p2p-unsigned.ipa`（给 6 Plus 自签）
- 短链：https://aka.doubaocdn.com/s/wmldNP6Xbf

---

## 5.0.26+27 / 5.0.27+28：把「守护形态」做成能长跑（2027-01-02）

### 一、守护怎么装（rootless 的关键差异）
`/Library/LaunchDaemons` 在 Dopamine rootless 上是只读的，写进去必然报
`Read-only file system`。正确位置是 **`/var/jb/Library/LaunchDaemons`**，
`launchctl` 也要用 **`/var/jb/usr/bin/launchctl`**（`bootout` → `bootstrap system`）。

`sh/install_daemon.sh`（首次安装）与 `sh/upgrade_daemon.sh`（升级包时停守护→就地替换&重签→
装新 plist→重新 bootstrap）已经把这两条固定下来。装好后 `launchctl print system/com.ab.engine`
能看到 `path = /private/preboot/.../procursus/Library/LaunchDaemons/com.ab.engine.plist`、`state = running`。

**plist 里 `KeepAlive` 改成了 `{SuccessfulExit=false}`**：崩溃/被杀会被 launchd 自动拉起，
正常退出就不管，配 `ThrottleInterval 30` 不会变成重启风暴。这是"长时间无人值守"的兜底。

### 二、抓到并修掉的真 bug：实时线程内存单向上涨
现象：守护跑起来内存一直涨，旧包（5.0.26+27）实测 35.5MB → 84.7MB（5.9 分钟，~8MB/分钟）。

根因：`RbP2PFlag()` 每次调用都 `stringByAppendingPathComponent:` 造一个 autoreleased NSString，
而它被**采集和渲染回调每 10ms 各调一次**（200 次/秒）；CoreAudio 的 IO 线程**没有 autorelease pool**，
这些字符串就这么永久挂住 —— 200×0.5KB ≈ 100KB/s ≈ 6MB/分钟，和实测完全对得上。跑两三个小时足以
把守护撑到被 jetsam 带走（而 `KeepAlive` 一开就会变成"跑一段、崩一次、重启"的抖动）。

修法（5.0.27+28）：
1. `RbP2PFlag()` 路径只拼一次、结果缓存；未启用时最多每 2 秒回查一次 → **实时线程零分配**
2. `vpioHandleCapture:` / `vpioHandleRender:` 整体套 `@autoreleasepool` 兜底
3. 顺手修两个可观测性问题：
   - `rb_p2p_home_dir()` 改用 `NSSearchPathForDirectoriesInDomains`，**root 守护与可见 App 现在写同一份
     `Documents/rbp2p.log`**（以前 root 下 `NSHomeDirectory()=/var/root`，日志根本落不下来）
   - 5 秒统计心跳的 `dispatch_source_t` 原来是局部变量，方法返回就被 ARC 释放 —— 定时器直接没了，
     `rbp2p.log` 里**一条 `stat` 行都没有**；改为静态持有后每 5 秒稳定一行

### 三、长跑观测：voice.log 每 3 秒多了一行体检
```
[长跑] 存活=10.5分钟 内存=33.5MB 采集回调=63218 渲染回调=63218
```
`存活` 从本进程第一行心跳算起（重启就归零，等于"这次跑了多久"），`内存` 是 `mach_task_basic_info`
的 resident_size。判断标准很简单：**内存这条线应该是一条平的**（修完稳在 33~34MB，不再爬升）。

### 四、真机实测记录
| 项 | 结果 |
|---|---|
| 5.0.26+27 守护启动 + VPIO 48k | 通过（但内存 8MB/分钟往上爬） |
| 5.0.27+28 守护启动 + VPIO 48k | 通过，内存 33.5MB **10.5 分钟零增长**（63218 帧采集/渲染，回调间隔 max 11ms） |
| `rbp2p.log` 统计心跳 | 每 5 秒一行 `stat rx=0 … peers=0`（未连对端） |
| 应用切换器是否会出现自家 App | 结构性排除：守护由 launchd 拉起、没有 UIApplication 场景；`/var/mobile/Library/SplashBoard/Snapshots` 里没有 `com.example.*` 快照 |
| 免提切扬声器 | 前一轮已验：`路由变化 reason=3 新路由=[Speaker(扬声器)]` / 回到 `Receiver` |

### 五、产物
- CI run 53240779963 success（`5.0.27+28`），短链 https://aka.doubaocdn.com/s/7J5xa0mtvc
- 桌面 `C:\Users\Administrator\Desktop\Runner-5.0.27+28-unsigned.ipa`（144MB，给 6 Plus 自签也用这份）
- 设备上守护已换成 5.0.27+28，`launchctl list` 里 pid 一直在涨但内存不动

## 2027-01-02 下午：6 Plus 签名入场 + 本机写文件异常

### XR 单机长跑结论（已验完）
- 5.0.27+28 守护形态：**33.5MB 连续 11 分钟零增长**（旧包同期 84.7MB 且仍在爬），采集/渲染各 66218 帧，回调间隔 max 11ms。
- `kill -9` 后 launchd **40 秒内**拉起新实例（pid 43620），VPIO 立刻恢复，内存 41.2MB 5 分钟零增长 → `KeepAlive={SuccessfulExit:false}` + `ThrottleInterval 30` 生效。
- 日志侧仍待观察：`voice.log` 2MB 滚动（当时 1.05MB，未亲眼看到 `.1` 出现）。

### 6 Plus（B 端）现状
- iPhone7,1 / iOS 12.5.7 / UDID `1a233cef2a55017a2bc738f58913ca10c549b2f9` / BuildVersion 16H81 / 未越狱。
- `pymobiledevice3 apps list` 里**没有** `com.example.iosVoiceCall`，即从未装过我们的包。
- 非越狱 ⇒ 只能签名安装（无 ldid/免签路径）。

### Sideloadly 两道坎（v0.80，路径 `C:\Users\Administrator\AppData\Local\Sideloadly\sideloadly.exe`）
1) **apptokens -80046 / hsc 400**：`Since 2026-10-21 Apple issues app tokens only to Mac-type anisette`。当时走的是 Fake2，而 Fake2 的数据包 `https://sideloadly.io/anis-64.zip`（76MB）由它自带下载器下到一半被 reset（`fakeAnis code 22`）；我单机 `Invoke-WebRequest` 下同 URL 是 200 OK，说明是它自己的下载栈问题。
   - 该机 `%LOCALAPPDATA%\Sideloadly\an\` 里已有 **176MB** 的 Apple Application Support（iTunesCore/CoreFP/ApplePushService…），那就是 Sideloadly 的 **Local / iTunes 型 anisette**，属于 Mac 型 → 在 Settings 里把 Anisette 从 Fake2 改成 **iTunes/Local** 后 apptoken 这一关就过了。
2) **Signing failed (code -72): sync output ipa: …sideloadly-Kyjvlo-电话.ipa（已到文件结尾，os error 38）**：临时输出名里带中文显示名（CFBundleDisplayName=电话）。

### 关键发现：这台 Windows 对大文件「写-刷盘」会偶发 EOF
同一症状（`已到文件结尾 / system_error=38`）在三个互不相干的组件上出现：
- Sideloadly 签名输出 ipa（Temp 下 ~150MB）
- PowerShell `Compress-Archive` 写 28KB zip（Dispose 时炸）
- `FileBatchUpload` 上传 50MB ipa（flush temporary file failed）
- 小文件、144MB **下载** 都正常；C 盘 158GB 空闲、无第三方杀软、内存 17.5GB 空闲。
⇒ 高度怀疑网吧还原卡的写过滤/磁盘层问题，不是工具本身。**重启后再观察一次**；若复现，改在别的 Windows 机器上签名，或走云主机+其他签名路线。
- 附带教训：这台机的 sandbox python 3.13 读 144MB 大 zip 会**无声硬崩**（exit 0x81000026，无 traceback），改 zip/打包一律用 .NET（`System.IO.Compression.ZipFile`）或 PowerShell 原语。

### 已备份到云主机（重启不丢）
- 脚本与配置：`/home/user/ab5/backup/nc1/_bk_nc1/`（dev.py/fr.py/xr.py/tunnel.py/mk_ipa.py/mkmeta.py/scan_log.py/scan2.py + `sh/` 31 个脚本 + `files/` 7 个 plist），源包 `backup/newchat1-scripts.zip`（短链 `https://aka.doubaocdn.com/s/v9JvwNb2pH`）。
- 精简包：`/home/user/ab5/out_p8/Runner-5.0.27+28-lite.ipa`（122.9MB，去掉 `meanvc2/` 的 28 个文件；B 端不变声用不到）。
- 完整包仍在：`out_p8/Runner-unsigned-ipa-ios12/Runner.ipa`（144,270,185B），短链 `https://aka.doubaocdn.com/s/7J5xa0mtvc`。
- 本机桌面残留（重启即失效）：`newchat1-scripts.zip`、`Runner-5.0.27+28-lite.ipa`(50.1MB，与本机 .NET 压缩产物，体积偏小可忽略)、`Runner-5.0.27+28-ascii.ipa`(未生成成功)。

### 重启后接着做（顺序）
1. 重装 Sideloadly（`https://sideloadly.io/SideloadlySetup64.exe`）→ Settings 里 Anisette = **iTunes**。
2. 从云主机取 `Runner-5.0.27+28-lite.ipa` 签名装 6P（Apple ID + 双重认证要用户自己输）。
3. 装好后 6P 进 App 选 **B 端（控制端）**；XR 侧守护已默认 A 端。
4. 双机联通看 `Documents/rbp2p.log` 的 `peers` 是否 0→1，人声双向，iOS 12 上 VPIO 是否起得来。
5. 若仍报 `os error 38`：换成另一台 Windows 签名，别在这台机耗。
