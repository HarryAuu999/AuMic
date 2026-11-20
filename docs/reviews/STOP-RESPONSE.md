# 给 Astra 的只读复核：Watch 停止按钮偶发不响应

更新：2026-11-15。当前执行者保持单一代码写入；本文件请求独立只读审查，不授权审查者修改代码或工程。

## 审查目标

定位真实Apple Watch上第一次/前两次点击“停止采集”可能不生效的问题，并给出最小、有区分力的验证方案及建议修复。不要继续让新手用户盲目重复十轮，不将构建成功、服务器complete或App已经收到的最后一次按钮动作当成首次触碰可靠。

用户最新反馈（build6）：**“这次点击两次都无法结束，点击第三次才结束”**，并询问是否需要Astra介入。停止可靠性仍未通过，M1整体未通过。暂不继续熄屏/中断/断网测试，也不调整用户要求暂缓的增益细节。

## 已通过的范围

- M0真Watch界面与Watch→Mac健康请求。
- 十秒独立麦克风采集、电平与自动结束。
- build4普通音量持续121.4秒：243片/1942400帧，边说边接收，最终WAV帧数正确。用户确认首尾、语速和连续性都正常。
- build4轻声30.2秒：61片/483200帧，用户确认句子、编号和尾字正常。
- iPhone USB拔线后可用；是否经iPhone无线代理未知。
- 整体音量仍偏小但用户能听清，暂不要求增益调整。
- 17项核心/传输/音频/生命周期测试通过；后续UI/诊断改动未改变协议与转换器，build5另跑4项生命周期回归通过。

## 环境与仓库

- 仓库：`/Users/harry/Project with Codex/Watch Mic/AuMic`，Git基线`c65176d`。
- 所有本轮实现保持工作区修改，未提交/未push。**很多实现文件是untracked，不能只看git diff。**
- 真表Series12（Watch8,2），watchOS27.0.1 (24R365)。Xcode27.2 (27B52)，Swift6.4.2，watchOS27.2 SDK；Mac26.6 (25G72)。
- 当前1.0 build6，普通devicectl启动，无调试器。既有登录/配对正常，不重复配置。
- 原工程为`AuMic.xcodeproj/project.xcproj`新格式，不要重建成pbxproj覆盖。
- Watch默认actor隔离设nonisolated，UI RecorderModel显式MainActor，转换器与上传为actor。使用watchOS27 `installAudioTap`的不可变Sendable缓冲。
- 地址/随机令牌只在ignored文件，**不要打印`.local/config.json`或LocalConfig.swift令牌，不写进审查报告。**

## 故障演进（不要混淆版本）

1. build2独立录音曾卡“正在确认尾音”。过度处理启动路由通知及旧任务跨await回写已用run UUID生命周期修复，build3十秒真机重测通过。
2. build4正常/轻声可懂度通过。四轮短句有一次首次点击停止后**仍显示“可以讲话”，秒数继续增长**，再点一次才停；不是用户把正常尾包确认等待误当故障。四份最终complete，但首次点击没有诊断证据。
3. build5添加控制日志，固定行高与系统borderedProminent按钮。用户发现停止与取消重叠，约十次有一次仍不立刻停止。此布局回归由执行者引入，不能算修复。
4. build6抽取CapturePanel，用plain按钮和显式尺寸/间距消除系统样式额外尺寸。先用仅Debug `--layout-check`在真表预览**未录音**的实际CapturePanel，用户和执行者都确认两个按钮分开；随后普通重启，不带预览参数。
5. build6正常录音仍有用户所述“前两次无法结束、第三次才结束”。停止问题没有解决。布局视觉分离只证明无可见重叠，不证明命中/触控可靠。

## 当前关键代码（请读实际文件）

