# GoldMic · 本机试用

Apple Silicon 本地开发版 1.3 (13)。设备显示名 GoldMic，沿用原型 UID `com.aumic.lab.duplex.v1`，仅可作为默认输入，不可作为默认输出和系统提示音设备。驱动独立实现，临时签名。其他应用也可向虚拟输出写入，未做写入方鉴权。

Mac 0.4.45 (49) 在主窗口和菜单栏共用「虚拟麦克风」。首次启动若未手工配置 UID、没有保存的选择且 GoldMic 双向流与默认输入资格有效，优先选 GoldMic。收音模式关闭时仅保存选择，开启时先验证目标、恢复原输入再绑定新设备，无需重连手表。上一次选择成功才记忆。录音、尾音与听写未收尾时拒绝切换。若失败先停止本段，必要时恢复原麦克风，再选 BlackHole。自定义输入输出对可从「自定义」选回。

## 本机安装与移出

先确认没有其他音频任务，关闭手表收音并退出 AuMic。征得同意后运行 `bash system-test.sh --keep`。该选项仅在系统回读通过且默认设备未变时保留驱动。卸载前请先选 BlackHole 并关闭收音，确认系统输入已恢复，再按下文移出。保留 BlackHole 不需要重新安装。

## 验证层次

在本目录执行 `make all test`、`bash stage.sh rehearsal`。前者构建插件和独立客户端，加载真实 bundle 的工厂，直接调用驱动接口。后者在 build 下演练复制、签名校验、加载和移出。两者均不需要管理员权限。单独运行 `build/probe` 只读系统枚举，退出 4 表示目标缺席，查询失败另报。沙盒可能禁止 HAL 访问。

**系统验收会影响所有音频应用。** 经协调，在音频空闲时以登录用户运行已实测的 `bash system-test.sh`（macOS 管理员弹窗），或在终端运行 `bash accept.sh --allow-restart`（sudo）。需要本机管理员验证，麦克风权限由系统决定。脚本检查默认设备 UID、空闲状态、目标缺席，再临时安装到 `/Library/Audio/Plug-Ins/HAL/GoldMic.driver`。拒绝覆盖。优先等系统自动发现，必要时才重启 coreaudiod。仅终端版可省略参数禁止重启。不要在通话、听写或播放期间运行。

独立程序 `build/probe test` 只按 UID 选择虚拟设备，并复核名称、虚拟传输类型和双向格式。通过两个 IOProc 分别读、写，同一进程，各自只处理所需方向的缓冲区，整个客户端限时 25 秒。每轮先启动读端，再送半秒双声道余弦，停止写端后继续采集。逐帧校验两声道、过零频率、完整 24000 帧、前后静音和波形误差。销毁两端后以另一频率重开。无录音落盘。只将两轮读回和清理都成功视为系统验收通过。

未指定 --keep 时脚本退出会将候选移到 HAL 目录外的隐藏备份目录，确认设备消失并比较三项默认 UID。异常中断后如目标仍在，运行 `bash stage.sh rollback`，它只移出标识匹配的 GoldMic.driver，保留备份路径。再次运行 `build/probe` 应退出 4。若服务缓存仍在，协调空闲窗口后运行 `sudo /usr/bin/killall -TERM coreaudiod` 并重新检查。不要删除其他驱动。退出 8 表示回退需复核，9 表示默认设备检查未通过，不自动改写设置。

## 实现依据

按 [Apple Audio Server Plug-in](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) 和本机 SDK 的 AudioServerPlugIn.h、AudioHardwareBase.h、AudioHardware.h 实现。固定 48 kHz 双声道交错 Float32。mach_absolute_time 以初始化为原点，按 16384 帧周期向下取整，停启不重置时钟。单一 WriteMix 写入，ReadInput 按输入时间取样。65536 帧环形缓冲用绝对帧号标记，每帧原子发布一对样本，未命中返回零。首个 StartIO 清标记。实时读写不分配、不加锁、不打印、不做 IPC。没有内置音源。未验证长时间漂移、睡眠唤醒、并发客户端压力、分发签名。真表蓝牙原型记录见 [D1.2](D12.md)。

## 2026-12-14 隔离记录（原名 AuMic Lab D1，版本 1.1）

