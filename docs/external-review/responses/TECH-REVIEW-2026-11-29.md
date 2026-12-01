# AuMic 独立技术审核报告

日期：2026-11-29
范围：Watch App（`AuMic Watch App/`）、共享核心（`Sources/AuMicCore/`）、Mac 接收端（`Sources/AuMicReceiver/`）、构建脚本，以及 `docs/` 中的状态、验收和既有审查记录。
方式：只读代码审核、对照已有真机验收记录、查阅 Apple 官方文档和开源项目许可证。**未修改代码，未运行真机测试，未编造性能数据。**

## 证据分级

报告里的每条结论都标注了来源类别：

| 标记 | 含义 |
|---|---|
| **【代码】** | 直接读代码就能确认的事实或缺陷 |
| **【推断】** | 根据技术原理、Apple 官方文档或许可证文本推出的结论，还没有用本项目实测证明 |
| **【实测】** | 必须在真机上测量才能确认；文中给出验证方法和指标 |

严重程度分四级：**P0** 影响正确性、影响产品目标或会在日常使用中出现；**P1** 明显影响体验或可靠性；**P2** 维护成本或潜在风险；**P3** 细节问题。

---

## 0. 结论摘要

1. **技术路线：建议改成纯蓝牙（BLE）单链路，移除 Wi-Fi。** 用户的首要场景是 Mac 在身边，但手表进不了公司 Wi-Fi（见 `docs/STATUS.md`）。在这个场景下 Wi-Fi 链路做不到“无需选择、即用”，因为它依赖手表自身的网络路由、mDNS、客户端隔离和 VPN 环境。BLE 链路已经在真机上完成 68.5 秒无缺帧的听写闭环。现有证据**不足以确认**“蓝牙延迟高于 Wi-Fi”。按代码结构推算，Wi-Fi 的稳态延迟反而更高（500 ms 分片）；蓝牙让人觉得慢，更可能来自**启动阶段**：每次录音都要重新扫描、连接、发现服务，而且“可以讲话”要等 Mac 回确认。
2. **延迟的主要来源是应用层的人为缓冲，不是链路本身。** Mac 端先攒满 **1 秒**音频才开始向 BlackHole 输出（`LivePCMOutput.swift:95`）。这 1 秒会成为整段录音固定的延迟下限，也决定了停录后还要等多久才能结束听写。另外，蓝牙数据在 Mac 上又被合并成 250 ms 一块，排空和完成检测靠 250 ms 定时轮询。这些都比 BLE 与 Wi-Fi 的差别大。
3. **Mac 端还不适合作为长期后台助手。** 会话对象、每个会话的 AVAudioEngine、录音 WAV 都只增不减，达到 1000 个会话后必须重启（`SessionStore.swift:85`）。每 250 ms 写两份 JSON，并遍历全部历史会话。每个音频分片都要 fsync。窗口不可见时，App Nap 可能拖慢定时器，而结束听写恰好依赖这个定时器。
4. **异常收尾的方向偏保守，代价落在用户身上。** 任何一次失败、取消或断线都会让听写联动进入 `uncertain` 状态：不发停止快捷键，不恢复输入，需要用户手动停掉 Codex 并重新启用。Mac 端崩溃后，系统输入会一直停在 BlackHole，直到用户重新打开 AuMic 并手动点恢复。产品目标要求 Mac 能自动恢复原输入，这是目前最大的体验缺口。
5. **有一个现成的官方 API 可以把“快捷键是否生效”从猜测变成观测。** macOS 的 Core Audio 进程对象属性（`kAudioProcessPropertyIsRunningInput` 等）可以查出目标进程是否正在读取音频输入。用它确认听写是否真的开始或结束，可以去掉大部分 `uncertain` 状态，也能把 1 秒预缓冲换成“目标开始读取后再供音”。需要先实测 Codex 的行为。
6. **虚拟音频：原型阶段可以继续用 BlackHole；闭源商业化之前，建议用 libASPL（MIT）或 Apple 示例代码自研一个只有麦克风的最小 HAL 驱动，且不参考 BlackHole 源码。** BlackHole 本身不增加延迟，换驱动带来的主要是许可、品牌和安装体验上的收益，不能指望它降低延迟。如果更看重上市速度，可以向 Existential Audio 购买商业授权作为替代。

---

## 1. 现状架构

```text
Watch:  AVAudioEngine tap(100ms) → [MainActor] 复制样本 → PCMConverter(16k/PCM16)
          ├─ Wi-Fi: PCMChunker(默认 500ms) → URLSession POST /chunks/{seq}（串行、每片新 TCP）
          └─ BLE:   ADPCM(≈62ms/包) → GATT writeWithoutResponse
Mac:    HTTPServer 串行队列（同时承载：NWListener、CBPeripheralManager 回调、250ms 定时器、快捷键投递）
          ├─ Wi-Fi: HTTPRequestParser → SessionStore.append
          └─ BLE:   BLEAudioRecording → BLESessionSink(再切成 250ms) → SessionStore.append
        SessionStore.append: SHA256 回执 + 写 WAV + fsync + 原子写 JSON + 写 events.jsonl → LivePCMOutput
        LivePCMOutput: 每会话一个 AVAudioEngine → BlackHole 2ch（攒满 1s 才播放）
        DictationLink: 会话创建时（Wi-Fi）或收到首个 PCM 时（BLE）发 ⇧⌘D；排空后再发一次
        InputMode: “启用/恢复手表麦克风”按钮级别的系统默认输入切换（带恢复记录）
```

---

## 2. A · 代码正确性

### A1【P0】Mac 端资源只增不减，后台长驻会退化甚至停止服务 【代码】

- **位置**：`LivePCMOutput.swift:139`，`outputs[id] = output` 从不移除；`SessionStore.swift:65-66` 的 `sessions`、`creationKeys` 从不清理；`SessionStore.swift:85` 达到 1000 个会话后拒绝服务；`HTTPServer.swift:243` 的 `startedSessions` 只增不减。
- **依据**：每段录音保留一个已停止的 `AVAudioEngine` 和完整会话快照。`publish()` 每 250 ms 执行一次（`HTTPServer.swift:87`），每次都遍历全部输出和会话：输出这边调用 `snapshot()`，再到 `validateDevice()` 做 Core Audio 查询；会话这边要排序、写两份 JSON，并把整个数组推给 SwiftUI。
- **影响**：每天使用几十次的话，几周后 CPU 和 IO 会线性上升；累计 1000 段后录音直接失败，提示“请重启接收程序”。这与“轻量后台助手”的定位直接冲突。
- **建议**：会话进入终态后，从内存里移除，只保留最近 N 条用于界面展示；输出改为一个常驻引擎（见 B5）。工作量小。

