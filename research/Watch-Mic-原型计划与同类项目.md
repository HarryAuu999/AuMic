Watch Mic 原型制作路径与同类项目

日期：2026-11-12。用户设备：Apple Watch Series 12 / watchOS 27.0.1，iPhone 17 Pro Max / iOS 27.2；无付费开发者会员。实机环境检查：Mac 为 macOS 26.6，已安装 Xcode 27.2。Apple 的版本表列出 Xcode 27.2 对 iOS/watchOS 27.2 SDK 与相应设备支持，当前版本组合可作为开发起点。[版本表](https://developer.apple.com/xcode/system-requirements)

目标：先证明手表真实麦克风采集的音频在讲话过程中持续到达 Mac，再证明目标应用可以把它当作麦克风录音。本文件是实施计划与调研结果，尚未制作或真机验证原型。

**制作路线**

第一阶段做两个程序：一个 watchOS 采集 App，一个 Mac 接收 App。手表点击开始后显示录音电平、连接状态和时长；Mac 显示持续收到的音频时长、电平、分片数与错误。停止后可以回放收到的 WAV 音频。

链路：Watch AVAudioEngine → PCM 分片 → URLSession HTTP 请求 → 同局域网 Mac 接收端 → WAV / 实时电平。

选择 HTTP 分片作为第一条可验证链路，是因为 watchOS 的低层网络有场景限制，而高层 HTTP 可用。初始分片设为 500 毫秒，并测试 250、500、1000 毫秒；这些是实验参数，不是承诺的端到端延迟。首版先保留正常音频信息，不做自动静音裁剪或强降噪，以免把轻声讲话切掉。[Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)

音频建议使用单声道 16 kHz / 16-bit PCM，约 32 KB/s，先追求易检查。消息包含会话 ID、顺序号、采样帧数、格式；接收端校验、去重、排序并记录缺片。队列有容量限制，网络跟不上时明确报错，不能无限积压伪装成实时。停止时发送最后不足一片的音频，等接收确认后关闭会话。

初次连接使用预配置 Mac 局域网地址，避免把 Bonjour 自动发现也加入第一轮变量。首次配置通过开发构建写入接收地址与随机配对令牌。局域网明文 HTTP 如用于测试，应仅限可信测试网络和无敏感内容的测试句，配置必要的 ATS 例外；进入真实办公试用前加入 TLS 与设备配对。用户不用手动输入长 URL。网络底层是否经配对 iPhone 代理由系统决定；不宣称物理链路已经是纯 Watch Wi-Fi 直连。

第二阶段让 Mac 接收端把连续音频送入 BlackHole 2ch，由 QuickTime 等录音应用读取。BlackHole 是现成的虚拟音频环回驱动，适合先验证跨应用输入，避免第一阶段就编写自己的驱动。接收端显式选择 BlackHole 为输出，电脑日常音频输出保持原设备。[BlackHole 官方说明](https://existential.audio/blackhole/)

第三阶段在当前 Codex 客户端测试：能否选择该输入或使用系统默认输入、是否真的收到手表声音、停止是否截断尾音。最初仍由用户在 Codex 点开始/停止，手表负责启停采集。若要手表按钮同时控制 Codex 的识别会话，作为后续独立功能验证。

**分工与验收**

| 阶段 | 我完成的工作 | 用户动作 | 验收 |
|---|---|---|---|
| 准备 | 创建 Xcode 工程、配置能力和构建；检查设备可见性 | 登录 Apple Account，连接/信任 iPhone，按提示启用开发者模式 | Xcode 可向 Watch 安装最小 App |
| 收音传输 | 采集、格式转换、HTTP 接收、WAV、电平、日志 | Watch 点开始，轻声说 30 秒，点停止 | 讲话时 Mac 持续增加收到的音频；回放是手表录到的声音 |
| 系统麦克风 | Mac 实时缓冲和 BlackHole 输出适配 | 安装驱动时确认系统提示；在录音工具选择输入 | 另一应用能录到手表音频 |
| AI 使用 | 排查输入设备、尾音、时延问题 | 在 Codex 开始/停止识别 | 原生识别得到所说内容 |
| 稳定性 | 分析缺片、积压、恢复和耗电记录 | 测试低声、遮嘴、放腕、灭屏和 5 分钟讲话 | 清楚界定能用的场景和失效条件 |

每阶段成功后再加入下一层，避免同时调试采集、网络、驱动和识别。若第一阶段只能停止后上传整段录音，应标为失败或降级结果，不能算实时链路通过。初次目标是连续传输与正确音质；低于 300 毫秒的理想体验需在链路跑通后另行优化，不作为 HTTP 首版承诺。

**用户需要准备的动作**

1. 在 Xcode → Settings → Accounts（具体名称以界面为准）登录自己的 Apple Account，并接受必要的免费开发者协议。密码和验证码自行输入，无需发到聊天。
2. 将配对 iPhone 用数据线连接 Mac，解锁并确认信任。Watch 保持佩戴、解锁、在附近，Mac 和手机保持 Wi-Fi、蓝牙开启；测试时手表与 Mac 接入能互访的同一网络，优先家庭网络。
3. Xcode 开始配对后，按设备提示在 iPhone 和 Watch 的“设置 → 隐私与安全性 → 开发者模式”启用、重启并确认。选项未出现时先完成 Xcode 配对触发，不需要重置手表或解除配对。[Apple 开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)
4. 工程准备好后选择个人 Team 并安装，第一次运行允许 Watch 麦克风和需要的本地网络访问；Mac 弹出入站网络请求时按测试程序确认。
5. 用相同一句测试句分别正常说、轻声说、遮嘴轻声说，各 30 秒；Mac 回放时使用耳机便于辨别和避免回授。虚拟麦克风阶段再安装 BlackHole，无需现在安装。

免费 Personal Team 可用于个人设备测试；Apple 说明其签名配置约 7 天过期，需要重建重装。先按免费路径走，实际 watchOS 签名以 Xcode 返回结果为准。原型无需 App Store 发布、TestFlight、云服务器或语音 API 订阅。[Apple 个人开发账号说明](https://developer.apple.com/help/account/basics/about-your-developer-account)

**同思路项目调查**

| 项目 | 已核实内容 | 与本项目的关系 |
|---|---|---|
| Ferry | 作者网站描述 Watch 采集、Mac 接收、系统音频输入；其 GitHub 链接 `mukulchugh/ferry` 在网页和 GitHub 连接器均返回 404 | 思路几乎完全一致，但源码、安装包、可运行性均未验证；不是可直接推荐安装的成熟产品 |
| apple-watch-captions | 公开仓库；已读取采集源码和 HTTP 传输设计，使用 AVAudioEngine；设计按约 1 秒 PCM 分批 HTTP 上送 | 最有价值的采集/传输参考，输出目标是字幕，未证明有系统麦克风 |
| Codex Watch Companion | 公开仓库；已读取 README 和 WatchAudioStreamer.swift，确有录音会话、input tap、PCM 分片；项目自称概念验证 | 同样面向手表给 Codex 输入，但走桥接转写、会话发送，非通用系统麦克风；其鉴权和长期运行做法不自动作为本项目方案 |
| CopyThat | 前一轮已静态检查 DMG，录音经 iCloud 同步后本地转写并粘贴 | 使用场景竞品，接口不同 |
| MicButton | 官网明确说不录制或传输麦克风音频，手表控制 Mac 输入静音 | 遥控器，不是手表收音 |
| Micstream | 官网提供手机 App、Windows/Linux 客户端和虚拟麦克风，macOS 客户端仍在开发 | 可参考无线麦产品形态，但没有核实 Watch 支持，不能当作 Watch→Mac 成品 |

来源：[Ferry](https://mukulchugh.com/projects/ferry)；[Apple Watch Captions](https://github.com/jonyen/apple-watch-captions)；[音频采集源码](https://github.com/jonyen/apple-watch-captions/blob/main/watch/WatchCaptions/AudioCapture.swift)；[HTTP 传输设计](https://github.com/jonyen/apple-watch-captions/blob/main/docs/superpowers/specs/2026-06-14-watch-http-transport-design.md)；[Codex Watch Companion](https://github.com/b-nnett/codex-apple-watch)；[其采集源码](https://github.com/b-nnett/codex-apple-watch/blob/main/CodexWatchCompanion/WatchAudioStreamer.swift)；[MicButton](https://www.nedrelow.com/pages/micbutton)；[Micstream 下载页](https://micstream.io/download)。

本次找到相同思路的实验项目和可参考的公开实现，尚未确认一款可直接安装、稳定把 Apple Watch 作为 Mac 系统麦克风的成熟成品。这是检索结论，不是全市场不存在的断言。任何开源代码若要直接复用，实施时还需核对许可证、依赖和当前代码行为；本次没有运行这些项目的安装脚本。
