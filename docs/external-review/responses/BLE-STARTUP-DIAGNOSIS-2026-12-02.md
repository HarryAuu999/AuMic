# AuMic 蓝牙启动与 Mac 输入切换延迟 · 诊断回复

日期：2026-12-02
对应问题：[BLE-STARTUP-DIAGNOSIS-PROMPT](../questions/BLE-STARTUP-DIAGNOSIS-PROMPT.md)

**实际读到的源码版本**：GitHub `main` 的 `e8c7b12`。它与 prompt 指定的 `822fa36` 在 `Sources/` 和 `AuMic Watch App/` 下没有差异（`git diff --stat 822fa36 e8c7b12` 在这两个目录为空），以下行号都按这个版本标注。Mac 0.4.27 / Watch build 31 的本地改动，例如缓存直连、500 ms 预算、`BLEAudioReceiver.swift`、低连接延迟请求，我**没有看到源码**。涉及这些改动的结论只根据 prompt 的描述和实测数据得出，需要补看的文件列在第 6 节。

本次只做阅读和分析，没有修改代码，也没有做真机测试。每条结论都标了来源：

- **【代码】**：读代码能直接确认。
- **【数据】**：由 prompt 给出的实测数据直接推出。
- **【文档】**：以 Apple 官方资料为依据。
- **【推断】**：按原理推断，还没有证据。
- **【待测】**：只能靠真机打点确认。

---

## 0. 结论与优先级

1. **缓存直连在现有数据下几乎没有收益，反而带来约 0.6 秒的固定惩罚。**【数据】
   - 扫描本身只用 26–40 ms。
   - 直连省不掉建连：扫描路径从找到 Mac 到 `didConnect` 用 511–543 ms，而直连那次在 512 ms 超时时**已经过了 `didConnect`**，卡在服务发现阶段。
   - 500 ms 预算同时覆盖了建连和服务发现，而健康连接这两步合计约 1.1–1.2 s。所以这个预算一定会砍掉健康连接，起不到过滤坏连接的作用。
   - 回退那次的传输就绪为 2.149 s，正常扫描为 1.53–1.58 s，差值约 0.6 s，几乎等于被丢弃的那次连接所花的时间。
   - **立即可做**：把预算收窄到“到 `didConnect` 为止”，连上之后不再因预算中止；或者直接去掉缓存直连，只保留扫描。
2. **点击后的关键路径里，约 1.1 s 是“建连约 0.5 s + 服务发现约 0.6 s”。**【数据】只调整缓存和扫描策略消除不了这部分，只有把物理连接移到点击之前才行：手表 App 前台预连接，或前台连续录音之间复用连接。我的**估算**是，传输就绪可以从约 1.55 s 降到约 0.1–0.3 s（第 3 节）。这是本轮收益最大的方向。
3. **传输就绪之后的约 0.6 s 里，有一部分是串行等待，可以和建连并行。**【代码】在 `822fa36` 中，`RecorderModel.swift:145` 先 `await sender.connect()`，然后在 `:152-153` 才 `setCategory`/`activate`，`:167` 才启动引擎。Wi-Fi 路径已经把麦克风激活和健康检查并行了，BLE 也应该这样做。**估算**收益约 0.1–0.3 s，修改范围很小。
4. **Mac 接受会话的耗时目前包含了不必要的工作。**【代码】开始请求的写回执（`BLEExperimentView.swift:75-81`）要等 `begin()` → `server.beginBLE()` → `createSession` → `store.create` 全部同步完成。这一串包括：新建 WAV 文件、**为本段新建并启动一个 `AVAudioEngine`、绑定 BlackHole**（`LivePCMOutput.swift:40-55`）、写 JSON 快照和事件文件，以及 `publish()` 再写两份 JSON 并查询 Core Audio（`HTTPServer.swift:129-145`）。这些都应该在进入收音模式时预先准备，或移出回执路径。
5. **对比口径需要统一。**【数据】Wi-Fi 在不等 Mac 确认的情况下就显示“可以讲话”，BLE 则要等首批确认。如果都按“Mac 已确认首批音频”计算，Wi-Fi 约为 1.082 + 0.422 ≈ **1.50 s**，BLE 约 **2.10–2.16 s**，真实差距约 0.6 s，而不是约 1.05 s。两条链路都没有判断 Codex 是否已经开始读麦。
6. **Mac 端切换输入的成本，原理上可以不进入手表的关键路径。**【推断】写默认输入本身是一次 Core Audio 属性写入。真正需要等待的是“切换已生效”和“Codex 打开的是 BlackHole”。正确做法是在收到开始请求后立即回执，切换输入与手表开麦并行进行，只用“切换已确认”来控制**开始快捷键的发送**。早期 3.322 s 那次样本的传输就绪多出约 1.1 s，我怀疑是因为切换输入被放进了开始回执路径，但目前没有源码可以确认【待测】。
7. **配对（bonding）可能同时解决三个问题。**【推断，待测】Mac 的 BLE 私有地址会轮换，未配对时手表无法解析，缓存的设备标识可能失效。配对后可以获得稳定标识、链路加密，还**可能**让系统缓存 GATT，从而缩短重连后的服务发现。这三点都要实测。