### A2【P0】接收、持久化、蓝牙回调、快捷键投递共用同一个串行队列 【代码】【推断】

- **位置**：`HTTPServer.swift:8` 定义的 `queue`；`BLEExperimentView.swift:24` 让 `CBPeripheralManager` 也使用这个队列；`SessionStore.swift:111-123` 中每个分片都要写 WAV、`flush()`（含 `synchronize()`，即 fsync，`SessionStore.swift:21`）、原子写快照 JSON、打开并追加再关闭 events 文件；`DictationShortcut.swift:17-31` 在这个队列里 `DispatchQueue.main.sync`，切前台时还会 `Thread.sleep` 轮询，最长 1 秒。
- **依据**：BLE 路径里，开始快捷键由收到的第一个 PCM 触发（`BLEAudioRecording.swift:127-130`），执行位置正好在 `didReceiveWrite` 回调里。打开“切回 Codex”时，这一步会把蓝牙收包处理阻塞到 1 秒。
- **影响**：会造成收包抖动、确认延后，Watch 端积压增长，极端情况下触发 4 秒无确认保护（`BLEAudioSender.swift:91`）。由于开头有 1 秒预缓冲，目前大部分抖动被掩盖了；一旦按第 4 节的建议缩短缓冲，这个问题就会暴露出来。
- **建议**：音频热路径只做“解码 → 写入环形缓冲”。录音归档改为可选，并放到独立的低优先级队列；快捷键和前台激活放到独立队列，异步回报结果。

### A3【P1】排空和完成检测靠 250 ms 轮询，后台运行时可能被 App Nap 进一步拖慢 【代码】【推断】

- **位置**：BLE 的 `.complete` 通知只在 `poll()` 中发出，`poll()` 由 `publish()` 调用（`BLEExperimentView.swift:150-161`、`HTTPServer.swift:135`）；结束快捷键 `link.drained` 也只在 `publish()` 里触发（`HTTPServer.swift:134`）。`publish()` 主要由 250 ms 定时器驱动。全工程没有调用 `ProcessInfo.beginActivity`。
- **影响**：停录后的收尾平均多出约 125 ms，最多约 250 ms。窗口被遮挡或最小化时，macOS 的定时器合并（App Nap）可能让这段等待更长，具体要看系统行为，需【实测】。
- **建议**：在 `scheduleBuffer` 的 `.dataPlayedBack` 回调里检测到排空后，直接投递事件到控制队列。录音进行期间持有 `beginActivity(options: [.userInitiated, .latencyCritical])`。

### A4【P1】BLE 停滞计时的起点错误（既有审查已指出，仍未修） 【代码】

- **位置**：`BLEAudioSender.swift:197` 在 begin 写入确认时设置 `lastProgress`；之后 `RecorderModel.swift:150-151` 才激活音频会话并启动引擎。`check()`（`BLEAudioSender.swift:91`）只要有积压，且距上次进展超过 4 秒，就判定失败。
- **影响**：音频会话激活或引擎启动较慢时（例如被其他音频占用、系统繁忙），第一批 PCM 入队就会立刻被判为“Mac 超过 4 秒没有确认”。
- **建议**：从第一次出现待确认音频时开始计时。只需改一行。

### A5【P1】Watch 端音频处理在 MainActor 上进行，缓冲只能容忍约 600 ms 卡顿 【代码】【实测】

- **位置**：`RecorderModel` 标注为 `@MainActor`，`start()` 中的 `Task` 继承主 Actor，逐样本复制到 `[Float]`（`RecorderModel.swift:180`）、计算 RMS、更新多个 `@Published` 属性，都在主线程完成。缓冲策略是 `bufferingOldest(6)`，即 6 个约 100 ms 的块（`RecorderModel.swift:270`），溢出时整段录音直接失败。
- **影响**：放下手腕、切换场景、系统动画等造成的主线程停顿如果超过约 0.6 秒，录音就会中断。目前没有观察到，但这是潜在的偶发故障。
- **建议**：转换、编码、发送移到非主线程的 Actor 或队列；UI 电平更新限制在 10 Hz 以内；队列上限加大到约 2 秒。工作量小。

### A6【P1】“停止”快捷键与“开始”使用同一组前置检查，导致可以停的时候也不停 【代码】

- **位置**：`DictationShortcut.swift:37-41`，`postToggle` 无论开始还是停止，都要求 Codex 在前台**并且**默认输入仍是 BlackHole。
- **影响**：录音期间用户切换了前台应用或手动改了输入设备，停止快捷键就不会发送，Codex 保持听写状态，联动进入 `uncertain`。检查输入设备是为了保护“开始”，放在“停止”上只会妨碍收尾。
- **建议**：停止时只检查“目标是否在前台”，或者按目标应用自己的安全规则判断；更好的做法是用 E 节的进程输入状态确认结果。

### A7【P2】取消录音时不通知 Mac 【代码】

- **位置**：`RecorderModel.swift:312-322`。Wi-Fi 取消只做 `session.invalidateAndCancel()`，Mac 要等 10 秒无活动才判失败（`SessionStore.swift:145`）。BLE 取消靠断开连接触发 Mac 失败。
- **影响**：两条路径的结果相同：Codex 已经开始的听写不会被停止，联动进入 `uncertain`，用户需要手动处理。
- **建议**：协议里增加显式的 `abort` 消息。Mac 收到后走 E 节的“确定性收尾”流程。

### A8【P2】超时常量分散，彼此不一致 【代码】

Watch 端：收尾截止 8 秒（`RecorderModel.swift:291`）；BLE 发尾 6 秒加完成确认 6 秒（`BLEAudioSender.swift:71-78`），总计可达 12 秒，会被前面的 8 秒先打断；采集看门狗 3 秒；BLE 停滞 4 秒；HTTP 请求 2 秒、资源 3 秒。Mac 端：无活动 10 秒。3 秒积压上限分别写在三处（`Protocol.swift:89`、`BLEAudioSender.swift:56`、`LivePCMOutput.swift:69`）。建议集中定义，并按“采集 → 传输 → 播放 → 听写”的因果顺序设置，确保外层超时大于内层。