- `AuMic Watch App/CapturePanel.swift:25`：停止Button。label全宽、高44，背景圆角，contentShape(Rectangle)，plain style，phase非recording禁用。取消按钮位于:38，高28，中间独立留白；各信息行固定高度。
- `AuMic Watch App/ContentView.swift:26`：normalContent；忙碌时渲染CapturePanel，onStop调用recorder.stop()。`.onChange(scenePhase)`在:24。Debug布局预览在文件前部，不触发麦克风。
- `AuMic Watch App/RecorderModel.swift:141`：主actor上的缓冲消费循环，复制Float数组、await converter.convert、更新Published seconds/level/peakDB，分片enqueue/check。可能与界面刷新/触控竞争，**未测定，不能作为已知根因**。
- `RecorderModel.swift:243`：stop()先记录stop_pressed，再守卫当前run且state.recording，然后stop_accepted和beginFinishing。
- `RecorderModel.swift:229`：beginFinishing置finishing/提示、stopCapture、8秒结束超时。
- `RecorderModel.swift:259`：finish continuation，engine.stop/removeTap（目前MainActor），记录停录耗时。
- `AuMic Watch App/RecordingDiagnostics.swift`：独立actor写稀疏JSONL；不在音频tap/UI线程执行磁盘I/O，记录时间在MainActor事件产生时捕获，含序号/run UUID，无原始触碰/触摸坐标。
- `Sources/AuMicCore/RecordingLifecycle.swift`：run UUID和状态转移约束。
- `Sources/AuMicCore/PCMConverter.swift`、`HTTPTransport.swift`：转换/上传actors，协议/有界队列/尾包确认。

## 最新build6证据

本机文件：

- `.local/watch-controls-build6-final.jsonl`：完整Watch导出的控制日志。
- `.local/acceptance-stop-diagnostics-build6.json`：排除旧build5 run后的两次新run摘要+事件。
- `.local/acceptance-stop6-all.json`：对应新增Mac会话摘要。
- `.local/watch-build6.log`、`watch-install6.log`、`watch-launch6.log`：构建/安装/普通启动。

| 录音run（Watch） | App收到stop动作 | accepted | 引擎stop耗时 | App收到动作→capture_stopped | 收到动作→completed |
|---|---:|---:|---:|---:|---:|
| 350B307E-464E-46B4-9E01-4C3B090F5814 | 1 | 1 | 10.23ms | 11.72ms | 812.52ms |
| 87E67C21-87A8-4B03-BB68-7AAC24BC3E52 | 1 | 1 | 11.16ms | 11.73ms | 759.69ms |

两次stop事件的scene均active。日志只记录到每轮**最后被按钮接收的一次动作**；没有原始触摸事件，所以不能确认用户前两次触碰是否到达App/按钮，也不能断言那两次必处于active。不要把约10ms当成用户手指点屏到停录的响应时间。

Mac对应两份WAV：

- `E2BA74B9-3FCC-4EAE-BC3A-660A51B049DD.wav`：6.0秒/96000帧，12片，complete。
- `359C0416-E07E-465B-9701-17A409F6E015.wav`：4.8秒/76800帧，complete。

都在`.local/recordings/`，同名JSON与events.jsonl可查。没有用不同设备时间戳相减判断单程延迟。

build5历史证据：`.local/watch-controls-build5-final.jsonl`、`.local/acceptance-stop-diagnostics-build5.json`。13组实际收到的停止动作均接受且完成，引擎停止5.36–14.01ms；这不能推翻用户“约十次一次未响应”的主诉。

## 已知与未知

已知：最终成功送达stop action后的状态转移/引擎停止/尾包确认很快，且WAV最终一致。已知：build5确有布局重叠；build6视觉已分离。未知：失败的前两次触碰去了哪里，UI主线程是否长时间忙、SwiftUI视图/命中/手势是否受刷新影响、是否存在系统唤醒/Inactive干扰。

Apple文档说明Inactive状态不接收控件动作，暗屏触碰可用于唤醒；这是一个候选因素，**尚未证实本例由此导致**：

- https://developer.apple.com/documentation/watchkit/working-with-the-watchos-app-life-cycle
- https://support.apple.com/en-lamr/105074

## 期望输出

1. 区分已证实缺陷和假设，指出最可能的两三条路径及依据，不凭“最终complete”判可靠。
2. 给出不超过一轮、用户最多三步的最小区分性验证，优先利用无录音预览/诊断而非要求反复长录音。不要直接堆新gesture/debounce掩盖未知原因。
3. 检查MainActor实时缓冲处理/发布节奏、SwiftUI按钮身份和命中区域、系统Scene/Always On状态，必要时建议具体可观测事件。
4. 给出建议最小修复、影响文件、必要回归及真机通过标准。由本执行对话统一实现/集成，审查者只读。