**优先级**：

| 顺序 | 事项 | 代价 | 依据 |
|---|---|---|---|
| P0-1 | Mac 打点和 HCI 抓包，先把 0.5 s 建连和 0.6 s 服务发现拆清楚（第 1 节） | 约 1 天 | 决定 P1 收益的上限 |
| P0-2 | 修正或去掉缓存直连预算 | 很小 | 结论 1，数据已能确认 |
| P0-3 | BLE 路径的麦克风准备与建连并行；Mac 进入模式时预启动输出引擎，把建会话的磁盘写入移出回执路径 | 小 | 结论 3、4 |
| P1 | **前台连接复用加预连接**（最小原型，第 4 节） | 中 | 结论 2，收益最大 |
| P2 | 配对加密实验（同时验证标识稳定性和 GATT 缓存） | 中 | 结论 7 |
| P2 | 是否恢复按段切换输入，等第 2 节的 A/B 数据再决定 | — | 结论 6 |

---

## 1. 问题 1：按真实耗时定位

### 1.1 现有数据能说明什么

| 段落（手表时钟） | 实测 | 现有数据能确认的 | 只能推断、需要打点的 |
|---|---:|---|---|
| 点击 → 扫描开始 | 约 50 ms（1.577 减去其余各段之和，粗算） | `822fa36` 每段都新建 `CBCentralManager`（`BLEAudioSender.swift:43`），要等 `poweredOn` 才开始扫描（`:136`） | 新版是否还这样做 |
| 扫描 → 找到 Mac | 26–40 ms | 这一段很快，不是瓶颈 | 这么快可能是因为系统有缓存的广播结果，不代表 Mac 广播间隔短（见 1.2） |
| 找到 → `didConnect` | 511–543 ms | 直连路径也在 512 ms 内过了 `didConnect`，说明直连没有让建连变快 | 时间花在“等到下一个广播并发起连接”，还是花在连接建立后系统自己的链路过程 |
| `didConnect` → 发现服务 | 596–653 ms | `822fa36` 只请求一个服务 UUID（`:153`），一两个 ATT 往返理论上就够 | 是连接间隔大、连接事件丢失，还是系统在这期间做了额外的 ATT 或链路交换 |
| 发现服务 → 开始回执 | 约 330 ms | 包括 3 个 ATT 往返：发现特征（`:170`）、写 CCCD 订阅（`:182`）、带回执写开始请求（`:189`），再加上 Mac 的 `begin()` 处理 | Mac 的处理时间占多少 |
| 传输就绪 → 可以讲话 | 570–596 ms | 包括麦克风激活、引擎启动、本地满 200 ms（`RecorderModel.swift:194`），以及等 Mac 第一次 `.progress`：Mac 每 1600 帧（100 ms）才通知一次（`BLEExperimentView.swift:129-132`），手表凑够一个最大写入长度（约 62 ms）才发包（`BLEAudioSender.swift:117`） | 麦克风激活和引擎启动各占多少 |

### 1.2 为什么建连和服务发现各要约半秒

在没有抓包数据的情况下，下面三类解释都无法排除。我按“能否用 Mac 单边证据区分”排列：

