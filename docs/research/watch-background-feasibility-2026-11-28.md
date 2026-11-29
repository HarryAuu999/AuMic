# Apple Watch 常态麦克风与后台能力核查

日期：2026-11-28。范围：Apple 官方公开文档与当前配置；未运行真机、未修改代码、未调查 Codex 内部实现。

## 结论

**优先验证“手表前台开启一次持续采集，Mac 分段使用音频”。** Apple 公开支持录音会话在后台继续；无需让界面永久保持前台。Mac 停止一次听写时，若手表仍持续采集，下一次听写可复用该音频源，这是架构推论，不是已验证的 Codex 联动能力。若停止的是手表的录音引擎/音频会话，则不能承诺以后由 Mac 随时从后台重新启动；Apple 要求后台会话先在前台开始。[后台会话](https://developer.apple.com/documentation/watchkit/enabling-background-sessions)、[录音与 frontmost 状态](https://developer.apple.com/documentation/watchkit/taking-advantage-of-frontmost-app-state)

## 公开支持与限制

| 问题 | 判断 |
|---|---|
| 应用能否常驻前台？ | 不能把它作为普通应用的永久保证。frontmost 默认约两分钟；watchOS 7 起由用户控制期限。按表冠或遮屏可立即转后台；常亮屏不等于持续执行权限。[frontmost](https://developer.apple.com/documentation/watchkit/taking-advantage-of-frontmost-app-state) |
| 放下手腕、熄屏或回表盘能否继续录音？ | 有公开支持：Apple 明确把 audio-recording apps 列为整个音频会话期间可继续后台运行的应用。录音类别文档要求麦克风授权及 `UIBackgroundModes=audio`；来电、闹钟等仍可中断。[frontmost](https://developer.apple.com/documentation/watchkit/taking-advantage-of-frontmost-app-state)、[record](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/record) |
| 能否用 extended runtime 保活普通听写？ | 不应据此设计。类别限于 self care、mindfulness、physical therapy、smart alarm，必须按真实用途选择，且存在资源限制；不是通用无限后台运行开关。[extended runtime](https://developer.apple.com/documentation/watchkit/using-extended-runtime-sessions) |
| 蓝牙能否在后台工作？ | 能，但须区分仍有运行时间的会话与已挂起应用。Apple 支持后台会话内通信；独立后台蓝牙任务须配置 `bluetooth-central`。watchOS 9 起系统可在应用挂起后保留连接，**保留连接不等于应用持续处理或发送音频**。[WWDC21](https://developer.apple.com/videos/play/wwdc2021/10005/)、[后台任务](https://developer.apple.com/documentation/watchkit/using-background-tasks) |
| 能否靠蓝牙通知随时唤醒开始听写？ | 不能当成无限即时控制通道。后台扫描和 timely alert 共用滚动 24 小时五次机会；用户启动应用会刷新预算。该预算针对这两类后台机会，不是对正常运行中每个音频包的限制。[后台任务](https://developer.apple.com/documentation/watchkit/using-background-tasks) |

以上蓝牙规则采用当前文档；WWDC21 所述“挂起就断连”不能覆盖 watchOS 9 之后保留连接的新行为。当前官方资料没有在这些页面承诺本项目音频码率下的无限稳定 BLE 流传输或固定延迟，应真机验证。

## 当前项目事实

- `AuMic/WatchInfo.plist` 已声明 `UIBackgroundModes = [audio]`，未声明 `bluetooth-central`。这是源文件事实，尚未核对最终安装包合并后的 plist。
- `AuMic/AuMic Watch App/RecorderModel.swift` 的 `start()` 申请录音权限，设置 `.record` 并激活会话，随后启动 `AVAudioEngine`。`sceneChanged()` 记录状态，没有因切后台而主动停录。
- 当前 `stop()` 经 `beginFinishing()` 调用 `stopCapture()`，真正停止引擎并移除 tap；完成收尾后停用音频会话。因此当前“停止”不等于“保持麦克风待命，仅结束 Mac 听写”。中断/配置变化会进入失败状态，提示重新开始。

## 最小真机验证与决策

先不扩展后台唤醒机制，也不为了保活引入运动/冥想会话。用目标手表及实际 watchOS，脱离 Xcode 调试器运行现有录音，记录版本、采集秒数、Mac 收到帧数、积压与错误：

1. 前台开始，依次放下手腕、等屏幕熄灭、按表冠回表盘、切换其他应用；各持续至少三分钟。分别测 Wi-Fi 和 BLE，确认熄屏期间 Mac 音频时间线连续。
2. 延长一次会话至 20–30 分钟，观察丢帧、积压、耗电和发热；短测通过不能宣称全天可靠。
3. 保持手表采集，在 Mac 连续开始/结束三次听写，检查每次首字、尾音、串段和停止后是否仍持续收音。这一步还依赖 Mac 端音频路由及 Codex 的实际输入选择，本研究未验证。
4. 单独测试来电/Siri 等音频中断及蓝牙离开范围再返回；明确失败后需要用户回手表前台重启，不能把“曾授予权限”理解为永久可后台重启。

如果第 1 项连续性失败，先区分“Watch 不再产生 PCM”与“PCM 产生但未送达 Mac”，再决定修录音还是传输。如果前两项通过，再设计明确的“进入/退出麦克风模式”，把 Mac 的听写分段与 Watch 的采集生命周期分开。常态模式意味着即使 Mac 当前未听写，手表也仍在采集；界面应明确显示这一状态，并提供真正停录入口。
