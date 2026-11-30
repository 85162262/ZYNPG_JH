# ZYNPG_JH

在 iPhone 上把 CarPlay 画面投到**极核（ZEEHO）6.2 寸仪表**的原生 iOS 工程：本机创建虚拟 MFi 配件端点启动 CarPlay 会话，解密接收 H.264 画面，重新编码为 `1024×600` 后按极核私有 PXC 协议推流，并把把件按键、车况遥测一并回注。

仪表侧还内建了一层**应用市场**：进入后整屏由 App 自绘，用把件四个键操作，可刷红果短剧、用 WorkBuddy 网页版、玩小游戏、看天气，退出后无缝回落到 CarPlay / 融合仪表。

> 非官方项目，未获 Apple MFi 认证，使用了 iOS 私有接口，仅用于个人研究。详见文末免责声明。

<p align="center">
  <img src="docs/screenshot-home.png" width="330" alt="ZYNPG_JH 主界面：连接步骤、状态磁贴与开始投屏">
</p>

## 功能

| 能力 | 说明 |
| --- | --- |
| 同设备 CarPlay 会话 | 通过 `CoreAccessories` 私有 `ACCTransportClient` 创建虚拟配件端点，走 iAP2 认证与 `0x4301` 会话发起，无需真实 CarPlay 车机 |
| CarPlay 接收 | 自建 RTSP 端，实现 MFiSAP、Pair-Setup / Pair-Verify、ChaCha20-Poly1305 控制加密、H.264 Annex-B 解帧 |
| 仪表投屏 | VideoToolbox 解码 + CoreImage 合成 + Baseline H.264 重编码，`1024×600`，60 / 30 / 25 FPS 可选 |
| 四种显示模式 | CarPlay + 悬浮条 / 全屏数字仪表 / 纯 CarPlay / 融合地图仪表（用 CarPlay 副屏真实地图打底） |
| 把件按键回传 | 极核易联双路把件：`*` 键短按 / 双击 / 长按，上下键长按连发，加密 HID 事件注入 CarPlay |
| 车况遥测叠加 | 独立 BLE 通道读 `FFE0` 透传模块（CF 帧），解析电机 / BMS / 仪表 / TBOX / 胎压后绘制到仪表 |
| 融合菜单 | 融合地图模式下用把件唤起快捷面板：播放控制、音频优先级、蓝牙归属校准、切换仪表样式 |
| 后台保活 | 静音音频循环 + 1 秒看门狗 + 音频中断桥，锁屏 / 切后台不断流（需在系统设置中允许锁屏 CarPlay） |
| 自动启动 | 绑定车机蓝牙（BLE 或经典蓝牙）后自动唤醒并开始投屏；支持 `zynpgjh://start`、`zynpgjh://stop` |
| Wi-Fi 绑定 | 扫仪表二维码一键写入热点、多预设管理、系统级热点加入（`NEHotspotConfiguration`） |
| 应用市场 | `AppScreenHost` 把「应用」做成可切换前台层，整屏由 App 绘制投到仪表；把件上下线性移动、`SET` 确认、`BACK` 逐级返回，`*` 键可设为开合市场 |
| 红果短剧 | 移植 `hongguo-tv` 的 Go 核心作为进程内静态库（`Frameworks/HongguoCore.a`，走 `127.0.0.1` 本地 HTTP）：榜单、片库、搜索、详情、扫码登录；播放帧由 `AVPlayerItemVideoOutput` 直接取，不截图不转码 |
| WorkBuddy | `WKWebView` 加载 WorkBuddy 网页版，`takeSnapshot` 约 8fps 投到仪表；原生键位翻译成网页事件，登录态持久化；手机端可键盘 / 语音输入（仪表没有麦克风与键盘） |
| 小游戏与天气 | 仪表上可直接玩的贪吃蛇 / 方块类小游戏，以及 `open-meteo` 的城市天气与空气质量页，同样只用把件四个键 |

## 应用市场界面

仪表上按 `*` 键（默认映射，可在「把件按键」页改成别的键）进入应用市场。整屏 `1024×600` 全部由 App 自绘后按 PXC 协议推给仪表，不是把手机画面镜像过去；下面三张是仪表上实际显示的画面。

<p align="center">
  <img src="docs/market-home.png" width="640" alt="应用市场首页：红果短剧 / WorkBuddy / 小游戏合集 / 天气空气">
</p>