### A9【P2】Mac 应用依赖源码仓库路径 【代码】

`build-mac.sh` 把构建时的 `$PWD` 写进 `AuMicRoot`，配置、录音、恢复记录都保存在源码仓库的 `.local/` 下（`App.swift:23`）。仓库一旦移动或删除，已安装的应用就无法启动；这种结构也不能分发给其他用户。应改为 `~/Library/Application Support/AuMic`。

### A10【P3】其他

- Watch 没有订阅 `AVAudioSession.interruptionNotification`，来电、Siri 等中断要等 3 秒看门狗才会发现（`RecorderModel.swift:45`）。【代码】
- `RecordingDiagnostics` 的 `controls.jsonl` 没有轮转机制，会无限增长。【代码】
- BLE 的 begin 口令是固定的 `SHA256(token)` 前缀，明文传输、可以重放，特征也没有要求加密（`BLEExperimentView.swift:43`）。开发阶段可以接受，商业化前必须改（见 F5）。【代码】
- 每个 HTTP 分片都使用 `Connection: close`（`HTTPServer.swift:254`），每片都要重新建立 TCP 连接。【代码】

### 已确认设计合理、应保留的部分

- `RecordingLifecycle` 用 run ID 防止异步回调串到下一段录音。
- `InputMode` 先写恢复记录再切换输入，恢复时“只在仍是我们设置的设备时才切回”，不会覆盖用户的主动选择。
- `DictationLink` 坚持“状态不确定时不盲目重发 toggle”。
- 结束时核对总帧数，确保尾音完整。
- 所有队列都有上限，不会无限缓存。

以上都是**必要的可靠性设计**，不属于过度设计。

---

## 3. B · 过度设计与冗余

| # | 现象 | 判断 | 建议 |
|---|---|---|---|
| B1 | **两套完整传输**：Wi-Fi 有手写的 HTTP/1.1 解析器、路由、Bearer 认证、幂等键、逐片 SHA256 回执、重试、mDNS 加 IPv4 备用地址，以及 HMAC 地址证明，合计约 600 行；BLE 另有一套握手、确认和收尾流程 | 双链路是复杂度的最大来源，测试矩阵也随之翻倍 | 选定 BLE 后删除 Wi-Fi 全栈（见第 4 节）。代码保留在 git 历史中 |
| B2 | **BLE 被迫套用 HTTP 形态的存储**：`BLESessionSink` 把连续的 BLE 流重新切成 250 ms 的“分片”，只为了适配 `SessionStore` 的序号和哈希回执 | 典型的“为适配旧抽象而打补丁”，还额外增加最多 250 ms 延迟 | 流式会话只需要“连续帧偏移 + 终帧核对”，删除重切和逐片回执 |
| B3 | **诊断持久化默认开启且很重**：每片 fsync、快照 JSON、events.jsonl、BLE metrics JSON，外加每 250 ms 写一次 `playback-status.json` 和 `dictation-link-status.json`；所有录音 WAV 永久保存 | 原型验收期的需要，不属于产品功能；默认保存用户全部语音还有**隐私问题** | 改为“调试模式”开关；默认只在内存中保留最近若干条指标 |
| B4 | **指标重复**：`SessionSnapshot`、`PlaybackSnapshot`、`BLEAudioRecording.Metrics`、Watch 的 `RecordingDiagnostics` 各自记录相近的数据 | 冗余 | 统一成一个会话指标结构 |
| B5 | **每段录音新建一个 AVAudioEngine**，由 `OutputSessionLease` 保证独占，`LiveOutputs` 负责管理 | Lease 和每会话引擎是为了避免“上一段尾音和下一段混音”而加的补丁 | 改为一个常驻输出引擎和一个环形缓冲，Lease 自然消失 |
| B6 | **历史遗留**：`BLEAudioRecording.init(directory:)`（旧的 10 秒实验）、`Kind.audio`（PCM16 旧格式）、`Kind.ready`（未使用）、begin 口令里的 `"AuMic BLE test"`、文件名 `BLEExperimentView.swift` 实际放的是接收器 | 遗留代码 | 清理 |
| B7 | **Watch 正式界面包含开发选项**：分片大小选择器、“只检查麦克风 10 秒”、“测试连接”、传输开关 | 产品目标是“无需选择连接方式” | 移到调试构建 |
| B8 | Mac 端 `modeUpdate` 闭包有 7 个位置参数，再加 `update` 闭包，通过 `Task { @MainActor }` 逐项赋值 | 状态管理分散 | 改成一个 `Sendable` 状态结构体，一次性发布 |

**由初始技术路径带来的额外复杂度**：项目从“HTTP 分片上传”起步，后续的会话、幂等、回执、分片、轮询都按“请求-响应”模型设计。而产品本质上是**连续音频流**。BLE 已经是流式传输，却被迫回到分片模型（B2）；播放端为了掩盖分片带来的抖动，又加了 1 秒缓冲（A3、D3）。改为“流 + 环形缓冲 + 事件驱动”之后，以上大部分复杂度会一起消失。

---

## 4. C · Wi-Fi 与蓝牙技术路线

### C1 两条链路的现状对比 【代码】

| 环节 | Wi-Fi | BLE |
|---|---|---|
| 发现与连接 | `.local`（mDNS）加构建时写入的私有 IPv4 备用地址；先 `GET /health`，再 `POST /sessions` | 每次录音**新建** `CBCentralManager` → 按令牌派生的 UUID 扫描 → 连接 → 发现服务和特征 → 订阅 → 带响应写入 begin |
| 开始采集的时机 | health 和 create 两次往返完成之后 | 整套 BLE 握手完成之后 |
| “可以讲话”的条件 | 本地已采集 200 ms | 本地已采集 200 ms，**并且** Mac 已确认至少 1600 帧 |
| 编码与分包 | PCM16，默认 500 ms 一片（16 KB） | IMA ADPCM 4-bit，每包约 1000 帧（约 62 ms，约 500 B） |
| 发送机制 | URLSession 串行，同时只有 1 个请求在途，每片新建 TCP，2 秒超时，最多重试 2 次 | `writeWithoutResponse`，按 `canSendWriteWithoutResponse` 流控 |
| Mac 侧处理 | 每片：解析、哈希、写入并 fsync、交给输出 | 解码后先攒到 250 ms 再走同一套存储 |
| 确认 | 每片 HTTP 响应 | 每 1600 帧发一次通知 |
| 停止 | 发尾片，再每 200 ms 轮询 `/stop`，直到 Mac 播放排空 | 发 stopped、finish 两个包，等 Mac 播放排空后的 complete 通知 |
| 公共部分 | Mac 播放前攒满 1 秒；完成检测依赖 250 ms 定时器 | 同左 |

