# liuliang · VPS 流量表格

在 VPS 输入 `liuliang`，直观查看每个连接的**端口**、**来源 IP**、**所在城市**、**近 24 小时 / 近 7 天流量**以及**最后使用时间**（按最新使用时间排序；加 `--wide` 可查看运营商）。后台每 60 秒采样，开机自启。也可以用 `liuliang --serve` 在浏览器里打开同源的网页控制台。


## 安装（root）

```sh
sh -c 'c(){ command -v "$1" >/dev/null 2>&1; }; c curl || c wget || { for pm in "apk add --no-cache" "apt-get install -y" "yum install -y" "dnf install -y"; do b=${pm%% *}; c $b || continue; [ $b = apt-get ] && { apt-get update -qq 2>/dev/null || sudo apt-get update -qq 2>/dev/null; }; $pm curl wget ca-certificates 2>/dev/null || sudo $pm curl wget ca-certificates 2>/dev/null; break; done; c curl || c wget || { echo "装不上 curl / wget，请手动装一个"; exit 1; }; }; t=$(mktemp) || exit 1; trap "rm -f \"$t\"" EXIT; ok=""; for u in https://raw.githubusercontent.com/imthnio/jiankong/main/install.sh https://cdn.jsdelivr.net/gh/imthnio/jiankong@main/install.sh; do (wget -qO "$t" "$u" || curl -fsSL -o "$t" "$u") 2>/dev/null && [ -s "$t" ] && head -1 "$t" | grep -q "^#!/bin/sh" && { ok=1; break; }; : > "$t"; done; [ -n "$ok" ] || { echo "下载 install.sh 失败，请检查网络"; exit 1; }; sh "$t"'
```

装好后输入 `liuliang` 就能看表格。升级时再运行一次上面的安装命令即可：端口、流量记录和设置都会保留。


## 表格怎么看

- **数据更新于**：表格最上面一行写着上次落盘的时间和距今多久（后台每分钟更新一次，刚产生的流量等 1~2 分钟就能看到）。
- **近 7 天** 一栏里的 `███░░░ 62%` 是占比条：这个 IP 的近 7 天流量占表格合计的比例，格子越满用得越多。
- **最后使用**：显示成 `刚刚`、`3 分钟前`、`2 小时前` 这样的大白话；加 `--wide` 看具体日期时间。
- **端口**：这个 IP 连的是本机哪个端口；`-` 表示新连接建立后会自动补上。
- **节点 / 网站**：机器上既有代理又有网站时，合计行会写出各有几个；`--wide` 宽表里有「类型」列。
- 默认只显示有流量的 IP；被隐藏的（扫描 IP、小流量、屏蔽名单、Cloudflare 中转）会在表格下方用一行写明，加 `--all` 看全部。
- 终端太窄（不到 80 列）会自动切到精简表（不显示 24 小时和占比条），表格不会换行错位。


## 常用操作

| 想做什么 | 命令 |
| --- | --- |
| 看流量表格 | `liuliang` |
| 宽表（运营商、类型、具体时间） | `liuliang --wide` |
| 只看网站访客 | `liuliang --web` |
| 看全部（含被隐藏的） | `liuliang --all` |
| 看某个 IP 访问了哪些网站 | `liuliang` 后输入序号，或 `liuliang --ip IP` |
| 屏蔽某个 IP（只在表格里隐藏） | `liuliang --block IP`，解除：`liuliang --unblock IP` |
| 隐藏 800KB 以下的小流量 | `liuliang --small on`，关闭：`liuliang --small off` |
| 设置服务商计费方式 | `liuliang --billing` |
| 设置每月重置日 | `liuliang --reset-day 5` |
| 设置统计端口范围 | `liuliang --scope` |
| 打开代理访问日志 | `liuliang --enable-log` |
| 自检 / 排查问题 | `liuliang --doctor` |
| 在浏览器里看流量面板 | `liuliang --serve`（默认 `127.0.0.1:8787`，见下文） |


## 网页版面板（可选）

在 VPS 上运行 `liuliang --serve`，它会启动一个只监听本机 `127.0.0.1:8787` 的网页控制台（不对外网开放，读的还是终端表格那份流量记录）。在自己电脑的终端里建一条 SSH 隧道：

```sh
ssh -L 8787:127.0.0.1:8787 root@你的服务器IP
```

然后在自己电脑的浏览器打开 `http://127.0.0.1:8787`。

- **能看**：流量总览（和 `liuliang` 同一套口径，可切换「正常流量 / 网站访客 / 含隐藏项」，支持搜索与排序）、每个 IP 访问的应用/网站明细、整机网卡对账、屏蔽名单。
- **能改**：屏蔽 / 解除屏蔽（写回同一份配置，和 `liuliang --block` 完全等价；实际连接不受影响，可随时撤销）。
- **外观**：自动跟随系统的浅色 / 深色模式；系统开启「减少透明度 / 减少动态效果」或设备性能较低时，顶栏和浮层的毛玻璃会自动降级为实底，不影响阅读。
- 端口被占用时换一个：`liuliang --serve 8788`；按 `Ctrl+C` 停止。


## 数据放在哪

- 程序：`/usr/local/lib/liuliang/liuliang.py`，命令入口：`/usr/local/bin/liuliang`
- 配置：`/etc/liuliang/config.json`；流量记录：`/var/lib/liuliang/history-v1.db`（保留 8 天）
- 只统计字节数、端口、域名和归属地，不保存上网内容。