**市场首页**：入口纵向排列，上下键线性移动，焦点行左侧有粉色描边与竖条，右侧提示 `SET 打开 ›`。WorkBuddy 行右侧直接显示登录态（`未登录 · 手机登录`），红果的登录态并进了刷剧流程，不单独占一行。底栏是键位提示与当前位次；全表共五项，第五项是把件键位说明，需要再往下移一屏。

<p align="center">
  <img src="docs/market-hongguo-rank.png" width="640" alt="红果短剧排行榜：左侧导航、四个榜单频道与热度列表">
</p>

**红果短剧 · 排行榜**：左侧是固定导航（推荐 / 排行榜 / 剧场 / 历史 / 收藏 / 我的预约），顶部四个榜单频道用 `↑↓` 切换，列表行给出名次、封面、集数与类型、简介和实时热度；`SET` 进入筛选，`BACK` 回应用市场。数据来自进程内 Go 核心的本地 HTTP，排版与绘制全在 App 侧，仪表不需要浏览器。

<p align="center">
  <img src="docs/market-workbuddy.png" width="640" alt="WorkBuddy 网页版在仪表上的全屏画面">
</p>

**WorkBuddy**：网页版原样铺满整屏，左侧是站点自身的侧栏与最近会话，右侧是输入区与建议问句。画面由 `WKWebView` 快照按约 8fps 推送，`↑↓` 滚动、`SET` 回车 / 发送、`BACK` 回市场；登录、键盘和语音都在手机上完成，麦克风按 `SET` 开始 / 停止说话。

> 三张截图都是 App 渲染输出的原始 `1024×600` 画面，账号 id 已抹去。

## 工作原理

```mermaid
flowchart TB
    A["CarPlay 源<br/>iPhone · 同设备虚拟配件"] --> B["RTSP 控制面<br/>NativeReceiver · MFiSAP · Pair-Verify"]
    B --> C["媒体通道<br/>视频 110 · 副屏 111 · 加密事件"]
    C --> D["ZeehoOutput<br/>解码 · 仪表合成 · 重编码"]
    D --> E["ZeehoConnection<br/>PXC 四端口协商"]
    E --> F["极核 6.2 寸仪表<br/>1024×600 逐帧拉流"]

    G["OBD BLE 遥测<br/>FFE0 · CF 帧"] -.-> D
    E -. "把件按键" .-> H["ZeehoKeyTranslator"] -. "HID 回传" .-> C
```

1. **会话引导**：`SameDeviceProbe` 经 `DirectAccessoryTransport`（`ACCTransportClient`，transportType 2 / protocol 4）建立 iAP2 端点，完成证书认证（`0xAA00` / `0xAA02`）与配件识别（`0x1D00`），收到 `0x4300` 后发 `0x4301` 把本机 IP:port 交给 iPhone。
2. **接收**：`NativeReceiver` 用 `NWListener` 裸监听 RTSP（刻意不带 Bonjour，规避 mDNSResponder 空闲 IPC 失败），自行处理 `OPTIONS` / `SETUP` / `RECORD` / `TEARDOWN`、`pair-setup`、`pair-verify`、`auth-setup`、`/info`、`/command`。
3. **媒体**：`CarPlayMediaSession` 管事件通道、视频流 110、副屏流 111（`altScreen` 特性协商成功才启用，需在设置中开启），事件通道承载 `hidSendReport`、`forceKeyFrame`、`showUI`、`changeModes`、`setNightMode`、`requestSiri`。
4. **推流**：`ZeehoConnection` 先在本机监听 `10922` / `10711` / `10710`，再主动连仪表 `10930` 发 `0x70000010`，由仪表反向回连三路。视频通道以仪表下发的 `0x72` 空载荷作为「拉一帧」节拍——**由仪表逐帧索取，App 不主动推**。

应用层插在「推流」这一格前面：`AppScreenHost` 处于前台时，`ZeehoOutput.buildFrame` 优先用应用帧（`AppScreenRenderer` 在 `1024×600` 上自绘，或 WorkBuddy 的网页快照），拿不到才回落到 CarPlay 画面。按键同理，应用前台时由 `AppScreenHost` 消费，不再注入 CarPlay。

```mermaid
flowchart LR
    A["把件按键"] --> B["AppScreenHost<br/>前台层状态机"]
    B --> C["AppScreenRenderer<br/>自绘 1024×600"]
    D["HongguoPlayer / WorkBuddyWeb"] --> C
    C --> E["ZeehoOutput.buildFrame<br/>应用帧优先"]
    F["CarPlay 画面"] -.-> E
    E --> G["仪表"]
```

## 极核协议与端口

