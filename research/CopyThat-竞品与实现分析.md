CopyThat 与 Watch Mic：竞品和实现分析

研究日期：2026-11-12。对象：copythat.app 当前网页与用户提供的 CopyThat-1.0.2.dmg。官网正式名称是 Copy That。

结论：CopyThat 是与你争夺相同使用场景的竞品，但不提供你要求的系统麦克风能力。它把录音送到 Mac 转写，再把文字粘贴到应用。你的目标是把实时声音送入 Mac 的输入设备，让目标应用继续负责识别。两者共享“抬腕说话”的入口，输出接口不同。

本次只读挂载 DMG，检查应用目录、Info.plist、Mach-O 类型、动态依赖、字符串、导入符号和 Objective-C 元数据。没有启动或安装应用，没有访问用户 iCloud，没有真实手表端测试。DMG 不包含完整 Swift 源码，也不包含可用于分析的手表端应用；以下不是完整源码审计或端到端性能测试。官网叙述是产品方声明；二进制线索是独立的静态佐证。

**使用方式和产品取舍**

官方流程：Mac 菜单栏应用完成 iCloud、语音模型、辅助功能配置；手机与 Mac 使用相同 Apple Account；在手表或手机点击开始，第二次点击发送，也支持按住说话后松开发送；Mac 完成转写，把文本放入剪贴板并可自动粘贴。安装时语音模型约 1.5 GB。官网列出的 Mac 最低版本是 macOS 15，iPhone 与 Mac 免费，Watch 解锁为一次性 4.99 美元；价格属官网展示，并非中国区实购验证。[官网](https://copythat.app/)；[设置指南](https://copythat.app/guide/)。

它的核心价值是离开电脑后收集语音提示词，回到电脑时得到文字。跨网络能力来自云端传递；不要求手表、手机和 Mac 处于同一局域网。其 Codex 页面描述的接入也是粘贴文字，不依赖目标软件原生语音功能。[Codex 适配说明](https://copythat.app/codex/)。

隐私政策称录音经用户私有 CloudKit 存储传递，在 Mac 本地转写，音频和文字还会进入历史记录。这里的“本地转写”不等于“音频完全不离开设备”。同样，私有 CloudKit 不应被直接等同于已经证明的端到端加密。政策还披露 Sentry 错误报告及 Firebase 使用统计；本次发现相应 SDK，但未审计实际上传字段。[隐私政策](https://copythat.app/privacy/)。

**安装包发现及证据强度**

| 发现 | 静态证据 | 能得出的结论 |
|---|---|---|
| 原生 Mac 应用 | Swift/SwiftUI 元数据；arm64 与 x86_64 Mach-O | 非网页包装应用；两个 CPU 架构均打包，但未验证两者运行表现 |
| 身份与版本 | `com.codeaxolot.watchwhisperer.mac`；1.0.2，build 3；`LSUIElement=true` | 菜单栏型 Mac 客户端，最低系统 15.0 |
| 私有 CloudKit | `iCloud.com.codeaxolot.watchwhisperer`；`privateCloudDatabase`；`CKAsset` | 与官方描述的私有云音频文件传递一致 |
| 增量获取与订阅 | `recordZoneChanges`、`modifySubscriptions`、`recordings-zone-changes` | 包含区域变更同步、订阅代码，不能据此断言精确轮询周期或延迟 |
| 应用业务层 | `Inbox`、`Transcriber`、`History`、`HistoryEntry`、`audioFile` | 收件、转写、历史分层；不是恢复出来的完整函数逻辑 |
| 本地模型 | `WhisperKit`、`argmaxinc/whisperkit-coreml`、CoreML 组件 | WhisperKit/CoreML 路线证据充分；多个模型名字可能来自库枚举，未确认实际默认型号 |
| 粘贴实现 | `NSPasteboard`、`setString:forType:`、`CGEventCreateKeyboardEvent`、`CGEventSetFlags`、`CGEventPost` | 与写剪贴板、模拟 ⌘V 的官方描述相互印证 |
| 历史和重复处理 | `pasteRequestedAt`、`handledPasteRequests`、`Open History Folder` | 有粘贴请求处理、历史相关逻辑；不能推断完整去重策略 |
| 实时麦克风缺少证据 | 未在应用包中发现 `.driver` 音频驱动；未找到 AudioServerPlugIn 入口 | 未发现系统虚拟麦克风实现，与官网文字输出定位一致；不以单个缺失符号证明绝对不存在 |

注意：`AudioStreamTranscriber`、VAD、音频输入类出现在 WhisperKit 内，不代表 CopyThat 业务层启用了手表到 Mac 实时流。链接 CoreAudio、Network 也不等于创建了虚拟音频设备或直接网络音频通道。

签名工具读取 entitlement 时报告 invalid entitlements blob，因此未把 entitlement 输出用于判断云容器授权或安全性。本次没有进一步验证签名、公证或可运行性，这个工具结果不构成应用不安全的结论。

可复核文件位于同目录 `copythat-1.0.2/`：`evidence.txt` 是精选证据，`strings.txt`、`symbols.txt`、`demangled-symbols.txt`、`objc-metadata.txt`、`Info.plist`、`bundle-files.txt` 保存原始输出。安装包 SHA256：`686e21b24f2895081e09520ff933379e8c0ca96073b823dbbaf2640caecca876`。

**与你的目标逐项比较**

| 维度 | CopyThat | 你要求的 Watch Mic |
|---|---|---|
| 输入动作 | 手表点击/按住说话 | 相同入口可以沿用 |
| 输出给目标应用 | 最终文本 | 持续音频流 |
| 识别方 | CopyThat 的 Mac 本地模型 | Codex 等目标应用自己的识别功能 |
| 主传输模式 | 录音文件经 iCloud 同步 | 低延迟持续传音，具体链路待原型验证 |
| 停止的含义 | 结束录音并发起处理 | 停止采集/传音；目标软件结束识别是另一动作 |
| 系统输入设备 | 未发现相关实现 | 必须有可被应用读取的音频输入设备 |
| 初始设置负担 | iCloud、模型下载、粘贴辅助功能权限 | 手表采集、连接配置、Mac 输入设备安装与选择 |
| 离开办公室录音 | 云同步路线较适合 | 本地实时路线不天然支持跨互联网 |
| 低声办公 | 未见实测或针对性保证 | 必须用低声和遮嘴姿势验证效果 |

CopyThat 对你的洞察构成真实竞争：若最终用户只关心“低声讲完得到可发送文字”，它即使不是实时麦克风，也可能解决大部分需求。真正的差异化应是更短且稳定的等待、复用用户已经习惯的识别、减少操作，并在轻声场景下可用。仅宣称“Apple Watch 可以说话给 AI”很难形成区分。

**为什么“像蓝牙麦克风”不能直接当成实现方式**

需要区分三层：标准蓝牙耳麦协议、自定义无线音频传输、Mac 系统输入设备。用户体验可以像无线麦克风，但并不意味着安装 Watch App 后手表就能作为标准蓝牙耳麦与 Mac 配对。本次未找到公开受支持的 watchOS API 可以让第三方应用注册这种耳麦角色，不能把它当成已解决能力。

Apple 文档明确说 watchOS 不支持使用 `CBPeripheralManager` 广播外设服务；手表可以作为 BLE central 连接外设。这不等于 BLE 完全不能用于你的项目：可以研究 Mac 广播服务、手表连接后向 Mac 写入压缩音频的自定义协议。但吞吐、后台连续性、耗电和重连必须实测；这仍需 Mac 接收程序和虚拟麦克风，不是标准蓝牙音频配对。[CBPeripheralManager](https://developer.apple.com/documentation/corebluetooth/cbperipheralmanager)；[Apple Watch 蓝牙开发说明](https://developer.apple.com/videos/play/wwdc2021/10005/)。

局域网音频流可作为优先验证方向，但 watchOS 的 `NWConnection`、WebSocket、Bonjour 等低层网络受限制，仅在指定场景可用；Apple 列出了正在音频流传输、CallKit 通话等例外。文档不能直接证明“任何录音 App 激活音频会话后都能稳定上行传音”。应在真实设备验证录音上行场景，不能用模拟器成功代替可行性结论。[TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)。

WatchConnectivity 面向配对 iPhone 与 Watch，并非 Watch 与 Mac 的直接桥梁。若加入 iPhone 中转，会增加后台行为、时延和连接状态的复杂度，不应一开始就假定它可以当稳定的实时音频管道。[Watch Connectivity](https://developer.apple.com/documentation/watchconnectivity)。

Mac 端收到音频后，需要暴露给其他应用一个系统输入设备。Apple 提供 Audio Server Driver Plug-in 虚拟音频设备样例；其 AudioDriverKit 文档反而建议虚拟设备使用前者。实现还包括音频格式转换、缓冲、时钟与欠载处理，并非仅播放收到的声音即可。[虚拟音频设备样例](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in)；[AudioDriverKit 边界](https://developer.apple.com/documentation/audiodriverkit/creating-an-audio-device-driver)。

Apple 的公开说明允许前台由用户开始录音后继续后台录音；但音频中断后，在后台自动恢复录音有限制。你的抬腕、遮嘴姿势可能伴随灭屏、返回表盘或中断，需作为主测试场景。[录音中断的 Apple 工程师说明](https://developer.apple.com/forums/thread/750432)。

**建议的最小验证架构**

`Watch 麦克风 → 实时音频传输 → Mac 接收/缓冲 → 虚拟麦克风 → 目标应用原生语音识别`

传输优先验证同局域网，若 watchOS 限制无法满足，再比较自定义 BLE 与 iPhone 中转。此路线不需要你自己集成 Whisper，也不需要先复制 CopyThat 的云历史和转写系统。图中传输链路仍属待验证设计。

先在 Mac 验证虚拟输入设备能被目标应用实际录到声音；再加入手表链路。读取到音频与控制目标应用开始/结束识别是两回事。第一版可以明确使用双端操作：手表开启传音，用户在 Mac 目标应用点开始/停止。若要求手表按钮一键同时启停 Codex 识别，需要单独研究目标应用快捷键或自动化接口，不能假设音频设备自带这一能力。

查阅官方 OpenAI 页面后，未得到足以保证当前用户所用 Codex 客户端支持指定虚拟输入设备、热切换或远程结束识别的说明。因此本报告不把这部分标记为兼容性已验证，也不以 CopyThat 对 Codex CLI 的宣传替代桌面客户端测试。

Windows 是未来另一个接收端与虚拟音频设备工程。若自定义协议与平台解耦，可复用音频传输规范；Mac 驱动不能直接移植成 Windows 输入设备。CopyThat 官网“coming soon”只是路线图，不是已发布的支持。

**最值得先做的验收实验**

1. 声学验证：同一批中文提示词，比较普通音量、低声有声讲话、耳语；测试遮嘴/不遮嘴、不同麦克风朝向，记录错字、专有名词与需要重说的次数。近讲有利于收音只是合理假设，遮挡和衣物摩擦也可能损坏信号。
2. 同事可懂度：在真实工位距离，请知情参与者记录听懂了哪些词。减少声音外泄是实测目标，不能保证“别人绝对听不到”。录得清楚和旁人听不懂是两个独立指标。
3. 链路验证：录音 30 秒、2 分钟、5 分钟，覆盖抬腕/放腕、屏幕变暗、返回表盘、电话或 Siri 中断、手机在/不在身边、公司 Wi-Fi 和家庭 Wi-Fi。记录首包时延、断流、音频缺口、重连和耗电。
4. 应用兼容：系统录音工具先验证，再验证用户当前 Codex 客户端。检查默认输入与独立设备选择、首次启动、重启、睡眠唤醒，以及停止时尾音是否截断。
5. 与 CopyThat 实测同一批提示词：总操作数、停说到文字可用时间、识别质量、粘贴位置是否正确。CopyThat 的延迟不只包括网络，还包括同步调度和转写；本次没有任何毫秒级性能测量。

可以先设工程目标（不是现有产品实测）：开始动作到可用音频 p95 小于 1 秒；稳定传输时音频额外延迟 p95 小于 300 毫秒；五分钟讲话没有可感知丢词。这些门槛可以在首次实测后调整。

对本项目的建议是保留“办公室低声给 AI 下指令”的目标，把第一阶段收敛到声学、实时传输、系统输入兼容三项可行性验证。产品界面可以很简单，但声音要跨过三个系统边界，工程难度不能用界面按钮数量衡量。