1. **等待广播**【推断】。中央设备调用 `connect` 后，要等到外设的下一个广播事件才能发出连接请求。如果 Mac 实际的广播间隔有几百毫秒，就会表现为约 500 ms 的建连时间。扫描只用 30 ms，看起来与此矛盾，但系统可能交付了此前已缓存的发现结果。Apple 在[配件设计指南](https://developer.apple.com/accessories/Accessory-Design-Guidelines.pdf)中给配件的建议是：先用 20 ms 间隔广播至少 30 秒，之后改用一组更长的间隔（152.5 ms 到 1285 ms 不等）。这是对配件的要求，**macOS 中 `CBPeripheralManager` 实际用的广播间隔没有公开**，需要实测。
2. **连接后的系统过程**【推断】。链路层建立后，watchOS 可能先完成特征交换、MTU 或数据长度协商，甚至读取 Mac 的 GAP/GATT 服务，然后才回调 `didConnect` 或交付服务发现结果。手表同时和 iPhone 保持连接，Wi-Fi 和蓝牙又共享射频，连接事件可能被排挤或丢失。
3. **连接间隔偏大**【推断】。服务发现的耗时大约等于“ATT 往返次数 × 连接间隔”。如果间隔是几十毫秒，一两个往返不应该用到 600 ms，所以更可能是往返次数比预期多，或者连接事件丢失较多。Mac 调用 `setDesiredConnectionLatency(.low)` 的时机是在接受开始请求之后（按 prompt 的描述），**这时服务发现已经结束，所以对发现阶段不起作用**【文档 + 推断】：只有中央设备订阅或写入之后，外设管理器才拿得到 `CBCentral` 对象，见 [setDesiredConnectionLatency](https://developer.apple.com/documentation/corebluetooth/cbperipheralmanager/setdesiredconnectionlatency(_:for:))。

### 1.3 用 Mac 单边证据拆分的方法（不需要专门的嗅探硬件）

1. 在 Mac 上安装 Bluetooth 日志描述文件，用 PacketLogger（Additional Tools for Xcode 中提供）抓取 **Mac 本机的 HCI**。参考 [Apple 日志与描述文件](https://developer.apple.com/bug-reporting/profiles-and-logs/)。需要读取的事件如下：
   - `LE Connection Complete` / `LE Enhanced Connection Complete`：给出连接建立时刻，以及**初始连接间隔、从设备延迟、监督超时**。连接间隔不需要猜，直接从这里读。
   - `LE Connection Update Complete`：低延迟请求是否生效、在什么时候生效。
   - 手表发来的 ATT 请求序列和时间戳，例如 `Find By Type Value`、`Read By Group Type`、`Read By Type`、写 CCCD、`Write Request`（开始请求），以及 Mac 的 `Write Response`。
   - 链路层控制过程，例如特征交换、版本、数据长度、MTU，以及是否出现加密或配对尝试。
2. **对齐两台设备的时钟**：Mac 收到开始请求的 `Write Request` 时刻，对应手表调用 `writeValue` 的时刻；手表的 `didWriteValueFor` 对应 Mac 的 `Write Response` 再加一个连接间隔左右。用这一对锚点把手表时钟对齐到 Mac 时钟，误差在一个连接间隔以内。
3. 拆分后可以得到的判断：
   - 手表 `didConnect` 之前，Mac 很早就出现了 `Connection Complete` → 时间花在连接后的系统过程上，属于解释 2。
   - `Connection Complete` 本身就很晚 → 时间花在等待广播或发起连接上，属于解释 1。再用另一台设备测 Mac 的广播间隔（例如 iPhone 上的 nRF Connect 会显示两次广播的间隔），或者让手表在前台用 `CBCentralManagerScanOptionAllowDuplicatesKey` 扫描 10 秒，统计广播到达的间隔。
   - 服务发现期间 ATT 往返次数很多 → 系统读取了额外的数据库内容；往返次数少但间隔很长 → 属于连接间隔或连接事件丢失的问题。
4. **Mac 接受会话的耗时**：在 `didReceiveWrite`（开始请求）进入时和 `respond` 之前各打一个 signpost（见第 2 节的打点表），两者之差就是 Mac 的处理时间。从 330 ms 中减去这部分，剩下的是 3 个 ATT 往返。
5. **手表等待首包确认**：手表记录首次 `pump` 写出音频的时刻和第一次收到 `.progress` 的时刻，Mac 记录首个音频包到达的时刻和发出 `.progress` 的时刻。这样可以分出麦克风启动、凑满一包、空中传输、Mac 凑满 1600 帧通知门槛这几段。

### 1.4 500 ms 直连预算

- **它覆盖了不该放在一起的步骤。**【数据】预算从直连开始，到服务发现之后才算完成。健康情况下，光建连加服务发现就要约 1.1–1.2 s，500 ms 的预算必然会砍掉正常连接。回退那次的超时恰好发生在服务发现阶段，正好符合这个推断。
- **直连本身也没有带来收益。**【数据】它能省掉的只有扫描，而扫描只需 30 ms 左右；建连并没有因此变快。
- **验证方法**：做一个诊断构建，对每次直连记录“发起连接 → `didConnect` → 发现服务 → 可用”的各个时刻，**到达预算时只记录，不中止**，最长观察 3 s。统计：
  - (a) 3 s 内一直没有 `didConnect` 的比例，这才是真正的坏连接，原因可能是标识过期或 Mac 不在附近；
  - (b) 连接成功的各阶段耗时分布。
  如果 (a) 接近 0，而 (b) 的中位数接近 1.1 s，就说明这个预算一直在砍可用连接。
- **建议**：
  - 预算只覆盖“发起连接到 `didConnect`”，可以设为 700–1000 ms，具体按 (a) 的分布确定；连上之后不再计时，只受整体超时约束。
  - 更简单的做法是**让直连和扫描同时进行**：`retrievePeripherals` 得到的连接请求和扫描并行，谁先连上就用谁，另一个取消。
  - 还可以试一试 [`retrieveConnectedPeripherals(withServices:)`](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/retrieveconnectedperipherals(withservices:))【待测】：如果手表和 Mac 因为同一 Apple 账户的连续互通功能，在系统层面已经存在 BLE 连接，App 层建连可能会很快。
- **标识可能失效**【推断】：Mac 使用可解析的私有地址，并会定期轮换。未配对时，手表无法解析新地址，所以 `retrievePeripherals` 返回的缓存标识可能过期，导致连接请求一直等不到。这说明“直连失败”的根本原因可能是没有配对，而不是预算长短（见结论 7）。

---

## 2. 问题 2：Mac 切换输入的额外等待

### 2.1 打点方案（全部使用同一台 Mac 的单调时钟）

使用 [`OSSignposter`](https://developer.apple.com/documentation/os/ossignposter) 的区间和事件，在 Instruments 的 os_signpost 视图中查看，或者导出为 JSONL。所有时刻都用 `ContinuousClock` 或 `mach_continuous_time`。

| 标记 | 位置（`822fa36`，新版对应处） | 含义 |
|---|---|---|
| M0 | `BLEExperimentView.swift:75` 收到开始请求的写入 | 会话请求到达 |
| M1 / M1' | `InputMode.prepare` 第 19 行前后 | 写恢复记录的耗时 |
| M2 | `InputDevices.select` 第 40 行调用前 | 发起默认输入写入 |
| M3 | 用 `AudioObjectAddPropertyListenerBlock` 监听 `kAudioHardwarePropertyDefaultInputDevice`，回调中值为 BlackHole 时 | **系统通知切换生效**，比第 22 行的读回更能反映实际状态 |
| M4 | `InputMode.prepare` 第 22 行读回成功 | 读回确认 |
| M5 / M5' | `LivePCMOutput.init` 第 40 行到第 53 行 `engine.start()` 之后；另外监听 BlackHole 的 `kAudioDevicePropertyDeviceIsRunning` | 输出引擎准备好、设备开始运行 |
| M6 | `BLEExperimentView.swift:79` 的 `respond` 之前 | Mac 接受会话、发出回执 |
| M7 | 收到首个有效 PCM，即 `BLEAudioRecording.swift:127` | 首包到达 |
| M8 | `DictationShortcut.postToggle` 中两次 `post` 之后（`DictationShortcut.swift:48-49`） | 快捷键已发出 |
| M9 | 监听 Codex 进程对象的 `kAudioProcessPropertyIsRunningInput` 变为 true（进程对象由 `kAudioHardwarePropertyProcessObjectList` 加 `kAudioProcessPropertyBundleID` 找到） | **Codex 真正开始读麦** |
| M10 | 监听 BlackHole 的 `kAudioDevicePropertyDeviceIsRunningSomewhere` 变为 true | 有客户端在读 BlackHole（作为 M9 的旁证） |
| M11 | `LivePCMOutput.startIfReady` 中 `player.play()`（`:98`） | 开始向 BlackHole 送音 |
| 进入模式 | `HTTPServer.prepare`（`:49`）从入口到 `publish` 结束；内部分为 `mode.prepare`、`bluetooth.start`、广播开始的回调 | 首次进入模式的总耗时 |

需要输出的区间：M1'−M1（写恢复记录）、M3−M2（切换生效）、M4−M2（切换并读回）、M5'−M0（输出准备）、M6−M0（Mac 接受耗时）、M9−M8（**Codex 启动听写的耗时**）、M11−M9（Codex 开始读麦时还要等多久才送音；负值说明开头会丢）。

### 2.2 两种模式在相同 BLE 条件下的 A/B 对比

- **固定 BLE 策略**：两组都强制走扫描路径，或者在实现连接复用之后都走已复用的连接。不能让一组碰上缓存回退、另一组没碰上。
- **交替进行**：A（进入模式时切一次）和 B（每段开始自动切）按 ABAB 交替，每组至少 20 段，同一 Codex 草稿，同一位置，同一时段。
- **两组都要报告**：
  - 手表点击到传输就绪、到可以讲话的耗时（手表时钟）；
  - M6−M0、M3−M2、M9−M8、M11−M9（Mac 时钟）；
  - 中位数和 P95，以及失败次数。
- **另加一组 B'**：每段自动切换，但开始回执不等切换完成（见 2.3）。这一组用来验证“切换不进入关键路径”这个设计。
- **原输入为蓝牙耳机（HFP）时单独测试**【推断】：把 AirPods 等耳机从“麦克风模式”切走或切回，会触发 A2DP/HFP 配置切换，可能需要秒级时间，期间输出音频可能中断，还会占用 Mac 的蓝牙射频，从而影响 BLE 吞吐。如果用户常用蓝牙耳机，按段切换的代价会明显高于按模式切换。

### 2.3 哪些步骤可以提前，哪些可以并行，哪些必须等待

```text
进入模式（可提前，全部离开每段关键路径）:
  开始广播 · 解析 BlackHole 设备 ID · 检查快捷键权限 · 查找 Codex 进程
  · 启动常驻输出引擎并绑定 BlackHole（持续送静音）   ← 去掉 LivePCMOutput 每段新建
  · [A 模式] 写恢复记录 → 切换输入 → 等 M3 确认

每段（B 模式）:
  M0 收到开始请求 ─┬─ 立即回执（只做校验和内存中的会话分配，磁盘写入异步进行）  → 手表开麦
                  └─ 并行: 写恢复记录 → 切换 → 等 M3
  首包到达 M7  ──── 等待 [M3 已确认]  → 发开始快捷键 M8      ← 必须串行：否则 Codex 可能打开内置麦
  M8 ──── 等待 M9（Codex 开始读麦，设置超时）
  送音闸门：M9 已到 且 缓冲 ≥ 最小抖动缓冲  → M11 开始播放   ← 代替“固定 1 s 预缓冲”，保住开头
  停止：排空 → 发结束快捷键 → 等 IsRunningInput 变为 false → [B 模式] 恢复输入
```

- 在 B 模式下，“恢复记录、切换、确认”这一串和手表开麦（约 0.3–0.6 s）并行。**只要它比开麦快，就不会让手表的等待时间增加**【推断，用 B' 组验证】。
- 恢复输入会增加收尾时间，而且必须等 Codex 停止读麦之后再进行。
- 必须串行的步骤只有三处：切换确认 → 开始快捷键；Codex 开始读麦 → 开始送音；Codex 停止读麦 → 恢复输入。

### 2.4 防止 BlackHole 路由失效，防止覆盖用户手动切换

- **默认输入监听**：Mac 自己写入时，记录下目标值和时间。之后若出现**指向其他设备的变化，且不是自己写的**，就判定用户已接管：清除恢复记录（之后不再切回），本段不再发送开始快捷键，并在手表和 Mac 上提示。现有 `InputMode.restore` “只在当前仍是 BlackHole 时才恢复”的规则保持不变。
- **设备在线监听**：监听 `kAudioHardwarePropertyDevices` 以及 BlackHole 的 `kAudioDevicePropertyDeviceIsAlive`。设备消失时立即让本段失败，不要等 `validateDevice` 的 250 ms 轮询（`LivePCMOutput.swift:60-64`）。
- **常驻输出引擎**：监听 `AVAudioEngineConfigurationChange`，需要时重建并重新绑定 BlackHole；每次发送开始快捷键前，确认引擎在运行，并且当前设备就是 BlackHole。
- **开始快捷键的门槛**：默认输入为 BlackHole，且输出引擎有效。这与现有 `DictationShortcut.swift:41` 的检查一致。**结束快捷键不应该检查输入**，否则用户中途改了输入，Codex 就停不下来（我在上一份评审 A6 已指出）。

---

## 3. 问题 3：三条路线比较

基线：从点击到传输就绪约 1.55 s，到可以讲话约 2.13 s（两次扫描样本的平均）。“收益”一栏都是**估算**，依据是第 1 节的阶段拆分，需要用第 4 节的验收表核实。

| | ① 调整扫描/直连策略 | ② 手表 App 前台预连接 | ③ 前台跨录音复用连接 |
|---|---|---|---|
| 移出关键路径的步骤 | 回退时浪费的约 0.6 s；可选：开始请求与订阅流水线化，省约一个 ATT 往返 | 扫描、建连、服务发现、特征发现、订阅，约 1.2 s；能否全部移出，取决于打开 App 到点击之间的时间是否够 | 从第 2 段起，同上，约 1.2 s |
| 点击后仍需的步骤 | 全部建连流程 | 开始请求往返、Mac 接受、开麦、首包确认 | 同② |
| 预期传输就绪（估算） | 正常 1.5 s 左右，回退时从 2.15 s 降到约 1.55 s | **约 0.1–0.3 s**（预连接已完成时） | 第 2 段起约 0.1–0.3 s |
| 预期可以讲话（估算，含 P0-3 并行开麦） | 约 1.6–1.9 s | 约 0.4–0.7 s | 第 2 段起约 0.4–0.7 s |
| 修改位置 | 新版 `BLEAudioSender` 的直连和超时逻辑；`822fa36` 对应 `:42-49`、`:136-148` | 发送端拆成“链路”和“会话”两层；`ContentView` 的 `scenePhase` 变为 `.active` 时建立链路；Mac 接收端允许已订阅但空闲的连接存在 | 与②相同的两层结构；去掉每段结束时的断开（`RecorderModel.swift:235`、`:317`、`:339`）；下行通知带会话号 |
| 实现成本 | 很小 | 中（与③共用约八成） | 中 |
| 失败回退 | 维持现有的扫描路径 | 预连接失效时，开始请求等不到回执，约 0.5–1 s 内超时后断开，再走完整建连 | 同②；下一段开始前先检查 `peripheral.state == .connected` |
| 耗电风险 | 无新增 | 【推断】前台时屏幕本来就亮着，空闲连接只在每个连接间隔做一次空包交换，增量应该较小；**需实测**。空闲时可以由 Mac 请求 `setDesiredConnectionLatency(.high)` 降低功耗，录音前再改回 `.low`，参数切换的生效时间需测量 | 与②相同；另外要决定 App 退到后台后保留连接多久 |
| 放腕 / 退回表盘 / 再次抬腕 | 不受影响 | 退到后台、没有录音时，App 会被挂起。【文档】watchOS 9 起系统**可能**为挂起的 App 保留连接，但 App 不处理回调（参见[后台任务](https://developer.apple.com/documentation/watchkit/using-background-tasks)和本仓库的[后台能力核查](../../research/watch-background-feasibility-2026-11-28.md)）。抬腕回来后先检查连接状态，已断开就重连；重连期间提示“正在连接”。 | 同② |
| 主要风险 | 低 | Mac 不在附近时，前台持续重试会耗电，需要退避，例如 1 s、2 s、5 s，然后停止 | 晚到的通知被当成新会话的，必须用会话号隔离 |

**补充：只在 Mac 菜单栏进入收音模式，能提前完成什么？**

- **能做到**：开始广播；解析设备；检查权限；**启动常驻输出引擎并绑定 BlackHole**；查找 Codex 进程；在 A 模式下切换输入并确认。这些都可以从每段的关键路径中移出，或者至少移出开始回执路径（结论 4）。
- **做不到**：在“Mac 广播、手表主动连接”的结构下，**外设不能主动发起连接，也不能唤醒手表 App**。只有手表 App 处于前台运行（或在录音的后台状态）时，它才会扫描和建连。Mac 能做的只是让广播更容易被发现。是否可以通过停止再重新开始广播，让系统回到快速广播间隔，目前没有公开资料，需要用 1.3 节的广播间隔测量法验证。
- **把角色反过来**（手表当外设，Mac 当中央）：Mac 可以在手表 App 打开、开始广播的那一刻立即发起连接，但前提同样是手表 App 在前台。效果和②相当，改动却很大，**不建议**。

**推荐**：先做①的预算修正，代价很小、收益确定。最小原型选择②+③合并实现：两者共用“链路和会话分离”这一结构，③是最直接的子集。

---

## 4. 问题 4：最小原型与验收表

### 4.1 最小变更：链路与会话分离

**手表端：两个状态机，只通过一个接口交互。**

```text
BLELink（物理连接，每个 App 进程最多一个）
  idle ──ensureReady()──▶ powering ─▶ connecting(direct ∥ scan) ─▶ discovering ─▶ subscribing ─▶ ready
   ▲                                                                                              │
   └────── didDisconnect / didFailToConnect / 开始请求超时 / Mac 不在附近（退避后）◀────────────┘
  - ensureReady() 的触发时机：scenePhase 变为 .active；点击“开始采集”（如果尚未 ready）
  - 进入 background 且没有会话时，开始保留计时（例如 60 s，按耗电数据调整），到期后断开
  - 只在 discovering 之前设置“直连预算”；连接成功后不再因预算中止
  - 订阅完成后不等待 didUpdateNotificationState，直接写开始请求（ATT 按顺序执行），可以省一个往返【待测】

BLESession（一段录音，只在 link == ready 时创建）
  beginSent(sid) ─回执─▶ streaming ─stop─▶ draining ─complete(sid)─▶ done
        │                    │                              │
        └── 回执超时 → link.reset() → 本段失败或自动重试一次（仅限回执还没收到时）
        └── 取消 → 发送 .abort(sid) → done
        └── didDisconnect → 本段失败，链路回到 idle（下一段重新建连）
```

- **会话号**：手表为每段生成一个 `sid`（1 字节递增即可），写在开始请求的载荷里。Mac 的 `.progress`、`.complete`、`.failed` 通知都带上 `sid`，手表**丢弃与当前会话不一致的通知**。这样，上一段晚到的 `complete` 或 `failed` 不会影响新一段。
- **上行不需要会话号**：同一连接上的写入是有序的，上一段的音频一定在新开始请求之前到达 Mac。Mac 在新开始请求到达时，如果上一段还没结束，就按现有规则拒绝。
- **晚到的回执**：开始请求用带回执的写入，同一时刻只允许一个请求在途。超时后**不要在同一连接上重发**，而是直接 `link.reset()`，避免 Mac 端出现两个会话。这与 prompt 所说的“开始请求发出后不重试”的原则一致。
- **下一段启动**：必须等上一段 `done`。现有流程中，`complete` 要等 Mac 尾音排空后才发出，所以 Mac 端此时已经空闲，可以直接写下一段的开始请求。
- **短暂离开前台后恢复**：回到 `.active` 时调用 `ensureReady()`：如果 `peripheral.state == .connected`，并且服务和特征对象仍然有效（同一连接内不需要重新发现），就直接进入 `ready`；否则重新建连。录音进行中退到后台时，因为音频后台模式的缘故，App 仍在运行，链路不受影响。

**Mac 端（新版 `BLEAudioReceiver.swift`，`822fa36` 中对应 `BLEExperimentView.swift`）：**

- 允许中央设备订阅后长时间空闲，并且在同一订阅下多次开始录音。`clearTransfer` 之后，订阅和 `sender` 关系仍然保留，只有 `didUnsubscribe` 时才清除。
- 在 `didSubscribeTo` 时就请求低连接延迟，这是外设能拿到 `CBCentral` 的最早时机。空闲功耗不理想时，再改为空闲时 `.high`、开始时 `.low`，并测量参数切换的生效时间。
- 开始回执路径只做内存分配：输出引擎使用常驻实例，WAV、JSON、事件文件的写入改为异步。
- 新增 `.abort(sid)` 消息，Mac 按正常的失败收尾处理。

### 4.2 验收表（同一环境、同一套版本，A/B 交替进行）

**场景**（每个场景下，“现行”和“原型”各做至少 20 次，交替进行）：

| # | 场景 | 操作 |
|---|---|---|
| S1 | 冷启动 | App 已被系统终止 → 从表盘打开 → 立即点击开始 |
| S2 | 刚打开 App | 打开 App，等 1 s 和 3 s 两档，再点击开始（用来衡量预连接能覆盖多少） |
| S3 | 连续短录音 | 5 段，每段 3 s，间隔 2 s |
| S4 | 放腕后回来 | 一段录完 → 放腕 30 s、2 min、5 min → 抬腕 → 点击开始 |
| S5 | Mac 不在附近 | 关闭 Mac 蓝牙，或者走到连接范围外 → 点击开始 |
| S6 | 录音中断 | 录音中分别：关闭 Mac 蓝牙；强制退出手表 App；强制退出 Mac App |
| S7 | 正常尾音 | 用固定句子“开始测试……编号七八九，结束”，说完立即点击停止 |
| S8 | Wi-Fi 基线 | 与 S2、S3 同条件，确认 Wi-Fi 链路没有回退 |

**指标**：

| 指标 | 来源 | 报告方式 | 判定 |
|---|---|---|---|
| Mac 进入模式耗时 | Mac signpost（2.1 的“进入模式”项） | 中位数和 P95 | 记录即可 |
| 点击 → 传输就绪 | 手表时钟 | 中位数和 P95 | 原型在 S2（3 s 档）、S3、S4（30 s 档）明显下降 |
| 点击 → 可以讲话 | 手表时钟；另外记录 Mac 的 M9−M8 | 中位数和 P95 | 同上；并且“可以讲话”早于 Codex 开始读麦的比例应为 0，或者已经由送音闸门兜底 |
| 失败率 | 两端日志 | 失败次数和原因分类 | 原型不高于现行；S5 能在可预期的时间内明确失败，并且不会触发 Codex |
| 首尾完整 | WAV 帧数核对；Codex 草稿是否包含“开始”和“七八九” | 通过比例 | 100% |
| 停录收尾 | 点击停止 → `complete`（手表）；排空 → 结束快捷键 → 停止读麦（Mac） | 中位数和 P95 | 不劣于现行 |
| 晚到通知或重复会话 | Mac 会话列表；手表丢弃的通知计数 | 次数 | 不出现重复会话 |
| 耗电 | 手表 `WKInterfaceDevice.batteryLevel` 每 5 min 记录一次 | 每小时下降百分比 | 预连接开启和关闭各测 1 h（屏幕和使用频率一致），比较差值 |

**声音到达 BlackHole 和 Codex 的稳态延迟**：

- **到 BlackHole**：用只依赖 Mac 单一时钟的咔嗒声法。Mac 从扬声器在 t0 播放一个短促的咔嗒声，手表放在固定距离处采集，经链路送到 BlackHole；Mac 同时录制 BlackHole 输入，检测到咔嗒声的时刻为 t1。t1 − t0 即为结果，每种配置测 30 次以上。
- **到 Codex 波形**：用 60 fps 屏幕录制，同时录下 Mac 播放的咔嗒声，逐帧数出“咔嗒声出现”到“Codex 波形变化”之间的时间。这只能作为参考，精度约 ±17 ms，加上 Codex 自身的渲染延迟。
- Codex 读麦的启停时间用 M8、M9 测，不需要依赖屏幕录制。

---

## 5. 主要 Apple 资料

- [retrievePeripherals(withIdentifiers:)](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/retrieveperipherals(withidentifiers:))、[retrieveConnectedPeripherals(withServices:)](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/retrieveconnectedperipherals(withservices:))（watchOS 2+）
- [CBConnectPeripheralOptionEnableAutoReconnect](https://developer.apple.com/documentation/corebluetooth/cbconnectperipheraloptionenableautoreconnect)（watchOS 10+，链路断开后由系统自动重连，适合复用方案作为兜底；对挂起中 App 的行为需实测）
- [setDesiredConnectionLatency(_:for:)](https://developer.apple.com/documentation/corebluetooth/cbperipheralmanager/setdesiredconnectionlatency(_:for:))
- [CBAttributePermissions.writeEncryptionRequired](https://developer.apple.com/documentation/corebluetooth/cbattributepermissions/writeencryptionrequired)（用于配对实验）
- [Accessory Design Guidelines（蓝牙广播间隔与连接参数）](https://developer.apple.com/accessories/Accessory-Design-Guidelines.pdf)
- [Bluetooth 日志描述文件与 PacketLogger](https://developer.apple.com/bug-reporting/profiles-and-logs/)
- [OSSignposter](https://developer.apple.com/documentation/os/ossignposter)
- [kAudioHardwarePropertyDefaultInputDevice](https://developer.apple.com/documentation/coreaudio/kaudiohardwarepropertydefaultinputdevice)、[kAudioProcessPropertyIsRunningInput](https://developer.apple.com/documentation/coreaudio/kaudioprocesspropertyisrunninginput)
- [watchOS 后台任务（蓝牙后台规则）](https://developer.apple.com/documentation/watchkit/using-background-tasks)

## 6. 需要补看的新版文件与日志字段

公开提交中看不到以下内容。请补充其中任意一部分，以便把第 1、4 节的推断变成确认：

1. Watch build 31 的 `BLEAudioSender.swift` 和 `RecorderModel.swift`：直连和扫描的切换逻辑；500 ms 预算从哪里开始、到哪里结束；“60 秒内直接扫描”的实现；每段结束时是否主动断开；麦克风激活是否仍在传输就绪之后。
2. Mac 0.4.27 的 `BLEAudioReceiver.swift`：`setDesiredConnectionLatency` 的调用位置；开始请求处理与回执之间做了哪些同步工作；`.progress` 的通知门槛。
3. Mac 0.4.24 中按段切换输入的实现：切换输入、写恢复记录、等待确认是否在开始回执之前完成。这一点可以解释早期样本传输就绪多出的约 1.1 s。
4. 手表诊断 JSONL 的字段：每个连接阶段的时间戳、直连还是扫描、失败所处阶段、首次写出音频的时刻、首次收到 `.progress` 的时刻、可以讲话的时刻。
5. `docs/acceptance/BLE.md` 中 0.4.27 / build 31 的同版本启动对照原始记录（公开的 `main` 中还没有这一节）。
6. 如果方便，在 Mac 上用 PacketLogger 抓取一次扫描路径和一次直连路径的完整建连过程，配合 1.3 节分析。
