# M2 最小兼容性验收

审查日期：2026-11-17（Asia/Shanghai）。基线：Watch 1.0 build8、Mac接收端0.2，以当前工作区及M2源码指纹为准。

## 结论

**M2最小兼容性验证通过。** 已有真实Watch→Mac→BlackHole→当前Codex听写的用户确认和对应接收/输出证据。没有阻塞本次单次最小链路验收的问题；本轮不追加用户操作，不重跑M1硬件测试。

此结论不等于原计划中5分钟稳定性等全部门槛通过。按用户已明确的最小验证范围，这些继续后移。当前原型已证明目标输入链路成立，未证明可日常可靠使用。

## 独立检查

- 35个源码/工程/脚本文件全部匹配 `.local/m2/source-hashes.json`；49个证据文件全部匹配 `.local/m2/evidence-manifest.json`。
- 独立运行 `swift test --scratch-path /private/tmp/aumic-m2-review-build`：20项全部通过。日志 `.local/M2-review-swift-test.log`。这不替代实际音频设备测试。
- 从保存的reference.wav和loopback.wav重新计算：261461帧，左右声道参考样本均逐样本完全一致；对齐偏移27648帧。偏移含探针等待，不是单程延迟。
- 真实Watch会话4B5DA23E：WAV为16000Hz/单声道/16位，182400帧=11.4秒；与23片接收记录及输出drained/playedFrames一致。
- Codex识别依据为原验收中用户确认测试句、6831和“测试结束”。未收集完整转写，不补造逐字结果。本轮未重新录音、切换系统设备或重跑识别。
- 核查WAV flush与finish已拆开；消费者只接收去重后的音频；持续播放节点预缓冲1秒、未播帧预算3秒；上传完成与尾音排空分别显示。
- 完整性重算结果：`.local/m2-review-integrity.json`。原证据与M1快照未覆盖。

## 非阻塞发现与后续限制

### P2：快速开启下一会话时，旧尾音可能与新语音混合

位置：`Sources/AuMicCore/SessionStore.swift:136`、`Sources/AuMicReceiver/LivePCMOutput.swift:145`。

静态代码路径：stop确认上传完就释放activeID，但旧消费者仍可能draining；LiveOutputs.create为新会话另建引擎，不检查旧会话排空。若旧会话尚余超过新会话预缓冲时间的尾音，立即重新录音会允许两个输出同时进入同一BlackHole设备。现有单次验收没有触发此情况，本轮未做硬件复现。

后续实现应明确策略：旧尾音排空前拒绝/等待创建新输出，或串行衔接会话，避免静默混音。现阶段操作上等待Mac显示“尾音已播完”再开始下一段。这个问题不推翻已完成的单次最小链路验证，但不能据此宣布连续快速启停已验收。

真实轮记录1次播放队列暂空；不能宣布零断音。长期/5分钟稳定性、完整熄屏、手机离场、设备热移除、UI/增益和TLS继续后移。默认输入已恢复的结论来自测试结束时设备证据，不代表本次审查重新查询了当前系统设置。

## 通信原理与已知边界

应用层是URLSession发送HTTP POST，Mac以NWListener/TCP接收；目标是Mac局域网地址及18765端口。声音转换为PCM16LE/16kHz/mono，默认每500ms发送8000帧/16000字节，附序号、起始帧和帧数。按序确认、有限重试、去重和最终总帧数核对保障本原型的数据连续性；过量积压明确失败，不承诺无限网络故障下持续录音。

Mac持续音频引擎把PCM送至BlackHole虚拟设备，目标App从系统输入读取。BlackHole只负责Mac内部音频路由，不负责Watch无线传输。该实现没有把Watch注册成标准蓝牙耳麦，也未使用自定义BLE音频协议或云中转服务。

HTTP/TCP是数据通信协议；Wi-Fi/蓝牙是底层链路，两者不是互斥选项。Apple说明URLSession请求可以由配对iPhone代理或由Watch使用网络发送。本轮尚未确定实际经过了哪条无线链路：可能Watch经Wi-Fi到局域网Mac，也可能Watch经手机代理再到Mac。拔掉手机USB线不能证明手机未参与。当前Mac为局域网地址，不能由此推断蜂窝网络也能访问。

官方依据：

- https://developer.apple.com/documentation/watchos-apps/keeping-your-watchos-app-s-content-up-to-date
- https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos

本轮仅写审查报告，应用代码保持不变。后续执行者先读取本报告，再更新STATUS中的待审查状态；无需重开已通过的用户测试。
