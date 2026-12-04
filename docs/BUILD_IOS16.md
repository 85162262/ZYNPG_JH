# iOS 16+ 构建、签名与安装（Windows 侧全流程）

本文把 `ZYNPG_JH` 从"源码"变成"iPhone 上能启动、能跑 CarPlay 会话的 App"，覆盖 iOS 16 / 17 / 18 / 26 四个大版本。
工程本身的 `IPHONEOS_DEPLOYMENT_TARGET` 已经是 `16.0`，所以这不是"移植"，而是**补齐构建链 + 实机可用的前置条件**。

---

## 0. 先明确三件事（顺序不能颠倒）

| 前置条件 | 是否仓库自带 | 没有会怎样 |
|---|---|---|
| macOS + Xcode（或 CI 上的 macOS runner） | ✗ | 编译不了，Swift/UIKit 无法在 Windows 上出 iOS 二进制 |
| MFi 配件身份（`certificate.p7b` + `identity.pk8`） | ✗（作者刻意移除） | App 能启动，但点"开始投屏"会停在 `iOS 拒绝了配件认证（0xAA04）` |
| 极核 6.2 寸仪表 + 已连热点 | 硬件 | 停在 `本机传输写入失败` 或 `未收到 CarPlay 控制连接` |

**关键点**：CarPlay 会话的第一步是 iAP2 认证（`0xAA00` → 送证书链，`0xAA02` → 签名挑战）。iPhone 会用 Apple MFi 根证书校验这条链，自签证书一定被拒。
所以"没有证书也能跑通 CarPlay"这个方向不存在；能合法拿到的途径只有：退役 MFi 车机 / MFi 转接盒里导出，或自己持有 MFi 会员身份。

---

## 1. 构建：三条路，按你手上的机器选

### 1.1 已有 Mac（最快）

```bash
git clone https://github.com/85162262/ZYNPG_JH.git
cd ZYNPG_JH
python3 Tools/generate_project.py          # 增删源文件后必须重跑
open ZYNPG_JH.xcodeproj
```

Xcode 里选 `ZYNPG_JH` scheme → Signing & Capabilities 选自己的 Team → 真机运行。
只想出 IPA：

```bash
bash Tools/build_unsigned_ipa.sh Release
```

### 1.2 没有 Mac：用本仓库附带的 GitHub Actions 流水线（推荐）

`.github/workflows/ios-unsigned-ipa.yml` 固定在 `macos-15-intel` 镜像（Intel 机器，排队几乎不用等；arm64 的 `macos-15` 在免费额度下经常排不到，15 分钟会被自动取消）+ **Xcode 16.4**（`xcode-select -s /Applications/Xcode_16.4.app`）上编译 `arm64` 真机包，打包成未签名 `.ipa` 作为 artifact 上传。

```bash
# 触发（在仓库目录内）
gh workflow run ios-unsigned-ipa.yml --ref ios16

# 看进度
gh run list --limit 3

# 构建成功后下载
gh run download <run-id> -n ZYNPG_JH-unsigned-ipa -D ./out
```

编译参数里固定了：`CODE_SIGNING_ALLOWED=NO`、`CODE_SIGN_ENTITLEMENTS=""`、`DEVELOPMENT_TEAM=""`、`ARCHS=arm64`。
这样出来的 IPA 不带任何签名，交给下一步的签名工具处理。

### 1.3 云 Mac 租用

任意按小时计费的 macOS 云机（MacStadium / AWS EC2 mac / 国内云 Mac）都行，流程同 1.1。
比 CI 贵，但能开 Xcode 直接调、能连真机看 Console 日志，排查 `0xAA04` 这类问题时唯一舒服的方式。

---

## 2. 签名与安装（iOS 16+）

未签名 IPA 必须自签，按你的设备状态选：

| 方式 | 适用 iOS | 能否带私有权限 | 备注 |
|---|---|---|---|
| **TrollStore**（巨魔） | 14.0 – 17.x（取决于内核漏洞） | ✅ 可带任意 entitlement | 最省事，装完不会被吊销；iOS 18+ 基本不可用 |
| **SideStore / AltStore** | 16.0 – 26.x | 仅个人开发者证书权限 | 7 天续签（SideStore 可自动），需要一台常开设备做配对 |
| **免费 Apple ID + Xcode** | 16.0 – 26.x | 仅个人开发者证书权限 | 需要 Mac，7 天 |
| **付费开发者账号 + 自签描述文件** | 16.0 – 26.x | 仅个人开发者证书权限 | 365 天，最稳 |

两个和本项目强相关的点：

