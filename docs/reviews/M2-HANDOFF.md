# M2 最小兼容性验证：交 Astra 审查

记录：2026-11-16夜间验证，2026-11-17收尾。状态：实现者验收完成，待Astra独立审查。用户要求今天收工，审查留到下一工作日；未自动启动审查，无新增用户测试。

## 结论及范围

本轮最小链路已真实成立：已知音频→BlackHole输入→当前Codex听写；再切换为真实Watch build8连续PCM→Mac→BlackHole→当前Codex，用户确认识别到手表测试句、6831和结尾“测试结束”。没有收集逐字转写原文，因此只记录用户确认，不伪造完整转写。

- 系统输入均已自动恢复BuiltInMicrophoneDevice，默认输出/系统输出保持BuiltInSpeakerDevice；未将所有系统声音路由进BlackHole。
- 当前接收端0.2，BlackHole2ch 0.7.1，Codex 26.1111.21308 (27194)，Watch仍1.0 build8；没有重新登录/配对/安装手表，没有重做M1真机全套。
- 本轮只验证最小兼容性。UI/增益优化、5分钟稳定性、完整熄屏、设备热移除、所有故障情形、TLS都未宣称通过。真实轮记录1次播放队列暂空；用户识别句完整，不能据此宣称零欠载或零断音。

## 主要证据

1. `.local/m2/loopback-analysis.json`：261461帧已知音频在BlackHole左右输入逐采样完全匹配，误差0，系统默认设备不变。原件reference.wav、loopback.wav。
2. `.local/m2/codex-known-audio-acceptance.json`：用户在当前Codex实际识别到已知测试句和5792；codex-probe-events.json记录临时选输入、播放及恢复。
3. `.local/m2/live-output-probe.json`：隔离真实HTTP→AVAudioEngine连续播放→BlackHole录回，1.2秒/19200帧，重复包不重复输出，440Hz首音/880Hz尾音正常，中间静音，最终drained且received=played=19200。不同设备时间未相减算单程延迟。
4. `.local/m2/watch-codex-acceptance.json`：真实会话4B5DA23E-32D8-4E2D-900C-F8BF64DC4E80，11.4秒/23片/182400帧，WAV一致、上传complete；输出drained且received=played=182400，播放队列峰值24000帧（1.5秒）、暂空1次。用户确认识别句/6831/尾字。watch-system-input.wav保存虚拟输入实录。
5. `.local/m2/watch-observations.json`：讲话期间持续收包；上传完成时还在draining（已播160000帧），稍后drained（182400帧），两种完成语义分离。观察分辨率约250ms，不将时间差解释成跨设备延迟。
6. `.local/m2/swift-tests.log`：20项自动检查通过，是既有17项加新增3项（既有4项生命周期测试包含在17项中，不另加）。mac-app-build.log构建通过，无应用源码警告。
7. `.local/m2/devices-after-watch-probe.json`与watch-input-events.json：原输入已恢复，扬声器未变。

## 代码与审查重点

- `Sources/AuMicCore/SessionStore.swift`：WAV.flush只刷新头/落盘；finish结束输入并关闭文件；可选PCMConsumer工厂让唯一确认的片进入输出。去重片不重复播放；stop仅调用一次consumer.finish；失联/错误cancel。WAV失败与输出失败保留部分录音，不误报成功。
- `Sources/AuMicReceiver/LivePCMOutput.swift`：一个持续AVAudioEngine/AVAudioPlayerNode，16k mono Float32经引擎连续转换到设备格式；预缓冲1秒，未播帧预算3秒。每个scheduleBuffer只是向同一连续节点排队，不是独立启动播放器。dataPlayedBack只更新Sendable Mutex中的进度；网络队列负责控制对象。
- 指定BlackHole2ch_UID及AudioUnit当前设备，append和周期状态检查核对设备存在/绑定/engine运行；不可用则失败停止，不主动回落扬声器。热移除尚未实际测试，请区分实现保障与已测结果。
- `HTTPServer.swift`：约250ms发布独立播放状态，输出错误终止活动接收会话。`App.swift`仅增必要的输出状态，上传完成与尾音排空分别呈现；未优化Watch UI/增益。
- `Tests/AuMicCoreTests/ConsumerLifecycleTests.swift`：去重与单次结束、播放失败保留WAV并释放会话、过期取消不排空。
- `Tools/AudioProbe/main.cpp`与scripts中的探针负责实际设备、数字环回及临时输入恢复；没有程序操作Codex界面或粘贴测试文字。Codex界面受工具限制，由用户操作。

当前很多实现文件仍untracked，请读实际文件，不只看git diff。M1快照保留，M2源码指纹`.local/m2/source-hashes.json`，证据清单`.local/m2/evidence-manifest.json`，本机归档`.local/checkpoints/M2-minimal-snapshot.tar.gz`，凭据和生成的LocalConfig均排除。

请以用户的最小功能验证范围审查，不自动重开全套用户测试或稳定性排查。只读审查应用源码；如需写结果，只写`docs/reviews/M2-REVIEW.md`，先列明阻塞项与非阻塞后移项。本执行对话继续是唯一代码写入者。
