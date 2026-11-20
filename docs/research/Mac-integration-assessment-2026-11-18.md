# AuMic Mac端一体化评估

日期：2026-11-18。只读代码核查与公开资料调研；未安装驱动、改变设备设置、启动录音或要求公司网络下的Watch测试。本文是建议，未改变项目许可证或自动启动新阶段。

## 建议

先把现有BlackHole准备/恢复逻辑产品化，再按GPLv3路线定制AuMic虚拟设备。暂不从零写驱动。M3真机体验待合适环境继续；本轮可提前做原产品化阶段的Mac端工作，不新增M3.5等里程碑。

## 驱动与许可

BlackHole官方FAQ明确允许GPL-3.0应用集成；非GPLv3项目联系另行授权。非盈利不是许可豁免，公开源码也不自动等于满足GPL。选择GPLv3集成发布路线时，保留版权/许可证/变更说明，提供相应源码及构建资料，并核对其他依赖许可。项目当前未发现自己的LICENSE；不能把用户的可能性询问当作已选GPL并直接合入。

集成不是把驱动代码塞进SwiftUI后系统自动认识它。仍有独立的AudioServerPlugIn驱动产物，需要安装、更新、卸载与签名公证安排。可统一交付AuMic安装包和首次启动引导。

官方支持名称、bundle ID、图标、输入/输出及隐藏镜像设备配置。可设计为可见“AuMic Microphone”输入和隐藏的送音端。需分配自己的设备UID及bundle ID，与用户已有BlackHole共存；不能只改显示名称。当前LivePCMOutput与DictationShortcut硬编码BlackHole2ch_UID，接入定制驱动时必须同步改为统一设备配置。隐藏设备查找需按UID解析，不能继续只依赖公开枚举。

替代方向：

| 项目 | 许可/定位 | 对AuMic的判断 |
|---|---|---|
| BlackHole | GPLv3；成熟回环驱动，支持定制 | 已有实际链路验证，GPL路线首选 |
| libASPL | MIT；C++17 AudioServerPlugIn开发库 | 宽松许可证路线首选候选，但仍需开发音频传递、安装和恢复逻辑，不能当即插即用产品 |
| Proxy Audio Device | Unlicense；输出代理与音量控制 | 可参考，功能方向不同，不能直接等同虚拟麦克风 |
| Background Music | 仓库GPL许可；音量管理与系统音频录制 | 功能过大，不建议为单一麦克风整套引入；README仍标alpha |

以上为文档与许可证级筛选，除当前BlackHole外未编译或验证替代驱动。选型前须固定版本并审查随附文件许可。

自研从零的成本最高：除呈现设备，还需采样时钟、持续缓冲、重采样、多个客户端、欠载静音、休眠唤醒、服务重启、升级卸载与多系统兼容验证。libASPL可减少属性/接口样板代码，不能消除这些责任。Apple为虚拟设备提供Audio Server Driver Plug-in示例，不必为此直接上DriverKit或内核扩展。

## 一键准备可行性

已有Tools/AudioProbe/main.cpp的set-input用CoreAudio设置默认输入；scripts/run-codex-input-probe.py曾保存并恢复原输入。证据是M2既有准备/恢复记录，非本轮新测。

建议“进入Watch麦克风模式”：检测驱动→保存当前输入UID→切换输入并确认→检查输出/权限/快捷键配置→启动接收→显示待命。退出模式或准备失败则恢复；恢复只在当前仍是AuMic设置的设备时进行，用户中途主动更换不覆盖。原设备离线要提示，不盲目改用任意设备。保存恢复记录，崩溃后下次启动提供恢复；不能承诺进程被强杀时仍必定执行恢复。

默认输入是全系统设置，可能影响会议软件，不能宣称只影响Codex。目标App若支持独立选源优先用独立选源；不能假定所有App即时跟随默认设备变化。切换应在目标开始录音之前完成，恢复应在尾音及目标录音结束之后，状态不确定时不能悄悄切回物理麦克风。

首次驱动安装/系统权限仍需用户确认，企业设备策略也可能限制。不能承诺首次无提示、静默授权或无需任何管理员操作。日常流程可以明显简化。正式面向他人分发还要开发者签名/公证；当前本地ad-hoc候选不等同正式安装体验。

## 全局快捷键

区分目标软件原生全局听写快捷键与AuMic自己注册的全局快捷键。前者若确为听写，可减少前台焦点依赖；后者只统一AuMic入口，不会自动赋予目标软件后台听写能力。

本机⇧⌘D只在已测输入框上下文确认。官方Voice页面的Voice chat hotkey是语音通话，不可直接替换听写。用户看到的具体设置需以功能名称确认，不预设它一定是听写全局键，也不否认本机存在未列入文档的能力。可先做可配置适配器；实际目标全局键由用户在合适时机手动做不依赖Watch的最小确认。

即使全局键有效，仍要确认落入哪个对话、第二次是停止还是切换、前台变化时是否保持目标、是否能知道ready。全局不等于状态回执。当前每轮显式启用可改进，但不能仅靠无限自动重置toggle计数就宣称可靠；失步必须可见。

## 可立即开工且不依赖Watch的顺序

1. 把输入设备保存/切换/恢复抽成Mac模块，替身验证权限/设备消失/用户改选/退出恢复等路径；正常收音路径不改。
2. Mac主界面改为连接、输入路由、目标联动三个明确状态；一个准备/结束模式入口，保留失败恢复动作。用模拟数据检查界面，不开启公司环境录音。
3. 快捷键改为配置项，保留现有已验证配置，区分目标原生全局模式与前台模式；先不切换真实目标设置。
4. 决定GPL路线后，固定BlackHole版本，准备独立AuMic驱动与安装包构建；构建和许可证整理可先做，安装/音频服务重启另约合适时机。

不更换识别，不转写，不复制粘贴，不发送文字。完成桌面候选不等于M3硬件场景通过。

## 来源

- https://github.com/ExistentialAudio/BlackHole （集成FAQ、定制、镜像设备和安装）
- https://github.com/ExistentialAudio/BlackHole/blob/master/LICENSE
- https://github.com/gavv/libASPL （库定位、例子与许可）
- https://github.com/gavv/libASPL/blob/main/LICENSE
- https://github.com/briankendall/proxy-audio-device （输出代理定位）
- https://github.com/briankendall/proxy-audio-device/blob/master/LICENSE
- https://github.com/kyleneideck/BackgroundMusic
- https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in
- https://learn.chatgpt.com/docs/features/voice
