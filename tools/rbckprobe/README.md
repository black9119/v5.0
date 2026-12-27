# rbckprobe —— 路线 A（CallKit）可行性探针（0.2，rootful / rootless 双包）

一次实验回答三件事，决定 A 端要不要走 CallKit：

1. `callservicesd` 是否接受「MobilePhone 进程」作为 CallKit 客户端（发起通话能否真的出现系统通话界面）；
2. 探针通话期间真实来电打进来，系统是否给出原生的「保留并接听 / 拒绝」界面；
3. 接听真实通话后，系统是否给 provider 下发 `CXSetHeldCallAction(isOnHold=YES)`，真实通话挂断后是否自动 `isOnHold=NO`。

## 上机步骤

```bash
# 1) 编包（macOS 本地或 CI 的 build-probe.yml）——一次出两个包
tools/rbckprobe/build.sh

# 2a) XR / iOS 18 + Dopamine 3（rootless）
scp tools/rbckprobe/out/rbckprobe_0.2.0_iphoneos-arm64.deb root@<xr-ip>:/var/root/
ssh root@<xr-ip> "/var/jb/usr/bin/dpkg -i /var/root/rbckprobe_0.2.0_iphoneos-arm64.deb; killall -9 MobilePhone"

# 2b) 6 Plus / iOS 12（rootful，checkra1n/unc0ver）
scp tools/rbckprobe/out/rbckprobe_0.2.0_iphoneos-arm.deb root@<6plus-ip>:/tmp/
ssh root@<6plus-ip> "dpkg -i /tmp/rbckprobe_0.2.0_iphoneos-arm.deb"

# 3) 想让探针通话一直挂着做来电实验
ssh root@<6plus-ip> "touch /var/mobile/Library/rbck.keep"

# 4) 看日志
ssh root@<6plus-ip> "tail -f /var/mobile/Library/Logs/rbck/ck.log"
```

## 判读表

| 日志现象 | 结论 |
|---|---|
| `CXStartCallAction 已受理` + 屏幕出现系统通话界面 + 观察器打出 `我们这通=1` | 路线 A 成立（电话进程可作为 CallKit 客户端） |
| `!! CXStartCallAction 失败` 且 domain 为 `com.apple.CallKit.error` | 电话进程被拒 → 改 helper 进程持 provider（方案 A2） |
| `providerDidReset` | 系统不认这个客户端，同上 |
| 真实来电时屏幕显示「保留并接听 / 拒绝」 | 原生呼叫等待界面成立 |
| `★ performSetHeldCallAction isOnHold=1` 在接听真实电话后出现 | 保持由系统代劳，我们的状态机可以砍掉大半 |
| 真实通话挂断后 `isOnHold=0` | 恢复也由系统代劳 |
| `★ didActivateAudioSession` 出现在通话建立时 | 音频必须从这里的 session 启动，VPIO 启动点要改 |
| 一直没有 `performSetHeldCallAction` | 系统没把我们的通话当可保持对象 → 只能走路线 B（伪造界面 + 自建状态机） |

## 0.2 的改动

- 一次编出 rootful（`/Library/MobileSubstrate/...`）与 rootless（`/var/jb/Library/MobileSubstrate/...`）两个 deb，
  rootless 用 `Architecture: iphoneos-arm64`、`Depends: ellekit | mobilesubstrate`。
- 日志开头多三行自检：系统版本/机型、`/var/jb` 是否存在与编译位 `RB_ROOTLESS`、bundle 路径。
  这三行对不上就说明包装错形态或没注入，别急着看后面的结论。
- 失败时额外打印 `error.userInfo`，便于区分「被拒」和「参数不对」。

## 备注

- 探针不改电话 App 任何原生行为，只额外注册一个 provider 并发起一通 `10000000000` 的假通话。
- 默认 10 分钟自动挂断；`touch /var/mobile/Library/rbck.keep` 可关掉自动挂断。
- 卸载：`dpkg -r com.rbck.probe`（会自动 `killall MobilePhone`）。
