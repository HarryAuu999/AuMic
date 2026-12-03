# F1–F7 许可、虚拟输入和产品分发选型

核对日期 2026-11-30。当前产品沿用用户自行安装的 BlackHole、BLE 和 Wi-Fi。自用版本继续验证按段切换与恢复。商业化时需分别决定虚拟音频设备和设备配对方案，再选择分发渠道。

## F1、F2、F3、F4、F6、F7 · 虚拟音频设备

| 路线 | 原理与收益 | 成本、边界和证据 |
|---|---|---|
| 用户单独安装 BlackHole | AuMic 通过系统音频设备接口送音。现有调用、设备和真机证据能够复用。 | BlackHole 现行许可证区分 GPL-3.0 源代码、官方编译件或安装器，以及名称商标。上游 README 明确要求非 GPLv3 项目联系获取许可。经系统接口互操作、将官方编译件装进 AuMic 安装包、以及修改并分发源码是三个不同情形。供应商的公开授权政策与闭源互操作是否触发 GPL 义务分别核对，闭源上线前取得适用的书面条款。 [BlackHole 许可证](https://github.com/ExistentialAudio/BlackHole/blob/master/LICENSE) · [上游授权说明](https://github.com/ExistentialAudio/BlackHole/blob/master/README.md#developer-guides) · [GPLv3 第 5 节](https://www.gnu.org/licenses/gpl-3.0.en.html#section5) |
| BlackHole 商业授权 | 可以最大限度复用已测链路。先核对独立安装、捆绑、专用名称、定制 UID 和更新的授权范围，再比较总成本。 | 公开资料没有 AuMic 的报价或书面条款。驱动体验、安装和更新的承诺取决于合同。 [上游授权说明](https://github.com/ExistentialAudio/BlackHole/blob/master/README.md#developer-guides) |
| 采用 Apple 示例或 libASPL 独立实现 HAL 插件 | HAL 插件把音频设备发布到系统。Apple 的 C 示例提供可用最小设备，libASPL 用 C++17 减少设备对象和属性的样板代码，AuMic 仍需独立实现进样、时钟和缓冲。 | Apple 示例安装到系统 HAL 目录后重启验证。libASPL 主许可证为 MIT，仓库还包含 Apple 许可文件，发布前按实际采用的文件检查声明。应评估用户能否安装、更新、恢复与卸载。 [Apple 虚拟音频设备示例](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) · [libASPL](https://github.com/gavv/libASPL#license) · [libASPL 许可证](https://github.com/gavv/libASPL/blob/main/LICENSE) |
| AudioDriverKit 系统扩展 | Apple 的可配置音频输入示例已经演示软件正弦输入和回环，说明技术上可生成软件输入源。macOS 的系统扩展机制可由宿主 App 安装和升级。 | Apple 公开流程要求匹配的 DriverKit 和 System Extension 权限。通用示例不能证明 AuMic 的纯软件用途会获生产权限，申请前应向 Apple 核对。 [Apple 音频驱动示例](https://developer.apple.com/documentation/audiodriverkit/creating-an-audio-device-driver) · [DriverKit 权限](https://developer.apple.com/documentation/driverkit/requesting-entitlements-for-driverkit-development) |
| Core Audio taps 研究路线 | Apple 示例展示了将进程输出捕获后作为 HAL 聚合设备的输入。若由 AuMic 先输出已接收的音频，值得在隔离环境验证目标 App 能否选中并稳定读到。 | tap 文档入口是捕获已有进程输出。AuMic 仍需验证送音路径、系统设备可见性、输出静音及相关权限。目前无兼容与延迟证据。 [Apple Core Audio tap 示例](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) |

自用阶段推荐保留 BlackHole 并允许配置输入、输出 UID。若决定闭源商业化，先并行比较授权条款和基于 Apple 示例／libASPL 自研的成本。授权能覆盖分发及所需品牌时，估计它能最快复用现有链路。若专用设备身份、卸载和后续控制能力重要，推荐在隔离环境对独立 HAL 插件做最小原型，再决定投入。自研驱动的主要预期收益是输入名称和安装体验可控、设备更容易识别，延迟收益留给同配置实测。设备级活跃状态只作辅助信号，目标进程是否真正读麦仍按会话验证。Claude 的 3–4 周是工程预估，当前没有驱动原型数据。进入开发前需确定时钟单调性、支持采样率、零填补、有界缓冲、目标 App 选择设备、睡眠唤醒、coreaudiod 重启和卸载后恢复的最小验收。 [Apple 虚拟音频设备示例](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) · [上游评审 F6](../external-review/responses/TECH-REVIEW-2026-11-29.md#f6-自研的难度工作量与维护成本-推断粗估)

## F5 · 签名、权限与分发

- **Mac**。目前使用 Apple Development 同标识原位更新。正式直发优先评估 Developer ID Application 签名、Hardened Runtime、时间戳和公证。采用 HAL 驱动和系统级安装包时，安装器使用 Developer ID Installer，核对驱动和 App 的签名，再验证公证票据和 Gatekeeper。App Store 规则 2.4.5 要求沙盒和自包含单应用，限制向共享位置安装资源。按现有 HAL 安装路径，直发更符合约束，其他架构的上架可能性以 Apple 审核为准。Universal 构建需确认包中两个架构切片，并在所承诺的设备和系统版本上运行验证。 [Apple 公证要求](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) · [App Review 规则 2.4.5](https://developer.apple.com/app-store/review/guidelines/#software-requirements) · [Apple Universal 二进制](https://developer.apple.com/documentation/apple-silicon/building-a-universal-macos-binary)
- **Watch**。Apple 支持可独立安装的 Watch-only App。AuMic 仍要分别验证干净安装、首次录音和配对、撤销或更换新 Mac、关闭 iPhone 后的流程，以及 App Store Connect 发布所需材料。区分 Mac 蓝牙、局域网、快捷键投递和 Watch 麦克风权限，根据实际功能首次请求。 [Apple 独立 watchOS 应用](https://developer.apple.com/documentation/watchos-apps/creating-independent-watchos-apps) · [Apple 局域网隐私](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- **BLE 和 Wi-Fi**。建议先做由用户在附近明确确认的 App 配对，生成每次安装或每对设备独立的凭据，保存于 Keychain，可撤销和重新配对。BLE 可以考虑使用需要受信设备的写入和通知特征，再以 App 层挑战确认这是用户批准过的同一对设备，挑战绑定本次会话以避免复用。Wi-Fi 继续保留，商用路径要求 TLS 和绑定已配对 Mac 的服务身份。配对方式应比较双端核对短码和设备侧转交凭据的摩擦，由产品确认；短码方案需要选择经过审核的协议并具备限次能力。冷安装、错误设备、撤销与重配、断线后重新连接、凭据轮换、无共同 Wi-Fi 下的 BLE、局域网 TLS 及旧候选迁移为两端共同验收。系统 BLE 加密与上层身份确认是不同责任，实际授权提示以 Watch↔Mac 测试为准。 [Apple BLE 写入保护](https://developer.apple.com/documentation/corebluetooth/cbattributepermissions/writeencryptionrequired) · [BLE 通知保护](https://developer.apple.com/documentation/corebluetooth/cbcharacteristicproperties/notifyencryptionrequired) · [Keychain](https://developer.apple.com/documentation/security/keychain-services) · [ATS 和 TLS](https://developer.apple.com/documentation/security/preventing-insecure-network-connections)

当前候选签名、既有 Watch 真机与双链路证据见 [STATUS](../STATUS.md)。设备 UID 可配置是原型侧的可逆改动。正式项目须分别确定许可／驱动和配对路线，交付时验证分发包无本机编译期凭据、开发用局域网例外或未获授权的第三方驱动。开发签名验证与 Apple 公证、商店发布及全新安装验收分别记录。

## 当前可复用的工程交付

- Mac 默认沿用 BlackHole 2ch，可在现有配置中指定输入与输出 UID。恢复记录保存当时选用的目标设备，后改配置仍能恢复同一段。回环设备需报告对应方向的虚拟流。
- 开发 Universal 构建包含 Apple Silicon 和 Intel 两个切片。Developer ID 入口接受本地证书，签 Hardened Runtime 并校验签名后生成 ZIP。它与日用开发安装的暂存指针分开。正式 ZIP 须用发布环境证书构建，再按 Apple 流程提交公证、装订票据及验证 Gatekeeper。 [Apple 公证工作流](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