### C2 能否确认“蓝牙延迟更高”？

**结论：证据不足，无法确认。** 【代码】已有记录：

- BLE 只有一次用户目测，“讲话与 Codex 波形相差约 0.5 秒”（`docs/acceptance/BLE.md`），并注明“现有日志没有为同一声音记录 Watch 采样与 Codex 波形显示时刻”。
- Wi-Fi 没有用同样方法做过对照测量。
- 两条链路的测试并非同一时间、同一环境、同一版本。

按代码推算的**稳态结构延迟**【推断】（不含 Codex 本身处理）：

| 组成 | Wi-Fi（默认） | BLE |
|---|---|---|
| tap 块 | ≤100 ms | ≤100 ms |
| 发送端攒包 | ≤500 ms | ≤62 ms |
| 传输与排队 | RTT，每片还要建 TCP | 通常较小；实测积压峰值 390 ms（build 11） |
| Mac 二次合并 | 无 | ≤250 ms |
| 播放预缓冲 | 1000 ms | 1000 ms |

稳态下 BLE 理论上应当**更快**，大约快 200 ms，除非 BLE 吞吐余量不足导致排队增长。所以用户“蓝牙更慢”的感受，更可能来自以下几点【推断，需实测】：

1. **启动延迟**：BLE 每次录音都要冷启动 Central，加上扫描、连接、发现、订阅，再等首个 Mac 确认才提示“可以讲话”。Wi-Fi 只需两个 HTTP 请求。
2. **听写开始时机**：Wi-Fi 在创建会话时就发出开始快捷键，此时还没有音频；BLE 要等第一个 PCM 到达才发（这是为修复 build 13 的问题而做的改动）。BLE 的 Codex 启动因此更晚，波形出现也更晚。
3. **吞吐余量**：原始 PCM 时，BLE 实测只有约 17-18 kB/s，无法满足实时需求。改用 ADPCM 后需求约 8 kB/s，余量取决于连接间隔，而连接间隔由系统决定。手表同时连着 iPhone，2.4 GHz 频段也和 Wi-Fi 共享。积压一旦出现，就只能等安静段慢慢追回。
4. **ADPCM 编码本身的延迟很小**（逐包、无前瞻），基本可以排除。

### C3 协议和系统本身的限制，与代码实现造成的问题

| | 协议或系统限制（无法通过代码消除） | 代码实现造成（可以修） |
|---|---|---|
| **Wi-Fi** | watchOS 普通应用只能用 URLSession 这类高层网络接口，NWConnection、Socket、WebSocket 仅限“音频**播放**流”或 CallKit 场景（[TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)），录音类应用无法建立长连接；请求的实际路径由系统决定，iPhone 在附近时可能经 iPhone 代理（走蓝牙）转发；mDNS 解析不可靠（已在真机复现 `.local` 超时）；客户端隔离；手表无法加入 802.1X 企业网；Mac 的 VPN 或代理会干扰 | 默认 500 ms 分片；每片新建 TCP；只允许一个请求在途；health 和 create 串行执行后才开始采集；IP 在构建时写死 |
| **BLE** | 吞吐受连接间隔、MTU 和共存影响，**手表端 App 无法设置连接参数**；室内有效距离通常在 10 m 左右；手表挂起后无法持续处理 | 每段录音都重新扫描和连接（可以复用或用 `retrievePeripherals` 直接重连）；Mac 没有调用 `CBPeripheralManager.setDesiredConnectionLatency(.low, for:)`（macOS 10.9+ 可用，Mac 作为外设可以请求低延迟连接）；Mac 二次合并 250 ms；必须等确认才提示讲话；完成检测靠轮询；GATT 写入还可以改用 L2CAP 通道（`openL2CAPChannel`，watchOS 4+ 可用），协议开销更低 |
| **公共** | — | 1 秒预缓冲；收包与 fsync 共用一个队列 |

### C4 优化空间

- **BLE**【推断，需实测】：复用连接、使用 `setDesiredConnectionLatency(.low)`、去掉二次合并、改为事件驱动完成检测，启动和稳态延迟都还有明显下降空间。是否改用 L2CAP 应先测 GATT 的吞吐余量，余量够就不必改。
- **Wi-Fi**：把分片缩到 100-200 ms、复用 keep-alive 连接、并行 health 和采集，可以降低稳态延迟。但**网络环境的问题无法通过代码解决**，这是根本限制。

### C5 四种方案比较

| 维度 | 纯蓝牙 | 纯 Wi-Fi | Wi-Fi 优先、蓝牙兜底 | 蓝牙优先、Wi-Fi 兜底 |
|---|---|---|---|---|
| 环境适应性（公司网、访客隔离、VPN、无共同网络） | **强**，与网络无关 | 弱，已有多次真机失败 | 中，但只有失败后才切换 | 强 |
| 连接速度 | 冷连接较慢，可优化到亚秒级【需实测】 | 网络好时快；坏时要等 2-3 秒超时 | 失败环境下最慢（先等 Wi-Fi 超时） | 正常情况与纯蓝牙相同 |
| 传输延迟 | 稳态可做到较低 | 受 URLSession 模型限制 | — | — |
| 稳定性 | 已有 68.5 秒零缺帧记录；更长时间和后台待测 | 多次超时，原因尚未定位 | 两套故障模式叠加 | 同左 |
| 功耗 | 【推断】手表 BLE 低于 Wi-Fi | 较高 | 较高 | 低 |
| 安全 | 可用配对加密（F5） | 需要 TLS 和证书配置 | 两套都要做 | 两套都要做 |
| 实现与维护 | **一套** | 一套 | 两套，再加切换状态机 | 两套，再加切换状态机 |
| 可用距离 | 约 10 m 内【推断】 | 同一局域网内 | — | — |

**建议：纯蓝牙。**