- **Entitlements**：工程默认 `CODE_SIGN_ENTITLEMENTS = "$(ZYNPG_WIFI_ENTITLEMENTS)"`，该变量为空，所以默认**不带**任何特殊权限，个人免费证书也能签过。
  代价是 `NEHotspotConfiguration`（App 内自动连仪表热点）不可用 —— App 已内置降级：手动去「设置 › 无线局域网」连极核热点即可，`ReceiverViewController` 的提示文案就是这条路径。
- **本地网络权限**：iOS 14+ 必须允许，否则 `NWListener` 监听 10922 与连 192.168.0.1 都会静默失败。首次启动会弹窗，务必点"允许"；误点了去「设置 › ZYNPG_JH › 本地网络」重开。

---

## 3. MFi 身份导入（决定能不能真的投屏）

App 支持三种导入方式，任选其一，导入后写入 Keychain，重启不丢：

1. **打进包里**：把 `certificate.p7b` + `identity.pk8` 放进 `App/authentication/`（或 `App/BundledIdentity/`），
   跑一次 `python3 Tools/generate_project.py` 重新生成工程，编译后首启自动导入。
2. **放进沙盒**：文件 App 里把两个文件拷到
   `我的 iPhone › ZYNPG_JH › Documents › IdentityImport/`，下次启动自动导入。
3. **App 内导入**：设置页 →「MFi 身份」→「从文件导入证书」，可多选两个文件一次导入。
   支持 `certificate.p7b + identity.pk8`，也支持 `leaf.cer + private.x963` 三件套形式。

导入成功的标志：设置页显示「已就绪（ECDSA P-256 自检通过）」。这一步只是本地做一次 P-256 签名自检，
**不代表 Apple 会接受**，真正的判定在实机会话的 `0xAA05`。

---

## 4. 首次使用顺序（照抄即可）

1. iPhone 连极核仪表热点（默认网关 `192.168.0.1`）。
2. 打开 App →「Wi-Fi 绑定」页扫码或手填 SSID / 密码 → 保存预设。
3. 回主界面点「开始投屏」，四步进度依次点亮：
   `Wi-Fi` → `MFi 认证` → `CarPlay` → `仪表推流`。
4. 系统「设置 › 通用 › CarPlay › ZYNPG_JH」→ 打开「锁定时允许 CarPlay」，否则锁屏断流。
5. 想看真实地图：设置里开副屏（`altScreen` / type 111），主界面切「融合地图仪表」。

---

## 5. 卡住了看哪一行日志

| 日志 | 原因 | 处理 |
|---|---|---|
| `CoreAccessories ACCTransportClient is unavailable on this iOS build` | 私有类没加载到 | 见 §6，多半是新系统改了类名/加载方式 |
| `CoreAccessories refused the connection. This signed app may lack access to the private transport.` | 签名缺少访问私有传输的权限 | 换 TrollStore 安装，或换带平台权限的签名 |
| `iOS 拒绝了配件认证（0xAA04）` | 证书链不是 Apple MFi 签发的 | 换合法 MFi 身份，无其它办法 |
| `iOS 拒绝了配件识别（0x1D03）` | 识别报文参数不合规 | 检查 `AccessoryMessages.identification` 的 name/deviceID |
| `未收到 CarPlay 控制连接` | iOS 没能力回连你的 RTSP 端口 | 检查本地网络权限、VPN、热点是否同一网段 |
| `仪表推流` 卡住 | PXC 四端口没协商上 | 确认仪表型号是 6.2 寸那款、`10930` 可达 |

---

## 6. iOS 16 / 17 / 18 / 26 的差异点

真正跟系统版本绑定、可能随版本失效的只有一处：`App/DirectAccessoryTransport.m` 里的 `CoreAccessories` 反射。

- iOS 16 / 17：`ACCTransportClient` 的 `createConnectionWithType:andIdentifier:` 与
  `createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:` 稳定可用。
- iOS 18+：`CoreAccessories` 与 `AccessoryTransport` 的内部实现有重构传闻，选择器可能改名或改签名。
  本仓库的加固版会在启动时按候选列表逐个探测，并把"哪一个选择器不可用"直接写进错误信息，
  而不是笼统报一句 `methods are unavailable or have changed`。

其余部分（RTSP、iAP2、OPACK、ChaCha20-Poly1305、VideoToolbox、NWListener）都是公开/稳定接口，不受大版本影响。

---

## 7. 没有仪表、没有证书时怎么验证能跑

打开设置里的「局域网投屏模拟器」（`LANSimulator`），把目标改成 PC 的局域网 IP，
在 PC 侧跑配套的 `Soft_Tool` 并勾选"极核投屏模拟器"（端口 `10930`）。
这样能完整验证 1024×600 编码、帧率、按键回传、应用市场绘制，唯独不经过 CarPlay ——
适合先把 App 跑起来、确认 UI 与推流链路正常，再去解决证书。


