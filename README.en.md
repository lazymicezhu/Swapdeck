<div align="center">

<img src="docs/icon.png" width="128" alt="Swapdeck icon">

# Swapdeck

**Switch Claude and Codex between accounts and relays on your Mac, and see balances, quotas and spend at a glance.**

[![Latest release](https://img.shields.io/github/v/release/lazymicezhu/Swapdeck?filter=v*&style=flat-square&label=release&color=111)](https://github.com/lazymicezhu/Swapdeck/releases/latest) [![macOS 15+](https://img.shields.io/badge/macOS-15%2B-111?style=flat-square&logo=apple&logoColor=white)](#install) [![Downloads](https://img.shields.io/github/downloads/lazymicezhu/Swapdeck/total?style=flat-square&label=downloads&color=111)](https://github.com/lazymicezhu/Swapdeck/releases)

[**Download for macOS**](https://github.com/lazymicezhu/Swapdeck/releases/latest) · [Features](#features) · [Usage](#usage) · [中文](README.md)

</div>

> [!IMPORTANT]
> **The Lazymice relay is in a small closed test**
>
> - Sign-up needs an invitation code: add **Lazymicezhu** on WeChat, or email **zxbz1112@gmail.com**
> - Open to Mac users only during the test, with **$30** of free credit
> - Top-up rate **¥1 = $1**, billed at the official rate, with no model downgrading

<p align="center">
  <img src="docs/screenshots/claude.png" width="24%" alt="Claude relays">
  <img src="docs/screenshots/codex.png" width="24%" alt="Codex accounts">
  <img src="docs/screenshots/agy.png" width="24%" alt="Antigravity quota">
  <img src="docs/screenshots/usage.png" width="24%" alt="Usage">
  <br>
  <sub>Claude relays · Codex accounts · Antigravity quota · Daily usage (demo data; the interface is in Chinese)</sub>
</p>

## Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>Claude relays</h3>
      Switch the Claude desktop app between third-party relays; Claude Code gets the same relay. Each card shows the balance and 30 days of spend.
    </td>
    <td width="50%" valign="top">
      <h3>Codex accounts</h3>
      Switch between ChatGPT accounts and relays, with live 5-hour / 7-day quota, reset times and Credits.
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>Antigravity quota</h3>
      Remaining quota for the signed-in account's Gemini and Claude / GPT model groups.
    </td>
    <td valign="top">
      <h3>Usage</h3>
      Daily spend across every relay and account, split by model, in yuan.
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>Menu bar</h3>
      Remaining quota or balance of the current line, without opening the window.
    </td>
    <td valign="top">
      <h3>History stays</h3>
      Same projects and chats before and after a switch. Swapdeck won't switch mid-conversation.
    </td>
  </tr>
</table>

## Install

1. Download `Swapdeck-x.y.z.dmg` from [Releases](https://github.com/lazymicezhu/Swapdeck/releases/latest) and drag 切号 (Swapdeck) into Applications.
2. Open it. New versions are offered automatically.

Requires macOS 15 or later, on Apple silicon or Intel.

<details>
<summary>macOS says it can't verify the developer?</summary>

Click "Open Anyway" in System Settings → Privacy & Security, or run:

```bash
xattr -dr com.apple.quarantine /Applications/Swapdeck.app
```

</details>

## Usage

- **Claude**: turn on third-party gateway mode once in the Claude desktop app's settings. Then click "＋ 添加中转" (Add relay), enter the Base URL, API key and top-up ratio, and click "切换" (Switch).
- **Codex**: click "＋ 添加账号" (Add account). Pick "官方订阅" (Official subscription) and sign in to ChatGPT in Codex, or pick "Lazymice 中转" (Lazymice relay) to sign in or sign up.

Data lives in `~/Library/Application Support/QieHao`; keys are readable only by your user.

## Development

<details>
<summary>Build and release</summary>

- Release edition (`main` branch), built and installed to `/Applications/Swapdeck.app`: `./build.command` (downloads a pinned [Sparkle](https://sparkle-project.org) into `Vendor/` and checks its hash).
- Developer edition (`dev` or any branch other than `main`, or pass `--dev`), built and installed to `/Applications/Swapdeck Dev.app` (shown as 切号 Dev, with its own bundle ID and no online updates, so it never overwrites the release edition): `./build.command`.
- The AGY tab reads Gemini and Claude / GPT 5-hour and 7-day quotas from Antigravity's locally running `language_server`.
- Installer only: `./dmg.command` (packs the installed release app into a dmg with install instructions).
- Publish a new version (`main` only): `./release.command 1.2.0 "release notes"`. Needs the Sparkle signing key on this Mac.

</details>
