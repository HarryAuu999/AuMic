# AuMic 代码与验证入口

## 声音从哪里走

**日常局域网模式**：手表采集 PCM 音频，分片上传到 Mac。Mac 一边接收一边向 BlackHole 送音，Codex 从系统输入听写。开始和停止听写另由快捷键控制。排查“有录音但没有草稿”时，可以分别查看音频是否送到输入设备、快捷键是否发出。

**蓝牙直连**：手表通过 BLE 发送 ADPCM，Mac 解码后经 BLESessionSink 接入与 Wi-Fi 共用的 SessionStore、BlackHole 和听写联动。真机证据见 [BLE 验收](acceptance/BLE.md)，评审后的实施顺序见 [PLAN](PLAN.md)。

| 要改或排查什么 | 从这里读 |
|---|---|
| 手表录音按钮、采集、停止和尾音 | [CapturePanel](../AuMic%20Watch%20App/CapturePanel.swift)、[RecorderModel](../AuMic%20Watch%20App/RecorderModel.swift)、[RecordingLifecycle](../Sources/AuMicCore/RecordingLifecycle.swift) |
| 局域网上传失败、分片重试、接收记录 | [HTTPTransport](../Sources/AuMicCore/HTTPTransport.swift)、[HTTPServer](../Sources/AuMicReceiver/HTTPServer.swift)、[SessionStore](../Sources/AuMicCore/SessionStore.swift) |
| 收音模式、输入恢复、声音进入虚拟设备 | [Mac 窗口与恢复入口](../Sources/AuMicReceiver/App.swift)、[InputMode](../Sources/AuMicCore/InputMode.swift)、[退出恢复看护](../Sources/AuMicReceiver/InputRecoveryWatcher.swift)、[InputDevices](../Sources/AuMicReceiver/InputDevices.swift)、[LivePCMOutput](../Sources/AuMicReceiver/LivePCMOutput.swift) |
| 重复触发、切回 Codex、确认读麦和结束听写 | [DictationLink](../Sources/AuMicCore/DictationLink.swift)、[DictationShortcut](../Sources/AuMicReceiver/DictationShortcut.swift)、[DictationAudioObservation](../Sources/AuMicReceiver/DictationAudioObservation.swift) |
| 蓝牙连接、缺帧、停录后收尾 | [手表发送端](../AuMic%20Watch%20App/BLEAudioSender.swift)、[包格式](../Sources/AuMicCore/BLEAudioWire.swift)、[Mac 接收端](../Sources/AuMicReceiver/BLEAudioReceiver.swift)、[WAV 与指标](../Sources/AuMicReceiver/BLEAudioRecording.swift) |

## 构建与验证

从含有 [Package.swift](../Package.swift) 的 AuMic 仓库目录运行：

| 目的 | 入口 |
|---|---|
| 在 Mac 跑自动测试 | `swift test --scratch-path .local/build`。协议与生命周期用例在 [AuMicCoreTests](../Tests/AuMicCoreTests)，Mac 恢复与蓝牙录音用例在 [AuMicReceiverTests](../Tests/AuMicReceiverTests)。 |
| 验证 Codex 输入状态能否被观测 | 运行 `./scripts/build-audio-probe.sh`，再运行 `.local/m2/AuMicAudioProbe observe-input --bundle-id com.openai.codex --seconds 90` 保存 JSONL。用 `python3 scripts/check-dictation-observation.py 快捷键日志 读麦.jsonl` 对照同一台 Mac 同一时间窗口的记录。快捷键日志由系统日志的 AuMic `DictationShortcut` 类别导出。工具只读状态，将缺失或不完整的采样标成未知。 |
| 核对最近的蓝牙实验产物 | `python3 scripts/check-ble-recording.py`。需要已有同名 WAV、JSON；也可以显式传入文件路径。 |
| 汇总手表与 Mac 录音指标 | `python3 scripts/measure-watch-timing.py controls.jsonl` 汇总 Watch 麦克风启用、连接就绪、首帧、首确认、停录和积压。可传入两份轮转日志。追加 `--receiver-dir "$HOME/Library/Application Support/AuMic"` 时，按会话 ID 汇集开启保存后的 Mac 记录、蓝牙积压曲线及 Watch Debug 文件。用 `--wifi-batch-ms 200` 或 `500` 只选一种 Wi-Fi 分片配置。两端的时钟分别计算，旧日志仍可统计其中已有的事件。 |
| 验证较短分片与低延迟请求 | 手表 Debug 的「分片」选择器可选 200 ms，默认 500 ms。Mac 接受蓝牙录音后默认请求低连接延迟，可用 `--ble-system-latency` 对照。开启诊断保存时，`lowLatencyRequested` 记录是否发出请求，实际连接参数由系统安排。 |
| 对照 D 组启动、启播和蓝牙重连 | Watch Debug 启动参数 `--d-early-capture` 启用采集与连接并行。Watch 参数 `--d-scan-only` 跳过按标识重连以测扫描基线。Mac 参数 `--d-short-buffer` 给自动听写选择 200 ms 启播阈值。按需诊断时 Mac 统一日志中 `DictationTiming` 类别记录切麦、读麦、尾音和恢复，同段数据可由 Watch 和 Mac 会话 ID 关联。 |
| 声学对照蓝牙和 Wi-Fi | 先运行 `scripts/build-audio-probe.sh`。录音链路稳定后，研发用 `python3 scripts/measure-acoustic-latency.py --transport ble --reference-uid BuiltInMicrophoneDevice --speaker-uid BuiltInSpeakerDevice` 采集 30 个测试音并输出时延，中间音频保存在临时目录。Wi-Fi 使用 `--transport wifi` 并确认手表开关已关闭。此测试使用 Mac 内置麦克风与扬声器，测量输入到 BlackHole 的时延。切换到手动麦克风模式可以隔离 Codex 听写对测试音的影响。用 `--fixture-dir` 只分析已有的两条 WAV 和 Mac 时钟记录。 |
| 更新本机 Mac 安装版 | [build-mac.sh](../scripts/build-mac.sh) 生成签名包。退出 AuMic 后运行 [install-mac.sh](../scripts/install-mac.sh)，更新至用户 Applications 目录。0.4.9 起首次安装会把旧运行数据复制到 `~/Library/Application Support/AuMic`。开发工具仍能用明确指定的临时目录。 |
| 配置虚拟音频设备 | 在 Mac 已有的 `config.json` 增加可选的 `inputDeviceUID` 和 `outputDeviceUID` 字符串。省略时两个方向均使用 BlackHole 2ch。替换时需确认输入与输出属于同一回环路径。更新保留原配置，重启 AuMic 后读取设置。 |
| 构建 Universal 或准备直发包 | `scripts/build-mac.sh --universal` 生成 Apple Development 签名候选，校验 arm64 和 x86_64。持有对应 Developer ID Application 证书的发布环境可用 `--developer-id` 生成本地 ZIP。公证与发布条件见 [F 组选型](reviews/F-DISTRIBUTION-OPTIONS.md)。 |
| 构建手表 App | [prepare.py](../scripts/prepare.py) 生成本机连接配置；用 Xcode 打开 [AuMic.xcodeproj](../AuMic.xcodeproj)，选择 Watch 目标。 |
| 查历史结论或验收细节 | [acceptance](acceptance) 存实验条件与结果，[reviews](reviews) 存独立审查结论。旧候选脚本和旧版本号用于追溯，当前正式开发安装走上表中的 Mac 构建与安装脚本。 |
