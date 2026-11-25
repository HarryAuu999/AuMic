# AuMic

AuMic 让 Apple Watch 充当 Mac 的麦克风。在手表上开始和停止采集，说的话可以通过 Mac 上的 Codex 听写进入当前对话草稿。

## 从哪里开始

- **使用 AuMic**：已安装的 Mac 上，双击 [启动 AuMic.command](启动%20AuMic.command)，点「使用手表麦克风」，再点回目标 Codex 草稿框。在手表上点开始，看到 Codex 开始听写后再讲话，讲完点手表停止。结束使用时在 Mac 上点「恢复原麦克风」。当前测试版使用已安装的 BlackHole 2ch。
- **看项目进展**：[当前状态与验收结论](docs/STATUS.md) · [开发顺序](docs/PLAN.md) · [GitHub 任务看板](https://github.com/users/HarryAuu999/projects/1)。
- **接手开发或设计**：[代码与验证入口](docs/CODEMAP.md) · [Mac 界面审批稿](design/mac-ui/index.html) · [定稿图标](design/app-icon/AuMicIcon-2.svg)。

## 在哪里可以用

当前测试版通过可信局域网传送音频。Mac 接收端需要运行，手表需要能在本地网络上找到并连接这台 Mac。两台设备即使连着同名 Wi-Fi，访客网络的设备隔离也可能阻止连接。当前版本无法让身处外地的手表通过蜂窝网络连接家里的 Mac。局域网音频使用未加密的 HTTP，测试时请使用非敏感内容。

已完成的真机验证覆盖局域网内从手表到 Codex 草稿的链路。针对换 Wi-Fi 后 Mac 地址变化，新候选版按 Mac 的本地名称查找地址，换网后的真机结果待确认。

## 接下来想简化什么

蓝牙直连已在真机连续接收并保存一段约十秒的语音，供 Mac 回放。家中局域网内，iPhone 关机时已复测手表经 Wi-Fi 传音并触发 Codex 听写。下一项为验证配对 iPhone 的系统网络代理。
