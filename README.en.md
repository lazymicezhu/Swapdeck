# Swapdeck

[中文](README.md) | English

> **The Lazymice relay is in a small closed test**
>
> - You need an invitation code to sign up: add **Lazymicezhu** on WeChat, or email **zxbz1112@gmail.com**.
> - During the test it is open to Mac users only.
> - Top-up rate: ¥1 buys $1 of credit, billed at the official rate.

A small macOS app for switching the accounts and API relays used by the **Claude** and **Codex** desktop apps, with each one's balance and ChatGPT 5-hour / 7-day quota at a glance. Chat history and projects stay intact across switches.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/claude.png" width="200" alt="Claude relays"><br><sub>Claude: relays and balances</sub></td>
    <td align="center"><img src="docs/screenshots/codex.png" width="200" alt="Codex accounts"><br><sub>Codex: account quotas</sub></td>
    <td align="center"><img src="docs/screenshots/agy.png" width="200" alt="Antigravity quota"><br><sub>AGY: Antigravity quota</sub></td>
    <td align="center"><img src="docs/screenshots/usage.png" width="200" alt="Usage"><br><sub>Usage: daily spend</sub></td>
  </tr>
</table>

<sub>The accounts and amounts in the screenshots are demo data. The interface is in Chinese.</sub>

## Features

- **Claude**: switch the Claude desktop app between third-party relays; the same relay is written to Claude Code's config.
- **Codex**: switch between ChatGPT accounts and relays, with 5-hour / 7-day quota and Credits.
- **AGY**: Antigravity's Gemini and Claude / GPT quota for the signed-in account.
- **Usage**: daily spend across all relays and accounts, in yuan.
- **Menu bar**: remaining quota or balance of the current line.

Swapdeck won't switch while a conversation is still running.

## Install

Requires macOS 15 or later.

1. Download `Swapdeck-x.y.z.dmg` from [Releases](https://github.com/lazymicezhu/Swapdeck/releases/latest) and drag 切号 (Swapdeck) into Applications.
2. If macOS blocks the first launch, click "Open Anyway" in System Settings → Privacy & Security, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/Swapdeck.app
   ```

New versions are offered automatically after that.

## Usage

1. **Claude**: turn on third-party gateway mode once in the Claude desktop app's settings. Then click "＋ 添加中转" (Add relay) in Swapdeck, enter the Base URL, API key and top-up ratio, and click "切换" (Switch).
2. **Codex**: click "＋ 添加账号" (Add account). Pick "官方订阅" (Official subscription) and sign in to a ChatGPT account in Codex, or pick "Lazymice 中转" (Lazymice relay) to sign in or sign up.
3. When Codex uses another third-party relay, keep Swapdeck running. Turning on "登录时打开" (Open at login) in settings helps.

Data is kept in `~/Library/Application Support/QieHao`.

## Development

- Release edition (`main` branch), built and installed to `/Applications/Swapdeck.app`: `./build.command` (downloads a pinned [Sparkle](https://sparkle-project.org) into `Vendor/` and checks its hash).
- Developer edition (`dev` or any branch other than `main`, or pass `--dev`), built and installed to `/Applications/Swapdeck Dev.app` (shown as 切号 Dev, with its own bundle ID and no online updates, so it never overwrites the release edition): `./build.command`.
- The AGY tab reads Gemini and Claude / GPT 5-hour and 7-day quotas from Antigravity's locally running `language_server`.
- Installer only: `./dmg.command` (packs the installed release app into a dmg with install instructions).
- Publish a new version (`main` only): `./release.command 1.2.0 "release notes"`. Needs the Sparkle signing key on this Mac.
