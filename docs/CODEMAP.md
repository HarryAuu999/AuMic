# AuMic 代码与验证入口

## 声音从哪里走

**日常局域网模式**：手表采集 PCM 音频，分片上传到 Mac。Mac 一边接收一边向 BlackHole 送音，Codex 从系统输入听写。开始和停止听写另由快捷键控制。排查“有录音但没有草稿”时，可以分别查看音频是否送到输入设备、快捷键是否发出。

**蓝牙直连**：手表通过 BLE 发送 ADPCM，Mac 解码后经 BLESessionSink 接入与 Wi-Fi 共用的 SessionStore、BlackHole 和听写联动。当前 0.4.7/build 14 源码已集成，真机闭环尚未验收；旧版十秒 WAV 成功证据不能替代新版听写验收。最新情况见 [STATUS](STATUS.md)，架构与下一步见[审查](reviews/ARCHITECTURE-2026-11-28.md)。

| 要改或排查什么 | 从这里读 |
|---|---|
| 手表录音按钮、采集、停止和尾音 | [CapturePanel](../AuMic%20Watch%20App/CapturePanel.swift)、[RecorderModel](../AuMic%20Watch%20App/RecorderModel.swift)、[RecordingLifecycle](../Sources/AuMicCore/RecordingLifecycle.swift) |
| 局域网上传失败、分片重试、接收记录 | [HTTPTransport](../Sources/AuMicCore/HTTPTransport.swift)、[HTTPServer](../Sources/AuMicReceiver/HTTPServer.swift)、[SessionStore](../Sources/AuMicCore/SessionStore.swift) |
| 收音模式、输入恢复、声音进入 BlackHole | [Mac 窗口与恢复入口](../Sources/AuMicReceiver/App.swift)、[InputMode](../Sources/AuMicCore/InputMode.swift)、[InputDevices](../Sources/AuMicReceiver/InputDevices.swift)、[LivePCMOutput](../Sources/AuMicReceiver/LivePCMOutput.swift) |
| 重复触发、切回 Codex、停录后结束听写 | [DictationLink](../Sources/AuMicCore/DictationLink.swift)、[DictationShortcut](../Sources/AuMicReceiver/DictationShortcut.swift) |
| 蓝牙连接、缺帧、停录后收尾 | [手表发送端](../AuMic%20Watch%20App/BLEAudioSender.swift)、[包格式](../Sources/AuMicCore/BLEAudioWire.swift)、[Mac 接收端](../Sources/AuMicReceiver/BLEExperimentView.swift)、[WAV 与指标](../Sources/AuMicReceiver/BLEAudioRecording.swift) |

## 构建与验证

从含有 [Package.swift](../Package.swift) 的 AuMic 仓库目录运行：

| 目的 | 入口 |
|---|---|
| 在 Mac 跑自动测试 | `swift test --scratch-path .local/build`。协议与生命周期用例在 [AuMicCoreTests](../Tests/AuMicCoreTests)，Mac 恢复与蓝牙录音用例在 [AuMicReceiverTests](../Tests/AuMicReceiverTests)。 |
| 核对最近的蓝牙实验产物 | `python3 scripts/check-ble-recording.py`。需要已有同名 WAV、JSON；也可以显式传入文件路径。 |
| 更新本机 Mac 安装版 | [build-mac.sh](../scripts/build-mac.sh) 生成签名包。退出 AuMic 后运行 [install-mac.sh](../scripts/install-mac.sh)，更新至用户 Applications 目录。 |
| 构建手表 App | [prepare.py](../scripts/prepare.py) 生成本机连接配置；用 Xcode 打开 [AuMic.xcodeproj](../AuMic.xcodeproj)，选择 Watch 目标。 |
| 查历史结论或验收细节 | [acceptance](acceptance) 存实验条件与结果，[reviews](reviews) 存独立审查结论。旧候选脚本和旧版本号用于追溯，当前正式开发安装走上表中的 Mac 构建与安装脚本。 |
