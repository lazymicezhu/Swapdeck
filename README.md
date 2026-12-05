<div align="center">

<img src="docs/icon.png" width="128" alt="Swapdeck 图标">

# Swapdeck（切号）

**在 Mac 上一键切换 Claude 和 Codex 的账号与中转，余额、额度、花费一眼看清。**

[![最新版本](https://img.shields.io/github/v/release/lazymicezhu/Swapdeck?filter=v*&style=flat-square&label=版本&color=111)](https://github.com/lazymicezhu/Swapdeck/releases/latest) [![系统要求](https://img.shields.io/badge/macOS-15%2B-111?style=flat-square&logo=apple&logoColor=white)](#安装) [![下载次数](https://img.shields.io/github/downloads/lazymicezhu/Swapdeck/total?style=flat-square&label=下载&color=111)](https://github.com/lazymicezhu/Swapdeck/releases)

[**下载 macOS 版**](https://github.com/lazymicezhu/Swapdeck/releases/latest) · [功能](#功能) · [使用](#使用) · [English](README.en.md)

</div>

> [!IMPORTANT]
> **Lazymice 中转正在小范围测试**
>
> - 注册需要邀请码：加微信 **Lazymicezhu**，或发邮件到 **zxbz1112@gmail.com** 索取
> - 测试期间只开放给 Mac 用户
> - 测试期间赠送 **$30** 额度
> - 充值比例 **¥1 = $1**，按官方倍率计费

<p align="center">
  <img src="docs/screenshots/claude.png" width="24%" alt="Claude 中转">
  <img src="docs/screenshots/codex.png" width="24%" alt="Codex 账号">
  <img src="docs/screenshots/agy.png" width="24%" alt="Antigravity 额度">
  <img src="docs/screenshots/usage.png" width="24%" alt="用量">
  <br>
  <sub>Claude 中转 · Codex 账号 · Antigravity 额度 · 每日用量（演示数据）</sub>
</p>

## 功能

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>Claude 中转</h3>
      切换 Claude 桌面端的第三方中转，同时写入 Claude Code 的配置。每张卡显示余额和近 30 天花费。
    </td>
    <td width="50%" valign="top">
      <h3>Codex 账号</h3>
      在多个 ChatGPT 官方账号和中转之间切换，实时显示 5 小时 / 7 天额度、重置时间和 Credits。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>Antigravity 额度</h3>
      读取当前账号 Gemini 和 Claude / GPT 两组模型的剩余额度。
    </td>
    <td valign="top">
      <h3>用量统计</h3>
      所有中转和账号每天花了多少，按模型拆分，统一折成人民币。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>菜单栏</h3>
      不用打开窗口，随时看当前线路的剩余额度或余额。
    </td>
    <td valign="top">
      <h3>不丢记录</h3>
      切换前后是同一份项目和聊天记录；正在对话时不会切换，以免打断。
    </td>
  </tr>
</table>

## 安装

1. 从 [Releases](https://github.com/lazymicezhu/Swapdeck/releases/latest) 下载 `Swapdeck-x.y.z.dmg`，把「切号」拖进「应用程序」。
2. 打开即可。之后有新版本会自动提示更新。

需要 macOS 15 及以上，支持 Apple 芯片和 Intel。

<details>
<summary>第一次打开提示「无法验证开发者」？</summary>

到「系统设置 → 隐私与安全性」，点「仍要打开」。或者在终端运行：

```bash
xattr -dr com.apple.quarantine /Applications/Swapdeck.app
```

</details>

## 使用

- **Claude**：先在 Claude 桌面端设置里开启第三方网关模式，然后点「＋ 添加中转」，填 Base URL、API Key 和充值比例，再点「切换」。
- **Codex**：点「＋ 添加账号」，选「官方订阅」在 Codex 里登录 ChatGPT 账号，或选「Lazymice 中转」登录或注册。

数据保存在 `~/Library/Application Support/QieHao`，Key 只有当前用户能读。

## 开发

<details>
<summary>构建与发布</summary>

- 正式版（`main` 分支）构建并安装到 `/Applications/Swapdeck.app`：`./build.command`（会下载固定版本的 [Sparkle](https://sparkle-project.org) 到 `Vendor/`，并校验哈希）。
- 开发者版（`dev` 等非 `main` 分支，或传入 `--dev`）构建并安装到 `/Applications/Swapdeck Dev.app`（显示为「切号 Dev」，独立 Bundle ID、不检查线上更新，与正式版互不覆盖）：`./build.command`。
- AGY 标签页通过本机运行的 Antigravity `language_server` 探测 Gemini 与 Claude / GPT 模型的 5 小时及 7 天额度。
- 只打安装包：`./dmg.command`（把已安装的正式版应用做成带安装说明的 dmg）。
- 发布新版本（仅限 `main` 分支）：`./release.command 1.2.0 "更新说明"`。需要本机有 Sparkle 签名私钥。

</details>