| 端口 | 方向 | 用途 |
| --- | --- | --- |
| `10930` | App → 仪表 | 通告通道，`0x70000010` 请求 iOS 投屏，等 `0x70000011` 确认 |
| `10922` | 仪表 → App | PXC 控制：`0x10010` 设备资料（回 RSA2048 签名 HUID）、`0x10450` 对时、`0x10350` 按键、`0x10490` 切前台、`0x20590` 开始/停止镜像，`0x70000000` 2 秒心跳 |
| `10711` | 仪表 → App | 媒体控制：`0x10` 媒体配置（校验签名回显）、`0x70` 启动、`0x20` 屏幕事件（`0x0412` 主页 / `0x0414` 返回） |
| `10710` | 仪表 → App | H.264 视频，`0x72` 拉帧请求 |

控制帧为 `cmd(4) + size(4) + cmd^size(4) + id(4) + payload`（小端），媒体帧为 `cmd(2) + len(2) + token(4) + payload`。

### 把件默认映射

| 按键 | 码 | 默认动作 |
| --- | --- | --- |
| 上 | `0x1050` | 旋钮上移（长按 0.4s 后每 0.15s 连发） |
| 下 | `0x1051` | 旋钮下移（同上） |
| SET | `0x1070` | 确认；融合模式下为快捷菜单 |
| 返回 | `0x0414` | 返回上一级 |
| `*` | `0x1030` | 短按主页 / 双击播放暂停 / 长按唤醒 Siri |

映射可在「把件按键」页逐键改为主页、返回、上一曲、下一曲、Siri、通话、切换融合屏或禁用。

## 目录结构

```
App/                          iOS App（Swift + 1 个 ObjC 桥）
├── NativeReceiver.swift      RTSP 控制面与连接编排
├── CarPlayMediaSession.swift 媒体流 / 事件通道 / showUI
├── SameDeviceProbe.swift     iAP2 会话引导
├── ZeehoConnection.swift     极核四端口协商与按键回传
├── ZeehoOutput.swift         解码槽、合成、编码、重连调度
├── ZeehoUltraRenderer.swift  仪表绘制（悬浮条 / 全屏 / 融合）
├── ZeehoKeyMapping.swift     把件手势状态机与键位配置
├── ZeehoOBDBleManager.swift  BLE 车况透传
├── AudioRouteManager.swift   输出设备优先级
├── FusionDashboardController.swift 融合模式菜单与状态
├── VehicleBluetoothAutoStart.swift 车机蓝牙自动唤醒
├── WiFiPresetStore.swift / WiFiQRScannerViewController.swift  Wi-Fi 绑定
├── ReceiverViewController.swift     主界面与连接流程
├── AppScreenHost.swift       应用市场前台层：页面状态机、把件按键、帧缓存
├── AppScreenRenderer.swift   应用层 1024×600 自绘（市场 / 片库 / 详情 / 播放 / 游戏 / 天气）
├── AppMarket.swift           市场卡片目录与封面缓存
├── HongguoCoreBridge.swift   红果 Go 核心的 dlsym 解析与启停（缺库时降级）
├── HongguoAPI.swift / HongguoPlayer.swift  本地 HTTP 接口与取帧播放
├── WorkBuddyWeb.swift / WorkBuddyWebController.swift  网页版封装与手机端窗口
├── WorkBuddyHost.swift / WorkBuddyVoice.swift / WorkBuddyCommands.swift / WorkBuddyAccount.swift  指令分发、语音、账号
├── AppMiniGames.swift / AppWeather.swift    小游戏引擎与天气服务
├── LANSimulator.swift        局域网投屏模拟器入口（把推流目标指向 PC 调试工具）
└── SettingsUI.swift / HandlebarKeyConfigViewController.swift  设置页
Sources/TDSCarKitCore/        iAP2、OPACK、MFiSAP、Pairing、RTSP、ScreenStream、CF 车况协议
Sources/CTDSCarKitCrypto/     AES-CTR C 桥接
Tests/TDSCarKitCoreTests/     协议单元测试
Tools/generate_project.py     无依赖生成 .xcodeproj
Tools/build_hongguo_core.sh   在 macOS 上编译红果 Go 核心（产物不入库）
App/Resources/                开机动画素材
docs/                         README 截图（主界面 / 市场三屏）
```

## 构建