- 用户场景是“坐在 Mac 旁边”，距离不是问题；网络环境才是主要故障源，而 BLE 完全避开了网络。
- “无需用户选择连接方式”最简单的实现方式就是只有一条链路。
- 双链路自动切换需要额外的探测、超时、录音中迁移等状态和测试矩阵，而 Wi-Fi 能覆盖的独有场景（离 Mac 十米以上）不在需求之内。
- **退路**：如果第 10 节的 BLE 关键实测（后台、长时、与 AirPods/键鼠共存、30 分钟耗电）失败，再根据数据考虑“蓝牙优先、Wi-Fi 兜底”。不建议在没有证据的情况下预先保留两套。

---

## 5. D · 产品体验与实现路径

### D1 Mac 能否作为轻量后台助手？可以 【推断】

- 改为 `LSUIElement` 菜单栏应用（`MenuBarExtra`），用 `SMAppService.mainApp` 注册为登录项。
- `CBPeripheralManager` 在 macOS 后台可以持续广播和接收。
- 录音期间使用 `beginActivity` 避免 App Nap（A3）。
- 前提是先修掉 A1 的资源增长、A9 的仓库路径依赖，并把诊断数据默认关闭（B3）。

### D2 音频输入的自动切换与恢复

改为**按录音段切换**（这也是用户原始需求），继续沿用现有 `InputMode` 的“先写记录，再切换，只恢复我们自己设置的设备”机制：

- **切换时机**：Mac 收到 BLE begin 后**立即**切换。这是一次 Core Audio 属性写入，耗时理论上在毫秒级【推断，需实测】，可以与 Watch 端麦克风启动并行，**不需要占用启动关键路径**。切换必须早于开始快捷键，因为大多数应用在开始录音时才打开默认输入。
- **恢复时机**：尾音排空，发出停止快捷键，并**确认目标已不再读取输入**（见 D5），之后再恢复；确认超时（例如 2 秒）也执行恢复。
- **副作用**【推断】：默认输入是全局设置。如果此时有会议软件正跟随“系统默认”麦克风，它也会被切到 AuMic。按段切换把这段影响时间缩短到每次录音期间，比现在整个“模式”期间都占用要好。
- **用户主动切换**：保留现有判断逻辑，当前输入不是我们设置的就不恢复。

### D3 推荐的执行顺序（关键路径与并行）

```text
Watch 点击 ─┬─ 立即：触觉反馈 + 启动 AVAudioEngine，写入本地环形缓冲（上限约 3 s）
            └─ 并行：BLE 连接（复用已有连接或 retrievePeripherals，扫描只作兜底）
                         │
Mac 收到 begin ─┬─ 并行：写恢复记录，切换默认输入到 AuMic 麦克风
                ├─ 并行：输出引擎已常驻运行（无需启动）
                └─ 切换确认后：发开始快捷键 → 观察目标进程 IsRunningInput = true（超时 1.5 s）
Mac 供音闸门：目标开始读取输入后，从缓冲**最开头**开始送音（保住开头）
                 → 之后只保留小抖动缓冲（目标 150-250 ms，需实测确定）
Watch 点击停止 → 发送尾音 → Mac 排空 → 补约 200 ms 静音（给识别器收尾）→ 发停止快捷键
             → 观察 IsRunningInput = false → 恢复输入 → 发 complete 给 Watch
```

要点：

1. **手表点击后马上就能讲话。** 开头的话保存在缓冲里，不需要等连接和 Codex 就绪。现在“看到 Codex 波形再讲话”的规则会被取消。
2. **开头不丢的原理**：用“目标开始读取”作为供音闸门，代替固定的 1 秒预缓冲。
3. **代价**：从点击到目标就绪这段时间（连接加 Codex 启动）会成为整段录音固定的偏移。这部分在讲话时感觉不到，只会体现在**停录后收尾要多等这么久**。如果要追回，可以在供音时裁掉开头的静音段（简单的能量阈值即可），但会增加复杂度，建议先测偏移有多大再决定。
4. **哪些步骤可以提前准备**：Mac 端的输出引擎和 BLE 广播常驻；Watch 端在 App 打开时预先建立 BLE 连接（只在前台进行）。

### D4 避免首尾丢失

- **开头**：Watch 从点击那一刻开始缓冲；Mac 以目标开始读取为闸门；所有缓冲都有上限，超出时明确报错，不静默丢弃。
- **结尾**：保留现有的“帧数核对加排空”机制，再补一小段静音；停止快捷键必须在排空之后发送（现有逻辑正确）。
- 两端都已有帧数核对，这部分是可靠的，应保留。

### D5 模拟快捷键是否合理？有没有更通用的方法？

- **作为通用适配层，快捷键是合理的最低公分母。** 大多数 Agent 的听写都由快捷键开关，也没有公开的程序化接口。建议做成按目标配置的适配器，字段包括：bundle ID、快捷键、模式（toggle 或按住说话；按住模式只需在开始时发 keyDown、停止时发 keyUp）、是否要求目标在前台。
- **最大的改进是“观测结果”，而不是“换一种触发方式”。** macOS 的 Core Audio 进程对象（`kAudioHardwarePropertyProcessObjectList`、`kAudioProcessPropertyBundleID`、`kAudioProcessPropertyIsRunningInput`，SDK 头文件标注为 macOS 14 起提供，需核对）可以查到目标进程是否正在读取音频输入。【推断，需实测】只要 Codex 只在听写期间打开麦克风，就可以：
  - 开始后确认“真的在听”，再给 Watch 发“可以讲话”触觉，去掉“看屏幕确认”这一步；
  - 停止后确认“真的停了”，再恢复输入；
  - 绝大多数 `uncertain` 情况都能自动判断：开始失败时不重发 toggle，直接提示用户；停止失败时可以安全地再发一次，因为状态已经观测清楚。
- **更通用的目标：macOS 系统听写。** 系统听写可以在任何文本框中使用，并能在“听写”设置中单独选择麦克风来源。如果系统听写的识别质量可以接受，只要一个适配器就能覆盖所有应用，而且不需要切换全局默认输入。【需实测】识别质量、中文与术语支持、快捷键触发方式。
- **Accessibility（AXPress 点击目标的麦克风按钮）** 可以不依赖前台快捷键，但需要逐个应用适配，界面改版就会失效。不建议作为通用方案。

### D6 长时间未使用后的恢复

