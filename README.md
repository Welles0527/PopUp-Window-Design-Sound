# PopUp Window Design & Sound for Codex

为 Windows 版 Codex 提供统一的高级暗色弹窗和独立提示音配置。安装后，所有代理发起的普通选择、自由文本输入和声音选择都通过同一个全局脚本显示，不依赖项目目录。

## 效果与功能

- 深色半透明遮罩、黑色内底、30px 圆角和彩色渐变发光描边。
- 自定义选项卡、单选状态、关闭按钮、取消按钮和悬停反馈。
- 普通确认弹窗与声音选择器使用同一视觉系统。
- 弹窗提示音与任务完成音效相互独立。
- 内置 10 个 Android Open Source Project 通知音。
- 支持选项、自由文本、取消状态和 JSON 返回值。
- 全局安装到 Codex Home，适用于所有项目和工作目录。

系统自身的权限、安全审批和 Windows 系统对话框不在可换肤范围内。

## 环境要求

- Windows 10 或 Windows 11
- Windows PowerShell 5.1 或 PowerShell 7
- Codex Desktop / Codex CLI

## 安装

```powershell
git clone https://github.com/Welles0527/PopUp-Window-Design-Sound.git
cd PopUp-Window-Design-Sound
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

安装器会：

1. 备份已有的 `codex-alert.ps1` 和全局 `AGENTS.md`。
2. 复制弹窗脚本与 AOSP 音效到 `$CODEX_HOME\scripts`；未设置 `CODEX_HOME` 时使用 `$HOME\.codex`。
3. 将统一弹窗规则写入全局 `AGENTS.md`，并使用标记块支持重复安装。
4. 在首次安装时创建声音设置；已有设置默认保留。

若要重置为本项目推荐声音：

```powershell
.\install.ps1 -ForceSoundSettings
```

## 使用与测试

普通选择弹窗：

```powershell
powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass `
  -File "$HOME\.codex\scripts\codex-alert.ps1" `
  -Mode Prompt `
  -Title "设计确认" `
  -Message "你对当前弹窗设计是否满意？" `
  -OptionsText "满意，保留当前设计||需要继续调整"
```

声音选择器：

```powershell
powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass `
  -File "$HOME\.codex\scripts\codex-alert.ps1" `
  -Mode SoundPicker
```

返回示例：

```json
{"status":"selected","value":"满意，保留当前设计","index":0}
```

取消或关闭返回：

```json
{"status":"cancelled"}
```

取消时进程退出码为 `2`。

## 项目结构

```text
.
├── assets/sounds/aosp/       # AOSP 通知音
├── config/AGENTS.popup.md    # 全局 Codex 规则模板
├── LICENSES/Apache-2.0.txt   # 第三方音效许可证
├── src/codex-alert.ps1       # 统一弹窗与声音逻辑
├── install.ps1               # 安装器
└── THIRD_PARTY_NOTICES.md     # 第三方来源与版权说明
```

## 第三方资源

内置通知音来自 Android Open Source Project。详情见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 和 [Apache 2.0 许可证](LICENSES/Apache-2.0.txt)。Windows 系统声音只在本机存在时引用，不随仓库分发。

本仓库暂未为原创脚本声明开源许可证；除第三方资源外，权利由仓库所有者保留。