1. 用 Xcode 打开 `ZYNPG_JH.xcodeproj`，选择 `ZYNPG_JH` scheme。
2. 在 Signing & Capabilities 里选择自己的 Team。仓库内 `DEVELOPMENT_TEAM` 为空，Bundle ID 默认 `local.zynpg.jh`，最低 iOS 16.0。
3. **准备 MFi 配件身份**（仓库不提供）。二选一：
   - 放到 `App/BundledIdentity/`，文件名 `certificate.p7b` + `identity.pk8`（或 `leaf.cer` + `private.x963`），再执行 `python Tools/generate_project.py` 重新生成工程；
   - 或编译后把证书文件放入 App 沙盒 `Documents/IdentityImport/`，或在 App 内「导入证书」选择文件。
4. 增删源文件后重新生成工程：

```bash
python Tools/generate_project.py
```

5. **（可选）编入红果短剧核心**。应用市场里的红果由 `hongguo-tv` 的 Go 核心驱动，核心以 C 静态库形式跑在 App 进程内，通过 `127.0.0.1` 本地 HTTP 提供列表、详情、扫码登录与播放解析。**仓库不提供这个库**（约 46 MB，且属第三方客户端协议的移植），缺库时市场右上角显示「红果核心未安装」，投屏与仪表功能不受影响。

```bash
# 需要 macOS + Xcode 命令行工具 + Go 1.25+，产物落到 Frameworks/
HONGGUO_REPO=~/hongguo-tv Tools/build_hongguo_core.sh
python Tools/generate_project.py     # 检测到 Frameworks/HongguoCore.a 才写入链接参数
```

生成的 `OTHER_LDFLAGS` 里 `-Wl,-force_load` 与 `-Wl,-u,_HongguoCoreStart` 缺一不可：`dlsym` 不产生链接期引用，不加 `-force_load` 归档里的目标文件根本不会进主二进制；不加 `-u` 则符号会被 dead-strip 剥掉，运行时仍然返回 nil。`Frameworks/HongguoCore.a` 已被 `.gitignore` 忽略，不会误提交。

6. 单元测试：`swift test`（`TDSCarKitCore` 与算法层不依赖 UIKit）。

## 使用

1. iPhone 连上极核仪表热点（默认网关 `192.168.0.1`），在 App 内扫码或手动填写 Wi-Fi 名称 / 密码并保存预设。
2. 回到主界面点「开始投屏」。四步进度依次点亮：Wi-Fi → MFi 认证 → CarPlay → 仪表推流。
3. 首次使用需在系统「设置 → 通用 → CarPlay → ZYNPG_JH」中允许「锁定时允许 CarPlay」，否则锁屏会断流。
4. 想在仪表上看真实地图，设置里开启副屏（`altScreen` / type 111），主界面切到「融合地图仪表」。
5. 如需上车自动启动，在设置里绑定车机蓝牙设备。
6. 按 `*` 键（可在「把件按键」里改成开合市场）进入应用市场：上下键是唯一的移动键，`SET` 进入 / 播放暂停，`BACK` 逐级返回，市场首页再按一次回仪表。红果首次播放会自动在仪表上弹二维码，用手机红果 App 扫码即可；WorkBuddy 页里 `SET` 是开始 / 停止说话，键盘与语音输入都在手机端完成。

## 已知限制

- 依赖 `CoreAccessories` 私有类与 `objc_msgSend` 反射，iOS 版本升级可能失效；上架 App Store 必然被拒。
- 需要有效的 MFi 配件身份，且该身份不受本项目许可覆盖，请自行取得合法来源。
- CarPlay 音频不经本 App（`audioEnabled` 固定关闭），声音走手机 / 头盔耳机 / 车机蓝牙；App 只负责把音频输出优先级和当前路由画到仪表上。
- 融合地图仪表依赖 iPhone 侧协商出副屏 111，部分 iOS 版本或导航 App 不提供。
- Wi-Fi OTA 固件升级仅保留协议骨架，`ZeehoWiFiOTAFeatureGate.isEnabled` 固定为 `false`，不会发起真实刷写。
- 红果短剧的播放受上游接口限制：列表、详情、登录可用，但匿名身份请求 `/api/v1/play/info` 会拿到上游风控的空包，因此点播放会提示「播放准备失败」。这不是 iOS 侧或移植造成的。
- 应用市场依赖红果核心静态库，仓库不提供该库；也没有它时的降级路径能编译通过，但市场里只有 WorkBuddy、小游戏、天气可用。
- WorkBuddy 页是网页版封装，需要手机联网；仪表侧只是画面镜像与按键转发，登录态保存在本机 `WKWebsiteDataStore`。
- 市场里的红果相关内容与播放能力仅作技术研究，内容版权归原权利人，本项目不分发任何视频内容。