- Watch App 被挂起后，BLE 连接可能已断开。重新打开时，先用 `retrievePeripherals(withIdentifiers:)` 按保存的标识直接连接，【推断】可以免去扫描。Mac 端需要一直广播。
- 可以提供“打开 App 即开始录音”的选项，或配合表盘复杂功能、Action 按钮直接进入录音，减少一次点击。
- Mac 进入睡眠后，BLE 和 Wi-Fi 都无法使用。但用户使用 Codex 时 Mac 处于唤醒状态，所以这一点不影响主要场景。
- 不在主线中实现后台唤醒或全天候待机（与现有 PLAN 一致）。

---

## 6. E · 异常处理与恢复

### E1 现状评估 【代码】

| 情况 | 当前行为 | 问题 |
|---|---|---|
| 录音中 BLE 断开 | Mac `fail` → 输出 `cancel`（**已缓冲的最多 1 秒以上音频被丢弃**）→ `link.failed` → `uncertain` | Codex 一直在听写；输入不恢复；已收到的话也没有送出 |
| 录音中 Wi-Fi 中断或 Watch 崩溃 | Mac 等 10 秒才判定失败，之后同上 | 同上，并多等 10 秒 |
| 用户在 Watch 点“取消” | 同上（A7） | 同上 |
| Mac 端 AuMic 崩溃或被强制退出 | 恢复记录保留；**输入一直停在 BlackHole**；下次启动后需要用户手动点恢复 | 在此期间，所有使用默认麦克风的应用都收不到声音 |
| Mac 睡眠 | Watch 端超时失败；Mac 唤醒后会话过期 → `uncertain` | 可以接受，但收尾要靠人工 |
| 输出设备变化 | `validateDevice` 检测到后失败 | 合理 |
| 用户在录音中改了输入 | 停止快捷键被拒（A6）；恢复时不覆盖用户的选择 | 前者有问题，后者合理 |
| 快捷键投递失败 | `uncertain`，不重试 | 原则正确，但缺少观测手段 |

### E2 建议：确定性收尾，统一由一个 `endSession(reason)` 处理

无论正常结束、断线、取消、超时还是输出失败，都走同一条路径：

1. **把已经收到的音频送完**（断线时也一样，不要直接丢弃），再补少量静音。
2. **只在目标确实在听写时才发停止快捷键。** 判断依据是 `IsRunningInput`：仍为 true 才发；发完再观察是否变为 false。
3. **恢复输入**：沿用现有规则，只恢复我们自己设置的设备。
4. 只有观测结果确实矛盾时（例如发了停止，目标仍在读取输入）才进入 `uncertain`，并在 Mac 菜单栏和 Watch 上明确提示。

这样，现有的“绝不盲目 toggle”原则仍然成立，只是改为基于观测结果作判断。若 D5 的 API 实测对 Codex 无效，就退回现有的保守策略，但仍要做到第 1 步和第 3 步。

### E3 崩溃恢复

- AuMic 启动时如果发现恢复记录，而且当前没有活动会话，就**自动恢复**，不再要求用户确认“Codex 已停止听写”。原因是 AuMic 进程已经不在，BlackHole 不会再有声音输入，此时恢复输入不会造成破坏。
- 登录项加上崩溃后自动重启（`SMAppService` 的 LaunchAgent 可以设置 KeepAlive），把输入停在 BlackHole 的时间缩短到秒级。
- 按段切换（D2）本身就能大幅降低崩溃时正好处于“输入已切换”状态的概率。

### E4 不要引入的复杂度

- 录音中途自动切换传输链路；
- 自动重连后续接上同一段录音；
- 无限重试快捷键；
- 后台唤醒。

这些都会显著增加状态，而用户目标并不需要。失败后让用户重新点一次开始即可，前提是失败能干净地自动收尾。

---

## 7. F · 虚拟音频方案与商业化

### F1 BlackHole 许可证的影响 【推断，非法律意见】

