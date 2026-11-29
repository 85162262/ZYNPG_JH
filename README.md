# ZYNPG_JH

在 iPhone 上把 CarPlay 画面投到**极核（ZEEHO）6.2 寸仪表**的原生 iOS 工程：本机创建虚拟 MFi 配件端点启动 CarPlay 会话，解密接收 H.264 画面，重新编码为 `1024×600` 后按极核私有 PXC 协议推流，并把把件按键、车况遥测一并回注。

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
└── SettingsUI.swift / HandlebarKeyConfigViewController.swift  设置页
Sources/TDSCarKitCore/        iAP2、OPACK、MFiSAP、Pairing、RTSP、ScreenStream、CF 车况协议
Sources/CTDSCarKitCrypto/     AES-CTR C 桥接
Tests/TDSCarKitCoreTests/     协议单元测试
Tools/generate_project.py     无依赖生成 .xcodeproj
docs/                         README 截图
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

5. 单元测试：`swift test`（`TDSCarKitCore` 与算法层不依赖 UIKit）。

## 使用

1. iPhone 连上极核仪表热点（默认网关 `192.168.0.1`），在 App 内扫码或手动填写 Wi-Fi 名称 / 密码并保存预设。
2. 回到主界面点「开始投屏」。四步进度依次点亮：Wi-Fi → MFi 认证 → CarPlay → 仪表推流。
3. 首次使用需在系统「设置 → 通用 → CarPlay → ZYNPG_JH」中允许「锁定时允许 CarPlay」，否则锁屏会断流。
4. 想在仪表上看真实地图，设置里开启副屏（`altScreen` / type 111），主界面切到「融合地图仪表」。
5. 如需上车自动启动，在设置里绑定车机蓝牙设备。

## 已知限制

- 依赖 `CoreAccessories` 私有类与 `objc_msgSend` 反射，iOS 版本升级可能失效；上架 App Store 必然被拒。
- 需要有效的 MFi 配件身份，且该身份不受本项目许可覆盖，请自行取得合法来源。
- CarPlay 音频不经本 App（`audioEnabled` 固定关闭），声音走手机 / 头盔耳机 / 车机蓝牙；App 只负责把音频输出优先级和当前路由画到仪表上。
- 融合地图仪表依赖 iPhone 侧协商出副屏 111，部分 iOS 版本或导航 App 不提供。
- Wi-Fi OTA 固件升级仅保留协议骨架，`ZeehoWiFiOTAFeatureGate.isEnabled` 固定为 `false`，不会发起真实刷写。

## 隐私与脱敏

本仓库为对外发布版本，已移除：

- `App/authentication/` 与 `App/BundledIdentity/` 中的 MFi 证书与私钥；
- 开发者 Team ID 与内部 Bundle ID；
- 个人部署脚本（远端构建、SideStore 服务）、构建产物（`build/*.ipa`）、本地日志与缓存。

仓库内不含任何令牌、证书、内网地址或个人账号信息。`192.168.0.1` 为极核仪表出厂默认网关，属产品公开信息。

## 许可

本项目衍生自 [CarWithin](https://github.com/youcci/playport) 与 TDSCarKit，完整组合作 **AGPL-3.0-only** 分发，见 [`LICENSE`](LICENSE)。第三方组件各自保留原许可：

- PlayPort / DiPlay / xcertplay 适配代码：GPL-3.0-or-later（见 `LICENSES/GPL-3.0.txt`）
- [BigInt](https://github.com/attaswift/BigInt) v5.4.0：MIT（见 `ThirdParty/BigInt-LICENSE.md`）

完整说明见 [`THIRD_PARTY_NOTICES.txt`](THIRD_PARTY_NOTICES.txt)。

## 免责声明

本项目与春风动力 / 极核（ZEEHO）、Apple 均无关联，未获其授权或认证。使用私有 API 与未认证的配件身份可能违反相关服务条款，仅限个人学习与研究，请勿用于商业分发，也不要将实验性投屏作为行车时的唯一仪表依赖。因使用本项目造成的设备损坏、账号风险或交通事故，作者不承担责任。