## 修改记录

### 2026-12-01

**红果二维码失败查不到原因** —— 获取二维码失败时仪表上只有一条几百毫秒的状态条，日志面板里什么都没有，事后无法追溯。

- 失败原因与核心当前状态一起写进「红果」日志：`红果：二维码获取失败（核心 running）：HTTP 502 …`；
- 补上两条以前完全静默的路径：响应里没有 `qr_login`、二维码图片不可用（带 `state` / `error` / 图片数据前缀）；
- 二维码轮询每 2 秒一次，按「同一问题只记一条」去重，避免日志被刷屏；
- 状态提示的日志前缀改为按当前页面归类（红果页含详情 / 播放 → `红果`，另有 `WorkBuddy` / `小游戏` / `天气` / `应用市场`）。以前一律写 `应用市场`，按「红果」过滤时看不到；
- 手机号登录与短信验证码发送失败原先只有弹窗，现在一并进日志。

**红果播放画面一闪一闪** —— 渲染 tick 固定 30fps，而视频帧率是 24/25/30fps 且有缓冲空档，`hasNewPixelBuffer` 为 false 是常态。原先这种情况返回 nil，渲染器就画「等待画面」把正常画面盖掉。

- 改为缓存最后一帧，没有新帧时回退到它，画面只会定格、不会闪回提示页；
- 切集 / 退出时清空缓存，否则新片源首帧到达前会闪一下上一集。

**手机端快捷按钮残影** —— 投屏时快捷按钮在「停止投屏」下方叠出半透明残影。

- 根因是 `UIStackView` 的 `isHidden` 切换被放在动画块里，而这个函数被 probe / telemetry 高频触发，`.beginFromCurrentState` 让动画反复重启；
- 结构性显隐改为 `UIView.performWithoutAnimation`，立即生效、不参与动画。

### 2026-11-30

首个公开版本：同设备 CarPlay 投屏与把件回传、仪表应用市场（红果短剧 / WorkBuddy / 小游戏 / 天气）、脱敏与文档。

## 隐私与脱敏

本仓库为对外发布版本，相对完整工作副本已移除：

- `App/authentication/`、`App/BundledIdentity/`、`IdentityImport/` 下的 MFi 证书材料（`certificate.p7b`、`identity.pk8`、`private.x963` 等），仓库内不含任何私钥；
- 开发者 Team ID（`DEVELOPMENT_TEAM` 置空）与内部 Bundle ID（改为 `local.zynpg.jh`），含 `Info.plist` 里的 URL Type 名称；
- 红果核心静态库 `Frameworks/HongguoCore.a` 与头文件（约 46 MB，本地产物，`.gitignore` 已忽略）；
- 个人部署脚本（远端构建、SideStore 服务、部署 GUI 等）、构建产物（`build/*.ipa`）、本地日志与缓存；
- 内网与个人环境信息：调试用的机器地址、局域网网段、开发者本机路径。

仓库内不含任何令牌、账号密码、证书或内网地址。`192.168.0.1` 为极核仪表出厂默认网关，`127.0.0.1` 为红果核心的进程内回环地址，均属产品公开信息。

## 许可

本项目衍生自 [CarWithin](https://github.com/youcci/playport) 与 TDSCarKit，完整组合作 **AGPL-3.0-only** 分发，见 [`LICENSE`](LICENSE)。第三方组件各自保留原许可：

- PlayPort / DiPlay / xcertplay 适配代码：GPL-3.0-or-later（见 `LICENSES/GPL-3.0.txt`）
- [BigInt](https://github.com/attaswift/BigInt) v5.4.0：MIT（见 `ThirdParty/BigInt-LICENSE.md`）

完整说明见 [`THIRD_PARTY_NOTICES.txt`](THIRD_PARTY_NOTICES.txt)。

## 免责声明

本项目与春风动力 / 极核（ZEEHO）、Apple 均无关联，未获其授权或认证。使用私有 API 与未认证的配件身份可能违反相关服务条款，仅限个人学习与研究，请勿用于商业分发，也不要将实验性投屏作为行车时的唯一仪表依赖。因使用本项目造成的设备损坏、账号风险或交通事故，作者不承担责任。

应用市场里的红果短剧、WorkBuddy 分别是第三方内容平台与第三方服务：本项目只做显示端移植与网页封装，不提供、缓存或分发任何视频内容，相关商标、内容与服务版权归各自权利人。是否可以用自己的账号访问这些服务，取决于你与服务方的协议。
