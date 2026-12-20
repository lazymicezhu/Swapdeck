# Swapdeck 额度记录器（服务器端）

每分钟读一次 sub2api 每个上游账号的 5 小时 / 7 天窗口，写成和 Mac 版 `server-usage-history.jsonl` 一样的行（读数没变就不写）。Mac 合盖、关机时也照常记录；切号 Dev 每次刷新时从这里取新记录，接得上就不再自己写。

同一台服务器上还有跑 Ciallo / 指纹检测的服务，见 [../checks/README.md](../checks/README.md)。

## 和 sub2api 的关系

- 单独的 systemd 服务 `swapdeck-recorder`，代码在 `/opt/swapdeck-recorder`，不在 `/opt/sub2api` 里，也不进它的 compose。升级 sub2api（换镜像、重启）碰不到它。
- 只通过管理接口读数据，用的是一个**只读的限定权限管理 key**（sub2api 后台「设置 → Admin API Keys」里的「Swapdeck 记录器」，权限只有 `accounts.read / identity.read / usage.read / stats.read`）。不连数据库，不改配置。
- 资源上限：内存 128 MB、CPU 20%、nice 10；以 DynamicUser 运行，只能写自己的数据目录。
- 升级 sub2api 期间读不到数据，记录器照样每分钟重试，日志只在连续失败第 1、3 次和之后每 60 次时各记一条，恢复后记一条「恢复正常」并自动接上。连续失败 3 次以上，切号会在站点页提示。

## 服务器上的文件

| 路径 | 内容 |
|---|---|
| `/opt/swapdeck-recorder/recorder.py` | 记录器（只用 Python 标准库） |
| `/etc/systemd/system/swapdeck-recorder.service` | 服务定义 |
| `/etc/swapdeck-recorder/sub2api-key` | 只读管理 key（600，仅 root） |
| `/etc/swapdeck-recorder/seed.jsonl` | 第一次启动时的历史起点（Mac 当时的历史） |
| `/var/lib/swapdeck-recorder/server-usage-history.jsonl` | 记录下来的历史，一直留着、只往后加（内存里只放最近 7 天，要更早的时从这个文件里读） |
| `/etc/caddy/Caddyfile` | 加了 `handle_path /swapdeck/*` → `127.0.0.1:8091`；改之前的备份在同目录 `Caddyfile.before-swapdeck-*` |

## 接口

- `GET https://api.lazymicezhu.com/swapdeck/health`：不用登录，记录器最近 5 分钟有没有读到数据。
- `GET https://api.lazymicezhu.com/swapdeck/history?since=<ISO 时间>`：带 sub2api 管理员的登录令牌（`Authorization: Bearer …`），返回 `since` 之后的记录和记录器状态。
- `GET https://api.lazymicezhu.com/swapdeck/traffic`：同样要管理员令牌，原样返回 `server/traffic` 记下的各代理流量（`TRAFFIC_FILE`，默认 `/var/lib/proxy-traffic/state.json`）；服务器上没装流量统计时回 404。

## 更新记录器

```bash
scp server/recorder/recorder.py root@<服务器>:/opt/swapdeck-recorder/recorder.py
scp server/recorder/swapdeck-recorder.service root@<服务器>:/etc/systemd/system/
ssh root@<服务器> 'systemctl daemon-reload && systemctl restart swapdeck-recorder && journalctl -u swapdeck-recorder -n 5 -o cat'
```

## 常用

```bash
ssh root@<服务器> 'systemctl status swapdeck-recorder; journalctl -u swapdeck-recorder -n 30 -o cat'
```

撤掉：`systemctl disable --now swapdeck-recorder`，把 Caddyfile 换回备份后 `systemctl reload caddy`，再在 sub2api 后台删掉「Swapdeck 记录器」这个 key。