- BlackHole 采用 GPL-3.0。README 写明：“A license is required for all non-GPLv3 projects”，以及“You can use BlackHole as long as your app is also licensed as GPL-3.0. For all other applications please contact Existential Audio”。（[README](https://github.com/ExistentialAudio/BlackHole)）
- 需要区分三种用法：
  1. **用户自行安装 BlackHole，AuMic 只通过 Core Audio 标准接口与之交互**：按 GPL 的一般理解，两者属于独立程序，闭源应用不一定构成衍生作品。但作者明确表示非 GPL 项目需要授权，存在**商业关系和声誉风险**。用户体验也差：需要另外安装驱动，设备名是通用的“BlackHole 2ch”，还可能与用户其他用途冲突。
  2. **在 AuMic 安装包里捆绑 BlackHole 二进制**：至少要对 BlackHole 部分履行 GPL 义务（提供源码、许可证等）。作者的立场是需要授权。
  3. **修改或重新命名 BlackHole（定制 UID、名称）**：明确属于 BlackHole 的衍生作品，必须以 GPL 发布或取得授权。
- 结论：**闭源商业化不能依赖 BlackHole，除非购买授权。** 正式决策前应咨询律师。

### F2 有没有必要自研？

需求非常窄：只要一个输入设备、单声道、单一数据源。

- **延迟**：BlackHole 本身是零附加延迟的回环，延迟瓶颈在应用层（见第 0 节第 2 点）。【推断】自研驱动**本身不会显著降低延迟**。
- **稳定性**：差别不大，前提是自研驱动质量达标。
- **集成体验上的真实收益**：
  - 设备名可以是“AuMic Microphone”，只有输入，不会出现在输出列表中，其他程序无法误用；
  - 与用户已安装的 BlackHole 互不影响；
  - 可以把“隐藏送音端”和“可见麦克风端”分开，于是用设备级属性 `kAudioDevicePropertyDeviceIsRunningSomewhere` 就能判断是否有人在读麦克风，可以作为 D5 进程 API 的补充或备选；
  - 以后可以在驱动内部做抖动缓冲和欠载补零。
- **结论**：做商业化就**有必要**；只是自用则没有必要。

### F3 可选方案

| 方案 | 许可证 | 适配度 | 维护状况与风险 |
|---|---|---|---|
| BlackHole（继续使用） | GPL-3.0；非 GPL 项目需商业授权 | 功能完全满足（已验证） | 成熟，约 2 万 star；闭源路线需购买授权 |
| BlackHole 商业授权 | 与作者协商 | 同上，可以定制 | 上市最快；费用和条款未知 |
| **libASPL + 自研** | MIT | 只负责属性和接口的样板代码，音频逻辑自己写 | 小型 C++ 库；许可最宽松，**推荐作为闭源路线的基础** |
| Apple AudioServerPlugIn 示例（如 NullAudio） | Apple 示例代码许可（宽松） | 官方的最小驱动骨架 | 官方路径；C 语言，样板代码多 |
| roc-vad | MPL-2.0（文件级 copyleft，可与闭源代码混合，但修改过的 MPL 文件必须开源） | 网络音频到虚拟设备，基于 libASPL；但绑定 Roc 协议和独立守护进程 | 项目规模小（约 70 star），用于本项目偏重，可作为参考 |
| Background Music / Proxy Audio Device | GPL / Unlicense | 功能方向不同 | 不建议 |

### F4 Apple 官方路径

- **AudioServerPlugIn（HAL 插件）** 是 Apple 官方支持的虚拟音频设备做法（[文档](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in)）。驱动运行在 coreaudiod 的沙盒里，必须安装到 `/Library/Audio/Plug-Ins/HAL`。
- **AudioDriverKit（DriverKit）** 主要面向硬件。它能否用于纯虚拟设备，以及能否拿到对应的 entitlement，【需向 Apple 确认】，不建议作为首选。它的好处是可以作为系统扩展从 App 内安装，不需要 pkg。
- **Core Audio taps**（macOS 14.2+）用于**捕获**输出音频，不能创建麦克风，不适用。
- **结论**：除了写驱动，没有其他官方 API 能让普通应用出现在系统麦克风列表里。

### F5 安装、权限、签名与分发 【推断】

- 驱动安装需要管理员权限：使用 Developer ID 签名的 pkg 安装器，再用 notarytool 公证并 staple。安装后需要重启 coreaudiod（需要 root）或重启电脑。
- Mac 端**不能上架 Mac App Store**：App Store 应用不能安装 HAL 插件，CGEvent 投递快捷键也与沙盒冲突。只能用 Developer ID 直接分发。Watch App 通过 App Store 分发（Watch-only App），两者分开上架。
- 需要的权限：蓝牙（`NSBluetoothAlwaysUsageDescription`）；快捷键投递（`CGRequestPostEventAccess`，即辅助功能或输入监控相关授权）；不需要 Mac 麦克风权限。
- BLE 安全：特征改为 `writeEncryptionRequired` / `notifyEncryptionRequired`，首次使用会弹出系统配对，之后链路加密。去掉明文 begin 口令，改为“配对 + 应用层挑战应答”。这样也不再需要把令牌编译进 Watch App（目前由 `prepare.py` 生成 `LocalConfig.swift`），每个用户都能独立配对，这是**商业分发的硬性前提**。
- 兼容性：构建 Universal 二进制；每个 macOS 大版本都要回归测试驱动加载、睡眠唤醒、coreaudiod 重启。

### F6 自研的难度、工作量与维护成本 【推断，粗估】

- **难点**：时钟和时间戳（`GetZeroTimeStamp`）、环形缓冲、运行状态上报、采样率协商、睡眠唤醒、驱动升级与卸载。业务需求很窄（单输入、单声道），可以避开多数复杂情况。
- **工作量**：熟悉 Core Audio 的工程师，驱动约 1-2 周，安装器、签名和公证约 1 周，多系统回归约 1 周，**合计约 3-4 周**。对没有 Core Audio 经验的开发者，风险会成倍增加。这是没有经过验证的粗略估计。
- **维护**：每年跟进 macOS 大版本做回归测试，通常代码改动不大。
- **独立实现与复用的区别**：直接复制或改写 BlackHole 源码，属于 GPL 衍生作品。只阅读 BlackHole 源码再“照着写”，在法律上存在灰色地带。最干净的做法是**以 libASPL 或 Apple 示例为基础，开发时不查阅 BlackHole 源码**（clean-room），并保留开发记录。

### F7 选型建议

| 阶段 | 建议 |
|---|---|
| 现在（自用和原型） | 继续使用用户自行安装的 BlackHole，但把设备 UID 改为可配置（目前硬编码在 `InputDevices.swift:6-7`） |
| 决定闭源商业化之前 | 二选一：**① libASPL clean-room 自研最小驱动（推荐，长期成本最低，体验最好）**；② 购买 BlackHole 商业授权（上市最快） |
| 不建议 | 捆绑或修改 BlackHole 但不取得授权；采用 roc-vad 整套 |

---

## 8. 整体架构评价

**做得好的地方**：核心价值已经在真机上验证，链路为“手表采集 → 实时传输 → 虚拟麦克风 → 目标应用原生听写”，这个方向是对的。可靠性的基本原则是正确的：有界队列、帧数核对、run ID、恢复记录、不盲目 toggle。验收记录很严谨。

**主要问题**：

1. 从“HTTP 分片上传”起步，留下了请求-响应式的会话模型。后来的流式 BLE 被迫适配它，播放端又加缓冲来掩盖抖动。
2. 双链路让代码量、状态和测试矩阵都翻倍，而用户场景并不需要 Wi-Fi。
3. 原型期的诊断和持久化逻辑混在音频热路径上，也不适合长期后台运行。
4. 听写联动只能“发出指令”，看不到结果，导致保守的人工复位成为常态。

**建议的目标架构**（更少，而不是更多）：

```text
Watch:  点击 → 引擎立即采集 → [后台队列] 转换 + ADPCM → BLE（连接复用，链路加密）
Mac 菜单栏助手（常驻，登录启动）:
        BLE 外设（常驻广播，低延迟连接）
          → 流会话（连续帧偏移 + 终帧核对，无分片和哈希回执）
          → 环形缓冲 → 常驻输出引擎 → 虚拟麦克风（先用 BlackHole，后换自研）
        会话控制器（单一状态机）：按段切换输入 ↔ 目标适配器（快捷键）↔ 观测（IsRunningInput）
        诊断：默认只在内存中，可选开启落盘
```

预计可以删除：Wi-Fi 全栈、`HTTPRequestParser`、`PCMChunker`、`QueueBudget`、`OutputSessionLease`、`BLESessionSink`、`SessionStore` 中的幂等和回执逻辑、按钮级的“模式”状态，以及大部分轮询。

---

## 9. 后续优先级

| 优先级 | 事项 | 对应章节 | 代价 |
|---|---|---|---|
| **P0-1** | 先做第 10 节的对照测量，用数据确认延迟构成和 BLE 吞吐余量 | C2、§10 | 小 |
| **P0-2** | 验证 `kAudioProcessPropertyIsRunningInput` 能否观测 Codex 听写的开始和结束；这决定 D5 和 E2 的方案 | D5 | 小，可以先写一个独立的命令行小工具验证 |
| **P0-3** | 修复 Mac 后台长驻的硬伤：资源只增不减（A1）、App Nap（A3）、仓库路径依赖（A9） | A1、A3、A9 | 小到中 |
| **P0-4** | 确定性收尾，包括断线后送完已收音频、停止快捷键去掉输入检查、取消时显式 abort、启动时自动恢复输入 | E2、E3、A6、A7 | 中 |
| **P1-1** | 按段自动切换和恢复输入，取消“启用/恢复手表麦克风”按钮 | D2 | 中 |
| **P1-2** | 降延迟：Watch 点击即采集（A5 一起修）、连接复用和 `retrievePeripherals`、`setDesiredConnectionLatency`、去掉 250 ms 二次合并、事件驱动排空、用“目标读取闸门 + 小抖动缓冲”替换 1 秒预缓冲、热路径与持久化分离（A2） | D3、C4、A2 | 中 |
| **P1-3** | 修 A4（停滞计时起点）、A8（统一超时） | A4、A8 | 小 |
| **P2-1** | BLE 关键实测通过后，删除 Wi-Fi 全栈并简化会话模型 | B1、B2、B5 | 中，以删除为主 |
| **P2-2** | 诊断落盘改为默认关闭，清理遗留代码，正式界面去掉开发选项 | B3、B6、B7 | 小 |
| **P3-1** | 商业化准备：菜单栏和登录项、BLE 配对加密、去掉编译期令牌、目标适配器配置化，以及 F7 的驱动决策（自研或购买授权）、签名公证 | D1、F5、F7 | 大 |

原则：**先测量，再删减，最后才加功能。** P1-2 的每一项都要用第 10 节的指标验证收益，不要叠加未经测量的优化。

---

## 10. 需要真机确认的项目与验证方法

**统一的端到端延迟测量方法（只用 Mac 一个时钟，不需要跨设备对时）**：Mac 通过扬声器在 t0 播放短促的咔嗒声，手表放在旁边固定距离处拾音，经由链路送到 BlackHole。Mac 同时录制 BlackHole 输入，检测到咔嗒声的时刻为 t1。t1 − t0 就是声学、采集、传输和缓冲的总延迟（声学部分 30 cm 约 1 ms，可以忽略）。每种配置测 30 次以上，报告中位数和 P95。

| # | 待确认项 | 方法 | 指标与判定 |
|---|---|---|---|
| T1 | BLE 与 Wi-Fi 的稳态延迟差 | 上面的咔嗒法；两条链路使用同一版本、同一环境、交替进行 | 中位数和 P95；仅当差值大于 P95 波动时才算有差异 |
| T2 | 启动延迟 | Watch 和 Mac 分别记录：点击 → 引擎首帧 → BLE 就绪 → 首包到 Mac → 快捷键发出 → 目标 IsRunningInput（各端用自己的时钟算区间） | 冷连接与热连接分别统计 |
| T3 | 停录收尾延迟 | 停止点击 → 最后一个样本输出 → 停止快捷键 → 目标停止读取 | 中位数和 P95 |
| T4 | BLE 吞吐余量 | 记录 Watch 端采集帧、提交帧、确认帧的差值曲线；分别测有无 iPhone、AirPods 连接 Mac、BT 键鼠、2.4 GHz Wi-Fi 高负载 | 积压峰值 < 300 ms，且不随时间增长 |
| T5 | `setDesiredConnectionLatency(.low)` 的效果 | A/B 对照 T1 和 T4，同时测耗电 | 延迟、积压、Watch 耗电率 |
| T6 | `IsRunningInput` 对 Codex 是否有效 | 独立小工具轮询目标进程属性，手动开关 Codex 听写 | 开关与属性变化一一对应，时延 < 300 ms |
| T7 | 按段切换输入的耗时与副作用 | 记录切换写入到读回生效的时间；同时开着一个跟随默认输入的会议软件观察影响 | 耗时；是否影响其他应用 |
| T8 | 后台和长时录音 | 放下手腕、熄屏、回到表盘各 3 分钟；连续 30 分钟 | 零缺帧；Watch 耗电百分比；无 A5 类队列溢出 |
| T9 | 异常收尾 | 录音中分别：关闭 Mac 蓝牙、强制退出 Watch App、强制退出 Mac App、合上 Mac 盖子、切换输入、切换前台应用 | 每种情况下，Codex 最终状态、输入设备最终状态、是否需要人工介入 |
| T10 | 长时间未使用后恢复 | Watch App 挂起 10 分钟、1 小时后打开并开始 | 点击到可以讲话的时间 |
| T11 | 系统听写作为通用目标 | 把系统听写的麦克风选为 BlackHole 或 AuMic，用同一组测试句与 Codex 对比 | 字词准确率、术语、可用性 |

---

## 附：主要依据

- 代码：本仓库各文件，行号见正文。
- 项目记录：`docs/STATUS.md`、`docs/acceptance/BLE.md`、`docs/acceptance/WIFI.md`、`docs/reviews/ARCHITECTURE-2026-11-28.md`、`docs/research/*.md`。
- Apple：[TN3135 watchOS 低层网络](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)、[setDesiredConnectionLatency](https://developer.apple.com/documentation/corebluetooth/cbperipheralmanager/setdesiredconnectionlatency(_:for:))、[openL2CAPChannel](https://developer.apple.com/documentation/corebluetooth/cbperipheral/openl2capchannel(_:))、[kAudioProcessPropertyIsRunningInput](https://developer.apple.com/documentation/coreaudio/kaudioprocesspropertyisrunninginput)、[Audio Server Driver Plug-in](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in)。
- 开源：[BlackHole（GPL-3.0）](https://github.com/ExistentialAudio/BlackHole)、[libASPL（MIT）](https://github.com/gavv/libASPL)、[roc-vad（MPL-2.0）](https://github.com/roc-streaming/roc-vad)。
- 许可证部分是技术层面的理解，不构成法律意见。
