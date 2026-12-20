# Swapdeck 检测服务（服务器端）

在服务器上跑站点页的 Ciallo 检测和指纹检测，用的还是 App 里那两个脚本（`ciallo.py`、`fingerprint.py`），检测 Key、历史、标记、指纹记录也都放在服务器上。Mac 合盖、关机时检测照样能跑完；手机和 Mac 看到的是同一份记录。CLI 线路的指纹检测仍在 Mac 本机跑，不经过这里。

## 和 sub2api 的关系

- 单独的 systemd 服务 `swapdeck-checks`，代码在 `/opt/swapdeck-checks`，不在 `/opt/sub2api` 里，也不进它的 compose。升级 sub2api 碰不到它。
- **服务自己不存任何管理 key。** 每个请求都要带 sub2api 管理员的登录令牌（`Authorization: Bearer …`）。服务先用 `auth/me` 确认对方是管理员（结果缓存 5 分钟），再拿**这个令牌**替来访者做事。
- 账号还没有检测 Key 时，服务用来访者的令牌按 Mac 原来的 4 步开一把：建独享分组 `ciallo-<账号 id>`（只含这个账号），把账号加进分组，允许自己用这个分组，在分组里开 Key。所以每把检测 Key 只能打到一个账号，检测走网关，看到的和用户一样。
- 出口时区：用 sub2api 的代理测试拿到每个账号代理的出口 IP，再用 ip-api 查这个 IP 的时区（每个代理缓存 30 分钟）。查不到时脚本用快照里的默认时区，并告诉来访者。
- 资源上限：内存 512 MB、CPU 50%、nice 10、最多 128 个任务；以 DynamicUser 运行，只能写自己的数据目录。一次指纹检测峰值大约 220 MB。

## 服务器上的文件

| 路径 | 内容 |
|---|---|
| `/opt/swapdeck-checks/checks.py` | 服务（只用 Python 标准库） |
| `/opt/swapdeck-checks/ciallo/` | App 里的检测脚本（`ciallo.py`、`fingerprint.py`、`setup_fingerprint.sh`、`codex_ciallo_context.json`），每次启动复制进数据目录 |
| `/etc/systemd/system/swapdeck-checks.service` | 服务定义 |
| `/etc/swapdeck-checks/seed/` | 第一次启动时搬进来的 Mac 数据（检测 Key、历史、标记、指纹记录；700/600，仅 root） |
| `/var/lib/swapdeck-checks/ciallo/` | 脚本和它们写的记录；指纹检测的 Python 环境在其中的 `.venv`，装好并确认能 `import lmfpd` 后才写 `.venv/.ready`，有它才算就绪 |
| `/usr/local/bin/uv` | 安装指纹检测环境要用的 uv |
| `/etc/caddy/Caddyfile` | 加了 `handle_path /swapdeck/checks/*` → `127.0.0.1:8092`（`flush_interval -1`，事件即时转发）；改之前的备份在同目录 `Caddyfile.before-swapdeck-checks-*` |

## 接口

都在 `https://api.lazymicezhu.com/swapdeck/checks/` 下；除 `health` 外都要管理员令牌。

| 接口 | 作用 |
|---|---|
| `GET health` | 不用登录：服务在不在、指纹环境好没好、有几个检测在跑 |
| `GET data` | `ciallo.py --app-data-json` 的内容，加上指纹环境状态和正在跑的检测 `jobs` |
| `POST run` `{kind: "ciallo"\|"fingerprint", accounts: [{name, id}]}` | 开始一次检测，返回 `{job}`；没有 Key 的账号先开 Key |
| `GET events?job=&from=` | 这次检测的事件（NDJSON），从第 `from` 条开始补发，再一条条跟到结束；没事件时每 10 秒一条 `ping` |
| `POST stop` `{job?}` | 停掉一个或全部检测 |
| `POST script` `{args, input}` | `ciallo.py` 的维护命令：`--accounts-json`、`--save-accounts`、`--rename-accounts`、`--forget-accounts`、`--mark`。改 Key 的命令在有检测在跑时返回 409 |
| `GET export` | 历史导出成 CSV |
| `POST setup-fingerprint` | 在后台安装指纹检测环境 |

事件除了脚本自己的（`start`、`connected`、`delta`、`result`、`sample`、`fatal`…），还有服务加的：`preparing` / `key` / `problem`（开 Key 的进度和失败）、`note`（出口时区的提示）、`log`（脚本打出的非 JSON 行），最后一条总是 `exit {status, stderr, stopped}`。跑完的检测保留 30 分钟，晚来的来访者（比如手机）也能从头看。

## 更新

App 里的检测脚本改了以后，服务器上的也要一起换：

```bash
scp App/Resources/ciallo/{ciallo.py,fingerprint.py,setup_fingerprint.sh,codex_ciallo_context.json} root@<服务器>:/opt/swapdeck-checks/ciallo/
scp server/checks/checks.py root@<服务器>:/opt/swapdeck-checks/checks.py
scp server/checks/swapdeck-checks.service root@<服务器>:/etc/systemd/system/
ssh root@<服务器> 'systemctl daemon-reload && systemctl restart swapdeck-checks && journalctl -u swapdeck-checks -n 5 -o cat'
```

重启会结束正在跑的检测。

## 常用

```bash
ssh root@<服务器> 'systemctl status swapdeck-checks; journalctl -u swapdeck-checks -n 30 -o cat'
```

撤掉：`systemctl disable --now swapdeck-checks`，把 Caddyfile 换回备份后 `systemctl reload caddy`。检测记录在 `/var/lib/private/swapdeck-checks/`，不要了再删。
