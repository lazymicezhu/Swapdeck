# 代理流量统计

在 sub2api 服务器上按代理分开记流量：nftables 的具名计数器按「代理 IP + 端口」计数，`proxy-traffic save` 每 5 分钟把增量累加进 `/var/lib/proxy-traffic/state.json`（按香港时间分日），关机时也会存一次，重启不丢。切号的站点详情「代理流量」表经记录器的 `/swapdeck/traffic` 读这个文件。

记的是服务器和代理之间的流量（经 sing-box 的代理记它连出去的那一段），不是用户和服务器之间的流量。

## 安装

```sh
install -m 755 proxy-traffic /usr/local/sbin/proxy-traffic
mkdir -p /etc/proxy-traffic
cp proxies.conf.example /etc/proxy-traffic/proxies.conf   # 改成真实的 id|名字|IP|端口
cp proxy-traffic.service proxy-traffic-save.service proxy-traffic-save.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now proxy-traffic.service proxy-traffic-save.timer
```

真实的 `proxies.conf` 只放在服务器上，不进仓库。

## 用法

- `proxy-traffic`：各代理累计和今日流量。
- `proxy-traffic days 7`：最近 7 天按日列出。
- 加减代理：改 `/etc/proxy-traffic/proxies.conf` 后跑 `proxy-traffic apply`（先存当前计数再重建规则，已记的数不丢）。
- `proxies.conf` 里写错的行会报出行号后跳过（`journalctl -u proxy-traffic -u proxy-traffic-save` 能看到）；IP 可以是 IPv6。
- 计数表被删掉（比如有人 `nft flush ruleset`）时，下一次 `save` 会按 `proxies.conf` 重新建表，日志里记一条。