基线 90b8f0daaa0ef3c178c82812f9bbbd5653f1ec9a，增量为本目录未提交文件，主线已有工作区差异未纳入构建。macOS 27.2.1 arm64。可执行文件 SHA-256 为 `991bd1efc7a1ea73e5d9dc888737a0479e882c4e0683dbb9697011750b5b5f3c`。

工厂、设备图、签名、时钟跨周期、写 375 帧与读 480 帧跨环回、重开无旧音均通过。1000 / 1500 Hz 各 24000 帧，首值 0.25，尾值 0.247861 / 0.245196，最大绝对误差小于 8e-9，前后静音 12000 / 84000 帧。删首、删尾、残音负例均被拒绝。独立目录 ASan + UBSan 构建运行通过。安装前系统只读枚举返回缺席，不能由此推断安装后结果。

## 2026-12-14 系统验收 · D1.0、D1.1 通过

同一驱动二进制。第一次安装已由 coreaudiod 加载并激活，独立进程按 UID 查到唯一匹配、输入和输出各一条，格式正确。第一次读写失败，取样见客户端等待 HAL 设置 IOProcStreamUsage，随后启动报错，未获得音频。已移出并复核消失。没有证据单独归因于权限、流方向设置或驱动。

复测运行 `bash system-test.sh`，普通登录会话直接启动独立客户端，不再设置 IOProcStreamUsage。系统管理脚本负责安装、必要的服务重启与退出移出。服务重启后再次枚举通过。两个 IOProc 在同一客户端内分工，读端先开，两轮间停止并销毁两端后重建。每轮读 144000 帧，左右声道一致。

| 实测频率 | 有效帧 / 时长 | 首值 / 尾值 | 前 / 后静音帧 | 最大绝对误差 |
| --- | --- | --- | --- | --- |
| 1000 Hz | 24000 / 500 ms | 0.250000 / 0.247861 | 13824 / 106176 | 7.1e-9 |
| 1500 Hz | 24000 / 500 ms | 0.250000 / 0.245196 | 13824 / 106176 | 7.4e-9 |

前静音包含主动等待，不能当作驱动延迟。写端停供后读端持续采集，后静音 2.212 秒。退出码 0，移出后重启音频服务，系统枚举确认缺席，默认输入、输出和系统声音设备 UID 均与复测前一致。两次移出的备份分别在 /Library/Audio/Plug-Ins/.aumic-disabled.5NEQsQ 和 .aumic-disabled.RcLa73 下，均在 HAL 外。BlackHole 保留。未接入 AuMic 主线或 Watch，未测试听写。

## GoldMic 1.3 与 Mac 49

基线 90b8f0d 及当时未提交源码。GoldMic 可执行文件 SHA-256 `bc5338083f38a4e2dc92b62c7adedb239765eee62ebcee988991d221bfdc2d52`，Mac 可执行文件 SHA-256 `c735a857a1966470528c108a8eadfca83ccc59f27b054c4601e8d9efa608cc3c`。138 项 Swift 测试通过，包括输入恢复、缺失与切换失败回退、录音期间锁定、断开后切回 BlackHole。隔离工厂与输入资格、200 次启停、两客户端及缓冲区绕回复验通过。

安装实测：GoldMic 1.3 留在 /Library/Audio/Plug-Ins/HAL/GoldMic.driver。安装期间一次枚举等待超时，必要的服务重启后确认设备在列，两次读回 1000 / 1500 Hz 均为 24000 帧，默认设备未变。Mac 49 已验签后安装于 ~/Applications/AuMic.app，47 原件保留在 ~/Applications/.AuMic-rollback-tc9uuzh5/AuMic.app，48 隔离候选仍保留。主窗口实测手表收音开启时 GoldMic → BlackHole → GoldMic，关闭恢复进入前输入（本机当时是 BlackHole），再开启选中 GoldMic。两处界面复用 microphonePicker，菜单栏点击交互尚未独立验收。

15:57:38–15:57:45，手表蓝牙 → GoldMic → Codex 听写首轮真机通过。49 版记录首包、reader_confirmed（快捷键后 193 ms）、playback_finished、reader_stopped，用户确认文字完整。系统默认输入及 AuMic 保存选择均为 GoldMic，录音保存关闭，近 15 分钟新增 WAV 为零。单次结果不能用于比较两款驱动的速度或长期可靠性。
