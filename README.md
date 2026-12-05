# Swapdeck（切号）

中文 | [English](README.en.md)

> **Lazymice 中转正在小范围测试**
>
> - 注册需要邀请码：加微信 **Lazymicezhu**，或发邮件到 **zxbz1112@gmail.com** 索取。
> - 测试期间只开放给 Mac 用户。
> - 充值比例 1 元人民币 = 1 美元额度，按官方倍率计费。

一个 Mac 小应用：切换 Claude 桌面端和 Codex 桌面端使用的账号或中转，并显示各自的余额和 ChatGPT 5 小时 / 7 天额度。切换不影响项目和聊天记录。

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/claude.png" width="200" alt="Claude 中转"><br><sub>Claude：中转和余额</sub></td>
    <td align="center"><img src="docs/screenshots/codex.png" width="200" alt="Codex 账号"><br><sub>Codex：账号额度</sub></td>
    <td align="center"><img src="docs/screenshots/agy.png" width="200" alt="Antigravity 额度"><br><sub>AGY：Antigravity 额度</sub></td>
    <td align="center"><img src="docs/screenshots/usage.png" width="200" alt="用量"><br><sub>用量：每天花了多少</sub></td>
  </tr>
</table>

<sub>截图里的账号和金额都是演示数据。</sub>

## 功能

- **Claude**：切换 Claude 桌面端的第三方中转，同时写入 Claude Code 的配置。
- **Codex**：在多个 ChatGPT 官方账号和中转之间切换，显示 5 小时 / 7 天额度和 Credits。
- **AGY**：显示 Antigravity 当前账号的 Gemini、Claude / GPT 额度。
- **用量**：所有中转和账号每天花了多少，统一折成人民币。
- **菜单栏**：随时看当前线路的剩余额度或余额。

正在对话时不会切换，以免打断。

## 安装

需要 macOS 15 及以上。

1. 在 [Releases](https://github.com/lazymicezhu/Swapdeck/releases/latest) 下载 `Swapdeck-x.y.z.dmg`，把「切号」拖进「应用程序」。
2. 第一次打开如果提示无法验证，到「系统设置 → 隐私与安全性」点「仍要打开」，或者运行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/Swapdeck.app
   ```

之后有新版本会自动提示更新。

## 使用

1. **Claude**：先在 Claude 桌面端设置里开启第三方网关模式，然后在切号点「＋ 添加中转」，填 Base URL、API Key 和充值比例，点「切换」。
2. **Codex**：点「＋ 添加账号」，选「官方订阅」在 Codex 里登录 ChatGPT 账号，或选「Lazymice 中转」登录或注册。
3. Codex 用其他第三方中转时，切号要保持运行，建议在设置里打开「登录时打开」。

数据保存在 `~/Library/Application Support/QieHao`。

## 开发

- 正式版（`main` 分支）构建并安装到 `/Applications/Swapdeck.app`：`./build.command`（会下载固定版本的 [Sparkle](https://sparkle-project.org) 到 `Vendor/`，并校验哈希）。
- 开发者版（`dev` 等非 `main` 分支，或传入 `--dev`）构建并安装到 `/Applications/Swapdeck Dev.app`（显示为「切号 Dev」，独立 Bundle ID、不检查线上更新，与正式版互不覆盖）：`./build.command`。
- AGY 标签页通过本机运行的 Antigravity `language_server` 探测 Gemini 与 Claude / GPT 模型的 5 小时及 7 天额度。
- 只打安装包：`./dmg.command`（把已安装的正式版应用做成带安装说明的 dmg）。
- 发布新版本（仅限 `main` 分支）：`./release.command 1.2.0 "更新说明"`。需要本机有 Sparkle 签名私钥。
