#!/bin/sh
set -eu
if [ "$(id -u)" != 0 ]; then echo "请先使用 root 登录 VPS" >&2; exit 1; fi
# ===== 同一时间只能有一个安装在跑 =====
# 两个一起装会互相抢 apt 锁，看起来就像卡住了。
# 名词小词典：进程号 = 系统给每个正在跑的程序编的号。锁文件里记着「正在安装的这个 sh 的进程号 + 启动时刻」，
# 那个进程还活着、启动时刻也对得上，才算有安装正在跑。
# 以前用 flock 锁 9 号文件描述符，它会传给 python 子进程：安装跑到一半 sh 被杀（小内存 Killed、关窗口），
# 留下的 python 在后台等输入被系统暂停、一直拿着锁，之后每次安装都说「正在运行」，只能重启机器。
PROC=${LIULIANG_PROC:-/proc}
LOCK=${LIULIANG_LOCK:-/run/liuliang-install.pid}
me=''
proc_start() { sed 's/.*) //' "$PROC/$1/stat" 2>/dev/null | cut -d' ' -f20; }
lock_owner_alive() {
  set -- $(cat "$LOCK" 2>/dev/null)
  [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null && { [ -z "${2:-}" ] || [ "$(proc_start "$1")" = "$2" ]; }
}
# 拿到锁之后还在跑的 liuliang 安装进程，都是上次被打断留下的半截（真在装的那个会拿着锁），清掉。
kill_leftovers() {
  for _d in "$PROC"/[0-9]*; do
    _p=${_d##*/}
    [ "$_p" = "$$" ] && continue
    tr '\0' ' ' < "$_d/cmdline" 2>/dev/null | grep -q 'liuliang\.py --install' || continue
    kill -CONT "$_p" 2>/dev/null || true
    kill -KILL "$_p" 2>/dev/null && echo "已清掉上次没装完的安装进程（进程号 ${_p}）"
  done
  return 0
}
take_lock() {
  me="$$ $(proc_start $$)"
  ( set -C; echo "$me" > "$LOCK" ) 2>/dev/null && return 0
  lock_owner_alive && return 1
  rm -f "$LOCK"   # 上次的安装已经不在了：锁作废
  ( set -C; echo "$me" > "$LOCK" ) 2>/dev/null
}
release_lock() { [ -n "$me" ] && [ "$(cat "$LOCK" 2>/dev/null)" = "$me" ] && rm -f "$LOCK"; return 0; }
if ! take_lock; then
  _owner=$(cut -d' ' -f1 "$LOCK" 2>/dev/null || true)
  echo "已经有一个 liuliang 安装正在运行（进程号 ${_owner}，可能在另一个窗口）。请回到那个窗口等它装完或按提示回答，不用再装一次。" >&2
  echo "那个窗口已经关掉、装不下去了的话：先运行 kill $_owner 再装。" >&2
  exit 1
fi
trap 'release_lock' EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
kill_leftovers
# 临时文件都放进只有 root 能进的私有目录（mktemp -d），退出时一起删。
# 以前 apt 的输出写在固定名字的 /tmp/liuliang-apt.log：/tmp 谁都能写，别的用户可以事先放一个
# 同名的软链接，让 root 把别的文件覆盖掉。
jobdir=$(mktemp -d)
trap 'rm -rf "$jobdir"; release_lock' EXIT
APT_LOG="$jobdir/apt.log"
# 已经装过也会继续往下走：python --install 更新程序，并保留流量记录和原端口。
# Install only standard packages from this machine's configured distribution repositories.
# apt/dpkg 锁被系统自动更新占住时等待重试（Ubuntu 刚开机常见）；非锁错误直接失败。
apt_retry() {
  _ar_rounds=$1; shift
  _ar_i=0
  while [ $_ar_i -lt "$_ar_rounds" ]; do
    if "$@" 2>"$APT_LOG"; then return 0; fi
    grep -qiE 'Could not get lock|Unable to acquire|lock.*frontend|frontend.*lock' "$APT_LOG" || return 1
    _ar_i=$((_ar_i + 1))
    echo "apt 正被系统更新占用，等待 20 秒后重试（$_ar_i/${_ar_rounds}）…"
    sleep 20
  done
  return 1
}
apt_update() { apt-get update; }
# python3 没装上必须把失败报出去：以前函数的结果只看最后一句，而最后一句是
# 「装 nftables，失败也没关系」，所以 python3 没装上也被当成成功：既不会等 apt 锁重试，
# 也不提示依赖安装失败，往下走到运行 python3 才报一句看不懂的 not found。
# apt 报错但 python3 本来就有（比如别的软件包坏了）时照旧继续，不因为不相干的问题装不了。
apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=120 python3 ca-certificates iproute2 \
    || command -v python3 >/dev/null 2>&1 || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=120 nftables || true
}
# 只抽出「Ubuntu 归档本身」失效的主机名。第三方源里碰巧出现 ubuntu 字样时不改。
ubuntu_eol_hosts() {
  grep -E 'no longer has a Release file' "$APT_LOG" 2>/dev/null \
    | grep -oE 'https?://[^[:space:]'\''"]+' \
    | sed -nE 's#^https?://([^/]+)/ubuntu(/.*)?$#\1#p' \
    | sort -u
}
if command -v apk >/dev/null 2>&1; then
  apk add --no-cache python3 ca-certificates iproute2
  apk add --no-cache nftables || true
elif command -v apt-get >/dev/null 2>&1; then
  if ! apt_retry 10 apt_update; then
    # 只有 apt 明确说某个 /ubuntu 归档没有 Release 文件时，才把那个主机换成 old-releases。
    # 别的仓库报同样的错，不能把还在维护的 archive.ubuntu.com 一起改掉。
    _hosts=$(ubuntu_eol_hosts || true)
    if [ -n "$_hosts" ]; then
      echo '检测到 Ubuntu 源已停止维护，只把失效的 Ubuntu 归档切换到 old-releases…'
      _rewrite_one() {
        _f=$1
        [ -f "$_f" ] || return 0
        printf '%s\n' "$_hosts" | while IFS= read -r host; do
          [ -n "$host" ] || continue
          host_esc=$(printf '%s' "$host" | sed 's/[].[*^$()+?{|\\]/\\&/g')
          sed -i -E "s#https?://${host_esc}/ubuntu#http://old-releases.ubuntu.com/ubuntu#g" "$_f"
        done
      }
      _rewrite_one /etc/apt/sources.list
      for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -f "$f" ] || continue
        _rewrite_one "$f"
      done
      apt_retry 10 apt_update || { cat "$APT_LOG" >&2; exit 1; }
    else
      cat "$APT_LOG" >&2
      exit 1
    fi
  fi
  apt_retry 3 apt_install || { echo '依赖安装失败，apt 最后输出：' >&2; tail -5 "$APT_LOG" >&2; exit 1; }
else
  echo "目前支持 Alpine、Debian、Ubuntu。" >&2; exit 1
fi
# ===== 自动对时 =====
# 名词小词典：对时 = 让服务器时钟和网上的标准时间保持一致；时钟不准，「最后上网」时间就会跟着错。
# 名词小词典：容器 = docker / podman / LXC / OpenVZ 这类「小鸡」，时钟由宿主机（母鸡）管，自己改不了。
# 容器直接跳过，什么都不装（以前会去装对时软件，每次装、每次超时，看起来像卡住）。
# 已经在对时就不动；装了但没开的直接打开，不再在 timesyncd 和 chrony 之间来回换。
in_container() {
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt -c -q 2>/dev/null; then return 0; fi
  if [ -f /run/.containerenv ] || [ -f /.dockerenv ]; then return 0; fi
  if [ -d /proc/vz ] && [ ! -d /proc/bc ]; then return 0; fi
  if tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -q '^container='; then return 0; fi
  return 1
}
time_sync() {
  if in_container; then
    echo '  这台是容器，时间跟着宿主机走，不用自己对时，跳过'
    return 0
  fi
  if command -v rc-update >/dev/null 2>&1 && [ ! -d /run/systemd/system ]; then
    if rc-service chronyd status >/dev/null 2>&1 || rc-service ntpd status >/dev/null 2>&1; then
      echo '  已经在自动对时'
      return 0
    fi
    echo '  安装对时服务 chrony…'
    timeout 120 apk add --no-cache chrony >/dev/null 2>&1 || { echo '  对时服务没装上，跳过（不影响 liuliang 使用）'; return 0; }
    rc-update add chronyd default >/dev/null 2>&1 || true
    if timeout 20 rc-service chronyd start >/dev/null 2>&1; then
      echo '  已打开自动对时'
    else
      rc-update del chronyd default >/dev/null 2>&1 || true
      echo '  这台机器不能自己对时（时间跟着母鸡走），已跳过'
    fi
  elif [ -d /run/systemd/system ]; then
    for _u in chronyd chrony ntp ntpd ntpsec systemd-timesyncd; do
      if systemctl is-active --quiet "$_u" 2>/dev/null; then echo '  已经在自动对时'; return 0; fi
    done
    if systemctl cat systemd-timesyncd >/dev/null 2>&1; then
      timeout 30 systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
    elif systemctl cat chrony >/dev/null 2>&1; then
      timeout 30 systemctl enable --now chrony >/dev/null 2>&1 || true
    else
      echo '  安装对时服务 systemd-timesyncd（最多等 2 分钟）…'
      if ! DEBIAN_FRONTEND=noninteractive timeout 120 apt-get install -y -o DPkg::Lock::Timeout=60 systemd-timesyncd >/dev/null 2>&1; then
        echo '  对时服务没装上，跳过（不影响 liuliang 使用）'
        return 0
      fi
      timeout 30 systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
    fi
    timeout 15 timedatectl set-ntp true >/dev/null 2>&1 || true
    echo '  已打开自动对时'
  fi
  return 0
}
echo '检查服务器时间同步…'
time_sync || true
cat > "$jobdir/liuliang.py" <<'LIULIANG_PYTHON'
#!/usr/bin/env python3
"""Per-IP port traffic accounting. Python standard library only."""
import argparse
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import sqlite3
import struct
import subprocess
import sys
import threading
import time
import unicodedata

VERSION = '1.4.0'
CONFIG = Path('/etc/liuliang/config.json')
DATA = Path('/var/lib/liuliang')
TABLE = 'liuliang_v1'
# 1.0.45 屏蔽用的 nft 表名，只用来在更新时清掉旧表（1.0.46 起屏蔽只隐藏显示，不再写内核）。
BLOCK_TABLE = 'liuliang_block'
PROGRAM = Path('/usr/local/lib/liuliang/liuliang.py')
# 每隔多少秒把计数写进数据库一次。60 秒：最后上网时间误差不超过 1 分钟。
INTERVAL = 60
POLL = 2
LOCK = Path('/run/liuliang.lock')
# 某次 ss/conntrack 读空时，已断开的流还留这么久，避免基线丢失后把累计字节再加一遍。
FLOW_KEEP = 120
# nft set 元素超时秒数，必须与 rules() 里 `timeout 8d` 保持一致。
# 每次有包命中，内核会把该元素的 expires 重置为该值，因此可以用它
# 反推出"最后一个包"的时间（约 1 秒精度），而不用采样时刻代替。
SET_TIMEOUT = 8 * 86400
# 展示过滤阈值：近7天总流量低于该值的 IP 不在表格中显示（也不计入合计）。
# 默认 0：有流量就显示，轻度使用的人也能看到。想隐藏小流量可在
# /etc/liuliang/config.json 里加 "min_kb": 800（单位 KB）。
MIN_TRAFFIC_BYTES = 0
# 网站（文件分享网盘等非代理的对外 TCP 服务）访客的显示门槛。打开一次分享页
# 只有几 KB，扫描器打一枪也是几 KB；上传/下载一个文件就会超过这个值。
# 800KB 门槛只管节点流量，网站访客按这里单独判断。
WEB_MIN_BYTES = 20 * 1024
# 后台每隔这么久重新看一次本机监听端口：装好 liuliang 之后才装的网站/节点
# （或者换了端口）会自动并入统计，不用再重跑安装。连续两次都看到才并入，
# 避免临时起来又关掉的端口混进来。
RESCAN = 60
# 两次采样隔了这么久以上，就是后台停过（更新、重启服务、卡住）。内核计数（nft、网卡）
# 停着的时候照样在数，下一次采到的是这一整段攒下的字节。
GAP = 3 * INTERVAL


def run(args, **kwargs):
    return subprocess.run(args, check=True, text=True, **kwargs)


def ports(value):
    pieces = re.split(r'[,\s]+', value.strip())
    if not pieces or any(not re.fullmatch(r'[0-9]{1,5}', p) for p in pieces):
        raise ValueError('端口格式应为 443 或 443,8443')
    result = sorted(set(map(int, pieces)))
    if any(p < 1 or p > 65535 for p in result) or len(result) > 64:
        raise ValueError('端口须在 1–65535，最多64个')
    return result


def rules(selected, web=(), forward=False, track_ports=False):
    """up/down 四个集合按 IP 数全部端口的字节；web4/web6 只数网站端口（两个方向合计）。
    track_ports=True 时再建 port4/port6 集合，在内核逐包记录 (IP, 端口)，避免短连接或 IPv6 漏记端口。

    forward=True 再加一条 forward 链：中转机用 iptables/nft 把端口转发给别的机器、
    Docker 用 -p 映射的端口，包不进 input/output，只走 forward，以前一个字节都数不到。
    转发后目的端口已经被改掉，所以按 conntrack 里客户端最初连的端口（ct original proto-dst）认。
    本机进程收发的包不走 forward，不会和 input/output 重复。
    只认做过目的地址转换（ct status dnat）的连接：本机兼做 WireGuard 等网关时，
    别人借道出去访问外网 443 的流量不会被错算进来。
    """
    selected = ports(','.join(map(str, selected)))
    portset = '{ ' + ', '.join(map(str, selected)) + ' }'
    web = sorted(set(web) & set(selected))
    webset = '{ ' + ', '.join(map(str, web)) + ' }'
    lines = ['table inet ' + TABLE + ' {']
    names = [(d, v) for d in ('up', 'down') for v in (4, 6)]
    if web:
        names += [('web', 4), ('web', 6)]
    for direction, version in names:
        lines.append(f' set {direction}{version} {{ type ipv{version}_addr; flags dynamic,timeout; timeout 8d; size 16384; }}')
    if track_ports:
        for version in (4, 6):
            lines.append(f' set port{version} {{ type ipv{version}_addr . inet_service; flags dynamic,timeout; timeout 8d; size 16384; }}')
    for chain, direction, field, address in [('input','up','dport','saddr'), ('output','down','sport','daddr')]:
        lines.append(f' chain {chain} {{ type filter hook {chain} priority 11; policy accept;')
        for version, family in [(4, 'ip'), (6, 'ip6')]:
            for protocol in ('tcp', 'udp'):
                pt = f' update @port{version} {{ {family} {address} . {protocol} {field} }}' if (track_ports and chain == 'input') else ''
                lines.append(f'  meta nfproto ipv{version} {protocol} {field} {portset} update @{direction}{version} {{ {family} {address} counter }}{pt}')
            if web:
                lines.append(f'  meta nfproto ipv{version} tcp {field} {webset} update @web{version} {{ {family} {address} counter }}')
        lines.append(' }')
    if forward:
        # 名词小词典：original = 客户端发来的方向（客户端是源地址）；reply = 回给客户端的方向（客户端是目的地址）。
        lines.append(' chain forward { type filter hook forward priority 11; policy accept;')
        for version, family in [(4, 'ip'), (6, 'ip6')]:
            for direction, ct, address in [('up', 'original', 'saddr'), ('down', 'reply', 'daddr')]:
                pt = f' update @port{version} {{ {family} {address} . ct original proto-dst }}' if (track_ports and direction == 'up') else ''
                lines.append(f'  meta nfproto ipv{version} meta l4proto {{ tcp, udp }} ct status dnat ct direction {ct} ct original proto-dst {portset} update @{direction}{version} {{ {family} {address} counter }}{pt}')
        lines.append(' }')
    return '\n'.join(lines + ['}', ''])


def nft_rules(selected, web=()):
    """优先启用内核逐包端口记录 + forward 链；旧内核不支持时自动逐级回退。"""
    for fwd, tp in ((True, True), (False, True), (True, False)):
        text = rules(selected, web, forward=fwd, track_ports=tp)
        if nft_works(text)[0]:
            return text
    return rules(selected, web)


def ensure_table():
    probe = subprocess.run(['nft','list','table','inet',TABLE], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if probe.returncode == 0:
        return False
    run(['nft','-f','/etc/liuliang/counters.nft'], capture_output=True)
    return True


def parse_duration(value):
    """把 expires 超时转成秒。

    不同 nft 版本的 -j 输出里，expires 可能是数字（秒），也可能是
    '7d23h59m' 或 '26s484ms' 这样的字符串。毫秒单位必须写在前面，
    否则 '484ms' 会被拆成 484 分钟。拿不到有效值时返回 None，
    调用方回退到采样时刻（精度降级，但不崩）。
    """
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return int(value)
    text = str(value or '').strip()
    if re.fullmatch(r'[0-9]+', text):
        return int(text)
    total = 0
    seen = False
    for amount, unit in re.findall(r'([0-9]+)\s*(ms|[dhms])', text):
        seen = True
        total += int(amount) * {'d': 86400, 'h': 3600, 'm': 60, 's': 1, 'ms': 0.001}[unit]
    if not seen:
        return None
    return int(total) or None


# 名词小词典：私有地址 = 10.x、172.16-31.x、192.168.x；CGNAT = 100.64-127.x（运营商级 NAT）。
# NAT 小鸡上，商家网关会把所有来访地址换成它自己的私有地址（如 10.91.0.1），
# 这时看不到真实 IP，但流量还是要算，所以这两类地址也入库。
NAT_NETS = [ipaddress.ip_network(n) for n in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10')]


def nat_gateway(route='/proc/net/route'):
    """本机只有内网地址、默认网关也是内网地址时返回网关（NAT 小鸡，如 10.91.0.1），否则空。"""
    try:
        for line in Path(route).read_text().splitlines()[1:]:
            f = line.split()
            if len(f) > 2 and f[1] == '00000000' and f[2] != '00000000':
                gw = str(ipaddress.IPv4Address(struct.pack('<I', int(f[2], 16))))
                return gw if ipaddress.ip_address(gw).is_private else ''
    except (OSError, ValueError):
        pass
    return ''


def is_nat_ip(value):
    try:
        ip = ipaddress.ip_address(str(value))
    except ValueError:
        return False
    return ip.version == 4 and any(ip in n for n in NAT_NETS)


def acceptable_ip(value):
    """可入库的地址：公网地址，以及私有/CGNAT 地址（NAT 小鸡的网关）。回环、组播、链路本地、保留丢掉。

    Python 3.9 的 IPv4Address.is_global 不排除组播，所以这里逐项判断。
    """
    try:
        ip = ipaddress.ip_address(str(value))
    except ValueError:
        return None
    if is_nat_ip(ip):
        return ip
    if ip.is_multicast or ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved or ip.is_unspecified:
        return None
    if getattr(ip, 'is_global', True) is False:
        return None
    return ip


def parse_counters(document):
    """返回 {(set 名, ip): (累计字节数, expires)}。

    expires 是该元素距离超时还剩的秒数（nft -j 输出）；元素每次被包命中
    都会被重置为 SET_TIMEOUT。若 nft 没给 expires（如旧版本），则为 None。
    """
    result = {}
    def walk(obj, setname):
        if isinstance(obj, dict):
            counter = obj.get('counter')
            value = obj.get('val', obj.get('elem'))
            if isinstance(counter, dict) and 'bytes' in counter:
                ip = acceptable_ip(value)
                if ip is not None:
                    try:
                        result[(setname, str(ip))] = (
                            int(counter['bytes']),
                            parse_duration(obj.get('expires')),
                        )
                    except (TypeError, ValueError):
                        pass
            for child in obj.values():
                walk(child, setname)
        elif isinstance(obj, list):
            for child in obj:
                walk(child, setname)
    for entry in document.get('nftables', []):
        obj = entry.get('set', {})
        if obj.get('name') in ('up4','down4','up6','down6','web4','web6'):
            walk(obj.get('elem', []), obj['name'])
    return result


def parse_nft_ports(document):
    """从 nft -j 的 port4/port6 集合里解析 [(ip, port, expires)]。"""
    result = []
    def walk(obj):
        if isinstance(obj, dict):
            if 'elem' in obj and isinstance(obj['elem'], dict):
                elem = obj['elem']
                val = elem.get('val')
                exp = parse_duration(elem.get('expires'))
                if isinstance(val, dict) and isinstance(val.get('concat'), list) and len(val['concat']) >= 2:
                    ip = acceptable_ip(val['concat'][0])
                    try:
                        port = int(val['concat'][1])
                    except (TypeError, ValueError):
                        port = None
                    if ip is not None and port is not None and 1 <= port <= 65535:
                        result.append((str(ip), port, exp))
                return
            if isinstance(obj.get('concat'), list) and len(obj['concat']) >= 2:
                ip = acceptable_ip(obj['concat'][0])
                try:
                    port = int(obj['concat'][1])
                except (TypeError, ValueError):
                    port = None
                if ip is not None and port is not None and 1 <= port <= 65535:
                    result.append((str(ip), port, None))
                return
            for child in obj.values():
                walk(child)
        elif isinstance(obj, list):
            for child in obj:
                walk(child)
    for entry in document.get('nftables', []):
        obj = entry.get('set', {})
        if obj.get('name') in ('port4', 'port6'):
            walk(obj.get('elem', []))
    return result


def open_db(path=None):
    c = sqlite3.connect(str(path or DATA / 'history-v1.db'), timeout=30)
    c.execute('PRAGMA journal_mode=WAL')
    c.executescript('''
        CREATE TABLE IF NOT EXISTS clients(ip TEXT PRIMARY KEY, country TEXT DEFAULT '', city TEXT DEFAULT '', isp TEXT DEFAULT '', last_seen REAL NOT NULL, geo_due REAL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS traffic(ts REAL NOT NULL, ip TEXT NOT NULL, bytes INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS traffic_ip_ts ON traffic(ip,ts);
        CREATE INDEX IF NOT EXISTS traffic_ts ON traffic(ts);
        CREATE TABLE IF NOT EXISTS counters(name TEXT, ip TEXT, bytes INTEGER NOT NULL, PRIMARY KEY(name,ip));
        CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS flows(key TEXT PRIMARY KEY, up INTEGER NOT NULL, down INTEGER NOT NULL, seen REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS pending(ip TEXT PRIMARY KEY, bytes INTEGER NOT NULL, last_seen REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS sites(ts REAL NOT NULL, ip TEXT NOT NULL, host TEXT NOT NULL, bytes INTEGER NOT NULL, hits INTEGER NOT NULL, last REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS sites_ip_ts ON sites(ip,ts);
        CREATE INDEX IF NOT EXISTS sites_ts ON sites(ts);
        CREATE TABLE IF NOT EXISTS ip_ports(ip TEXT NOT NULL, port INTEGER NOT NULL, last_seen REAL NOT NULL, PRIMARY KEY(ip, port));
    ''')
    # web：这一笔字节里走网站端口的部分（不另算，web <= bytes）。老库自动加列。
    for table in ('traffic', 'pending'):
        if 'web' not in [row[1] for row in c.execute(f'PRAGMA table_info({table})')]:
            c.execute(f'ALTER TABLE {table} ADD COLUMN web INTEGER NOT NULL DEFAULT 0')
            c.commit()
    cols = [row[1] for row in c.execute('PRAGMA table_info(clients)')]
    if 'isp' not in cols:
        c.execute("ALTER TABLE clients ADD COLUMN isp TEXT DEFAULT ''")
        # Re-resolve existing rows once so they gain an ISP label.
        c.execute("UPDATE clients SET geo_due=0 WHERE country<>''")
        c.commit()
    # 1.0.42 以前国家只存两位代码（GB），表格只显示城市。重新查一次，换成「英国-伦敦」要的中文国家名。
    # 只做一次（记在 metadata 的 geo_cn）：接口偶尔只给两位代码、不给中文名，以前每次打开数据库
    # 都会把这些 IP 重新排进查询队列，每分钟查一遍、永远查不完，还把别的 IP 挤在后面。
    if c.execute("SELECT 1 FROM metadata WHERE key='geo_cn'").fetchone() is None:
        c.execute("UPDATE clients SET geo_due=0 WHERE length(country)=2 AND country GLOB '[A-Z][A-Z]'")
        c.execute("INSERT OR REPLACE INTO metadata VALUES('geo_cn','1')")
        c.commit()
    return c


def last_sample(c):
    """上一次采样的时间（metadata 里的 sample），没有就是 None。"""
    try:
        row = c.execute("SELECT value FROM metadata WHERE key='sample'").fetchone()
        return float(row[0]) if row else None
    except (sqlite3.OperationalError, TypeError, ValueError):
        return None


def boot_time(now):
    """这次开机的时刻。读不到 /proc/uptime 时返回 None。"""
    try:
        return now - float(Path('/proc/uptime').read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return None


def spread(n, start, end, floor=None, step=3600):
    """把 (start, end] 之间攒下的 n 字节按时间平摊，每小时一笔，返回 [(时间, 字节)]，合计正好 n。

    后台停过一阵再采到的字节，全记在采到的那一刻会让「近24小时」虚高、
    跨过重置日的流量算进错的计费周期。没有断档（不到 GAP）时整笔记在 end。
    floor：早于它的那几笔反正马上会被清理，不写。
    """
    if start is None or end - start <= GAP:
        return [(end, n)]
    k = max(1, int((end - start + step - 1) // step))
    out, given = [], 0
    for i in range(1, k + 1):
        part = n * i // k - given
        given += part
        t = end - (end - start) * (k - i) / k
        if floor is None or t >= floor:
            out.append((t, part))
    return out


def save_sample(c, current, now, reset=False):
    since = last_sample(c)
    if reset:
        # 计数是开机（或建表）后才开始的，最早只能从那时摊起。
        boot = boot_time(now)
        since = max(since, boot) if since is not None and boot is not None else None
        c.execute('DELETE FROM counters')
    previous = {(name, ip): n for name, ip, n in c.execute('SELECT name,ip,bytes FROM counters')}
    activity = {}
    web = {}
    last_seen = {}
    for (name, ip), (n, expires) in current.items():
        old = previous.get((name, ip), 0)
        delta = n - old if n >= old else n
        if delta > 0 and name.startswith('web'):
            # 网站端口的字节已经算在 up/down 里，这里只记其中多少是网站的。
            web[ip] = web.get(ip, 0) + delta
        elif delta > 0:
            activity[ip] = activity.get(ip, 0) + delta
            if expires is not None:
                # 该 set 元素在本轮采样内被包命中过：用 expires 反推最后
                # 一个包的时间（约 1 秒精度），比直接用采样时刻准得多。
                t = min(max(now - (SET_TIMEOUT - expires), 0), now)
                if t > last_seen.get(ip, 0):
                    last_seen[ip] = t
        c.execute('INSERT OR REPLACE INTO counters VALUES(?,?,?)', (name, ip, n))
    for name, ip in previous.keys() - current.keys():
        c.execute('DELETE FROM counters WHERE name=? AND ip=?', (name, ip))
    for ip, n in activity.items():
        # 断档后攒下的字节摊到「上次采样 ~ 最后一个包」之间：最后一个包之后肯定没有流量了。
        end = last_seen.get(ip, now)
        if since is None or now - since <= GAP or end <= since:
            start, end = None, now
        else:
            start = since
        w = min(web.get(ip, 0), n)
        for (ts, part), (_t, wpart) in zip(spread(n, start, end, now - 8 * 86400), spread(w, start, end, now - 8 * 86400)):
            if part > 0:
                c.execute('INSERT INTO traffic(ts,ip,bytes,web) VALUES(?,?,?,?)', (ts, ip, part, min(wpart, part)))
        # 取四个方向里最晚的那个包的时间；没有 expires 时回退到采样时刻；
        # max() 保证 last_seen 只增不减，避免时钟抖动造成时间倒退。
        c.execute('INSERT INTO clients(ip,last_seen) VALUES(?,?) ON CONFLICT(ip) DO UPDATE SET last_seen=max(clients.last_seen, excluded.last_seen)', (ip, last_seen.get(ip, now)))
    c.execute('DELETE FROM traffic WHERE ts<?', (now - 8*86400,))
    c.execute('DELETE FROM clients WHERE last_seen<?', (now - 8*86400,))
    c.commit()
    return activity


def geo_lookup_fallback(ip, timeout=2):
    """ipwho.is 失败或限流时的备用查询接口（ip-api.com 支持 zh-CN 和 ISP）。"""
    import urllib.parse, urllib.request
    clean = lambda s: ''.join(ch for ch in str(s or '') if ch.isprintable())[:60]
    for url in (
        'http://ip-api.com/json/' + urllib.parse.quote(ip, safe=':') + '?fields=status,country,countryCode,city,isp&lang=zh-CN',
        'https://ipapi.co/' + urllib.parse.quote(ip, safe=':') + '/json/',
    ):
        try:
            req = urllib.request.Request(url, headers={'User-Agent': 'liuliang/' + VERSION})
            with urllib.request.urlopen(req, timeout=timeout) as response:
                data = json.load(response)
            if 'status' in data:
                if data.get('status') == 'success':
                    co = clean(data.get('country') or data.get('countryCode'))
                    ci = clean(data.get('city'))
                    isp = clean(data.get('isp'))
                    if co or ci:
                        return co, ci, isp
            elif not data.get('error'):
                co = clean(data.get('country_name') or data.get('country'))
                ci = clean(data.get('city'))
                isp = clean(data.get('org'))
                if co or ci:
                    return co, ci, isp
        except Exception:
            continue
    raise ValueError('归属地查询暂不可用')


def geo_lookup(ip, timeout=2):
    # 用到时才加载网络模块，后台常驻时少占几 MB 内存。
    # timeout 是单次请求的上限：三个接口依次尝试，最坏约 3×timeout 秒。
    import urllib.parse, urllib.request
    clean = lambda s: ''.join(ch for ch in str(s or '') if ch.isprintable())[:60]
    try:
        url = 'https://ipwho.is/' + urllib.parse.quote(ip, safe=':') + '?fields=success,country,country_code,city,connection.isp&lang=zh-CN'
        req = urllib.request.Request(url, headers={'User-Agent':'liuliang/' + VERSION})
        with urllib.request.urlopen(req, timeout=timeout) as response:
            data = json.load(response)
        if not data.get('success'):
            raise ValueError('归属地查询暂不可用')
        # Never render terminal control sequences supplied by an external service.
        connection = data.get('connection') or {}
        # 存国家中文名（如「英国」），表格里显示成「英国-伦敦」；接口没给中文名时退回两位代码。
        return clean(data.get('country') or data.get('country_code')), clean(data.get('city')), clean(connection.get('isp'))
    except Exception:
        return geo_lookup_fallback(ip, timeout)


def place_name(country, city):
    """表格里的城市栏：国家-城市，如「英国-伦敦」。城市和国家同名（新加坡、香港）只写一个。"""
    country, city = (country or '').strip(), (city or '').strip()
    if country and city and city != country and not city.startswith(country):
        return country + '-' + city
    return city or country


def isp_display(raw):
    """Short carrier label: Chinese carriers in Chinese, others as returned."""
    s = ''.join(ch for ch in str(raw or '') if ch.isprintable()).strip()
    low = s.lower()
    if 'china mobile' in low or 'cernet' in low and 'mobile' in low or 'cmnet' in low:
        return '中国移动'
    if 'china telecom' in low or 'chinanet' in low or 'chinatelecom' in low:
        return '中国电信'
    if 'china unicom' in low or 'china united network' in low or 'unicom' in low:
        return '中国联通'
    if not s:
        return '-'
    return s[:18]


# 表格里运营商一栏最多显示这么宽（中文算 2），太长的截断加 …，让表格窄一点。
# 名词小词典：扫描 = 服务商或网上的机器人挨个探测端口，每个 IP 只来几 KB、从不真正上网；
# /16 = IP 的前两段相同（如 175.30.x.x），同一家机房/运营商的一批地址。
# 判定规则（门槛都可在 /etc/liuliang/config.json 里改，填 0 关闭该条）：
#   1. scan_tiny_kb（默认 16）：近7天总共不到这么多 KB；
#   2. scan_kb（默认 64）：不到这么多 KB，且只有一个方向有数据（另一方向 0 B）；
#   3. scan_batch（默认 5）个以上同一 /16 的新 IP，在 scan_window（默认 60）秒内先后出现，
#      每个都不到 scan_batch_kb（默认 50）KB：整批算扫描。
# 三条都只针对「访问日志里没打开过网站、也不是网站访客」的 IP，真人用户不会被藏。
def scan_ips(c, rows, config, opened, now, hasweb=True):
    kb = lambda key, d: int(config.get(key, d) or 0) * 1024
    tiny, small, batch_kb = kb('scan_tiny_kb', 16), kb('scan_kb', 64), kb('scan_batch_kb', 50)
    batch, window = int(config.get('scan_batch', 5) or 0), float(config.get('scan_window', 60) or 0)
    since = now - 604800
    # 每个 IP 两个方向的字节（nft 计数里 up=用户发来，down=发给用户）。
    dirs = {}
    for name, ip, n in c.execute('SELECT name,ip,bytes FROM counters'):
        if name.startswith('up'):
            dirs.setdefault(ip, [0, 0])[0] += n
        elif name.startswith('down'):
            dirs.setdefault(ip, [0, 0])[1] += n
    cand, bad = [], set()
    for r in rows:
        ip, w = r[0], r[4]
        if opened.get(ip) or ip.startswith(HY_PREFIX) or (hasweb and diff(c, ip, since, now, 'web') > 0):
            continue
        d = dirs.get(ip)
        if (tiny and w < tiny) or (small and w < small and d and min(d) == 0 and max(d) > 0):
            bad.add(ip); continue
        cand.append(r)
    if batch and window:
        groups = {}
        for r in cand:
            if r[4] >= batch_kb or ':' in r[0]:
                continue
            first = c.execute('SELECT min(ts) FROM traffic WHERE ip=?', (r[0],)).fetchone()[0] or now
            groups.setdefault('.'.join(r[0].split('.')[:2]), []).append((first, r[0]))
        for items in groups.values():
            items.sort()
            j = 0
            for i in range(len(items)):
                while items[i][0] - items[j][0] > window:
                    j += 1
                if i - j + 1 >= batch:
                    bad.update(ip for _t, ip in items[j:i + 1])
    return bad


def short(text, width=10):
    # 截断用两个点 '..'（各占 1 格），不用 '…'：它在有的终端占 1 格、有的占 2 格，会让表格对不齐。
    text = str(text); out = ''
    for ch in text:
        if ww(out + ch) > width - (2 if ww(text) > width else 0):
            return out + '..'
        out += ch
    return out


def ip_text(ip, wide):
    """表格「IP」栏：宽表完整显示；默认表里过长的 IPv6 只留前 20 格加 ..（通常是 /64 前缀，够认出是哪个用户），
    免得一行被撑到 90 多列、在 80 列的窗口里折行。完整地址用 liuliang --wide 看。"""
    text = str(ip)
    return text if wide or ':' not in text else short(text, 22)


def port_text(ports):
    """表格「端口」栏：46099，或 46099,46762；超过 2 个只显示前两个加数量（46099,46762+1），表格不被撑宽。"""
    ports = sorted(set(ports or []))
    if not ports:
        return '-'
    if len(ports) <= 2:
        return ','.join(map(str, ports))
    return ','.join(map(str, ports[:2])) + '+%d' % (len(ports) - 2)


def drop_local(counters, pairs, local):
    """把本机地址从 nft 计数和端口记录里去掉，返回 (计数, 端口记录)。

    本机自己连自己时（比如本机反向代理把请求转给绑定在内网地址上的节点，或者自己在机器上
    curl 自己的服务端口），nft 的 input/output 链会把它当成一次来访：表格里多出一行本机 IP。
    抓包和连接采样那边早就用本机地址排除了，这里补上 nft 这条路径。
    NAT 小鸡的网关地址是另一个内网地址，不受影响。
    """
    if not local:
        return counters, pairs
    kept = {key: value for key, value in counters.items() if key[1] not in local}
    kept_pairs = [pair for pair in pairs or () if pair[0] not in local]
    return kept, kept_pairs


def collect(config, sniffer=None, sites=None):
    if config.get('backend') == 'diag':
        hy = HyStats(config['ports']) if (config.get('diag') or {}).get('udp') == 'hysteria' else None
        diag_tick(config, True, sniffer=sniffer, sites=sites, hy=hy)
        if config.get('geo', True):
            geo_resolve()
        return
    with open(LOCK, 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        recreated = ensure_table()
        doc = json.loads(run(['nft','-j','list','table','inet',TABLE], capture_output=True).stdout)
        # 本机自己连自己不算访客（比如本机反向代理把请求转给绑定在内网地址上的节点）。
        current, port_pairs = drop_local(parse_counters(doc), parse_nft_ports(doc), local_ips())
        # 表格「端口」栏：这一分钟的连接快照里，这个 IP 连的是哪个本机端口。
        flows = read_flow_snapshot(config['ports'], port_sources())
        now = time.time()
        c = open_db()
        try:
            boot = boot_id()
            last_boot = c.execute("SELECT value FROM metadata WHERE key='boot'").fetchone()
            # 读不到开机编号时（''）不能当成本次换了开机：否则每秒都会把计数当重置、重复计入。
            reset = recreated or not last_boot or (bool(boot) and last_boot[0] != boot)
            delta_map = save_sample(c, current, now, reset)
            if sites is not None:
                sites.feed_ip_deltas(delta_map, now)
            record_nft_ports(c, port_pairs, now)
            record_ports(c, flows, now)
            save_realip(c, sniffer, now)
            take_pending(c, now)
            save_sites(c, sites, now)
            save_nic(c, now)
            c.execute("INSERT OR REPLACE INTO metadata VALUES('boot',?)", (boot,))
            c.execute("INSERT OR REPLACE INTO metadata VALUES('sample',?)", (str(now),))
            c.commit()
        finally:
            c.close()
    # Geo lookups run outside the lock: each one is a network round trip
    # (up to 10 per cycle), and holding the lock that long would stall any
    # concurrent `liuliang --once`. The DB itself is safe via WAL + busy timeout.
    if config.get('geo', True):
        geo_resolve()


def geo_resolve():
    now = time.time()
    # 归属地查询是联网的：给这一轮设一个时间预算，接口慢的时候先停，剩下的下一轮再查，
    # 不让它把每分钟一次的采样拖成好几分钟。
    deadline = time.time() + 8
    c = open_db()
    try:
        for ip, in c.execute('SELECT ip FROM clients WHERE geo_due<=? ORDER BY last_seen DESC LIMIT 10', (now,)).fetchall():
            if time.time() > deadline:
                break
            if ip.startswith(HY_PREFIX):   # hy2 按用户记的流量，没有 IP
                c.execute("UPDATE clients SET country='',city='hy2节点',geo_due=? WHERE ip=?", (now + 30 * 86400, ip)); c.commit(); continue
            if is_nat_ip(ip):   # 内网地址查不到归属地，不浪费网络
                c.execute("UPDATE clients SET country='',city='内网',geo_due=? WHERE ip=?", (now + 30 * 86400, ip)); c.commit(); continue
            try:
                country, city, isp = geo_lookup(ip, timeout=1.5)
                c.execute('UPDATE clients SET country=?,city=?,isp=?,geo_due=? WHERE ip=?', (country,city,isp,now+30*86400,ip))
            except Exception:
                c.execute('UPDATE clients SET geo_due=? WHERE ip=?', (now+86400,ip))
            c.commit()
    finally:
        c.close()


PROXY_PROCESS = re.compile(
    r'(xray|v2ray|sing-box|hysteria|tuic|juicity|shadowsocks|ss-server|ssserver|trojan|anytls|shadowtls|naive|gost|brook)',
    re.I,
)

def ephemeral_bounds():
    """本机临时端口区间。UDP 客户端套接字也落在这里，不能当成监听端口。"""
    try:
        low, high = Path('/proc/sys/net/ipv4/ip_local_port_range').read_text().split()[:2]
        return int(low), int(high)
    except (OSError, ValueError):
        return 32768, 60999


def in_ephemeral(port, bounds=None):
    low, high = bounds or ephemeral_bounds()
    return low <= port <= high


def split_host_port(token):
    match = re.search(r':([0-9]+)$', token)
    if not match:
        return None, None
    host = token[:match.start()]
    if host.startswith('[') and host.endswith(']'):
        host = host[1:-1]
    return host.split('%', 1)[0], int(match.group(1))


def bind_scope(host):
    """any=通配监听，loop=只有本机能连，public=绑在具体地址上。"""
    if host in ('*', '0.0.0.0', '::', ''):
        return 'any'
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return 'public'
    mapped = getattr(ip, 'ipv4_mapped', None)
    if mapped is not None:
        ip = mapped
    if ip.is_loopback or ip.is_link_local:
        return 'loop'
    return 'public'


def process_name(line):
    found = re.search(r'\(\("([^"]+)"', line)
    if found:
        return found.group(1)
    found = re.search(r'(?:^|\s)\d+/(\S+)', line)
    return found.group(1) if found else ''


def read_socket_table():
    # TCP 和 UDP 都要列出来：hy2 这类纯 UDP 代理只监听 UDP，
    # 以前只跑 -lntup（t = 仅 TCP），它的端口根本看不见。
    if shutil.which('ss'):
        commands = [['ss', '-H', '-lntup'], ['ss', '-H', '-lnup'],
                    ['ss', '-lntup'], ['ss', '-lnup']]
    else:
        commands = [['netstat', '-lntup'], ['netstat', '-lnup']]
    chunks = []
    for cmd in commands:
        try:
            chunks.append(run(cmd, capture_output=True).stdout)
        except (OSError, subprocess.CalledProcessError):
            continue
    return '\n'.join(chunks)


def iter_sockets(text):
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        words = stripped.split()
        head = words[0].lower()
        if head in ('netid', 'proto', 'state', 'active'):
            continue
        endpoints = []
        for word in words:
            host, port = split_host_port(word)
            if host is None or not 1 <= port <= 65535:
                continue
            endpoints.append((host, port))
        if not endpoints:
            continue
        host, port = endpoints[0]
        if head.startswith('udp'):
            proto = 'udp'
        elif head.startswith('tcp') or 'listen' in stripped.lower():
            proto = 'tcp'
        else:
            continue
        yield {'proto': proto, 'port': port, 'host': host, 'scope': bind_scope(host), 'line': stripped, 'name': process_name(stripped)}


def server_ports(group, bounds):
    """一个进程真正在对外服务的端口。

    ss -lu 会把 UDP 客户端的临时端口也列出来。代理若已有 TCP 监听，
    只保留同端口的 UDP，以及临时端口区间之外的 UDP（sing-box 一个进程里
    vless 走 TCP 443、hy2/tuic 走 UDP 8443 很常见，以前 8443 会漏掉）；
    纯 UDP 进程则丢掉临时端口，除非它只监听临时端口
    （NAT VPS 经常把内部端口分在这个区间里）。
    """
    tcp = {item['port'] for item in group if item['proto'] == 'tcp'}
    udp = [item for item in group if item['proto'] == 'udp']
    udp_open = [item for item in udp if item['scope'] != 'loop']
    if tcp:
        ports = set(tcp)
        ports.update(item['port'] for item in udp_open if item['port'] in tcp or not in_ephemeral(item['port'], bounds))
        return ports
    chosen = udp_open or udp
    outside = {item['port'] for item in chosen if not in_ephemeral(item['port'], bounds)}
    if outside:
        return outside
    return {item['port'] for item in chosen}


def detect_ports(proxy_only=True):
    """返回 (端口列表, 来源)。来源是 proxy / frontend / loopback / service / fallback / none。"""
    return scan_ports(proxy_only)[:2]


def scan_ports(proxy_only=True):
    """返回 (端口列表, 来源, 网站端口)。网站端口 = 非代理进程的对外 TCP 端口。

    除了代理端口（TCP+UDP），还会带上其他对外服务的 TCP 端口
    （比如文件传输网站），SSH 22 除外，这样哪台机器上的网站被谁访问了也能看到。
    """
    bounds = ephemeral_bounds()
    sockets = list(iter_sockets(read_socket_table()))
    grouped = {}
    for item in sockets:
        if not PROXY_PROCESS.search(item['line']):
            continue
        grouped.setdefault(item['name'] or item['line'], []).append(item)
    public, loopback = set(), set()
    for group in grouped.values():
        for port in server_ports(group, bounds):
            scopes = {item['scope'] for item in group if item['port'] == port}
            if 'any' in scopes or 'public' in scopes:
                public.add(port)
            else:
                loopback.add(port)
    # 非代理进程的对外 TCP 端口：文件传输网站、面板等。UDP 不收，
    # 不然 dhclient 这类客户端的 UDP 端口会混进来。
    service = {
        item['port'] for item in sockets
        if item['proto'] == 'tcp' and item['port'] != 22 and item['scope'] != 'loop'
        and not item['name'].startswith('sshd') and not PROXY_PROCESS.search(item['line'])
    }
    web = sorted(service)
    if proxy_only:
        if public:
            return sorted(public | service), 'proxy', web
        if loopback:
            if service:
                return sorted(service), 'frontend', web
            return sorted(loopback), 'loopback', web
        if service:
            return sorted(service), 'service', web
        return [], 'none', web
    fallback = set()
    for item in sockets:
        if item['port'] == 22 or item['scope'] == 'loop':
            continue
        if item['proto'] == 'tcp' or not in_ephemeral(item['port'], bounds):
            fallback.add(item['port'])
    return sorted(fallback), ('fallback' if fallback else 'none'), web


def listening_ports(proxy_only=True):
    """Return sorted ports to account.

    proxy_only=True: proxy listen ports (TCP and UDP, so a pure-UDP proxy like
    hysteria2 is included) plus other public TCP service ports (e.g. a
    file-transfer website), except SSH 22. Loopback-only proxies fall through
    to the public TCP ports in front of them (nginx/caddy), because client
    addresses never appear on 127.0.0.1. UDP client sockets are not included.
    proxy_only=False: public TCP listeners except SSH 22, plus UDP listeners
    outside the ephemeral range.
    """
    return detect_ports(proxy_only)[0]


def port_notes(selected, text=None):
    """统计的端口本机有没有在对外监听。返回给人看的提示（空 = 都正常，或读不到监听表）。

    手动填端口最常见的两种填错：NAT 小鸡填了商家给的外网端口（本机监听的是内部端口），
    或者填了只绑 127.0.0.1 的代理端口（来访全是本机反代，看不到用户 IP）。
    中转/Docker 转发的端口本机也没人监听，但 forward 链能数到，所以只提醒、不拦。
    """
    try:
        sockets = list(iter_sockets(read_socket_table() if text is None else text))
    except Exception:
        return []
    if not sockets:
        return []
    public = {item['port'] for item in sockets if item['scope'] != 'loop'}
    loop = {item['port'] for item in sockets if item['scope'] == 'loop'} - public
    local = [p for p in selected if p in loop]
    gone = [p for p in selected if p not in public and p not in loop]
    notes = []
    if local:
        notes.append('端口 %s 只监听在 127.0.0.1：来访都是本机反代转进来的，看不到用户 IP，'
                     '要统计前面对外的那个端口（如 443）' % ','.join(map(str, local)))
    if gone:
        notes.append('本机没有程序在监听端口 %s：NAT 小鸡要填内部端口（不是商家给的外网端口）；'
                     '是中转/Docker 转发的端口就不用管这条' % ','.join(map(str, gone)))
    # UDP 临时端口多半是代理自己往外连的客户端套接字，不列出来。
    bounds = ephemeral_bounds()
    others = sorted({item['port'] for item in sockets
                     if item['scope'] != 'loop' and item['port'] != 22 and item['port'] not in selected
                     and (item['proto'] == 'tcp' or not in_ephemeral(item['port'], bounds))})
    if notes and others:
        notes.append('本机在对外监听的其他端口：' + ','.join(map(str, others[:20])))
    return notes


def load_config():
    """读配置给各个命令用；读不到时说人话，不甩一行 Errno。"""
    try:
        data = json.loads(CONFIG.read_text())
    except FileNotFoundError:
        raise RuntimeError('还没有安装 liuliang（找不到 %s），请先运行一键安装' % CONFIG) from None
    except PermissionError:
        raise RuntimeError('请使用 root 运行 liuliang') from None
    except ValueError:
        raise RuntimeError('配置文件 %s 损坏了，重跑一键安装即可修复（流量记录会保留）' % CONFIG) from None
    if not isinstance(data, dict) or not data.get('ports'):
        raise RuntimeError('配置文件 %s 里没有端口，重跑一键安装即可修复（流量记录会保留）' % CONFIG)
    return data


def write_config(config):
    """先写临时文件再改名。直接覆盖写的那一瞬间文件是空的/半截的，
    后台或另一个 liuliang 命令正好在读就会报错；写到一半断电还会把配置弄丢。
    临时文件名带进程号：两个 liuliang 命令同时保存（后台并入新端口 + 用户改设置）
    不会抢同一个临时文件而报「找不到文件」。"""
    tmp = CONFIG.with_name('%s.%d.tmp' % (CONFIG.name, os.getpid()))
    try:
        with open(tmp, 'w') as handle:
            handle.write(json.dumps(config, ensure_ascii=False, indent=2) + '\n')
            handle.flush()
            os.fsync(handle.fileno())
        tmp.chmod(0o600)
        os.replace(str(tmp), str(CONFIG))
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass


def saved_config():
    """已安装时读出端口和城市查询开关。读不到就当没装过。"""
    try:
        data = json.loads(CONFIG.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or not data.get('ports'):
        return None
    return data


def merge_ports(saved, detected, cap=64):
    """原有端口一个不删，新检测到的从小到大往里加，总数不超过 cap。

    以前是合并后排序再截前 64 个：原有端口号大、新端口号小时，原有端口反而被挤掉。
    """
    saved = sorted(set(saved))
    extra = sorted(set(detected or []) - set(saved))[:max(cap - len(saved), 0)]
    return sorted(saved + extra)


def resolve_install(existing, args, detected=None):
    """决定这次安装用哪些端口、是否查城市、是不是在更新。

    更新时保留原来的端口和城市查询开关：新检测到的端口会自动并进来
    （老版本可能漏检，比如纯 UDP 代理的端口），但已有端口一个不删，
    避免代理重启瞬间检测不到导致端口丢失。只有命令行明确写了 --ports
    / --geo 才覆盖。流量数据库不在这里处理，调用方不能删它。
    """
    updating = existing is not None
    if args.ports:
        selected = ports(args.ports)
    elif updating:
        saved = ports(','.join(str(port) for port in existing['ports']))
        new_ports = merge_ports(saved, detected)
        selected = ports(','.join(str(port) for port in new_ports))
    elif detected:
        selected = ports(','.join(str(port) for port in detected))
    else:
        raise RuntimeError('未检测到任何监听端口：请先把节点装好，再重跑一键安装')
    if args.geo is not None:
        geo = args.geo != 'no'
    elif updating:
        geo = bool(existing.get('geo', True))
    else:
        geo = True
    return selected, geo, updating


def table_loaded():
    probe = subprocess.run(['nft', 'list', 'table', 'inet', TABLE], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return probe.returncode == 0


def stop_service(init):
    cmd = ['systemctl', 'stop', 'liuliang'] if init == 'systemd' else ['rc-service', 'liuliang', 'stop']
    subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def normalize_ip(value):
    """ss / conntrack 里的地址转成可入库的 IP。IPv4 映射地址先拆成 IPv4。"""
    text = str(value or '').strip().strip('[]')
    if not text:
        return None
    try:
        ip = ipaddress.ip_address(text.split('%', 1)[0])
    except ValueError:
        return None
    mapped = getattr(ip, 'ipv4_mapped', None)
    if mapped is not None:
        ip = mapped
    return acceptable_ip(ip)


def nft_works(nft_text):
    """nft -c 会连内核。容器没给 NET_ADMIN 时这里就是 Operation not permitted。"""
    import tempfile
    try:
        with tempfile.NamedTemporaryFile(mode='w', suffix='.nft') as handle:
            handle.write(nft_text)
            handle.flush()
            run(['nft', '-c', '-f', handle.name], capture_output=True)
        return True, ''
    except (OSError, subprocess.CalledProcessError) as exc:
        stderr = getattr(exc, 'stderr', None) or ''
        lines = stderr.strip().splitlines()
        return False, (lines[-1] if lines else '')


# 名词小词典：本机地址 = 这台机器网卡上配的 IP。
# conntrack 和抓包看到的是「所有经过的连接」，不只是连进来的：节点替用户去访问外面网站的 443，
# 目的端口也是 443。统计端口里正好有 443 时，以前这些往外连的流量会被记到本机自己的 IP 头上
# （表格里多出一行本机 IP，流量巨大）。用本机地址把「自己发起的」排除掉。
_LOCAL_IPS = [0.0, frozenset()]


def parse_local_ips(text):
    """ip -o addr 的输出里取出全部本机地址。"""
    out = set()
    for found in re.finditer(r'\binet6?\s+([0-9A-Fa-f:.]+)', text or ''):
        try:
            out.add(str(ipaddress.ip_address(found.group(1))))
        except ValueError:
            continue
    return frozenset(out)


def local_ips(ttl=60):
    """本机地址，每分钟重读一次。读不到就是空集合（等于不排除，和以前一样）。"""
    now = time.monotonic()
    if not _LOCAL_IPS[0] or now - _LOCAL_IPS[0] > ttl:
        try:
            found = parse_local_ips(subprocess.run(['ip', '-o', 'addr', 'show'], capture_output=True, text=True, timeout=5).stdout)
        except (OSError, subprocess.SubprocessError):
            found = frozenset()
        # 这次没读到就沿用上次的，不要因为一次失败把本机流量又算进来。
        _LOCAL_IPS[:] = [now, found or _LOCAL_IPS[1]]
    return _LOCAL_IPS[1]


def read_ss():
    """先试 -H。老版 iproute2 不认识 -H 时退回带表头的输出，解析时会跳过表头。"""
    for cmd in (['ss', '-H', '-tin'], ['ss', '-tin']):
        try:
            return run(cmd, capture_output=True).stdout
        except (OSError, subprocess.CalledProcessError):
            continue
    return None


def ss_works():
    if not shutil.which('ss'):
        return False
    return read_ss() is not None


def conntrack_text():
    for path in ('/proc/net/nf_conntrack', '/proc/net/ip_conntrack'):
        try:
            with open(path, 'r', errors='replace') as handle:
                return handle.read()
        except OSError:
            continue
    return None


def capture_devices():
    """抓包只用默认路由那块网卡，避免同一包在两块网卡上各数一次。"""
    try:
        names = [name for _idx, name in socket.if_nameindex() if name != 'lo']
    except OSError:
        return []
    try:
        lines = Path('/proc/net/route').read_text().splitlines()[1:]
    except OSError:
        lines = []
    for line in lines:
        cols = line.split()
        if len(cols) >= 2 and cols[1] == '00000000' and cols[0] in names:
            return [cols[0]]
    return names[:1]


# ===== 整块网卡用量（和服务商后台对账用）=====
# 名词小词典：网卡 = 服务器连外网的那块网络接口（默认路由走的那块）；
# rx = 收到的字节（进站），tx = 发出的字节（出站）；/proc/net/dev 里是开机以来的累计值，重启会归零。
BILLING = {'both': '进+出', 'out': '出站', 'max': '取大'}


def boot_id():
    """这次开机的编号，每次开机都不一样；读不到返回空。"""
    try:
        return Path('/proc/sys/kernel/random/boot_id').read_text().strip()
    except OSError:
        return ''


def nic_bytes(dev, text=None):
    """读 /proc/net/dev，返回这块网卡的 (收, 发) 累计字节；读不到返回 None。"""
    try:
        text = Path('/proc/net/dev').read_text() if text is None else text
    except OSError:
        return None
    for line in text.splitlines():
        if ':' not in line:
            continue
        name, rest = line.split(':', 1)
        if name.strip() == dev:
            cols = rest.split()
            try:
                return int(cols[0]), int(cols[8])
            except (IndexError, ValueError):
                return None
    return None


def save_nic(c, now, dev=None, counts=None):
    """把这次和上次之间网卡多收/多发的字节存进 nic 表；计数变小（重启/换网卡）就从 0 算起。"""
    c.execute('CREATE TABLE IF NOT EXISTS nic(ts REAL NOT NULL, rx INTEGER NOT NULL, tx INTEGER NOT NULL)')
    if dev is None:
        devs = capture_devices()
        dev = devs[0] if devs else None
    if not dev:
        return
    counts = nic_bytes(dev) if counts is None else counts
    if counts is None:
        return
    rx, tx = counts
    row = c.execute("SELECT value FROM metadata WHERE key='nic'").fetchone()
    try:
        old = json.loads(row[0]) if row else None
    except ValueError:
        old = None
    booted = boot_id()
    if old and old.get('dev') == dev:
        since = last_sample(c)
        # 重启过：计数从 0 重新数。只看「计数变小」不够，重启后流量大、后台又停了一阵，
        # 新计数可能已经超过旧值，这时相减会少算，所以再对一下开机编号。
        rebooted = bool(booted and old.get('boot') and old['boot'] != booted)
        if rebooted or rx < old['rx'] or tx < old['tx']:
            # 读到的是开机以来的字节，最早只能从开机摊起。
            boot = boot_time(now)
            since = max(since, boot) if since is not None and boot is not None else None
        drx = rx if rebooted or rx < old['rx'] else rx - old['rx']
        dtx = tx if rebooted or tx < old['tx'] else tx - old['tx']
        if drx > 0 or dtx > 0:
            # 后台停过一阵：攒下的用量按时间摊开，不全算进采到的这一刻（以免跨重置日算错周期）。
            start = since if since is not None and now - since > GAP else None
            for (ts, prx), (_t, ptx) in zip(spread(drx, start, now, now - 40 * 86400), spread(dtx, start, now, now - 40 * 86400)):
                if prx > 0 or ptx > 0:
                    c.execute('INSERT INTO nic(ts,rx,tx) VALUES(?,?,?)', (ts, prx, ptx))
    c.execute("INSERT OR REPLACE INTO metadata VALUES('nic',?)", (json.dumps({'dev': dev, 'rx': rx, 'tx': tx, 'boot': booted}),))
    # 网卡数据很小，留 40 天，够覆盖一整个月的计费周期。
    c.execute('DELETE FROM nic WHERE ts<?', (now - 40 * 86400,))


def nic_usage(c, since, until):
    """这段时间网卡的 (收, 发) 合计。"""
    try:
        return tuple(c.execute('SELECT coalesce(sum(rx),0),coalesce(sum(tx),0) FROM nic WHERE ts>? AND ts<=?', (since, until)).fetchone())
    except sqlite3.OperationalError:
        return (0, 0)


# 名词小词典：计费周期 = 服务商每月重置流量的那一天到下个月同一天；
# 重置日是 31 号而这个月只有 30 天时，就按这个月最后一天算（月底对齐）。
def cycle_bounds(ts, day):
    """返回 ts 所在计费周期的 (开始, 结束) 时间戳，按北京时间（和表格一致）。"""
    import calendar
    day = min(max(int(day or 1), 1), 31)
    def start_of(y, m):
        return datetime(y, m, min(day, calendar.monthrange(y, m)[1]), tzinfo=Z)
    now = datetime.fromtimestamp(ts, Z)
    y, m = now.year, now.month
    start = start_of(y, m)
    if now < start:
        y, m = (y - 1, 12) if m == 1 else (y, m - 1)
        start = start_of(y, m)
    ny, nm = (y + 1, 1) if m == 12 else (y, m + 1)
    return start.timestamp(), start_of(ny, nm).timestamp()


def billing_figure(mode, rx, tx):
    return {'both': rx + tx, 'out': tx, 'max': max(rx, tx)}[mode]


def billing_lines(config, c, now):
    """合计下面那一行：服务商口径的整块网卡用量（精简显示）。"""
    d = nic_usage(c, now - 86400, now); w = nic_usage(c, now - 604800, now)
    a, b = cycle_bounds(now, config.get('reset_day', 1)); cyc = nic_usage(c, a, now)
    if not any(d + w + cyc):
        return []
    span = '%s~%s' % (datetime.fromtimestamp(a, Z).strftime('%m-%d'), datetime.fromtimestamp(b - 1, Z).strftime('%m-%d'))
    mode = config.get('billing', 'both')
    try:
        first = c.execute('SELECT min(ts) FROM traffic').fetchone()[0]
    except sqlite3.OperationalError:
        first = None
    since_note = (' · %s 起记' % datetime.fromtimestamp(first, Z).strftime('%m-%d %H:%M')) if (first and first > now - 604800 + 3600) else ''
    if mode in BILLING:
        return ['网卡  %s（%s）%s · 24小时 %s · 7天 %s%s' % (
            span, BILLING[mode], sz(billing_figure(mode, *cyc)), sz(billing_figure(mode, *d)), sz(billing_figure(mode, *w)), since_note)]
    return [
        '网卡  %s  %s%s' % (span, ' · '.join('%s %s' % (BILLING[k], sz(billing_figure(k, *cyc))) for k in ('out', 'both', 'max')), since_note),
        '提示: 核对服务商后台后可用 liuliang --billing 设置计费方式',
    ]


def set_billing(value=None):
    """liuliang --billing：改服务商计费方式。不带值时一步一步问。"""
    config = load_config()
    if value is None:
        value = ask_billing(config.get('billing', 'both'))
    config['billing'] = value
    write_config(config)
    print('已设置计费方式：' + BILLING.get(value, '不确定（三种都显示）'))


def parse_reset_day(text):
    """每月重置日：1-31 的整数，其他返回 None。"""
    text = str(text).strip()
    return int(text) if re.fullmatch(r'[0-9]{1,2}', text) and 1 <= int(text) <= 31 else None


def ask_reset_day(current=1):
    """问一次每月几号重置流量，直接回车 = 当前值（默认 1 号）。输错了再问。"""
    while True:
        got = ask('服务商每月几号重置流量？输入 1-31（直接回车 = %d 号；31 号遇到小月按月底算）：' % current)
        if not got:
            return current
        day = parse_reset_day(got)
        if day:
            return day
        print('请输入 1 到 31 之间的数字')


# 名词小词典：小流量 IP = 近7天总共不到 800KB 的 IP。服务商扫描服务器时会冒出一大堆这样的 IP，
# 打开「隐藏」后表格里就不显示它们（config.json 里 "min_kb": 800；关掉是 0）。
SMALL_KB = 800


def ask_small(current=0):
    """问一次要不要隐藏 800KB 以下的 IP。直接回车 = 保持现在的设置。返回 800 或 0。"""
    now = '现在：隐藏' if current else '现在：不隐藏'
    print('是否隐藏 800KB 以下的 IP？（服务商会扫描时建议打开）' + now)
    print('  1) 不隐藏' + ('  ← 直接回车' if not current else ''))
    print('  2) 隐藏' + ('  ← 直接回车' if current else ''))
    got = ask('输入序号：')
    if got == '1':
        return 0
    if got == '2':
        return SMALL_KB
    return SMALL_KB if current else 0


def set_small(value=None):
    """liuliang --small on|off：打开/关闭隐藏小流量 IP；不带参数就一步一步问。"""
    config = load_config()
    cur = int(config.get('min_kb') or 0)
    if value is None or value == '':
        kb = ask_small(cur)
    elif value in ('on', 'yes', '1'):
        kb = SMALL_KB
    elif value in ('off', 'no', '0'):
        kb = 0
    else:
        raise ValueError('用法：liuliang --small on（隐藏）或 liuliang --small off（不隐藏）')
    config['min_kb'] = kb
    write_config(config)
    print('已设置：' + ('隐藏 800KB 以下的 IP' if kb else '不隐藏小流量 IP'))


# 名词小词典：统计范围 = 统计哪些端口的流量。
#   整机：本机全部节点和网站端口（自动检测），以后新装的也自动并入；
#   指定端口：只统计填的端口，比如 10000 是网站、20000 是节点，就填 10000,20000，别的端口不管、也不自动加。
def ask_scope(existing=None, detected=(), web=()):
    """问统计范围。返回 None = 整机；返回端口列表 = 只统计这些端口。直接回车 = 保持现在的设置。"""
    manual = bool(existing) and existing.get('auto', True) is False
    print('统计范围（现在：' + ('只统计 ' + ','.join(map(str, existing['ports'])) if manual else '整机') + '）')
    print('  1) 整机：全部节点和网站端口，新装的自动并入' + ('' if manual else '  ← 直接回车'))
    print('  2) 指定端口：只统计你填的端口' + ('  ← 直接回车' if manual else ''))
    if detected:
        print('  检测到：' + ' · '.join('%d %s' % (p, '网站' if p in set(web) else '节点') for p in detected))
    got = ask('输入序号：')
    if got == '1' or (got != '2' and not manual):
        return None
    # 一次输入一个端口，回车；输完了直接回车结束。现在已经是指定端口时，第一个就直接回车 = 保持原来的。
    keep = list(existing['ports']) if manual else []
    print('一次输入一个端口按回车，输完了直接回车结束')
    picked = []
    while len(picked) < 64:
        tip = '（直接回车 = 保持 ' + ','.join(map(str, keep)) + '）' if keep and not picked else ''
        got = ask('  第 %d 个端口%s：' % (len(picked) + 1, tip))
        if not got:
            if picked:
                break
            if keep or not has_tty():
                return keep or None
            print('  至少输入一个端口')
            continue
        try:
            new = [p for p in ports(got) if p not in picked]
        except ValueError as exc:
            print('  ' + str(exc).replace('或 443,8443', ''))
            continue
        if not new:
            print('  %s 已经加过了' % got)
            continue
        picked += new
    picked = sorted(picked)[:64]
    print('  只统计：' + ','.join(map(str, picked)))
    for note in port_notes(picked):
        print('  注意：' + note)
    return picked


def set_scope(value=None):
    """liuliang --scope：改统计范围。all = 整机，10000,20000 = 只统计这些端口，不带参数就一步一步问。"""
    config = load_config()
    try:
        detected, _mode, service = scan_ports(True)
    except Exception:
        detected, service = [], []
    if value is None or value == '':
        scope = ask_scope(config, detected, service)
    elif value in ('all', 'auto'):
        scope = None
    else:
        scope = ports(value)
    # 整机：原来的端口一个不删（代理重启的瞬间可能检测不到），加上现在检测到的。
    selected = scope or merge_ports(config['ports'], detected)
    web = sorted((set(service) | set(config.get('web') or [])) & set(selected))
    config.update(ports=selected, web=web, auto=scope is None)
    # 先停后台再改：后台内存里还是旧端口，改完重启才会用新的。
    if systemd_running():
        subprocess.run(['systemctl', 'stop', 'liuliang'], capture_output=True)
    elif shutil.which('rc-service'):
        subprocess.run(['rc-service', 'liuliang', 'stop'], capture_output=True)
    try:
        if config.get('backend') == 'nft':
            reload_nft(config)   # 先把旧端口的计数落盘，再换统计规则
        write_config(config)
    finally:
        if systemd_running():
            subprocess.run(['systemctl', 'restart', 'liuliang'], capture_output=True)
        elif shutil.which('rc-service'):
            subprocess.run(['rc-service', 'liuliang', 'restart'], capture_output=True)
    print('已设置统计范围：' + ('整机（端口 ' + ','.join(map(str, selected)) + '，新装的自动并入）' if scope is None
                          else '只统计端口 ' + ','.join(map(str, selected))))
    # 一步一步问的时候 ask_scope 已经提醒过了。
    if scope is not None and value:
        for note in port_notes(selected):
            print('注意：' + note)


def set_block(value, unblock=False, assume_yes=False):
    """liuliang --block IP[/前缀] / --unblock IP[/前缀]：屏蔽或解除屏蔽。
    屏蔽只管显示：以后 liuliang 表格里不再显示它，实际连接不受影响。"""
    if os.geteuid() != 0:
        raise RuntimeError('请使用 root 运行 liuliang --block')
    config = load_config()
    target = normalize_block(value)
    if target is None:
        raise ValueError('屏蔽目标要是 IP 或网段，如 1.2.3.4 或 1.2.3.0/24')
    net = ipaddress.ip_network(target, strict=False)
    blocked = list(config.get('blocked') or [])
    if unblock:
        if target not in blocked:
            print('没有屏蔽过 ' + target)
            return
        blocked.remove(target)
        action = '已解除屏蔽：'
    else:
        if target in blocked:
            print('已经屏蔽了 ' + target)
            return
        if len(blocked) >= 1024:
            raise ValueError('屏蔽名单已满（1024 个），先解除几个再加')
        if not assume_yes and has_tty():
            scope = '' if net.prefixlen == net.max_prefixlen else '（整个网段，约 %d 个地址）' % net.num_addresses
            got = ask('确定屏蔽 %s 吗？以后 liuliang 表格里不再显示它%s [y/n]：' % (target, scope))
            if got.lower() not in ('y', 'yes'):
                print('已取消')
                return
        blocked.append(target)
        action = '已屏蔽：'
    config['blocked'] = sorted(blocked)
    write_config(config)
    print(action + target + ('（下次打开 liuliang 就能看到它）' if unblock else '（以后 liuliang 表格里不再显示，实际连接不受影响）'))


def list_blocked():
    """liuliang --blocked：列出屏蔽名单。"""
    config = load_config()
    blocked = config.get('blocked') or []
    if not blocked:
        print('(没有屏蔽任何 IP，屏蔽：liuliang --block IP)')
        return
    print(col('已屏蔽 %d 个（表格里不显示，liuliang --all 可以查看）' % len(blocked), B, C))
    info = {}
    try:
        c = sqlite3.connect(str(DATA / 'history-v1.db'), timeout=30)
        try:
            info = {ip: (country, city) for ip, country, city in c.execute('select ip,country,city from clients')}
        finally:
            c.close()
    except sqlite3.Error:
        pass
    for item in blocked:
        place = place_name(*info[item]) if item in info else ''
        print('  ' + item + (' · ' + place if place else ''))
    print(col('解除：liuliang --unblock IP', D))


def set_reset_day(value=None):
    """liuliang --reset-day N：改每月重置日；不带数字时一步一步问。"""
    config = load_config()
    if value is None:
        day = ask_reset_day(int(config.get('reset_day') or 1))
    else:
        day = parse_reset_day(value)
        if not day:
            raise ValueError('重置日要是 1 到 31 之间的数字')
    config['reset_day'] = day
    write_config(config)
    print('已设置：每月 %d 号重置流量' % day)


def ask_billing(current='both'):
    """问一次服务商怎么算流量。直接回车 = 当前/推荐的选项。"""
    keys = ['both', 'out', 'max', 'all']
    names = ['进+出双向（大多数服务商）', '只算出站', '进和出取大的那个', '不确定，三种都显示']
    print('你的服务商怎么算流量？（看服务商后台或套餐说明）')
    for i, n in enumerate(names, 1):
        print('  %d) %s%s' % (i, n, '  ← 直接回车' if keys[i-1] == current else ''))
    got = ask('输入序号：')
    return keys[int(got) - 1] if got in ('1', '2', '3', '4') else current


def raw_possible():
    if not hasattr(socket, 'AF_PACKET'):
        return False
    names = capture_devices()
    if not names:
        return False
    try:
        sock = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.ntohs(0x0003))
    except OSError:
        return False
    try:
        sock.bind((names[0], 0))
        return True
    except OSError:
        return False
    finally:
        sock.close()


def detect_diag_sources():
    """nft 不可用时还能怎么数字节。TCP 优先 ss（不要 NET_ADMIN），UDP 再看 conntrack / 抓包。"""
    tcp = 'ss' if ss_works() else None
    udp = None
    # 容器里 /proc/net/nf_conntrack 常常读得到、但一行都没有（这个网络空间里没开连接跟踪），
    # 以前只看「能不能读」就选了它，UDP 一个字节都数不到。至少有一条连接才算能用。
    if (conntrack_text() or '').strip():
        udp = 'conntrack'
        if tcp is None:
            tcp = 'conntrack'
    if (tcp is None or udp is None) and raw_possible():
        if tcp is None:
            tcp = 'raw'
        if udp is None:
            udp = 'raw'
    # 最后一招：hy2 节点自己的流量统计接口（只有 UDP 代理用得上）。
    if udp is None and hy_processes():
        udp = 'hysteria'
    return {'tcp': tcp, 'udp': udp}


_PORT_SOURCES = [0.0, {}]


def port_sources(ttl=3600):
    """表格「端口」栏的数据来源：TCP 看 ss，UDP 看 conntrack。每小时重测一次（ss 刚装上也能用上）。
    nft 机器也用这个：nft 只按 IP 计数，不记端口，端口只能从连接快照里看。
    conntrack 只要文件能读就算可用：机器上正好没连接的那一刻文件是空的，
    不能因此断定它没开（和 diag 后端不同，那里选了 conntrack 就会跳过别的办法，这里没有别的办法）。"""
    now = time.monotonic()
    if not _PORT_SOURCES[0] or now - _PORT_SOURCES[0] > ttl:
        sources = {}
        if ss_works():
            sources['tcp'] = 'ss'
        if conntrack_text() is not None:
            sources['udp'] = 'conntrack'
            sources.setdefault('tcp', 'conntrack')
        _PORT_SOURCES[:] = [now, sources]
    return _PORT_SOURCES[1]


def probe_backend(nft_text):
    ok, detail = nft_works(nft_text)
    if ok:
        return 'nft', {}, ''
    sources = detect_diag_sources()
    if sources.get('tcp') or sources.get('udp'):
        return 'diag', sources, detail
    raise RuntimeError(
        '这台机器用不了 nftables'
        + ('（' + detail + '）' if detail else '')
        + '，连接采样也起不来（ss、conntrack、抓包都不可用）。'
          'liuliang 需要其中一种来按 IP 统计流量。'
    )


def explain_diag(detail, sources):
    why = ('（' + detail + '）') if detail else ''
    tcp_how = {
        'ss': 'TCP 读取每个连接的收发字节',
        'conntrack': 'TCP 读取 conntrack',
        'raw': 'TCP 按网卡计数',
    }.get(sources.get('tcp'), 'TCP 统计不到')
    udp_how = {
        'conntrack': 'UDP 读取 conntrack',
        'raw': 'UDP 按网卡计数',
        'hysteria': 'UDP 读取 hy2 节点自带的流量统计（按用户，看不到来访 IP）',
    }.get(sources.get('udp'), 'UDP 统计不到（纯 UDP 代理如 hy2 这次没有字节数）')
    print('nftables 不可用' + why + '。改用连接采样，安装继续：' + tcp_how + '；' + udp_how + '。')


def parse_ss(text, selected):
    """ss -tin：本机端口上的 TCP 连接。bytes_received 是客户端上行，bytes_sent 是下行。"""
    flows = {}
    selected = set(selected)
    lines = text.splitlines()
    i, n = 0, len(lines)
    while i < n:
        line = lines[i]
        if not line.strip() or line[:1].isspace():
            i += 1
            continue
        endpoints = []
        for word in line.split():
            host, port = split_host_port(word)
            if host is None or not 1 <= port <= 65535:
                continue
            endpoints.append((host, port))
        info = []
        i += 1
        while i < n and lines[i][:1].isspace():
            info.append(lines[i])
            i += 1
        if len(endpoints) < 2:
            continue
        local_host, local_port = endpoints[0]
        peer_host, peer_port = endpoints[1]
        if local_port not in selected:
            continue
        blob = line + ' ' + ' '.join(info)
        sent = re.search(r'\bbytes_sent:(\d+)', blob) or re.search(r'\bbytes_acked:(\d+)', blob)
        recv = re.search(r'\bbytes_received:(\d+)', blob)
        if not sent and not recv:
            continue
        ip = normalize_ip(peer_host)
        if ip is None:
            continue
        up = int(recv.group(1)) if recv else 0
        down = int(sent.group(1)) if sent else 0
        key = 'tcp|%s|%s|%s|%s' % (local_host, local_port, peer_host, peer_port)
        flows[key] = (str(ip), up, down)
    return flows


# 名词小词典：nf_conntrack_acct = 内核「要不要给每条连接记字节数」的开关，默认关。
# 关着时 /proc/net/nf_conntrack 里只有五元组、没有 packets=/bytes=。端口栏只用五元组，
# 所以字节数可有可无：有就记下来（diag 后端数 UDP 字节用），没有就当 0。
CT_FLOW = re.compile(r'\bsrc=(\S+)\s+dst=(\S+)\s+sport=(\d+)\s+dport=(\d+)')
CT_BYTES = re.compile(r'\bbytes=(\d+)')


def parse_conntrack(text, selected, tcp=False, udp=False, local=()):
    """local：本机地址。源地址是本机的连接是本机自己往外连的，不是用户。"""
    flows = {}
    if not text or (not tcp and not udp):
        return flows
    selected = set(selected)
    for line in text.splitlines():
        head = line.split()
        if len(head) < 3 or head[2] not in ('tcp', 'udp'):
            continue
        proto = head[2]
        if (proto == 'tcp' and not tcp) or (proto == 'udp' and not udp):
            continue
        found = CT_FLOW.search(line)
        if not found:
            continue
        src, dst, sport, dport = found.groups()
        sport, dport = int(sport), int(dport)
        if dport not in selected:
            continue
        ip = normalize_ip(src)
        if ip is None or str(ip) in local:
            continue
        # 每个方向的 bytes=（如果有）跟在它自己的五元组后面、下一个五元组前面。
        reply = CT_FLOW.search(line, found.end())
        end = reply.start() if reply else len(line)
        up = CT_BYTES.search(line, found.end(), end)
        down = CT_BYTES.search(line, reply.end()) if reply else None
        prefix = 'ctcp' if proto == 'tcp' else 'udp'
        key = '%s|%s|%s|%s|%s' % (prefix, src, sport, dst, dport)
        flows[key] = (str(ip), int(up.group(1)) if up else 0, int(down.group(1)) if down else 0)
    return flows


def parse_ip_packet(pkt):
    if len(pkt) < 20:
        return None
    version = pkt[0] >> 4
    if version == 4:
        ihl = (pkt[0] & 0x0f) * 4
        if ihl < 20 or len(pkt) < ihl + 4:
            return None
        if int.from_bytes(pkt[6:8], 'big') & 0x1fff:
            return None
        total = int.from_bytes(pkt[2:4], 'big') or len(pkt)
        return pkt[9], str(ipaddress.IPv4Address(pkt[12:16])), str(ipaddress.IPv4Address(pkt[16:20])), pkt[ihl:], total
    if version != 6 or len(pkt) < 40:
        return None
    total = 40 + int.from_bytes(pkt[4:6], 'big')
    nxt = pkt[6]
    src = str(ipaddress.IPv6Address(pkt[8:24]))
    dst = str(ipaddress.IPv6Address(pkt[24:40]))
    off = 40
    seen = 0
    while nxt in (0, 43, 60) and seen < 8 and off + 2 <= len(pkt):
        nxt_next = pkt[off]
        ext_len = (pkt[off + 1] + 1) * 8
        if ext_len < 8 or off + ext_len > len(pkt):
            return None
        off += ext_len
        nxt = nxt_next
        seen += 1
    if nxt in (44, 51) or off > len(pkt):
        return None
    return nxt, src, dst, pkt[off:], total


def account_packet_port(pkt, ports, count_tcp, count_udp, local=()):
    """和 account_packet 一样，同时返回命中的本机服务端口：(ip, total, port)。"""
    parsed = parse_ip_packet(pkt)
    if not parsed:
        return None, 0, None
    proto, src, dst, l4, total = parsed
    if proto == 6 and not count_tcp:
        return None, 0, None
    if proto == 17 and not count_udp:
        return None, 0, None
    if proto not in (6, 17) or len(l4) < 4:
        return None, 0, None
    sport, dport = struct.unpack('!HH', l4[:4])
    if dport in ports and src not in local:
        ip, matched = normalize_ip(src), dport
    elif sport in ports and dst not in local:
        ip, matched = normalize_ip(dst), sport
    else:
        return None, 0, None
    if ip is None or total <= 0:
        return None, 0, None
    return str(ip), total, matched


def account_packet(pkt, ports, count_tcp, count_udp, local=()):
    ip, total, _port = account_packet_port(pkt, ports, count_tcp, count_udp, local)
    return ip, total


class PacketPump:
    """没权限改防火墙时，用 AF_PACKET 数选中端口的 IP 包长。只累计字节，不保存内容。"""

    def __init__(self, ports, count_tcp, count_udp, web=()):
        self.ports = set(ports)
        self.web = set(web)
        self.count_tcp = count_tcp
        self.count_udp = count_udp
        self.lock = threading.Lock()
        self.pending = {}
        self.pending_web = {}
        self.pending_ports = set()

    def start(self):
        if not hasattr(socket, 'AF_PACKET'):
            return False
        socks = []
        for name in capture_devices():
            try:
                sock = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.ntohs(0x0003))
                sock.bind((name, 0))
                sock.setblocking(False)
                socks.append(sock)
            except OSError:
                continue
        if not socks:
            return False
        threading.Thread(target=self._run, args=(socks,), daemon=True).start()
        return True

    def _run(self, socks):
        while True:
            readable, _, _ = select.select(socks, [], [], POLL)
            for sock in readable:
                try:
                    pkt = sock.recv(65535)
                except OSError:
                    continue
                local = local_ips()
                ip, n, port = account_packet_port(pkt, self.ports, self.count_tcp, self.count_udp, local)
                if ip and n > 0:
                    wip, wn = account_packet(pkt, self.web, self.count_tcp, False, local) if self.web else (None, 0)
                    with self.lock:
                        self.pending[ip] = self.pending.get(ip, 0) + n
                        if port is not None:
                            self.pending_ports.add((ip, port))
                        if wip and wn > 0:
                            self.pending_web[wip] = self.pending_web.get(wip, 0) + wn

    def drain(self):
        return self.drain_all()[0]

    def drain_all(self):
        with self.lock:
            data, web = self.pending, self.pending_web
            self.pending, self.pending_web = {}, {}
            return data, web

    def drain_ports(self):
        with self.lock:
            pairs = self.pending_ports
            self.pending_ports = set()
            return pairs


# ---- Hysteria2 自带的流量统计接口 ----
# 名词小词典：trafficStats = Hysteria2 配置里的一个开关，打开后它在本机开一个小接口，
# 报告每个用户收发了多少字节。容器小鸡（LXC 等）里 nftables、抓包都没权限，conntrack 也是空的，
# 纯 UDP 的 hy2 节点用别的办法一个字节都数不到，只能问它自己。
# 这个接口只给「用户」的流量，不给来访 IP，所以这类流量在表格里记成 hy2:端口（多用户时 hy2:端口/用户名）。
HY_PREFIX = 'hy2:'


def hy_processes():
    """正在运行的 hysteria 服务端：[(pid, 命令行, 工作目录)]。"""
    found = []
    for d in Path('/proc').glob('[0-9]*'):
        try:
            argv = [a.decode(errors='replace') for a in (d / 'cmdline').read_bytes().split(b'\0') if a]
            cwd = os.readlink(str(d / 'cwd'))
        except OSError:
            continue
        if argv and 'hysteria' in os.path.basename(argv[0]).lower() and 'server' in argv[1:]:
            found.append((d.name, argv, cwd))
    return found


def hy_config(argv, cwd):
    """hysteria 用的配置文件：-c / --config，没写时是工作目录下的 config.yaml。"""
    args = argv[1:]
    for i, arg in enumerate(args):
        key, eq, value = arg.partition('=')
        if key in ('-c', '--config'):
            value = value if eq else (args[i + 1] if i + 1 < len(args) else '')
            if value:
                return Path(cwd, value)
    return Path(cwd, 'config.yaml')


def hy_port(text):
    """配置里 listen 的端口（顶格的 listen: ":30133"）。"""
    got = re.search(r'^listen:\s*["\']?[^"\'\s#]*:(\d+)', text, re.M)
    return int(got.group(1)) if got else None


def hy_stats(text):
    """配置里已经有的 trafficStats：返回 (地址, 密钥)，没有返回 None。"""
    got = re.search(r'^trafficStats:[ \t]*\n((?:[ \t]+.*\n?|[ \t]*\n)*)', text, re.M)
    if not got:
        return None
    body = got.group(1)
    listen = re.search(r'^\s+listen:\s*["\']?([^"\'\s#]+)', body, re.M)
    secret = re.search(r'^\s+secret:\s*["\']?([^"\'\s#]*)', body, re.M)
    if not listen:
        return None
    addr = listen.group(1)
    # 只写了 :端口 时接口监听全部地址，本机用 127.0.0.1 访问。
    if addr.startswith(':'):
        addr = '127.0.0.1' + addr
    return addr, secret.group(1) if secret else ''


def hy_nodes(selected=None):
    """统计端口上正在跑的 hy2 节点：[(端口, 进程号, 配置文件, (地址, 密钥) 或 None)]。"""
    nodes = []
    for pid, argv, cwd in hy_processes():
        path = hy_config(argv, cwd)
        try:
            text = path.read_text()
        except OSError:
            continue
        port = hy_port(text)
        if port is None or (selected is not None and port not in selected):
            continue
        nodes.append((port, pid, path, hy_stats(text)))
    return sorted(nodes)


def hy_traffic(addr, secret, timeout=2):
    """读一次接口并清零：{用户: 字节}。读完清零，下一次拿到的就是这之间新增的。"""
    import urllib.request
    req = urllib.request.Request('http://' + addr + '/traffic?clear=1', headers={'Authorization': secret})
    with urllib.request.urlopen(req, timeout=timeout) as response:
        data = json.load(response)
    out = {}
    for user, v in (data or {}).items():
        if isinstance(v, dict):
            n = int(v.get('tx') or 0) + int(v.get('rx') or 0)
            if n > 0:
                out[str(user)] = n
    return out


def hy_names():
    """{端口: 节点名}。一键脚本把节点名写在配置旁边的 name 文件里（如 /etc/xray-node/nodes/1/name）。"""
    names = {}
    try:
        for port, _pid, path, _stats in hy_nodes():
            try:
                name = ''.join(ch for ch in path.with_name('name').read_text().strip() if ch.isprintable())
            except OSError:
                name = ''
            names[port] = name[:20]
    except Exception:
        pass
    return names


def hy_show(key):
    """表格 IP 栏：hy2:30133 → 端口 30133，hy2:30133/alice → 端口 30133/alice；真 IP 原样。"""
    key = str(key)
    return '端口 ' + key[len(HY_PREFIX):] if key.startswith(HY_PREFIX) else key


def hy_label(port, user):
    # 密码认证时 hysteria 把所有人都叫 user，这时只写端口。
    return HY_PREFIX + str(port) + ('' if user in ('', 'user') else '/' + ''.join(ch for ch in user if ch.isprintable())[:24])


def enable_hy_stats(selected, assume_yes=False):
    """给统计端口上还没开 trafficStats 的 hy2 节点打开它（先备份配置，再重启节点）。返回打开了几个。"""
    import secrets
    todo = [(port, pid, path) for port, pid, path, stats in hy_nodes(set(selected)) if stats is None]
    if not todo:
        return 0
    print('这台机器数不到 UDP 流量（容器里 nftables、抓包都没权限），hy2 节点 '
          + ','.join(str(p) for p, _pid, _path in todo) + ' 要打开它自带的流量统计才能统计。')
    print('  只在本机 127.0.0.1 上开一个带密钥的小接口，外面连不上；会先备份配置，节点重启几秒')
    if not assume_yes:
        got = ask('  现在打开吗？（推荐，直接回车）[y/n]：', 'y').lower()
        if got in ('n', 'no'):
            print('  已跳过，hy2 节点的流量这次统计不到。以后想开：重跑一键安装')
            return 0
    done = 0
    for port, pid, path in todo:
        original = None
        try:
            text = path.read_text()
            # 配置文件是 JSON、或者已经有 trafficStats 但读不出 listen：直接追加会写坏配置，
            # 节点重启会失败甚至起不来，交给用户手动处理。
            if text.lstrip().startswith('{'):
                print('  hy2 节点 %d 没打开：配置文件是 JSON 格式，请手动加上 trafficStats 后重启节点' % port)
                continue
            if re.search(r'^trafficStats[ \t]*:', text, re.M):
                print('  hy2 节点 %d 没打开：配置里已有 trafficStats 但读不到 listen，请手动检查' % port)
                continue
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(('127.0.0.1', 0))
                free = s.getsockname()[1]
            backup = path.with_name(path.name + '.liuliang-bak')
            if not backup.exists():
                shutil.copy2(str(path), str(backup))
            block = '\n# liuliang：流量统计接口，只在本机，按用户报告收发字节\ntrafficStats:\n  listen: 127.0.0.1:%d\n  secret: %s\n' % (free, secrets.token_hex(16))
            original = text
            path.write_text(text.rstrip('\n') + '\n' + block)
            why = restart_proxy(pid, 'hysteria', path)
            if why:
                # 节点没重启成功：把配置还原，免得留下「配置改了、进程还是旧的」的半截状态。
                path.write_text(original)
                print('  hy2 节点 %d：%s（配置已还原）' % (port, why))
            else:
                print('  hy2 节点 %d：已打开流量统计（原配置备份在 %s）' % (port, backup))
                done += 1
        except Exception as exc:
            if original is not None:
                try:
                    path.write_text(original)
                except OSError:
                    pass
            print('  hy2 节点 %d 没打开：%s' % (port, exc))
    return done


class HyStats:
    """后台每次采样时问一遍各个 hy2 节点的流量接口。节点重启、换配置后自动重新找。"""

    def __init__(self, ports):
        self.ports = set(ports)
        self.nodes = []
        self.refresh()

    def refresh(self):
        try:
            self.nodes = [(port, stats) for port, _pid, _path, stats in hy_nodes(self.ports) if stats]
        except Exception:
            self.nodes = []

    def drain(self):
        activity = {}
        for port, (addr, secret) in self.nodes:
            try:
                for user, n in hy_traffic(addr, secret).items():
                    label = hy_label(port, user)
                    activity[label] = activity.get(label, 0) + n
            except Exception:
                continue
        return activity


class ClosedWatcher:
    """`ss -E` 订阅内核的「TCP 连接关闭」事件，拿到每条连接关闭那一刻的收发字节。

    连接采样每 2 秒看一次 ss：网盘上传/下载、打开网页这种几百毫秒就结束的
    短连接，两次采样之间就断开了，以前一个字节都记不到。这里把关闭时的
    最终字节补进下一次采样。ss -E 用不了时（老内核/没权限）就只靠轮询。
    """

    def __init__(self, ports):
        self.ports = set(ports)
        self.lock = threading.Lock()
        self.closed = {}

    def start(self):
        if not shutil.which('ss'):
            return False
        threading.Thread(target=self._run, daemon=True).start()
        return True

    def _run(self):
        commands = [['ss', '-E', '-H', '-tin'], ['ss', '-E', '-tin']]
        while True:
            for cmd in commands:
                started = time.time()
                try:
                    self._follow(cmd)
                except OSError:
                    pass
                if time.time() - started > 5:
                    break  # 跑过一阵才退出：不是参数不认识，按原命令重连
            time.sleep(30)

    def _follow(self, cmd):
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors='replace')
        header = None
        try:
            for line in proc.stdout:
                if not line.strip():
                    continue
                if not line[:1].isspace():
                    header = line.rstrip('\n')
                    continue
                if header is None:
                    continue
                flows = parse_ss(header + '\n' + line, self.ports)
                header = None
                if flows:
                    with self.lock:
                        self.closed.update(flows)
        finally:
            proc.kill()
            proc.wait()

    def drain(self):
        with self.lock:
            data = self.closed
            self.closed = {}
            return data


# Cloudflare 公布的网段。橙色云 / Tunnel 时连到本机的是这些地址，不是访客。
CLOUDFLARE = tuple(ipaddress.ip_network(n) for n in (
    '173.245.48.0/20', '103.21.244.0/22', '103.22.200.0/22', '103.31.4.0/22',
    '141.101.64.0/18', '108.162.192.0/18', '190.93.240.0/20', '188.114.96.0/20',
    '197.234.240.0/22', '198.41.128.0/17', '162.158.0.0/15', '104.16.0.0/13',
    '104.24.0.0/14', '172.64.0.0/13', '131.0.72.0/22',
    '2400:cb00::/32', '2606:4700::/32', '2803:f800::/32', '2405:b500::/32',
    '2405:8100::/32', '2a06:98c0::/29', '2c0f:f248::/32',
))


def is_cloudflare(value):
    try:
        ip = ipaddress.ip_address(str(value).strip())
    except ValueError:
        return False
    mapped = getattr(ip, 'ipv4_mapped', None)
    if mapped is not None:
        ip = mapped
    return any(ip.version == net.version and ip in net for net in CLOUDFLARE)


HTTP_METHODS = (b'GET ', b'POST ', b'PUT ', b'HEAD ', b'DELETE ', b'PATCH ', b'OPTIONS ')
HEADER_LIMIT = 16384


def header_ip(head):
    """反代转给网站的请求头里，经 Cloudflare 来的访客真实 IP。

    只认 CF-Connecting-IP，并用反代写的 X-Forwarded-For 最后一跳把关：
    - 最后一跳是 Cloudflare（橙色云 + 本机 Caddy/nginx）：采信；
    - 最后一跳就是 CF-Connecting-IP（Cloudflare Tunnel，cloudflared 原样转发）：采信；
    - 没有 X-Forwarded-For（cloudflared / 不加转发头的反代）：采信；
    - 最后一跳是别的地址：访客直连反代、头是自己带的。这时公网端口已经
      按真实 IP 记过一次，这里不再算，伪造的头也不会生效。
    """
    cf = xff = None
    for line in head.split(b'\r\n')[1:]:
        if not line:
            break
        name, _, value = line.partition(b':')
        name = name.strip().lower()
        if name == b'cf-connecting-ip':
            cf = value.decode('latin-1').split(',')[0].strip()
        elif name == b'x-forwarded-for':
            xff = value.decode('latin-1')
    ip = normalize_ip(cf) if cf else None
    # 请求头里的「真实 IP」不收内网地址（伪造或代理链内部的），只有网卡上看到的来访地址才收。
    if ip is not None and is_nat_ip(ip):
        ip = None
    if ip is None:
        return None
    if xff is not None:
        hop = xff.split(',')[-1].strip()
        if hop and not is_cloudflare(hop) and normalize_ip(hop) != ip:
            return None
    return str(ip)


class RealIPSniffer:
    """网站开了 Cloudflare 代理（橙色云）或 Cloudflare Tunnel 时，连到公网端口的
    全是 Cloudflare 的地址，真实访客 IP 只在 HTTP 请求头里。HTTPS 在公网上是
    加密的看不到，但本机反代（Caddy/nginx/cloudflared）转给网站程序这一段走
    回环口、是明文：这里只看回环口上指定端口的 TCP 包，从请求头取访客 IP，
    然后把这条连接后续的字节都记到这个 IP 上。只读请求头，不保存任何内容。
    同一条长连接上反代会轮流转发不同访客的请求，所以每个新请求重新认一次 IP。
    """

    IDLE = 300
    MAX_FLOWS = 4096

    def __init__(self, ports):
        self.ports = set(ports)
        self.lock = threading.Lock()
        self.flows = {}
        self.pending = {}
        self.seen = {}
        self.requests = 0

    def start(self):
        if not hasattr(socket, 'AF_PACKET'):
            return False
        try:
            sock = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.ntohs(0x0003))
            sock.bind(('lo', 0))
        except OSError:
            return False
        threading.Thread(target=self._run, args=(sock,), daemon=True).start()
        return True

    def _run(self, sock):
        outgoing = getattr(socket, 'PACKET_OUTGOING', 4)
        last_gc = time.time()
        while True:
            try:
                pkt, addr = sock.recvfrom(65535)
            except OSError:
                time.sleep(1)
                continue
            # 回环口上每个包会出现两次（发出 + 收到），只数收到的那次。
            if len(addr) > 2 and addr[2] == outgoing:
                continue
            now = time.time()
            try:
                self.feed(pkt, now)
            except Exception:
                pass
            if now - last_gc > 60:
                last_gc = now
                self.gc(now)

    def feed(self, pkt, now):
        parsed = parse_ip_packet(pkt)
        if not parsed or parsed[0] != 6 or len(parsed[3]) < 20:
            return
        _proto, src, dst, l4, total = parsed
        sport, dport = struct.unpack('!HH', l4[:4])
        ports = self.ports
        if dport in ports:
            key, to_server = (src, sport, dport), True
        elif sport in ports:
            key, to_server = (dst, dport, sport), False
        else:
            return
        payload = l4[(l4[12] >> 4) * 4:]
        flags = l4[13]
        flow = self.flows.get(key)
        if to_server and payload:
            if flow is not None and flow[2] is not None:
                flow[2] += payload
                flow[3] += total
                total = self._finish_header(flow, total)
            elif payload.startswith(HTTP_METHODS):
                if flow is None:
                    if len(self.flows) >= self.MAX_FLOWS:
                        self.gc(now, force=True)
                    flow = self.flows[key] = [None, now, None, 0]
                flow[0], flow[2], flow[3] = None, bytearray(payload), total
                total = self._finish_header(flow, total)
        if flow is None:
            return
        flow[1] = now
        ip = flow[0]
        if ip and total > 0:
            with self.lock:
                self.pending[ip] = self.pending.get(ip, 0) + total
                self.seen[ip] = now
        if flags & 0x05:  # FIN / RST
            self.flows.pop(key, None)

    def _finish_header(self, flow, total):
        """请求头收齐了就认 IP，返回这个包要记的字节（含之前攒着的请求头包）。"""
        buf = flow[2]
        end = buf.find(b'\r\n\r\n')
        if end < 0 and len(buf) < HEADER_LIMIT:
            return 0
        flow[0] = header_ip(bytes(buf[:end if end >= 0 else HEADER_LIMIT]))
        flow[2], total, flow[3] = None, flow[3], 0
        if flow[0]:
            with self.lock:
                self.requests += 1
        return total

    def gc(self, now, force=False):
        idle = self.IDLE // 10 if force else self.IDLE
        for key in [k for k, v in self.flows.items() if now - v[1] > idle]:
            self.flows.pop(key, None)

    def drain(self):
        """返回 ({ip: 字节}, {ip: 最后一个包的时间}, 认出的请求数)。"""
        with self.lock:
            data, seen, n = self.pending, self.seen, self.requests
            self.pending, self.seen, self.requests = {}, {}, 0
            return data, seen, n


# 不是网站的本机服务：DNS（53、853、5353）、邮件、数据库、缓存。它们不会收到反代转来的 HTTP，
# 以前也被当成「网站后端端口」，自检里误报「监听但没统计：53」，回环口还要白白抓 DNS 包。
NOT_WEB_PORTS = {25, 53, 110, 143, 465, 587, 853, 993, 995, 3306, 5353, 5432, 6379, 11211, 27017}
NOT_WEB_PROCESS = {'dnsmasq', 'unbound', 'named', 'systemd-resolve', 'dnscrypt-proxy', 'smartdns', 'mosdns',
                   'coredns', 'mysqld', 'mariadbd', 'postgres', 'redis-server', 'memcached', 'mongod',
                   'postfix', 'exim', 'dovecot'}


def backend_ports(text=None):
    """本机非代理、非 SSH 进程的 TCP 监听端口（含只绑 127.0.0.1 的）。反代
    就是把请求转给这些端口，在回环口上看这些端口就能读到转发头。"""
    sockets = iter_sockets(read_socket_table() if text is None else text)
    return sorted({
        item['port'] for item in sockets
        if item['proto'] == 'tcp' and item['port'] != 22 and item['port'] not in NOT_WEB_PORTS
        and not item['name'].startswith('sshd') and not PROXY_PROCESS.search(item['line'])
        and item['name'].lower() not in NOT_WEB_PROCESS
    })


def start_sniffer(config):
    if not config.get('realip', True):
        return None
    try:
        sniffer = RealIPSniffer(backend_ports())
    except Exception:
        return None
    if not sniffer.start():
        print('liuliang: 回环口抓包不可用，Cloudflare 后面的网站访客只能看到 Cloudflare 的 IP', file=sys.stderr, flush=True)
        return None
    return sniffer


def save_realip(c, sniffer, now):
    """把回环口认出的访客字节写进 pending（全部算网站流量）。"""
    if sniffer is None:
        return
    data, seen, requests = sniffer.drain()
    for ip, n in data.items():
        add_pending(c, {ip: n}, seen.get(ip, now), {ip: n})
    if requests or data:
        c.execute("INSERT OR REPLACE INTO metadata VALUES('realip_last',?)", (str(now),))


def flow_port(key):
    """流的 key 里取本机服务端口：tcp|本机|端口|对端|端口，ctcp/udp|源|端口|目的|端口。"""
    parts = str(key).split('|')
    try:
        return int(parts[2] if parts[0] == 'tcp' else parts[4])
    except (IndexError, ValueError):
        return None


def record_nft_ports(c, pairs, now):
    """把 nft port4/port6 集合里的 (ip, port, expires) 写入 ip_ports。"""
    for ip, port, exp in pairs or ():
        if not ip or str(ip).startswith(HY_PREFIX):
            continue
        seen = now - max(0.0, SET_TIMEOUT - exp) if exp is not None else now
        c.execute('INSERT INTO ip_ports(ip,port,last_seen) VALUES(?,?,?) '
                  'ON CONFLICT(ip,port) DO UPDATE SET last_seen=max(ip_ports.last_seen, excluded.last_seen)',
                  (str(ip), int(port), seen))


def record_ports(c, flows, now, pairs=()):
    """把连接快照 flows 和抓包得到的 (ip, port) 对记入 ip_ports。"""
    for key, value in (flows or {}).items():
        port = flow_port(key)
        ip = value[0] if value else None
        if port is None or not ip or str(ip).startswith(HY_PREFIX):
            continue
        c.execute('INSERT INTO ip_ports(ip,port,last_seen) VALUES(?,?,?) '
                  'ON CONFLICT(ip,port) DO UPDATE SET last_seen=max(ip_ports.last_seen, excluded.last_seen)',
                  (str(ip), port, now))
    for ip, port in pairs or ():
        if not ip or port is None or str(ip).startswith(HY_PREFIX):
            continue
        c.execute('INSERT INTO ip_ports(ip,port,last_seen) VALUES(?,?,?) '
                  'ON CONFLICT(ip,port) DO UPDATE SET last_seen=max(ip_ports.last_seen, excluded.last_seen)',
                  (str(ip), int(port), now))
    c.execute('DELETE FROM ip_ports WHERE last_seen<?', (now - 8 * 86400,))


def web_activity(previous, current, web, now):
    """只看网站端口上的流，算出每个 IP 的网站字节（已包含在总字节里）。"""
    if not web:
        return {}
    web = set(web)
    pick = lambda d: {k: v for k, v in d.items() if flow_port(k) in web}
    return account_flows(pick(previous), pick(current), now)[1]


def account_flows(previous, current, now):
    """previous: key -> (up, down, seen)。current: key -> (ip, up, down)。"""
    activity = {}
    for key, (ip, up, down) in current.items():
        old = previous.get(key)
        old_up, old_down = (old[0], old[1]) if old else (0, 0)
        du = up - old_up if up >= old_up else up
        dd = down - old_down if down >= old_down else down
        total = du + dd
        if total > 0 and ip:
            activity[ip] = activity.get(ip, 0) + total
    if not current and previous:
        return previous, activity
    baselines = {key: (up, down, now) for key, (_ip, up, down) in current.items()}
    for key, old in previous.items():
        if key not in baselines and now - old[2] <= FLOW_KEEP:
            baselines[key] = old
    return baselines, activity


def load_flows(c):
    return {key: (up, down, seen) for key, up, down, seen in c.execute('SELECT key,up,down,seen FROM flows')}


def save_flows(c, baselines):
    c.execute('DELETE FROM flows')
    if baselines:
        c.executemany(
            'INSERT INTO flows(key,up,down,seen) VALUES(?,?,?,?)',
            [(key, up, down, seen) for key, (up, down, seen) in baselines.items()],
        )


def add_pending(c, activity, now, web=None):
    """now 是这批流量的最后时间（last_seen）。"""
    web = web or {}
    for ip, n in activity.items():
        if n <= 0:
            continue
        c.execute(
            'INSERT INTO pending(ip,bytes,last_seen,web) VALUES(?,?,?,?) '
            'ON CONFLICT(ip) DO UPDATE SET bytes=pending.bytes+excluded.bytes, '
            'web=pending.web+excluded.web, '
            'last_seen=max(pending.last_seen, excluded.last_seen)',
            (ip, int(n), now, int(min(max(web.get(ip, 0), 0), n))),
        )


def take_pending(c, now):
    rows = list(c.execute('SELECT ip,bytes,last_seen,web FROM pending WHERE bytes>0'))
    for ip, n, seen, web in rows:
        c.execute('INSERT INTO traffic(ts,ip,bytes,web) VALUES(?,?,?,?)', (now, ip, int(n), int(min(web or 0, n))))
        c.execute(
            'INSERT INTO clients(ip,last_seen) VALUES(?,?) '
            'ON CONFLICT(ip) DO UPDATE SET last_seen=max(clients.last_seen, excluded.last_seen)',
            (ip, seen),
        )
    c.execute('DELETE FROM pending')
    c.execute('DELETE FROM traffic WHERE ts<?', (now - 8 * 86400,))
    c.execute('DELETE FROM clients WHERE last_seen<?', (now - 8 * 86400,))


def read_flow_snapshot(ports, sources):
    flows = {}
    if sources.get('tcp') == 'ss':
        flows.update(parse_ss(read_ss() or '', ports))
    want_tcp = sources.get('tcp') == 'conntrack'
    want_udp = sources.get('udp') == 'conntrack'
    if want_tcp or want_udp:
        flows.update(parse_conntrack(conntrack_text() or '', ports, tcp=want_tcp, udp=want_udp, local=local_ips()))
    return flows


def diag_tick(config, flush, pump=None, watcher=None, sniffer=None, sites=None, hy=None):
    ports = config['ports']
    sources = config.get('diag') or {}
    now = time.time()
    with open(LOCK, 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        current = read_flow_snapshot(ports, sources)
        # 两次采样之间已经关掉的连接：用关闭时的最终字节，跟基线相减只补差额。
        closed = watcher.drain() if watcher is not None else {}
        current.update(closed)
        c = open_db()
        try:
            prev = load_flows(c)
            baselines, activity = account_flows(prev, current, now)
            web = web_activity(prev, current, config.get('web'), now)
            # 关掉的连接不会再有字节：基线作废。客户端马上复用同一个端口时，新连接从 0 算，
            # 不然新连接的字节要先减掉旧连接的总数，少算。
            for key in closed:
                baselines.pop(key, None)
            # 从已经有流量记录的 nft 安装切过来时，套接字上的历史字节不要再加一遍。
            # 只在第一次采样时判断（记在 metadata 的 flows）：以前用「flows 表是空的」判断，
            # 没有 TCP 连接的机器（纯 hy2/tuic）flows 表一直是空的，每分钟都被清零。
            if c.execute("SELECT 1 FROM metadata WHERE key='flows'").fetchone() is None:
                if not prev and c.execute('SELECT 1 FROM traffic LIMIT 1').fetchone():
                    activity, web = {}, {}
                c.execute("INSERT OR REPLACE INTO metadata VALUES('flows','1')")
            # 抓包数的是这两秒新来的包，没有「历史字节」，任何时候都要算上。
            if pump is not None:
                raw, raw_web = pump.drain_all()
                for ip, n in raw.items():
                    if n > 0:
                        activity[ip] = activity.get(ip, 0) + n
                for ip, n in raw_web.items():
                    if n > 0:
                        web[ip] = web.get(ip, 0) + n
            # hy2 接口读一次就清零，拿到的也全是新增字节。
            if hy is not None:
                for label, n in hy.drain().items():
                    activity[label] = activity.get(label, 0) + n
            save_flows(c, baselines)
            if sites is not None:
                sites.feed_ip_deltas(activity, now)
            add_pending(c, activity, now, web)
            save_realip(c, sniffer, now)
            pump_ports = pump.drain_ports() if (pump is not None and hasattr(pump, 'drain_ports')) else ()
            if current or pump_ports:
                record_ports(c, current, now, pump_ports)
            if flush:
                take_pending(c, now)
                save_sites(c, sites, now)
                save_nic(c, now)
                c.execute("INSERT OR REPLACE INTO metadata VALUES('sample',?)", (str(now),))
            c.commit()
        finally:
            c.close()


def follow_ports(config, seen):
    """后台重新检测监听端口。连续两次都在、但还没统计的端口并入配置。

    seen 是上一次检测到的端口集合（调用方保存）。返回 (这次的集合, 是否有新端口)。
    手动 --ports 安装的（auto=False）不自动加。已有端口一个不删。
    """
    if not config.get('auto', True):
        return seen, False
    try:
        detected, _mode, service = scan_ports(True)
    except Exception:
        return seen, False
    now = set(detected)
    fresh = sorted((now & seen) - set(config['ports']))
    web_fresh = sorted((set(service) & seen & (set(config['ports']) | set(fresh))) - set(config.get('web') or []))
    room = 64 - len(config['ports'])
    fresh = fresh[:max(room, 0)]
    if not fresh and not web_fresh:
        return now, False
    config['ports'] = sorted(set(config['ports']) | set(fresh))
    config['web'] = sorted((set(config.get('web') or []) | set(web_fresh)) & set(config['ports']))
    # 用户在后台运行期间用命令改过的选项（计费方式、日志）以硬盘上的为准，不要被旧值盖掉。
    try:
        disk = json.loads(CONFIG.read_text())
        # min_kb 也要同步：用户可能刚用 liuliang --small 改过，不能被旧内存值盖回去。
        for key in ('billing', 'log', 'reset_day', 'min_kb', 'blocked'):
            if key in disk:
                config[key] = disk[key]
    except (OSError, ValueError):
        pass
    write_config(config)
    print('liuliang: 新检测到端口 ' + ','.join(map(str, fresh or web_fresh)) + '，已并入统计', file=sys.stderr, flush=True)
    return now, True


def reload_nft(config):
    """端口变了：先把旧表里的计数落盘，再换表，并清掉基线（新表从 0 数起）。"""
    text = nft_rules(config['ports'], config.get('web') or [])
    collect(dict(config, geo=False))
    with open(LOCK, 'w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if apply_nft(text):
            clear_counters()


def diag_daemon(config):
    sources = config.get('diag') or {}
    pump = None
    watcher = None
    if sources.get('tcp') == 'ss':
        watcher = ClosedWatcher(config['ports'])
        if not watcher.start():
            watcher = None
    if sources.get('tcp') == 'raw' or sources.get('udp') == 'raw':
        pump = PacketPump(config['ports'], sources.get('tcp') == 'raw', sources.get('udp') == 'raw', config.get('web') or [])
        try:
            if not pump.start():
                print('liuliang: 抓包没有权限，原始计数未启动', file=sys.stderr, flush=True)
                pump = None
        except OSError as exc:
            print('liuliang: ' + str(exc), file=sys.stderr, flush=True)
            pump = None
    hy = HyStats(config['ports']) if sources.get('udp') == 'hysteria' else None
    sniffer = start_sniffer(config)
    sites = start_sites(config)
    last = 0
    scanned, seen = 0, set()
    while True:
        try:
            now = time.time()
            if now - scanned >= RESCAN:
                scanned = now
                refresh_sniffer(sniffer)
                seen, changed = follow_ports(config, seen)
                if hy is not None:
                    # 节点重启换了进程、改了配置、新加了端口：重新找一遍接口。
                    hy.ports = set(config['ports'])
                    hy.refresh()
                if changed:
                    if watcher is not None:
                        watcher.ports = set(config['ports'])
                    if pump is not None:
                        pump.ports, pump.web = set(config['ports']), set(config.get('web') or [])
                    if sites is not None:
                        sites.set_ports(config['ports'])
            flush = now - last >= INTERVAL
            diag_tick(config, flush, pump, watcher, sniffer, sites, hy)
            if flush:
                last = now
                if config.get('geo', True):
                    geo_resolve()
        except Exception as exc:
            print('liuliang:', str(exc), file=sys.stderr, flush=True)
        time.sleep(POLL)


def refresh_sniffer(sniffer):
    """网站换了端口 / 后装的网站：回环口要看的端口跟着变。"""
    if sniffer is None:
        return
    try:
        sniffer.ports = set(backend_ports())
    except Exception:
        pass


# ---- 每个 IP 访问了哪些应用/网站 ----
# 代理程序（Xray / V2Ray / sing-box）的访问日志里写着「哪个客户端 IP:端口 要连哪个
# 域名」。同一条 TCP 连接在 ss 里能看到收发字节，按「客户端 IP:端口」对上，就知道
# 每个域名用了多少流量。hy2/tuic 这类 UDP 协议、开了 mux 的连接是多个网站共用一条
# 连接，只能记下访问次数，流量在报表里算进「其他」。只记域名，不记网址和内容。
SITE_KEEP = 600      # 日志里认到、但 ss 里一直没看到的连接，对应关系留这么久
SITE_GRACE = 15      # 连接关了、日志还没读到时，关闭时的字节先等这么久
SITE_RESCAN = 300    # 每隔这么久重新找一次代理的访问日志（代理重启、换了配置）
SITE_PROCESS = re.compile(r'(xray|v2ray|sing-box)', re.I)
SITE_MANUAL = ('Xray/V2Ray 配置里写 "log": {"access": "/var/log/xray/access.log"}（不能是 none），'
               'sing-box 配置里 "log": {"level": "info"}，'
               'Hysteria2 在启动它的服务文件里写 export HYSTERIA_LOG_LEVEL=debug，改完重启代理。')
SITE_HELP = ('解决办法：在 VPS 上运行 liuliang --enable-log，自动打开代理的访问记录（会先备份原配置，代理重启几秒），'
             '过几分钟再来看。想自己改的话：' + SITE_MANUAL)

# 常见应用的域名后缀。没列出的网站按主域名（如 example.com）归类。
APPS = (
    ('YouTube', 'youtube.com youtu.be googlevideo.com ytimg.com youtube-nocookie.com youtubei.googleapis.com youtubekids.com yt3.ggpht.com'),
    ('Netflix', 'netflix.com netflix.net nflxvideo.net nflximg.net nflximg.com nflxext.com nflxso.net'),
    ('TikTok', 'tiktok.com tiktokv.com tiktokv.us tiktokcdn.com tiktokcdn-us.com byteoversea.com ibytedtos.com ibyteimg.com muscdn.com musical.ly'),
    ('Instagram', 'instagram.com cdninstagram.com'),
    ('Threads', 'threads.net threads.com'),
    ('Facebook', 'facebook.com facebook.net fbcdn.net fb.com fbsbx.com messenger.com'),
    ('WhatsApp', 'whatsapp.com whatsapp.net wa.me'),
    ('Telegram', 'telegram.org telegram.me t.me telesco.pe cdn-telegram.org tdesktop.com'),
    ('X (Twitter)', 'twitter.com x.com twimg.com t.co'),
    ('ChatGPT', 'openai.com chatgpt.com oaistatic.com oaiusercontent.com'),
    ('Claude', 'claude.ai claude.com anthropic.com'),
    ('Gemini', 'gemini.google.com bard.google.com'),
    ('Google', 'google.com google.com.hk googleapis.com gstatic.com googleusercontent.com ggpht.com gvt1.com gvt2.com '
               'googlesyndication.com doubleclick.net googletagmanager.com google-analytics.com app-measurement.com'),
    ('GitHub', 'github.com githubusercontent.com githubassets.com github.io'),
    ('Discord', 'discord.com discord.gg discordapp.com discordapp.net discord.media'),
    ('Reddit', 'reddit.com redd.it redditmedia.com redditstatic.com'),
    ('Wikipedia', 'wikipedia.org wikimedia.org'),
    ('Spotify', 'spotify.com scdn.co spotifycdn.com spotifycdn.net'),
    ('Twitch', 'twitch.tv ttvnw.net jtvnw.net'),
    ('Disney+', 'disneyplus.com disney-plus.net dssott.com bamgrid.com'),
    ('HBO Max', 'max.com hbomax.com'),
    ('Prime Video', 'primevideo.com aiv-cdn.net aiv-delivery.net amazonvideo.com'),
    ('Amazon', 'amazon.com amazonaws.com media-amazon.com ssl-images-amazon.com'),
    ('Apple', 'apple.com icloud.com icloud-content.com mzstatic.com apple-cloudkit.com cdn-apple.com aaplimg.com'),
    ('Microsoft', 'microsoft.com live.com office.com office.net outlook.com bing.com msn.com skype.com windowsupdate.com msftconnecttest.com'),
    ('Steam', 'steampowered.com steamcommunity.com steamstatic.com steamcontent.com steamserver.net'),
    ('PlayStation', 'playstation.com playstation.net sonyentertainmentnetwork.com'),
    ('LINE', 'line.me line-scdn.net line-apps.com'),
    ('Signal', 'signal.org whispersystems.org'),
    ('Zoom', 'zoom.us zoom.com'),
    ('Pixiv', 'pixiv.net pximg.net'),
    ('Pinterest', 'pinterest.com pinimg.com'),
    ('LinkedIn', 'linkedin.com licdn.com'),
    ('Snapchat', 'snapchat.com sc-cdn.net snapkit.com'),
    ('Bilibili', 'bilibili.com bilivideo.com hdslb.com biliapi.net biligame.com'),
    ('小红书', 'xiaohongshu.com xhscdn.com'),
    ('抖音', 'douyin.com douyincdn.com byteimg.com bytedance.com snssdk.com amemv.com'),
    ('微信/WeChat', 'wechat.com weixin.qq.com servicewechat.com tenpay.com'),
    ('腾讯/QQ', 'qq.com gtimg.cn myqcloud.com tencent.com qpic.cn'),
    ('百度', 'baidu.com bdstatic.com bdimg.com baidupcs.com'),
    ('阿里/淘宝', 'taobao.com tmall.com alicdn.com aliyun.com aliyuncs.com alipay.com'),
    ('京东', 'jd.com 360buyimg.com jd.hk'),
    ('知乎', 'zhihu.com zhimg.com'),
    ('微博', 'weibo.com weibo.cn sinaimg.cn'),
    ('网易', '163.com 126.net netease.com'),
    ('Speedtest', 'speedtest.net ookla.com fast.com'),
    ('Cloudflare', 'cloudflare.com cloudflare-dns.com cloudflareclient.com'),
)
APP_SUFFIX = {suffix: name for name, suffixes in APPS for suffix in suffixes.split()}
# 常见客户端多直接连 IP、日志里不带域名时的已知网段归属
KNOWN_IP_NETS = tuple((name, tuple(ipaddress.ip_network(n) for n in nets.split())) for name, nets in (
    ('Telegram', '91.105.192.0/23 91.108.4.0/22 91.108.8.0/22 91.108.12.0/22 91.108.16.0/22 '
                 '91.108.20.0/22 91.108.56.0/22 95.161.64.0/20 149.154.160.0/20 185.76.151.0/24 '
                 '2001:67c:4e8::/48 2001:b28:f23c::/47 2001:b28:f23f::/48 2a0a:f280::/32'),
    ('Google', '8.8.8.0/24 8.8.4.0/24 142.250.0.0/15 172.217.0.0/16 216.58.192.0/19 74.125.0.0/16 '
               '2001:4860:4860::/48'),
    ('Cloudflare', '1.1.1.0/24 1.0.0.0/24 104.16.0.0/12 172.64.0.0/13 162.158.0.0/15 2606:4700::/32'),
    ('Apple', '17.0.0.0/8'),
    ('Facebook', '31.13.24.0/21 31.13.64.0/18 157.240.0.0/16 179.60.192.0/22 185.60.216.0/22'),
    ('Netflix', '23.246.0.0/18 37.77.184.0/21 45.57.0.0/17 64.120.128.0/17 66.197.128.0/17 108.175.32.0/20'),
))
TELEGRAM_NETS = KNOWN_IP_NETS[0][1]


def base_domain(host):
    """主域名：www.example.com -> example.com，a.b.example.co.uk -> example.co.uk。"""
    parts = host.split('.')
    if len(parts) <= 2:
        return host
    if len(parts[-1]) == 2 and parts[-2] in ('co', 'com', 'net', 'org', 'gov', 'edu', 'ac', 'ne', 'or', 'go'):
        return '.'.join(parts[-3:])
    return '.'.join(parts[-2:])


def site_label(host):
    """域名/IP 归到哪个应用或网站。"""
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        ip = None
    if ip is not None:
        for name, nets in KNOWN_IP_NETS:
            if any(ip.version == n.version and ip in n for n in nets):
                return name
        return host
    parts = host.split('.')
    for i in range(len(parts) - 1):
        name = APP_SUFFIX.get('.'.join(parts[i:]))
        if name:
            return name
    return base_domain(host)


def clean_host(text):
    """日志里的目标地址只留可打印字符，防止终端控制字符混进报表。"""
    host = ''.join(ch for ch in str(text or '') if ch.isprintable() and not ch.isspace())
    return host.strip('[]').rstrip('.').lower()[:253]


def split_target(token):
    return split_host_port(re.sub(r'^(?:tcp|udp):', '', token))


ANSI = re.compile(r'\x1b\[[0-9;]*[A-Za-z]')
XRAY_ACCEPT = re.compile(r'(\S+)\s+accepted\s+(\S+)')
SINGBOX_CONN = re.compile(r'\[(\d+)[^\]]*\]\s+inbound/[^:]*:\s+inbound (?:packet )?connection (from|to) (\S+)')
# Hysteria2 的日志是一行一条，末尾是 JSON，里面有客户端地址 addr 和目标地址 reqAddr。
# debug 级别每条请求都记（TCP request / UDP request），warn 级别只记出错的（TCP error）。
HY_EVENT = re.compile(r'\b(?:TCP|UDP) (request|error)\b')
HY_ADDR = re.compile(r'"addr":\s*"([^"]+)"')
HY_REQ = re.compile(r'"reqAddr":\s*"([^"]+)"')


class AccessParser:
    """读 Xray/V2Ray、sing-box 和 Hysteria2 的访问日志，认出 (客户端 IP, 客户端端口, 目标域名)。

    Xray：2024/05/01 12:00:00 from 1.2.3.4:5678 accepted tcp:www.youtube.com:443 [in -> out]
    sing-box 分两行，用连接编号对上：
      [3856612376 0ms] inbound/vless[in]: inbound connection from 1.2.3.4:5678
      [3856612376 0ms] inbound/vless[in]: inbound connection to www.youtube.com:443
    Hysteria2：2026-11-15T16:18:00+08:00 DEBUG TCP request {"addr": "1.2.3.4:5678", "id": "user", "reqAddr": "www.youtube.com:443"}
    """

    def __init__(self):
        self.pending = {}
        # debug 级别下，一条连接失败时会先记 request、再记 error：error 行不再重复算一次访问。
        # warn 级别没有 request 行，error 行照常算（只能看到出错的请求）。
        self.hy_seen = set()

    def feed(self, line):
        line = ANSI.sub('', line)
        found = XRAY_ACCEPT.search(line)
        if found:
            return self._event(found.group(1), found.group(2))
        found = HY_EVENT.search(line)
        if found:
            addr = HY_ADDR.search(line)
            req = HY_REQ.search(line)
            if not addr or not req:
                return None
            event = self._event(addr.group(1), req.group(1))
            if event is None:
                return None
            if found.group(1) == 'error':
                if event in self.hy_seen:
                    return None
            else:
                if len(self.hy_seen) >= 4096:
                    self.hy_seen.pop(next(iter(self.hy_seen)))
                self.hy_seen.add(event)
            return event
        found = SINGBOX_CONN.search(line)
        if not found:
            return None
        cid, way, addr = found.groups()
        if way == 'from':
            if len(self.pending) >= 4096:
                self.pending.pop(next(iter(self.pending)))
            self.pending[cid] = addr
            return None
        src = self.pending.pop(cid, None)
        return self._event(src, addr) if src else None

    def _event(self, src, dst):
        src_host, src_port = split_target(src)
        dst_host, dst_port = split_target(dst)
        # 53 端口是 DNS 查询，不算访问网站。
        if src_host is None or dst_host is None or dst_port == 53:
            return None
        ip = normalize_ip(src_host)
        host = clean_host(dst_host)
        if ip is None or not host:
            return None
        return str(ip), src_port, host


def load_json(path):
    """读代理配置。Xray 允许 // 注释，读不出来时去掉注释行再试一次。"""
    try:
        text = Path(path).read_text(errors='replace')
    except OSError:
        return None
    for attempt in (text, re.sub(r'^\s*//.*$', '', text, flags=re.M)):
        try:
            data = json.loads(attempt)
        except ValueError:
            continue
        return data if isinstance(data, dict) else None
    return None


def proxy_processes():
    """正在运行的 Xray/V2Ray/sing-box：[(pid, 种类, 命令行)]。"""
    found = []
    for d in Path('/proc').glob('[0-9]*'):
        try:
            argv = [a.decode(errors='replace') for a in (d / 'cmdline').read_bytes().split(b'\0') if a]
        except OSError:
            continue
        hit = SITE_PROCESS.search(os.path.basename(argv[0])) if argv else None
        if hit:
            found.append((d.name, hit.group(1).lower(), argv))
    return found


def proxy_configs(kind, argv, cwd):
    """命令行里的配置文件（-c / -config / -confdir / -C），没写时用默认位置。返回 (文件, 工作目录)。"""
    files = []
    args = argv[1:]
    for i, arg in enumerate(args):
        if arg in ('-D', '--directory') and i + 1 < len(args):
            cwd = os.path.join(cwd, args[i + 1])
    i = 0
    while i < len(args):
        key, eq, value = args[i].partition('=')
        if key in ('-c', '-config', '--config', '-C', '-confdir', '--confdir', '--config-directory'):
            if not eq:
                i += 1
                value = args[i] if i < len(args) else ''
            path = Path(cwd, value)
            if key in ('-C', '-confdir', '--confdir', '--config-directory'):
                files += sorted(path.glob('*.json')) if path.is_dir() else []
            elif value:
                files.append(path)
        i += 1
    if not files:
        defaults = {
            'xray': ['/usr/local/etc/xray/config.json', '/etc/xray/config.json'],
            'v2ray': ['/usr/local/etc/v2ray/config.json', '/etc/v2ray/config.json'],
            'sing-box': [os.path.join(cwd, 'config.json'), '/etc/sing-box/config.json'],
        }[kind]
        files = [Path(p) for p in defaults if Path(p).is_file()][:1]
    return files, cwd


def service_unit(pid):
    """进程属于哪个 systemd 服务；它的终端输出在 journald 里。"""
    try:
        text = Path('/proc/%s/cgroup' % pid).read_text()
    except OSError:
        return None
    found = re.findall(r'/([^/\s]+\.service)', text)
    return found[-1] if found else None


PROXY_NAMES = {'xray': 'Xray', 'v2ray': 'V2Ray', 'sing-box': 'sing-box', 'hysteria': 'Hysteria2'}
PANEL = re.compile(r'(x-ui|3x-ui|s-ui|h-ui|marzban|hiddify|v2board|xrayr|v2bx)', re.I)
# liuliang --enable-log 打开的访问日志写在这里。文件由 liuliang 读完后定期清空，不会越写越大。
ACCESS_DIR = Path('/var/log/liuliang-access')
ACCESS_LOG = ACCESS_DIR / 'access.log'
ACCESS_MAX = 20 * 1024 * 1024
# 小内存机器（内存 ≤128MB）上，日志文件超过 5MB 就清空，少占硬盘、少读数据。
ACCESS_MAX_SMALL = 5 * 1024 * 1024


# 名词小词典：MemTotal = 这台机器的总内存（/proc/meminfo 里那一行，单位 KB）。
# 名词小词典：tty = 你正在打字的那个终端。用 curl … | sh 安装时，标准输入是下载的脚本，
# 不是键盘，所以提问要直接去终端（/dev/tty）读；连终端都没有时才用默认值，并说一声。
TTY = '/dev/tty'


def has_tty():
    """有终端、而且自己在前台（能问用户问题）。"""
    try:
        with open(TTY) as inp:
            try:
                return os.tcgetpgrp(inp.fileno()) == os.getpgrp()
            except OSError:
                return True
    except OSError:
        return False


def ask(prompt, default=''):
    """问一个问题，从终端读一行；没有终端就打印提示、返回默认值。"""
    try:
        # 终端不能「读写同开」（不支持 seek，会报错），所以读、写分开打开。
        with open(TTY, 'w') as out, open(TTY) as inp:
            # 安装的 sh 被杀掉后，留下的 python 成了后台进程：这时读终端会被系统暂停，
            # 一直卡在那里。不在前台就不问，直接用默认值把安装做完。
            try:
                if os.tcgetpgrp(inp.fileno()) != os.getpgrp():
                    return default
            except OSError:
                pass
            out.write(prompt); out.flush()
            line = inp.readline()
            return line.strip() if line else default
    except OSError:
        print(prompt + '（没有终端可以输入，用默认值）')
        return default
    # Ctrl+C 不在这里接：以前当成「直接回车」，想取消安装的人按了 Ctrl+C，
    # 安装反而用默认值一路装下去（还会去改代理配置、重启代理）。现在交给 main 统一退出。


def mem_mb():
    """返回机器总内存（MB），读不到返回 0。"""
    try:
        for line in Path('/proc/meminfo').read_text().splitlines():
            if line.startswith('MemTotal:'):
                return int(line.split()[1]) // 1024
    except (OSError, ValueError, IndexError):
        pass
    return 0


def uses_file(pid, path):
    """进程有没有打开这个文件（或同一目录下的文件，日志被轮转改名也算）。看不到 /proc 时返回 None。"""
    folder = os.path.dirname(os.path.realpath(path))
    try:
        fds = os.listdir('/proc/%s/fd' % pid)
    except OSError:
        return None
    for fd in fds:
        try:
            target = os.readlink('/proc/%s/fd/%s' % (pid, fd))
        except OSError:
            continue
        if os.path.dirname(target.replace(' (deleted)', '')) == folder:
            return True
    return False


# 安装时要不要自动打开代理访问日志：
# 用户明确说过（--log yes/no 或之前选过）就照用户的；
# 否则默认打开，内存小于 48MB 的机器默认不开，免得代理多写日志拖慢机器。
def log_action(explicit, choice):
    """安装时读不到访问记录怎么办：用户明确选过就照办（enable/skip），没选过就问（ask）。"""
    if explicit:
        return 'enable' if choice == 'yes' else 'skip'
    return 'ask'


def auto_log_choice(arg, existing, mem):
    if arg in ('yes', 'no'):
        return arg
    old = (existing or {}).get('log')
    if old in ('yes', 'no'):
        return old
    return 'no' if 0 < mem < 48 else 'yes'


def access_cap(mem=None):
    """日志清空门槛：小内存机器用 5MB，其他 20MB。"""
    mem = mem_mb() if mem is None else mem
    return ACCESS_MAX_SMALL if 0 < mem <= 128 else ACCESS_MAX


def proc_status(pid):
    try:
        text = Path('/proc/%s/status' % pid).read_text()
    except OSError:
        return {}
    return dict(line.split(':', 1) for line in text.splitlines() if ':' in line)


def panel_name(pid, argv):
    """代理是不是由面板（x-ui / 3x-ui / Marzban 等）启动的，是的话返回面板名。"""
    ppid = proc_status(pid).get('PPid', '').strip()
    try:
        parent = Path('/proc/%s/comm' % ppid).read_text().strip() if ppid else ''
    except OSError:
        parent = ''
    for text in (parent, argv[0] if argv else ''):
        found = PANEL.search(text)
        if found:
            return found.group(1)
    return None


def output_target(pid, fd):
    """进程的标准输出/错误指向哪里：文件路径、/dev/null、pipe:[..]、socket:[..]。"""
    try:
        return os.readlink('/proc/%s/fd/%d' % (pid, fd))
    except OSError:
        return ''


def docker_log(pid):
    """Docker 容器里的代理：终端输出在 /var/lib/docker/containers/<id>/<id>-json.log。"""
    try:
        text = Path('/proc/%s/cgroup' % pid).read_text()
    except OSError:
        return None
    for cid in re.findall(r'[0-9a-f]{64}', text):
        path = Path('/var/lib/docker/containers', cid, cid + '-json.log')
        if path.is_file():
            return str(path)
    return None


def systemd_running():
    return Path('/run/systemd/system').is_dir()


def proxy_log(pid, kind, argv):
    """一个代理进程的访问日志在哪。返回 (来源或 None, 说明, 配置文件, 工作目录, 日志设置)。

    来源是 ('file', 路径) 或 ('journal', 服务名)。说明用大白话写给不懂配置的人看。
    """
    try:
        cwd = os.readlink('/proc/%s/cwd' % pid)
    except OSError:
        cwd = '/'
    files, cwd = proxy_configs(kind, argv, cwd)
    log = {}
    for path in files:
        data = load_json(path)
        if data and isinstance(data.get('log'), dict):
            log.update(data['log'])
    name = PROXY_NAMES[kind]
    if kind == 'sing-box':
        level = str(log.get('level') or 'info').lower()
        if log.get('disabled'):
            return None, 'sing-box 把日志关掉了（log.disabled），所以看不到访问了哪些网站', files, cwd, log
        if level in ('warn', 'warning', 'error', 'fatal', 'panic'):
            return None, 'sing-box 日志级别是 ' + level + '，这个级别不记访问了哪些网站（要 info）', files, cwd, log
        target, fd = str(log.get('output') or ''), 2
    else:
        target, fd = str(log.get('access') or ''), 1
        if target.lower() == 'none':
            panel = panel_name(pid, argv)
            if panel:
                return None, (name + ' 由 ' + panel + ' 面板管理，面板里把「访问日志」关掉了（none）。请在面板的 Xray 设置 → 日志 → '
                              '访问日志里选 ./access.log 并保存重启，liuliang 会自动读取'), files, cwd, log
            return None, name + ' 把访问记录关掉了（log.access 为 none），所以看不到访问了哪些网站', files, cwd, log
    if target:
        # 文件还不存在也先记下（代理第一次写时才创建）；「是不是真有访问记录」由 has_access_lines 判断。
        return ('file', os.path.join(cwd, target)), '', files, cwd, log
    # 配置里没写日志文件：访问记录输出到终端。看终端输出最后去了哪里。
    out = output_target(pid, fd) or output_target(pid, 3 - fd)
    if out.startswith('/') and not out.startswith('/dev/') and os.path.isfile(out):
        return ('file', out), '', files, cwd, log
    if out == '/dev/null':
        return None, name + ' 的访问记录直接被丢掉了（输出到 /dev/null），没有保存', files, cwd, log
    docker = docker_log(pid)
    if docker:
        return ('file', docker), '', files, cwd, log
    panel = panel_name(pid, argv)
    if panel:
        return None, (name + ' 由 ' + panel + ' 面板启动，访问记录被面板接走了。请在面板的 Xray 设置 → 日志 → '
                      '访问日志里选 ./access.log 并保存重启，liuliang 会自动读取'), files, cwd, log
    unit = service_unit(pid)
    if unit and shutil.which('journalctl') and systemd_running():
        return ('journal', unit), '', files, cwd, log
    return None, name + ' 没有把访问记录保存下来（没写进文件，也没有 systemd 日志）', files, cwd, log


def hy_level(pid, argv, proc='/proc'):
    """这个 hysteria 进程的日志级别：命令行 -l/--log-level 优先，再看环境变量
    HYSTERIA_LOG_LEVEL（一键脚本写在启动文件里），都没有就是默认的 info。
    只有 debug 级别才记每条请求，info/warn 只记出错的请求。"""
    args = argv[1:]
    for i, arg in enumerate(args):
        key, eq, value = arg.partition('=')
        if key in ('-l', '--log-level'):
            value = value if eq else (args[i + 1] if i + 1 < len(args) else '')
            if value:
                return value.lower()
    try:
        env = Path(proc, str(pid), 'environ').read_bytes().split(b'\0')
    except OSError:
        return 'info'
    for item in env:
        key, _eq, value = item.decode(errors='replace').partition('=')
        if key == 'HYSTERIA_LOG_LEVEL' and value:
            return value.lower()
    return 'info'


def hy_log(pid, argv, cwd):
    """一个 hysteria 进程的访问日志在哪。返回 (来源或 None, 说明, 配置文件, 日志级别)。
    日志默认输出到终端：看标准输出/错误最后写进了哪个文件；systemd 管的看 journal。"""
    path = hy_config(argv, cwd)
    level = hy_level(pid, argv)
    out = (output_target(pid, 1) or output_target(pid, 2)).replace(' (deleted)', '')
    if out.startswith('/') and not out.startswith('/dev/') and os.path.isfile(out):
        source = ('file', out)
    elif out == '/dev/null':
        return None, 'Hysteria2 的访问记录直接被丢掉了（输出到 /dev/null），没有保存', path, level
    elif docker_log(pid):
        source = ('file', docker_log(pid))
    else:
        panel = panel_name(pid, argv)
        if panel:
            return None, ('Hysteria2 由 ' + panel + ' 面板启动，访问记录被面板接走了。请在面板里把日志级别改成 debug 再重启节点'), path, level
        unit = service_unit(pid)
        if unit and shutil.which('journalctl') and systemd_running():
            source = ('journal', unit)
        else:
            return None, 'Hysteria2 没有把访问记录保存下来（没写进文件，也没有 systemd 日志）', path, level
    note = '' if level == 'debug' else 'Hysteria2 日志级别是 ' + level + '，只能看到出错的请求（要 debug 才能看到全部访问）'
    return source, note, path, level


def hy_log_ok(pid, argv, cwd):
    """返回 (是否已开好 debug, 大白话原因, 日志位置或 None)。"""
    source, note, _path, level = hy_log(pid, argv, cwd)
    if source is None:
        return False, note, None
    where = source[1] if source[0] == 'file' else 'systemd 日志（' + source[1] + '）'
    if level != 'debug':
        return False, note, where
    return True, '', where


def has_access_lines(source, kind=None):
    """日志里真的有访问记录才算能读到：文件要存在且最近 256KB 里有访问行；
    systemd 日志看最近 300 行。只配了路径、或者只有 warning 报错行，都不算。"""
    parser = AccessParser()
    # liuliang 自己打开的那个日志：要代理配置里真的写着这个文件才算开好了（刚开时可能还是空的）。
    # 只看目录/文件在不在不行：删掉代理的日志设置后，旧目录还留着。
    if source[0] == 'file' and source[1] == str(ACCESS_LOG):
        if ours_configured():
            return True
    try:
        if source[0] == 'file':
            with open(source[1], 'rb') as f:
                f.seek(0, 2); f.seek(max(0, f.tell() - (256 << 10)))
                text = f.read().decode('utf-8', 'replace')
        else:
            text = subprocess.run(['timeout', '10', 'journalctl', '-u', source[1], '-n', '300', '--no-pager', '-o', 'cat'],
                                  capture_output=True, text=True).stdout
    except OSError:
        return False
    return any(parser.feed(line) for line in text.splitlines())


def ours_configured():
    """有没有正在运行的代理，配置里把访问日志写到 liuliang 的文件。"""
    for pid, kind, argv in proxy_processes():
        try:
            if proxy_log(pid, kind, argv)[0] == ('file', str(ACCESS_LOG)):
                return True
        except Exception:
            continue
    return False


def site_sources(extra=()):
    """找代理的访问日志。返回 (来源, 说明)：来源是 ('file', 路径) 或 ('journal', 服务名)。"""
    sources = [('file', str(p)) for p in extra]
    if ACCESS_LOG.exists():
        sources.append(('file', str(ACCESS_LOG)))
    notes = []
    for pid, kind, argv in proxy_processes():
        source, note, _files, _cwd, _log = proxy_log(pid, kind, argv)
        if source:
            sources.append(source)
        elif note:
            notes.append(note)
    for pid, argv, cwd in hy_processes():
        source, note, _path, _level = hy_log(pid, argv, cwd)
        if source:
            sources.append(source)
        if note:
            notes.append(note)
    seen = set()
    sources = [s for s in sources if not (s in seen or seen.add(s))]
    notes = [n for n in notes if not (n in seen or seen.add(n))]
    return sources, notes


# 名词小词典：log.access = Xray 配置里「访问日志写到哪个文件」那一项；sing-box 对应 log.output。
# 判断「这个代理的访问记录能不能读到」，以它自己的配置为准，每个节点分开看：
# 配置里写了访问日志文件、不是 none、文件（或所在目录）可写，才算 ✔。
# 只看「有个旧日志文件在、里面有旧记录」不行：配置被删以后它就不再更新了。
def config_log_ok(pid, kind, argv):
    """返回 (是否已开好, 大白话原因, 日志文件路径或 None)。"""
    try:
        cwd = os.readlink('/proc/%s/cwd' % pid)
    except OSError:
        cwd = '/'
    files, cwd = proxy_configs(kind, argv, cwd)
    log = {}
    for path in files:
        data = load_json(path)
        if data and isinstance(data.get('log'), dict):
            log.update(data['log'])
    name = PROXY_NAMES[kind]
    if kind == 'sing-box':
        if log.get('disabled'):
            return False, 'sing-box 把日志关掉了（log.disabled）', None
        if str(log.get('level') or 'info').lower() in ('warn', 'warning', 'error', 'fatal', 'panic'):
            return False, 'sing-box 日志级别太高，不记访问（要 info）', None
        target = str(log.get('output') or '')
    else:
        target = str(log.get('access') or '')
    if not target or target.lower() == 'none':
        return False, name + ' 配置里没有设置访问日志（log.access）', None
    path = os.path.join(cwd, target)
    folder = os.path.dirname(path) or '/'
    if os.path.isfile(path) and os.access(path, os.W_OK) or (not os.path.exists(path) and os.access(folder, os.W_OK)):
        # sing-box 启动时就打开日志文件、一直开着。配置里写了、进程却没打开：配置改了还没重启
        # （比如上次安装改完配置、重启代理前被内存不足杀掉），要重启一下才生效。
        if kind == 'sing-box' and not path.startswith(('/dev/', '/proc/')) and uses_file(pid, path) is False:
            return False, 'sing-box 配置里已经打开访问日志，但代理还没重启，没用上', None
        return True, '', path
    return False, name + ' 配置里的访问日志 ' + path + ' 写不进去', None


def missing_logs():
    """正在运行、配置里没开访问日志、又不是面板管的代理（面板要在面板里开）。"""
    out = []
    for pid, kind, argv in proxy_processes():
        good, why, _p = config_log_ok(pid, kind, argv)
        if not good and not panel_name(pid, argv):
            out.append((pid, kind, argv, why))
    for pid, argv, cwd in hy_processes():
        good, why, _p = hy_log_ok(pid, argv, cwd)
        if not good and not panel_name(pid, argv):
            out.append((pid, 'hysteria', argv, why))
    return out


def can_enable(sources, notes):
    """读不到访问记录、又不是面板管理的（面板要在面板里开），--enable-log 能帮上忙。"""
    # 只要有一个来源里真的有访问记录就不用开；只是配了路径/只有报错行的不算。
    return not any(has_access_lines(x) for x in sources) and (not notes or any('面板' not in n for n in notes))


def notes_can_fix(notes):
    """说明里有没有 liuliang --enable-log 能修的问题（面板管的代理要在面板里改，不算）。
    日志来源找得到、但某个代理的级别太高时用：比如 Hysteria2 的 warn 只记出错的请求。"""
    return bool(notes) and any('面板' not in n for n in notes)


def check_config(kind, exe, argv, cwd):
    """改完配置先让代理自己检查一遍，不通过就还原，避免代理起不来。"""
    args = list(argv[1:])
    if kind == 'sing-box':
        if 'run' in args:
            args[args.index('run')] = 'check'
        else:
            args.insert(0, 'check')
    else:
        args.append('-test')
    def first_to_kill():
        # 内存不够时让内核先杀这个检查进程，而不是安装程序或正在用的代理：
        # 检查被杀 = 没通过，配置会还原。
        try:
            Path('/proc/self/oom_score_adj').write_text('1000')
        except OSError:
            pass
    try:
        out = subprocess.run([exe] + args, cwd=cwd, capture_output=True, text=True, timeout=30, preexec_fn=first_to_kill)
    except (OSError, subprocess.SubprocessError) as exc:
        return False, str(exc)
    if out.returncode == -9:
        return False, '内存不够，检查新配置的进程被系统杀掉了'
    text = (out.stdout + out.stderr).strip().splitlines()
    return out.returncode == 0, (text[-1] if text else '')


# 名词小词典：服务 = 让代理开机自启、挂了自动拉起的那个启动文件；
# OpenRC 在 /etc/init.d/，systemd 在 /etc/systemd/system/ 等目录。
# 一键脚本常用 xray-node-1、sing-box-xxx 这类名字，所以按「启动文件里写着这个配置文件路径」来找。
SERVICE_DIRS = ('/etc/init.d', '/etc/systemd/system', '/lib/systemd/system', '/usr/lib/systemd/system')
SERVICE_NAME = re.compile(r'(xray|v2ray|sing-?box|hysteria|node)', re.I)


def services_for_config(config, dirs=SERVICE_DIRS):
    """返回启动文件里写着这个配置路径的服务：[('openrc'|'systemd', 名字)]。"""
    found = []
    config = str(config)
    for d in dirs:
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for name in names:
            path = os.path.join(d, name)
            if not SERVICE_NAME.search(name) or not os.path.isfile(path):
                continue
            try:
                text = Path(path).read_text(errors='replace')
            except OSError:
                continue
            # 写着这个配置文件；或者用 -confdir 指向它所在的目录（目录太通用如 /etc 不算）。
            folder = os.path.dirname(config)
            if config in text or (folder not in ('', '/', '/etc', '/root', '/usr/local/etc') and re.search(re.escape(folder) + r'/?["\s]', text)):
                if 'init.d' in d:
                    found.append(('openrc', name))
                elif name.endswith('.service'):
                    found.append(('systemd', name))
    seen = set()
    return [x for x in found if not (x in seen or seen.add(x))]


# 名词小词典：pidfile = 服务启动后把进程号写进去的文件（如 /run/xray-node-1.pid），
# OpenRC 靠它认出「这个进程归哪个服务管」。
def proc_parents(pid, proc='/proc'):
    """这个进程和它的上级进程号（一直到 1），用来对 pidfile：服务可能先起一个外壳再起 xray。"""
    chain, seen = [], set()
    pid = str(pid)
    while pid and pid not in ('0', '1') and pid not in seen:
        seen.add(pid); chain.append(pid)
        try:
            status = Path(proc, pid, 'status').read_text()
        except OSError:
            break
        found = re.search(r'^PPid:\s*(\d+)', status, re.M)
        pid = found.group(1) if found else ''
    return chain


def services_for_pid(pid, config=None, initd='/etc/init.d', proc='/proc', unitdirs=SERVICE_DIRS[1:]):
    """找管着这个代理进程的服务：
    1. OpenRC 启动文件里的 pidfile，里面的进程号是它自己或它的上级；
    2. 名字约定：配置在 /etc/xray-node/nodes/<N>/ 下 → 服务 xray-node-<N>（VPS-dajianjiedian 一键脚本）。"""
    found = []
    chain = set(proc_parents(pid, proc))
    try:
        names = sorted(os.listdir(initd))
    except OSError:
        names = []
    for name in names:
        try:
            text = Path(initd, name).read_text(errors='replace')
        except OSError:
            continue
        got = re.search(r'^\s*pidfile=["\']?([^"\'\s]+)', text, re.M)
        if not got or '$' in got.group(1):
            continue
        try:
            if Path(got.group(1)).read_text().strip() in chain:
                found.append(('openrc', name))
        except OSError:
            continue
    node = re.search(r'/xray-node/nodes/(\d+)/', str(config or ''))
    if node and not found:
        svc = 'xray-node-' + node.group(1)
        if svc in names:
            found.append(('openrc', svc))
        for d in unitdirs:
            for unit in (svc + '.service', 'xray-node@.service', 'hysteria-node@.service', 'singbox-node@.service'):
                if os.path.isfile(os.path.join(d, unit)):
                    inst = unit.replace('@.service', '@%s.service' % node.group(1))
                    found.append(('systemd', inst))
    seen = set()
    return [x for x in found if not (x in seen or seen.add(x))]


def restart_proxy(pid, kind, config=None):
    """重启代理让新日志设置生效。返回 None 表示已重启，否则返回要用户自己做的事。"""
    # 先找「启动文件里写着这个配置」的服务，有几个就全重启。
    owners = services_for_pid(pid, config)
    owners += [x for x in (services_for_config(config) if config else []) if x not in owners]
    done = 0
    for init, name in owners:
        if init == 'systemd' and systemd_running():
            subprocess.run(['timeout', '60', 'systemctl', 'restart', name], check=True, capture_output=True, text=True); done += 1
        elif init == 'openrc' and shutil.which('rc-service'):
            subprocess.run(['timeout', '60', 'rc-service', name, 'restart'], check=True, capture_output=True, text=True); done += 1
    if done:
        # 确认真的重启了：原来那个进程号应该没了。
        for _ in range(20):
            if not Path('/proc', str(pid)).exists():
                break
            time.sleep(0.5)
        print('  已重启服务：' + '、'.join(n for _i, n in owners) + ('（进程号已更换）' if not Path('/proc', str(pid)).exists() else '（旧进程还在，请稍后用 liuliang --doctor 看一下）'))
        return None
    unit = service_unit(pid)
    if unit and systemd_running():
        subprocess.run(['systemctl', 'restart', unit], check=True, capture_output=True, text=True)
        return None
    if Path('/etc/init.d', kind).exists() and shutil.which('rc-service'):
        subprocess.run(['rc-service', kind, 'restart'], check=True, capture_output=True, text=True)
        return None
    if docker_log(pid):
        return '代理在 Docker 容器里，请重启这个容器（docker restart 容器名）'
    return '没找到 ' + PROXY_NAMES[kind] + ' 的服务，请自己重启一下代理（或者重启 VPS）'


def enable_log(assume_yes=False):
    """给没有访问日志的代理打开访问日志：Xray/V2Ray/sing-box 改配置写到 liuliang 的日志文件，
    Hysteria2 把日志级别改成 debug。都先备份，改完自检，再重启代理。"""
    if os.geteuid() != 0:
        raise RuntimeError('请使用 root 运行：liuliang --enable-log')
    procs = proxy_processes()
    hyps = hy_processes()
    if not procs and not hyps:
        print('没找到正在运行的 Xray / V2Ray / sing-box / Hysteria2。代理装好并运行后再试。')
        return
    todo = []
    for pid, kind, argv in procs:
        source, note, files, cwd, _log = proxy_log(pid, kind, argv)
        name = PROXY_NAMES[kind]
        good, why, path = config_log_ok(pid, kind, argv)
        if good:
            print('✔ ' + name + '（进程 ' + str(pid) + '）的访问日志已经开着（' + path + '），不用改。')
            continue
        if panel_name(pid, argv):
            print('✘ ' + note)
            continue
        if not files:
            print('✘ 找不到 ' + name + ' 的配置文件，没法自动打开。请自己改：' + SITE_MANUAL)
            continue
        target = next((f for f in files if isinstance((load_json(f) or {}).get('log'), dict)), files[0])
        if load_json(target) is None:
            print('✘ ' + name + ' 的配置文件 ' + str(target) + ' 不是 JSON 格式，没法自动改。请自己改：' + SITE_MANUAL)
            continue
        todo.append((pid, kind, argv, cwd, Path(target)))
    for pid, argv, cwd in hyps:
        source, note, config, level = hy_log(pid, argv, cwd)
        if source is None:
            print('✘ ' + note)
            continue
        if level == 'debug':
            where = source[1] if source[0] == 'file' else 'systemd 日志（' + source[1] + '）'
            print('✔ Hysteria2（进程 ' + str(pid) + '）的访问日志已经开着（' + where + '），不用改。')
            continue
        if panel_name(pid, argv):
            print('✘ Hysteria2 由面板管理，请在面板里把日志级别改成 debug 再重启节点')
            continue
        todo.append((pid, 'hysteria', argv, cwd, config))
    if not todo:
        return
    for _pid, kind, _argv, _cwd, target in todo:
        if kind == 'hysteria':
            print('将修改 Hysteria2 的启动设置：日志级别改成 debug（会先备份启动文件），日志还是写到原来的地方')
        else:
            print('将修改 ' + PROXY_NAMES[kind] + ' 的配置 ' + str(target) + '：打开访问日志，写到 ' + str(ACCESS_LOG) + '（会先备份原配置）')
    print('改完要重启一下代理：正在使用的人会断开几秒钟，然后自动重连。')
    if not assume_yes and has_tty():
        answer = ask('确定要继续吗？输入 y 回车继续：').lower()
        if answer not in ('y', 'yes'):
            print('已取消，什么都没改。')
            return
    # 先停 liuliang 后台腾出内存：检查新配置时代理会整个再加载一遍配置，64MB 的小鸡上
    # 安装程序 + 后台 + 代理 + 检查四个一起跑会内存不足，安装程序被系统杀掉（Killed）。
    # 改完（或出错）都会在最后重新启动后台。
    if systemd_running():
        subprocess.run(['systemctl', 'stop', 'liuliang'], capture_output=True)
    elif shutil.which('rc-service'):
        subprocess.run(['rc-service', 'liuliang', 'stop'], capture_output=True)
    try:
        _enable_each(todo)
    finally:
        # liuliang 后台立刻重新找日志，不用等 5 分钟。
        if systemd_running():
            subprocess.run(['systemctl', 'restart', 'liuliang'], capture_output=True)
        elif shutil.which('rc-service'):
            subprocess.run(['rc-service', 'liuliang', 'restart'], capture_output=True)
    print('完成。之后的访问会开始记录：过几分钟运行 liuliang，输入序号查看。')


def _enable_each(todo):
    for pid, kind, argv, cwd, target in todo:
        if kind == 'hysteria':
            _enable_hy(pid, argv, cwd, target)
            continue
        name = PROXY_NAMES[kind]
        uid = int((proc_status(pid).get('Uid', '0').split() or ['0'])[0])
        ACCESS_DIR.mkdir(parents=True, exist_ok=True)
        ACCESS_LOG.touch()
        for path in (ACCESS_DIR, ACCESS_LOG):
            os.chown(str(path), uid, -1)
        ACCESS_DIR.chmod(0o755)
        ACCESS_LOG.chmod(0o666)
        original = target.read_bytes()
        st = target.stat()
        backup = target.with_name(target.name + '.liuliang-bak-' + time.strftime('%Y%m%d%H%M%S'))
        backup.write_bytes(original)
        data = load_json(target)
        log = data.get('log') if isinstance(data.get('log'), dict) else {}
        if kind == 'sing-box':
            log.pop('disabled', None)
            if str(log.get('level') or 'info').lower() in ('warn', 'warning', 'error', 'fatal', 'panic'):
                log['level'] = 'info'
            log['output'] = str(ACCESS_LOG)
            log.setdefault('timestamp', True)
        else:
            # 只加 log.access，原来的 loglevel、error 等设置都保留；loglevel 是 none 时改成 warning。
            log['access'] = str(ACCESS_LOG)
            if str(log.get('loglevel') or '').lower() == 'none':
                log['loglevel'] = 'warning'
        data['log'] = log
        target.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n')
        os.chmod(str(target), st.st_mode & 0o7777)
        try:
            os.chown(str(target), st.st_uid, st.st_gid)
        except OSError:
            pass
        try:
            exe = os.readlink('/proc/%s/exe' % pid)
        except OSError:
            exe = argv[0]
        exe = exe[:-len(' (deleted)')] if exe.endswith(' (deleted)') else exe   # 代理升级过、还没重启
        ok, detail = check_config(kind, exe, argv, cwd)
        if not ok:
            target.write_bytes(original)
            backup.unlink()
            print('✘ ' + name + ' 检查新配置没通过，已还原原配置，什么都没改' + ('（' + detail + '）' if detail else ''))
            continue
        try:
            todo_msg = restart_proxy(pid, kind, target)
        except (OSError, subprocess.CalledProcessError) as exc:
            target.write_bytes(original)
            backup.unlink()
            try:
                restart_proxy(pid, kind, target)
            except (OSError, subprocess.CalledProcessError):
                pass
            print('✘ ' + name + ' 重启失败，已还原原配置：' + str(getattr(exc, 'stderr', '') or exc).strip())
            continue
        print('✔ ' + name + ' 访问日志已打开（原配置备份在 ' + str(backup) + '）')
        if todo_msg:
            print('  还差一步：' + todo_msg)


def _enable_hy(pid, argv, cwd, config, initd='/etc/init.d'):
    """把 Hysteria2 的日志级别改成 debug：OpenRC 改启动文件里的 HYSTERIA_LOG_LEVEL，
    systemd 加一个 drop-in。都先备份，改完重启节点。"""
    owners = services_for_pid(pid, config, initd=initd)
    owners += [x for x in (services_for_config(config) if config else []) if x not in owners]
    for init, name in owners:
        if init == 'openrc':
            _enable_hy_openrc(pid, name, Path(initd, name), config)
            return
    for init, name in owners:
        if init == 'systemd' and systemd_running():
            _enable_hy_systemd(pid, name, config)
            return
    unit = service_unit(pid)
    if unit and systemd_running():
        _enable_hy_systemd(pid, unit, config)
        return
    print('✘ 没找到 Hysteria2 的服务，没法自动改。请自己改：启动它的地方加上 HYSTERIA_LOG_LEVEL=debug 再重启节点')


def _enable_hy_openrc(pid, name, path, config):
    try:
        original = path.read_bytes()
    except OSError as exc:
        print('✘ 读不到启动文件 ' + str(path) + '：' + str(exc))
        return
    backup = path.with_name(path.name + '.liuliang-bak-' + time.strftime('%Y%m%d%H%M%S'))
    backup.write_bytes(original)
    text = original.decode(errors='replace')
    new, n = re.subn(r'^(export\s+)?HYSTERIA_LOG_LEVEL\s*=\s*\S+.*$', 'export HYSTERIA_LOG_LEVEL=debug', text, flags=re.M)
    if not n:
        lines = text.split('\n')
        at = 1 if lines and lines[0].startswith('#!') else 0
        lines.insert(at, 'export HYSTERIA_LOG_LEVEL=debug')
        new = '\n'.join(lines)
    path.write_text(new)
    try:
        todo_msg = restart_proxy(pid, 'hysteria', config)
    except (OSError, subprocess.CalledProcessError) as exc:
        path.write_bytes(original)
        try:
            restart_proxy(pid, 'hysteria', config)
        except (OSError, subprocess.CalledProcessError):
            pass
        print('✘ Hysteria2 重启失败，已还原启动文件：' + str(getattr(exc, 'stderr', '') or exc).strip())
        return
    print('✔ Hysteria2 访问日志已打开（启动文件备份在 ' + str(backup) + '）')
    if todo_msg:
        print('  还差一步：' + todo_msg)


def _enable_hy_systemd(pid, unit, config, systemd_dir='/etc/systemd/system'):
    drop = Path(systemd_dir, unit + '.d', 'liuliang-debug.conf')
    drop.parent.mkdir(parents=True, exist_ok=True)
    drop.write_text('# liuliang：打开 Hysteria2 的访问记录（debug 级别才能看到每个 IP 访问了哪些网站）\n'
                    '[Service]\nEnvironment=HYSTERIA_LOG_LEVEL=debug\n')
    try:
        subprocess.run(['systemctl', 'daemon-reload'], check=True, capture_output=True, text=True)
        todo_msg = restart_proxy(pid, 'hysteria', config)
    except (OSError, subprocess.CalledProcessError) as exc:
        try:
            drop.unlink()
        except OSError:
            pass
        subprocess.run(['systemctl', 'daemon-reload'], capture_output=True)
        print('✘ Hysteria2 重启失败，已删掉刚加的设置：' + str(getattr(exc, 'stderr', '') or exc).strip())
        return
    print('✔ Hysteria2 访问日志已打开（设置在 ' + str(drop) + '，删掉它再重启节点就关掉）')
    if todo_msg:
        print('  还差一步：' + todo_msg)


class FileFollower:
    """像 tail -F 一样跟着读日志文件，日志轮转（换文件 / 清空）后从新文件开头读。"""

    def __init__(self, path):
        self.path = path
        self.cap = access_cap()  # 日志超过这个大小就清空
        self.handle = None
        self.ident = None
        self.buf = ''
        self._open(seek_end=True)

    def _open(self, seek_end):
        try:
            handle = open(self.path, 'r', errors='replace')
        except OSError:
            return
        st = os.fstat(handle.fileno())
        if seek_end:
            handle.seek(0, 2)
        self.handle, self.ident, self.buf = handle, (st.st_dev, st.st_ino), ''

    def _read(self):
        if self.handle is None:
            return []
        data = self.handle.read(256 << 10)  # 每次最多读 256KB，小内存机器不爆
        if not data:
            return []
        lines = (self.buf + data).split('\n')
        self.buf = lines.pop()
        if len(self.buf) > 65536:
            self.buf = ''
        return lines

    def lines(self):
        if self.handle is None:
            self._open(seek_end=False)
            return self._read()
        out = self._read()
        # --enable-log 打开的日志由 liuliang 负责清理：读完、超过 20MB 就清空（代理是追加写，不受影响）。
        if self.path == str(ACCESS_LOG) and self.handle.tell() > self.cap and not self.buf:
            try:
                os.truncate(self.path, 0)
                self.handle.seek(0)
            except OSError:
                pass
        try:
            st = os.stat(self.path)
        except OSError:
            return out
        if (st.st_dev, st.st_ino) != self.ident or st.st_size < self.handle.tell():
            self.handle.close()
            self.handle = None
            self._open(seek_end=False)
            out += self._read()
        return out

    def close(self):
        if self.handle is not None:
            self.handle.close()
            self.handle = None


class JournalFollower:
    """journalctl -f 跟着读代理服务输出到 systemd 日志里的访问记录。"""

    def __init__(self, units):
        self.units = list(units)
        self.lock = threading.Lock()
        self.buf = []
        self.proc = None
        self.alive = True
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        cmd = ['journalctl', '-f', '-n', '0', '-q', '-o', 'cat'] + [x for u in self.units for x in ('-u', u)]
        while self.alive:
            try:
                self.proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors='replace')
                for line in self.proc.stdout:
                    with self.lock:
                        if len(self.buf) < 100000:
                            self.buf.append(line.rstrip('\n'))
                self.proc.wait()
            except OSError:
                pass
            if self.alive:
                time.sleep(10)

    def lines(self):
        with self.lock:
            data, self.buf = self.buf, []
            return data

    def close(self):
        self.alive = False
        if self.proc is not None:
            self.proc.kill()


def peer_port(key):
    """ss 流的 key：tcp|本机|端口|对端|端口，取对端（客户端）端口。"""
    try:
        return int(str(key).split('|')[4])
    except (IndexError, ValueError):
        return None


class SiteTracker:
    """后台跟着读访问日志，每 2 秒看一次 ss + conntrack（TCP/UDP），把每条连接的字节记到它访问的域名上。
    遇到 UDP/QUIC（如 Hysteria2、TUIC）或 mux 多路复用等单条连接无法直接读字节数的场景，
    根据同一周期内该 IP 的未细分流量与各域名活跃度智能归属流量。"""

    def __init__(self, ports, extra=()):
        self.ports = set(ports)
        self.extra = list(extra)
        self.lock = threading.Lock()
        self.parser = AccessParser()
        self.followers = {}
        self.journal = None
        self.watcher = None
        # (ip, 客户端端口) -> [主域名, 认到的时间, 流表里还在, 是否曾在流表出现过, {域名: 次数}]
        self.conns = {}
        self.base = {}     # 流 key -> [已记字节, 时间]
        self.closed = {}   # 已关闭、日志还没对上的流：key -> (ip, up, down, 关闭时间)
        self.usage = {}    # (ip, 域名) -> [字节, 次数, 最近一次打开的时间]
        self.recent_hosts = {}  # ip -> {域名: [近期次数, 最近时间]}，用于给 UDP/QUIC 周期增量归属流量
        self.status = None  # 还没找过日志时不写状态，免得报表误说「读不到」

    def start(self):
        self.watcher = ClosedWatcher(self.ports)
        if not self.watcher.start():
            self.watcher = None
        threading.Thread(target=self._run, daemon=True).start()
        return True

    def set_ports(self, ports):
        self.ports = set(ports)
        if self.watcher is not None:
            self.watcher.ports = set(ports)

    def refresh(self):
        sources, notes = site_sources(self.extra)
        files = [p for kind, p in sources if kind == 'file']
        units = sorted(u for kind, u in sources if kind == 'journal')
        for path in list(self.followers):
            if path not in files:
                self.followers.pop(path).close()
        for path in files:
            if path not in self.followers:
                self.followers[path] = FileFollower(path)
        if (self.journal.units if self.journal else []) != units:
            if self.journal is not None:
                self.journal.close()
            self.journal = JournalFollower(units) if units else None
        with self.lock:
            self.status = {'sources': [kind + ':' + p for kind, p in sources], 'notes': notes}

    def _run(self):
        scanned = 0
        while True:
            try:
                now = time.time()
                if now - scanned >= SITE_RESCAN:
                    scanned = now
                    self.refresh()
                lines = []
                for follower in self.followers.values():
                    lines += follower.lines()
                if self.journal is not None:
                    lines += self.journal.lines()
                self.tick(now, lines)
            except Exception as exc:
                print('liuliang: 网站记录 ' + str(exc), file=sys.stderr, flush=True)
            time.sleep(POLL)

    def _read_flows(self):
        flows = parse_ss(read_ss() or '', self.ports)
        ct = conntrack_text()
        if ct:
            for k, v in parse_conntrack(ct, self.ports, tcp=True, udp=True, local=local_ips()).items():
                if v[1] + v[2] > 0:
                    flows.setdefault(k, v)
        return flows

    def tick(self, now, lines, flows=None, closed=None):
        with self.lock:
            for line in lines:
                event = self.parser.feed(line)
                if event:
                    self._map(now, *event)
            if closed is None:
                closed = self.watcher.drain() if self.watcher is not None else {}
            for key, (ip, up, down) in closed.items():
                self.closed[key] = (ip, up, down, now)
            if not self.conns:
                for k in [k for k, v in self.closed.items() if now - v[3] > SITE_GRACE]:
                    del self.closed[k]
                return
            if flows is None:
                flows = self._read_flows()
            for entry in self.conns.values():
                entry[2] = False
            for key, (ip, up, down) in flows.items():
                entry = self.conns.get((ip, peer_port(key)))
                if entry is not None:
                    entry[2] = True
                    entry[3] = True  # 在流表里见到过，断开后再来别的网站就是端口复用，不是 mux
                    self._account(key, ip, entry, up + down, now)
            for key, (ip, up, down, t) in list(self.closed.items()):
                entry = self.conns.get((ip, peer_port(key)))
                if entry is not None:
                    self._account(key, ip, entry, up + down, now)
                    entry[2] = False
                    entry[3] = True  # 关闭事件也说明这条连接真实存在过
                    del self.closed[key]
                    self.base.pop(key, None)
                elif now - t > SITE_GRACE:
                    del self.closed[key]
            for k in [k for k, e in self.conns.items() if not e[2] and now - e[1] > SITE_KEEP]:
                del self.conns[k]
            for k in [k for k, b in self.base.items() if now - b[1] > FLOW_KEEP]:
                del self.base[k]

    def _map(self, now, ip, port, host):
        use = self.usage.setdefault((ip, host), [0, 0, now])
        use[1] += 1
        use[2] = now
        rh = self.recent_hosts.setdefault(ip, {})
        hinfo = rh.get(host)
        if hinfo and now - hinfo[1] <= 300:
            hinfo[0] += 1
            hinfo[1] = now
        else:
            rh[host] = [1, now]
        old = self.conns.get((ip, port))
        # 同一条连接访问了多个网站（mux 或 QUIC 多流）：按该连接上各域名的请求权重分摊流量。
        # 短连接断开后 NAT 马上复用同一端口：换成新网站。
        if old is not None and old[0] != host:
            if old[2] or (not old[3] and now - old[1] < 5):
                old[0], old[1] = None, now
                old[4][host] = old[4].get(host, 0) + 1
            else:
                self.conns[(ip, port)] = [host, now, False, False, {host: 1}]
        elif old is not None:
            old[1] = now
            old[4][host] = old[4].get(host, 0) + 1
        else:
            self.conns[(ip, port)] = [host, now, False, False, {host: 1}]

    def _account(self, key, ip, entry, total, now):
        old = self.base.get(key)
        before = old[0] if old else 0
        delta = total - before if total >= before else total
        self.base[key] = [total, now]
        if delta <= 0:
            return
        if entry[0]:
            # 单域名连接：全部记入该域名，不改最近访问时间
            use = self.usage.setdefault((ip, entry[0]), [0, 0, 0])
            use[0] += delta
        elif entry[4]:
            # mux / 多流复用连接：按该连接内各域名的请求次数比例分摊字节，避免全部掉进 0
            weights = entry[4]
            total_w = sum(weights.values()) or 1
            given = 0
            items = list(weights.items())
            for idx, (h, w) in enumerate(items, 1):
                part = (delta - given) if idx == len(items) else (delta * w // total_w)
                given += part
                if part > 0:
                    use = self.usage.setdefault((ip, h), [0, 0, 0])
                    use[0] += part

    def feed_ip_deltas(self, ip_deltas, now):
        """每个采样周期（60s）拿到内核/采样器算出的各 IP 真实总流量增量后，
        若该 IP 在本周期的域名已记流量小于总增量（常见于 Hysteria2/TUIC 等 UDP 协议或内核未开 conntrack 字节计数），
        将未归属的差额按该 IP 本周期/近期活跃域名的访问权重自动归属到对应域名上。"""
        if not ip_deltas:
            return
        with self.lock:
            for ip, delta in ip_deltas.items():
                if delta <= 0 or str(ip).startswith(HY_PREFIX):
                    continue
                # 统计本周期该 IP 已通过 ss/conntrack 精确记到域名上的字节
                already = 0
                active = {}
                for (u_ip, host), vals in self.usage.items():
                    if u_ip == ip:
                        already += vals[0]
                        if vals[1] > 0:
                            active[host] = vals[1]
                rem = delta - already
                if rem <= 0:
                    continue
                if not active:
                    # 本周期没有新请求行，但近期（5分钟内）打开的流仍在持续传输（如看视频/下载）
                    rh = self.recent_hosts.get(ip) or {}
                    for host, (cnt, last_t) in list(rh.items()):
                        if now - last_t <= 300:
                            active[host] = cnt
                        else:
                            del rh[host]
                if not active:
                    continue
                total_w = sum(active.values()) or 1
                given = 0
                items = list(active.items())
                for idx, (host, w) in enumerate(items, 1):
                    part = (rem - given) if idx == len(items) else (rem * w // total_w)
                    given += part
                    if part > 0:
                        use = self.usage.setdefault((ip, host), [0, 0, 0])
                        use[0] += part
            # 清理过期的 recent_hosts
            for ip in list(self.recent_hosts):
                rh = self.recent_hosts[ip]
                for host in [h for h, (_c, t) in rh.items() if now - t > 300]:
                    del rh[host]
                if not rh:
                    del self.recent_hosts[ip]

    def drain(self):
        with self.lock:
            data, self.usage = self.usage, {}
            return data, (dict(self.status) if self.status is not None else None)


def start_sites(config):
    if not config.get('sites', True):
        return None
    tracker = SiteTracker(config['ports'], config.get('access_logs') or [])
    try:
        tracker.start()
    except Exception as exc:
        print('liuliang: 网站记录没能启动：' + str(exc), file=sys.stderr, flush=True)
        return None
    return tracker


def save_sites(c, tracker, now):
    """把这一轮每个 IP 访问的域名、字节、次数写进 sites 表，只留 8 天。"""
    if tracker is None:
        return
    data, status = tracker.drain()
    rows = [(now, ip, host, int(b), int(h), last) for (ip, host), (b, h, last) in data.items() if b > 0 or h > 0]
    if rows:
        c.executemany('INSERT INTO sites(ts,ip,host,bytes,hits,last) VALUES(?,?,?,?,?,?)', rows)
    if status is not None:
        c.execute("INSERT OR REPLACE INTO metadata VALUES('sites',?)", (json.dumps(dict(status, at=now), ensure_ascii=False),))
    c.execute('DELETE FROM sites WHERE ts<?', (now - 8 * 86400,))


def apply_nft(text):
    """写入规则文件。内容和正在用的表一致时不动内核计数器，变了才换表（返回 True）。"""
    import tempfile
    with tempfile.NamedTemporaryFile(mode='w', suffix='.nft') as handle:
        handle.write(text)
        handle.flush()
        run(['nft', '-c', '-f', handle.name], capture_output=True)
    path = CONFIG.parent / 'counters.nft'
    previous = path.read_text() if path.exists() else None
    path.write_text(text)
    if previous == text and table_loaded():
        return False
    if table_loaded():
        run(['nft', 'delete', 'table', 'inet', TABLE])
    run(['nft', '-f', str(path)], capture_output=True)
    return True


def clear_counters():
    """换了新表，内核计数从 0 开始：旧基线作废，否则新计数会被少算。旧表的数已经先落盘。"""
    c = open_db()
    try:
        c.execute('DELETE FROM counters')
        c.commit()
    finally:
        c.close()


# ---- 屏蔽某个 IP ----
# 屏蔽只管显示：名单存在 config.json 的 blocked 里，表格默认不显示这些 IP、不计入合计，
# liuliang --all 才显示（标 [封]）。不拦连接、不动防火墙——自己的服务器、监控探针的 IP
# 屏蔽了也照常用，只是表格里看不到。1.0.45 曾用 nft 真拦过连接，1.0.46 起改成只隐藏，
# 更新时把旧版留在内核里的屏蔽表清掉（clear_legacy_block_table）。
def normalize_block(value):
    """屏蔽目标：单个 IP 或 CIDR 网段（如 1.2.3.0/24）。返回规范写法，不合法返回 None。
    只隐藏显示，不拦连接，所以内网地址也能屏蔽（比如 NAT 小鸡的网关）；回环、组播、
    未指定这些表格里根本不会出现的地址才拒绝。"""
    text = str(value or '').strip().strip('[]')
    if not text:
        return None
    try:
        net = ipaddress.ip_network(text, strict=False)
    except ValueError:
        return None
    addr = net.network_address
    if addr.is_multicast or addr.is_loopback or addr.is_link_local or addr.is_reserved or addr.is_unspecified:
        return None
    if net.prefixlen == net.max_prefixlen:
        return str(addr)
    return str(net)


def blocked_networks(blocked):
    """屏蔽名单转成 ip_network 列表，非法条目跳过。"""
    nets = []
    for item in blocked or []:
        try:
            nets.append(ipaddress.ip_network(str(item), strict=False))
        except ValueError:
            continue
    return nets


def blocked_match(ip, networks):
    """这个 IP 在不在屏蔽名单里（单个 IP 或网段都算）。"""
    try:
        addr = ipaddress.ip_address(str(ip))
    except ValueError:
        return False
    return any(addr.version == net.version and addr in net for net in networks)


def block_loaded():
    probe = subprocess.run(['nft', 'list', 'table', 'inet', BLOCK_TABLE], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return probe.returncode == 0


def clear_legacy_block_table():
    """1.0.45 的屏蔽是防火墙拦截，1.0.46 起只隐藏显示：把旧版留在内核里的屏蔽表清掉，
    不然之前屏蔽过的 IP 还是连不上节点。返回 True = 清掉了一张旧表。"""
    try:
        loaded = block_loaded()
    except OSError:
        loaded = False
    if loaded:
        run(['nft', 'delete', 'table', 'inet', BLOCK_TABLE])
    try:
        (CONFIG.parent / 'blocked.nft').unlink()
    except OSError:
        pass
    return loaded


def install(args):
    if os.geteuid() != 0:
        raise RuntimeError('请使用 root 用户运行安装')
    if Path('/run/systemd/system').is_dir():
        init = 'systemd'
    elif Path('/sbin/openrc-run').exists():
        init = 'openrc'
    else:
        raise RuntimeError('需要正在使用 systemd 或 OpenRC 的 Linux VPS')
    existing = saved_config()
    detected, mode = [], None
    service = scan_ports(True)[2]
    if not args.ports:
        # 全自动：代理端口（TCP+UDP，hy2 的纯 UDP 端口也能认出来）+ 其他对外
        # 服务的 TCP 端口（比如文件传输网站）。UDP 临时端口不算；代理若只绑在
        # 回环上，改统计前面的对外端口。都没有时再用本机对外监听端口（不含 SSH 22）。
        # 更新时也会重新检测，新端口自动并入（已有端口保留）。
        detected, mode = detect_ports(proxy_only=True)
        if not detected:
            detected, mode = detect_ports(proxy_only=False)
            mode = 'fallback' if detected else None
        if len(detected) > 64:
            print('监听端口超过 64 个，只统计其中 64 个。需要取舍时用 --ports 指定。')
            detected = detected[:64]
        # 每次安装都问统计范围（直接回车保持现在的）：整机，还是只统计指定的几个端口。
        scope = ask_scope(existing, detected, service)
        if scope:
            args.ports = ','.join(map(str, scope))
    selected, geo, updating = resolve_install(existing, args, detected)
    listed = ','.join(map(str, selected))
    # 网站端口（文件分享网盘等非代理服务）：访客门槛更低，表格里标「网站」。
    web = sorted((set(service) | set((existing or {}).get('web') or [])) & set(selected))
    # 先探测、再停服务。nft 没权限时改走连接采样，两种都不行才退出。
    nft_text = nft_rules(selected, web)
    backend, sources, nft_detail = probe_backend(nft_text)
    if backend == 'diag':
        explain_diag(nft_detail, sources)
        if sources.get('udp') == 'hysteria':
            enable_hy_stats(selected)
    if updating and not args.ports:
        added = sorted(set(selected) - set(existing['ports']))
        if added:
            print('已安装 liuliang，更新到 ' + VERSION + '。新增检测到端口 ' + ','.join(map(str, added)) + '，已并入统计（原有端口保留）。已有流量保留。')
        else:
            print('已安装 liuliang，更新到 ' + VERSION + '。保留端口 ' + listed + ' 和已有流量。')
    elif updating:
        print('已安装 liuliang，更新到 ' + VERSION + '。只统计端口 ' + listed + '。已有流量保留。')
    elif args.ports:
        print('只统计指定的端口：' + listed)
    elif mode == 'proxy':
        print('自动检测到端口：' + listed + '（代理端口 + 其他对外服务端口；NAT VPS 取内部监听端口）')
    elif mode == 'frontend':
        print('代理只监听在回环地址，已改统计对外端口：' + listed + '（常见于前面还有 nginx/caddy）')
    elif mode == 'loopback':
        print('只检测到回环地址上的代理端口：' + listed)
    elif mode == 'service':
        print('未识别出代理进程，已自动选用本机对外服务端口：' + listed + '（不含 SSH 22）')
    else:
        print('未识别出代理进程，已自动选用本机对外监听端口：' + listed + '（不含 SSH 22）')
    if web:
        print('网站端口：' + ','.join(map(str, web)) + '（文件分享等网站，上传/下载达到 ' + sz(WEB_MIN_BYTES) + ' 就显示访客 IP）')
    if cloudflared_running():
        print('检测到 Cloudflare Tunnel（cloudflared）：网站访客不经过公网端口，改从本机转发的请求头认真实 IP。')
    if not updating or args.geo is not None:
        if geo:
            print('城市查询：已开启（向 ipwho.is 发送客户端 IP；归属地是估计值，仅供参考）')
        else:
            print('城市查询：已关闭')
    # 先停采集，再把内核里还没落盘的计数记下来。更新不删除 /var/lib/liuliang。
    stop_service(init)
    if updating and table_loaded():
        try:
            collect({'ports': selected, 'geo': False})
        except Exception as exc:
            print('更新前没能记下最后一次采样，继续更新：' + str(exc), file=sys.stderr)
    # auto：整机 = 以后新装的网站/节点端口由后台自动并入；指定端口（安装时选 2 或 --ports）不自动加。
    auto = not args.ports
    # realip：网站在 Cloudflare 后面时，从本机反代转发的请求头里认真实访客 IP。
    if getattr(args, 'realip', None) is not None:
        realip = args.realip != 'no'
    else:
        realip = bool((existing or {}).get('realip', True))
    # sites：读代理访问日志，记下每个 IP 访问了哪些应用/网站、各用了多少流量。
    if getattr(args, 'sites', None) is not None:
        sites = args.sites != 'no'
    else:
        sites = bool((existing or {}).get('sites', True))
    if getattr(args, 'access_log', None):
        access_logs = [p.strip() for p in args.access_log.split(',') if p.strip()]
    else:
        access_logs = list((existing or {}).get('access_logs') or [])
    # log：安装时是否自动打开代理访问日志（yes/no），用户明确选过就一直保留。
    explicit_log = getattr(args, 'log', None) in ('yes', 'no') or (existing or {}).get('log') in ('yes', 'no')
    log_choice = auto_log_choice(getattr(args, 'log', None), existing, mem_mb())
    config = {'version':VERSION, 'ports':selected, 'geo':geo, 'backend':backend, 'web':web, 'auto':auto, 'realip':realip,
              'sites':sites, 'access_logs':access_logs}
    if explicit_log:
        config['log'] = log_choice
    # billing：服务商计费方式。已经选过就一直保留（更新不再问），没选过默认进+出。
    config['billing'] = (existing or {}).get('billing') or ''
    # reset_day：每月几号重置流量。选过就保留，没选过安装时问一次。
    config['reset_day'] = (existing or {}).get('reset_day') or 0
    # min_kb：隐藏小流量 IP 的门槛，更新时保留原来的设置（新装默认 0 = 不隐藏），下面每次安装都会再问一次。
    config['min_kb'] = int((existing or {}).get('min_kb') or 0)
    # blocked：屏蔽名单，更新时保留（新装默认空）。
    config['blocked'] = sorted({b for b in (normalize_block(item) for item in (existing or {}).get('blocked') or []) if b})
    if backend == 'diag':
        config['diag'] = sources
    for folder in [CONFIG.parent, PROGRAM.parent, DATA]:
        folder.mkdir(parents=True, exist_ok=True)
    DATA.chmod(0o700)
    write_config(config)
    if backend == 'nft' and apply_nft(nft_text):
        clear_counters()
    PROGRAM.write_bytes(Path(__file__).read_bytes()); PROGRAM.chmod(0o755)
    wrapper = Path('/usr/local/bin/liuliang')
    wrapper.write_text('#!/bin/sh\nexec /usr/bin/python3 /usr/local/lib/liuliang/liuliang.py "$@"\n'); wrapper.chmod(0o755)
    if init == 'systemd':
        Path('/etc/systemd/system/liuliang.service').write_text('''[Unit]
Description=Per-IP port traffic statistics
After=network.target nftables.service
[Service]
Type=simple
Environment=MALLOC_ARENA_MAX=1 PYTHONDONTWRITEBYTECODE=1
ExecStart=/usr/bin/python3 -u /usr/local/lib/liuliang/liuliang.py --daemon
Restart=on-failure
RestartSec=5
UMask=0077
[Install]
WantedBy=multi-user.target
''')
        run(['systemctl','daemon-reload'])
        run(['systemctl','enable','liuliang'])
        run(['systemctl','restart','liuliang'])
        run(['systemctl','is-active','--quiet','liuliang'])
    else:
        logdir = Path('/var/log/liuliang'); logdir.mkdir(exist_ok=True); logdir.chmod(0o700)
        service = Path('/etc/init.d/liuliang')
        service.write_text('''#!/sbin/openrc-run
name="liuliang"
description="Per-IP port traffic statistics"
supervisor="supervise-daemon"
command="/usr/bin/python3"
export MALLOC_ARENA_MAX=1
command_args="-u /usr/local/lib/liuliang/liuliang.py --daemon"
respawn_delay=5
respawn_max=5
respawn_period=60
output_log="/var/log/liuliang/collector.log"
error_log="/var/log/liuliang/collector.log"
depend() { need net; after firewall nftables; }
start_pre() { /usr/bin/python3 /usr/local/lib/liuliang/liuliang.py --once; }
'''); service.chmod(0o755)
        run(['rc-service','liuliang','restart'])
        run(['rc-update','add','liuliang','default'])
        run(['rc-service','liuliang','status'])
    collect(config)
    done = '更新完成' if updating else '安装完成'
    how = 'nftables' if backend == 'nft' else '连接采样'
    print('\n'+done+'。以后输入：liuliang\n端口：'+','.join(map(str,selected))+'；城市查询：'+('已启用' if geo else '关闭')+'；统计：'+how
          +'；Cloudflare 后的真实访客 IP：'+('已开启' if config['realip'] else '关闭'))
    if config.get('blocked'):
        print('屏蔽名单：%d 个（表格里隐藏，查看：liuliang --blocked）' % len(config['blocked']))
    # 1.0.45 的屏蔽是防火墙拦截：更新到 1.0.46 后屏蔽只隐藏显示，把旧表清掉，
    # 不然之前屏蔽过的 IP 还是连不上节点。
    try:
        if clear_legacy_block_table():
            print('已清理旧版的防火墙屏蔽规则（屏蔽现在只隐藏显示，不拦连接）')
    except (OSError, subprocess.CalledProcessError) as exc:
        print('旧版防火墙屏蔽规则没清掉，手动清一下：nft delete table inet ' + BLOCK_TABLE + '（' + str(exc) + '）', file=sys.stderr)
    if sites:
        sources, notes = site_sources(access_logs)
        print('访问的应用/网站：已开启（读代理访问日志，只记域名和流量，不记网址和内容；--sites no 关闭）')
        for note in notes:
            print('  原因：' + note)
        if missing_logs():
            print('  现在还读不到代理的访问记录，所以看不到每个 IP 访问了哪些网站。')
            # 默认打开（推荐）：直接回车 = 打开；输入 n = 不打开，并记住这个选择，以后更新不再问。
            # 之前选过「打开」（config 里 log=yes），代理的日志设置后来被删了：直接重新加上，不再问。
            answer = 'y' if log_choice == 'yes' else 'n'
            if log_action(explicit_log, log_choice) == 'ask':
                tip = '（推荐，直接回车）' if log_choice == 'yes' else '（这台内存小，推荐不开，直接回车跳过）'
                got = ask('  要自动打开代理访问日志吗？会先备份代理配置、代理重启几秒' + tip + ' [y/n]：').lower()
                if got in ('y', 'yes', 'n', 'no'):
                    answer = got[0]
                    config['log'] = 'yes' if answer == 'y' else 'no'
                    write_config(config)
            if answer == 'y':
                enable_log(assume_yes=True)
            else:
                print('  ' + SITE_HELP)
    if not config.get('billing'):
        config['billing'] = ask_billing('both')
        write_config(config)
    # 每次运行安装都问一次（显示现在的设置，直接回车不变）。
    config['min_kb'] = ask_small(config.get('min_kb', 0))
    write_config(config)
    print('小流量 IP：' + ('隐藏 800KB 以下' if config['min_kb'] else '不隐藏') + '（以后改：liuliang --small on/off）')
    if not config.get('reset_day'):
        config['reset_day'] = ask_reset_day(1)
        write_config(config)
    print('计费方式：' + BILLING.get(config['billing'], '不确定（三种都显示）') + '；每月 %d 号重置' % config['reset_day'] + '（以后改：liuliang --billing / liuliang --reset-day 几号）')
    print('统计范围：' + ('整机，新装的端口自动并入' if auto else '只统计端口 ' + listed) + '（以后改：liuliang --scope）')
    print('只看网站访客：liuliang --web    排查问题：liuliang --doctor')
    print('查看某个 IP 近7天访问的应用/网站：运行 liuliang 后输入序号，或 liuliang --ip IP')


def cloudflared_running():
    for comm in Path('/proc').glob('[0-9]*/comm'):
        try:
            if comm.read_text().strip().startswith('cloudflared'):
                return True
        except OSError:
            continue
    return False


def service_state():
    if Path('/run/systemd/system').is_dir():
        cmd = ['systemctl', 'is-active', 'liuliang']
    else:
        cmd = ['rc-service', 'liuliang', 'status']
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return '未检测到服务状态'
    text = (out.stdout or out.stderr).strip().splitlines()
    state = (text[-1] if text else '').strip()
    # OpenRC 会输出「 * status: started」，前面的星号和 status: 是它自己的格式，去掉更清爽。
    state = re.sub(r'^\*?\s*status:\s*', '', state).strip()
    return (state or '未知') + ('' if out.returncode == 0 else '（没在运行）')


def log_summary(found, nbad, ok):
    """自检里「代理访问日志」那一行的 ✔/✘：找到日志来源、并且没有节点缺日志才 ✔。"""
    return ok(found and nbad == 0)


def doctor():
    """把“为什么看不到网站访客 IP”最常见的几种原因逐条查一遍。"""
    ok = lambda b: col('✔', G) if b else col('✘', Y)
    print(col('liuliang ' + VERSION + ' 自检', B, C))
    config = saved_config()
    if not config:
        print(ok(False) + ' 没有安装（/etc/liuliang/config.json 不存在），先运行一键安装'); return
    print(ok(True) + ' 统计方式：' + ('nftables' if config.get('backend') != 'diag' else '连接采样 ' + json.dumps(config.get('diag') or {})))
    state = service_state()
    print(ok('没在运行' not in state) + ' 后台服务：' + state)
    print('  统计端口：' + ','.join(map(str, config['ports'])))
    notes = port_notes(config['ports'])
    for note in notes:
        print(ok(False) + ' ' + note)
    if config.get('backend') != 'diag':
        try:
            text = Path(CONFIG.parent / 'counters.nft').read_text()
        except OSError:
            text = ''
        try:
            loaded = table_loaded()
        except OSError:
            loaded = False
        print(ok(loaded) + ' nftables 计数表：' + ('已加载' if loaded else '没加载（后台每分钟会自动重建）')
              + ('，中转/Docker 转发的端口也统计' if 'hook forward' in text else '，只统计本机收发（重跑一键安装可加上转发端口）'))
    if config.get('blocked'):
        print('  已屏蔽 %d 个 IP（表格里隐藏，查看：liuliang --blocked）' % len(config['blocked']))
    if config.get('backend') == 'diag':
        diag = config.get('diag') or {}
        if diag.get('udp') == 'conntrack' and not (conntrack_text() or '').strip():
            print(ok(False) + ' conntrack 一条连接都没有，UDP（hy2/tuic）数不到：重跑一键安装会换成别的办法')
        for port, _pid, path, stats in hy_nodes(set(config['ports'])):
            if diag.get('udp') != 'hysteria':
                break
            good = False
            if stats:
                try:
                    with socket.create_connection(tuple(stats[0].rsplit(':', 1)), timeout=2):
                        good = True
                except (OSError, ValueError):
                    pass
            print(ok(good) + ' hy2 节点 %d 流量统计接口：' % port + ('%s 正常' % stats[0] if good else
                  ('配置里有但连不上（节点改完配置还没重启？）' if stats else '没打开（%s 里没有 trafficStats），重跑一键安装会自动打开' % path)))
    print('  网站端口：' + (','.join(map(str, config.get('web') or [])) or '无'))
    try:
        backends = backend_ports()
    except Exception:
        backends = []
    listening = set()
    try:
        listening = {i['port'] for i in iter_sockets(read_socket_table()) if i['proto'] == 'tcp'}
    except Exception:
        pass
    missing = sorted(p for p in listening - set(config['ports']) - {22} if p in backends and p not in (config.get('web') or []))
    if missing:
        print('  本机还有这些 TCP 端口在监听但没统计：' + ','.join(map(str, missing)) + '（只绑 127.0.0.1 的是正常的，由反代转过去）')
    tunnel = cloudflared_running()
    realip = config.get('realip', True)
    print(ok(realip) + ' Cloudflare 后的真实访客 IP 识别：' + ('开启' if realip else '关闭（重装时加 --realip yes 打开）'))
    print('  回环口要看的网站后端端口：' + (','.join(map(str, backends)) or '无'))
    if tunnel:
        print('  检测到 cloudflared（Cloudflare Tunnel）：访客 IP 只能从请求头取，需要上面这项开启')
    sites = config.get('sites', True)
    print(ok(sites) + ' 访问的应用/网站记录：' + ('开启' if sites else '关闭（重装时加 --sites yes 打开）'))
    if sites:
        sources, notes = site_sources(config.get('access_logs') or [])
        names = [('日志文件 ' if kind == 'file' else 'systemd 日志 ') + p for kind, p in sources]
        # 先逐个节点检查，总的一行要和下面每个节点一致：全部 ✔ 才 ✔，否则写明几个没开。
        checks = [(pid, kind, config_log_ok(pid, kind, argv)) for pid, kind, argv in proxy_processes()]
        checks += [(pid, 'hysteria', hy_log_ok(pid, argv, cwd)) for pid, argv, cwd in hy_processes()]
        nbad = sum(1 for _p, _k, r in checks if not r[0])
        if not checks and not sources:
            # 只跑网站、没有节点的机器：没有代理就没有访问日志，这是正常的，不打 ✘。
            print('  代理访问日志：本机没有运行 Xray / V2Ray / sing-box / Hysteria2，不需要（只统计网站访客）')
        else:
            print(log_summary(bool(sources), nbad, ok) + ' 代理访问日志：' + ('、'.join(names) or '没找到') + ('（%d 个节点没开）' % nbad if nbad else ''))
        for note in notes:
            print('  原因：' + note)
        bad = nbad > 0
        for pid, kind, (good, why, path) in checks:
            print(ok(good) + ' ' + PROXY_NAMES[kind] + '（进程 ' + str(pid) + '）访问日志：' + (path if good else why))
        if bad:
            print('  ' + SITE_HELP)
    db = DATA / 'history-v1.db'
    if not db.exists():
        print(ok(False) + ' 还没有流量数据库：服务刚装好的话等两分钟'); return
    c = sqlite3.connect(str(db), timeout=30)
    try:
        meta = dict(c.execute('SELECT key,value FROM metadata'))
        now = time.time()
        sample = float(meta.get('sample') or 0)
        if sample:
            print(ok(now - sample < 600) + ' 最近一次落盘：%d 秒前' % (now - sample))
        ips = [ip for ip, in c.execute('SELECT ip FROM clients WHERE last_seen>=?', (now - 604800,))]
        cf = [ip for ip in ips if is_cloudflare(ip)]
        print('  近7天记录到 IP %d 个，其中 Cloudflare 节点 %d 个' % (len(ips), len(cf)))
        last = float(meta.get('realip_last') or 0)
        if last:
            print(ok(True) + ' 最近一次从请求头认出真实访客：' + datetime.fromtimestamp(last, Z).strftime('%Y-%m-%d %H:%M:%S'))
        elif cf or tunnel:
            print(ok(False) + ' 还没从请求头认出过真实访客。用浏览器打开一次网站、等两分钟再看；'
                  '仍然没有的话，确认网站程序是本机反代（Caddy/nginx/cloudflared）用 http 转过去的')
        if cf and not last:
            print('  说明：网站开了 Cloudflare 代理（橙色云），公网端口上只能看到 Cloudflare 的 IP。')
    finally:
        c.close()


def main():
    parser = argparse.ArgumentParser(description='按 IP 查看近24小时和近7天端口流量')
    parser.add_argument('--install', action='store_true')
    parser.add_argument('--ports', help='高级：手动指定统计端口，如 443,8443（默认自动检测）')
    parser.add_argument('--geo', choices=['yes','no'], help='高级：--geo no 关闭城市查询（默认开启）')
    parser.add_argument('--realip', choices=['yes','no'], help='高级：--realip no 关闭 Cloudflare 后真实访客 IP 识别（默认开启）')
    parser.add_argument('--wide', action='store_true', help='宽表：多显示运营商、近24小时等栏（电脑上看）')
    parser.add_argument('--web', action='store_true', help='只看网站访客（有网站流量就显示，不设门槛）')
    parser.add_argument('--all', action='store_true', help='显示全部 IP：包括未达门槛的和 Cloudflare 节点 IP')
    parser.add_argument('--doctor', action='store_true', help='检查安装状态，排查“看不到访客 IP”')
    parser.add_argument('--ip', help='查看这个 IP 近7天访问的应用/网站和各自的流量')
    parser.add_argument('--sites', choices=['yes','no'], help='高级：--sites no 关闭访问的应用/网站记录（默认开启）')
    parser.add_argument('--access-log', help='高级：代理访问日志路径（自动找不到时用），多个用逗号隔开')
    parser.add_argument('--billing', nargs='?', const='', choices=['', 'both', 'out', 'max', 'all'], help='设置服务商计费方式：both 进+出 / out 出站 / max 取大 / all 三种都显示')
    parser.add_argument('--small', nargs='?', const='', help='隐藏 800KB 以下的 IP：on 隐藏 / off 不隐藏，不带参数就一步一步问')
    parser.add_argument('--reset-day', nargs='?', const='', help='设置服务商每月几号重置流量（1-31），不带数字就一步一步问')
    parser.add_argument('--scope', nargs='?', const='', help='统计范围：all 整机（全部节点和网站端口）或 10000,20000 只统计这些端口，不带参数就一步一步问')
    parser.add_argument('--block', help='屏蔽一个 IP 或网段，如 1.2.3.4 或 1.2.3.0/24（以后表格里不再显示，不影响实际连接）')
    parser.add_argument('--unblock', help='解除屏蔽：liuliang --unblock IP')
    parser.add_argument('--blocked', action='store_true', help='列出已屏蔽的 IP')
    parser.add_argument('--serve', nargs='?', const=8787, type=int, metavar='PORT', help='启动网页控制台：只监听本机 127.0.0.1（默认端口 8787），远程 VPS 用 SSH 端口转发访问')
    parser.add_argument('--log', choices=['yes','no'], help='高级：安装时是否自动打开代理访问日志（默认打开，内存<48MB 默认不开）')
    parser.add_argument('--enable-log', action='store_true', help='自动打开 Xray / sing-box / Hysteria2 的访问日志（看不到访问的网站时用）')
    parser.add_argument('-y', '--yes', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--daemon', action='store_true')
    parser.add_argument('--once', action='store_true')
    parser.add_argument('--version', action='version', version=VERSION)
    args = parser.parse_args()
    if args.install:
        install(args); return
    if args.doctor:
        doctor(); return
    if args.enable_log:
        enable_log(args.yes); return
    if args.billing is not None:
        set_billing(args.billing or None)
        # 不带参数的 --billing 顺便问一下重置日（直接回车保留原值）。
        if not args.billing:
            set_reset_day(None)
        return
    if args.small is not None:
        set_small(args.small); return
    if args.reset_day is not None:
        set_reset_day(args.reset_day or None); return
    if args.scope is not None:
        set_scope(args.scope); return
    if args.block is not None:
        set_block(args.block, assume_yes=args.yes); return
    if args.unblock is not None:
        set_block(args.unblock, unblock=True, assume_yes=args.yes); return
    if args.blocked:
        list_blocked(); return
    if args.serve is not None:
        serve(args.serve); return
    config = load_config()
    if args.once:
        collect(config)
    elif args.daemon:
        if config.get('backend') == 'diag':
            diag_daemon(config)
            return
        seen = set()
        sniffer = start_sniffer(config)
        sites = start_sites(config)
        while True:
            started = time.monotonic()
            try:
                collect(config, sniffer, sites)
            except Exception as exc:
                print('liuliang:', str(exc), file=sys.stderr, flush=True)
            # 每分钟采一次（INTERVAL），端口也每分钟看一次：新端口连续两次见到才并入，最多约 2 分钟。
            for i in range(INTERVAL // RESCAN):
                try:
                    refresh_sniffer(sniffer)
                    seen, changed = follow_ports(config, seen)
                    if changed:
                        reload_nft(config)
                        if sites is not None:
                            sites.set_ports(config['ports'])
                except Exception as exc:
                    print('liuliang:', str(exc), file=sys.stderr, flush=True)
                # 按钟点睡，不是固定睡 60 秒：查归属地（最多 10 个×3 秒）、扫端口花的时间
                # 不再把下一次采样往后推，间隔稳定在一分钟。
                time.sleep(max(1, started + RESCAN * (i + 1) - time.monotonic()))
    elif args.ip:
        site_report(args.ip, config, show_all=args.all, wide=args.wide)
    else:
        report(config, web_only=args.web, show_all=args.all, wide=args.wide)


from datetime import datetime, timedelta, timezone
Z = timezone(timedelta(hours=8))
E = '\33[0m'; B = '\33[1m'; C = '\33[36m'; G = '\33[32m'; Y = '\33[33m'; D = '\33[2m'; X = '\33[90m'


def col(x, *a):
    return ''.join(a) + str(x) + E if sys.stdout.isatty() and a else str(x)


def sz(n):
    u = ['B', 'KB', 'MB', 'GB', 'TB']
    v = float(max(0, n or 0))
    for q in u:
        if v < 1024 or q == u[-1]:
            break
        v /= 1024
    return f'{v:.0f} {q}' if q == 'B' or v >= 10 else f'{v:.1f} {q}'


def ago_text(seconds):
    """把「距今多少秒」说成大白话：刚刚 / 12 分钟前 / 3 小时前 / 2 天前。"""
    seconds = int(max(0, seconds or 0))
    if seconds < 60:
        return '刚刚'
    if seconds < 3600:
        return '%d 分钟前' % (seconds // 60)
    if seconds < 86400:
        return '%d 小时前' % (seconds // 3600)
    return '%d 天前' % (seconds // 86400)


def pct_bar(part, whole, width=6):
    """流量占比条（默认 6 格）：有流量就至少亮一格，流量为 0 时全暗。"""
    try:
        ratio = float(part) / float(whole) if whole and whole > 0 else 0.0
    except (TypeError, ValueError, ZeroDivisionError):
        ratio = 0.0
    ratio = min(max(ratio, 0.0), 1.0)
    filled = int(round(ratio * width))
    if part > 0 and filled == 0 and whole and whole > 0:
        filled = 1
    if part <= 0 or not whole or whole <= 0:
        filled = 0
    return '█' * filled + '░' * (width - filled)


def tip(t):
    s = t.strip()
    if s.startswith('网卡'):
        return col(t, B, Y)
    if s.startswith('无流量节点:') or s.startswith('注意:'):
        return col(t, B, Y)
    return col(t, D)


def ww(s):
    return sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in 'WF' else 1 for c in str(s))


def cell(s, n):
    return str(s) + ' ' * max(0, n - ww(s))


def rcell(s, n):
    return ' ' * max(0, n - ww(s)) + str(s)


def _pad(s, n, align):
    return rcell(s, n) if align == 'r' else cell(s, n)


def fmt_table(headers, rows, aligns, styles=None):
    """干净的现代终端表格：细横线分隔、无竖线干扰、数值右对齐、CJK 精确对齐。"""
    widths = [max([ww(h)] + [ww(r[i]) for r in rows]) for i, h in enumerate(headers)]
    rule = '─' * (sum(widths) + 2 * (len(widths) - 1))
    print(col(rule, D))
    print(col('  '.join(_pad(h, widths[i], aligns[i]) for i, h in enumerate(headers)), B, C))
    print(col(rule, D))
    for idx, r in enumerate(rows):
        row_st = styles[idx] if styles else None
        parts = []
        for i, val in enumerate(r):
            st = row_st[i] if row_st else ()
            parts.append(col(_pad(val, widths[i], aligns[i]), *st))
        print('  '.join(parts))
    print(col(rule, D))


def diff(c, ip, a, b, col='bytes'):
    return c.execute(f'select coalesce(sum({col}),0) from traffic where ip=? and ts>? and ts<=?', (ip, a, b)).fetchone()[0]


def report(config, web_only=False, show_all=False, wide=False):
    DB = str(DATA / 'history-v1.db')
    now = time.time()
    ports = config.get('ports') or []
    web_ports = set(config.get('web') or [])
    if web_only:
        title = 'liuliang · 网站访客（近7天）'
    elif web_ports and web_ports >= set(ports):
        title = 'liuliang · 网站流量（近7天）'
    elif web_ports & set(ports):
        title = 'liuliang · 节点 + 网站流量（近7天）'
    else:
        title = 'liuliang · 节点流量（近7天）'
    ports_str = ', '.join(map(str, ports))
    print(col(title, B, C) + ('  ' + col('端口: ' + short(ports_str, 48), D) if ports_str else ''))
    if not os.path.exists(DB):
        if DATA.exists() and not os.access(str(DATA), os.R_OK | os.X_OK):
            print('无法读取流量数据，请使用 root 运行：liuliang')
            return
        print('(暂无流量数据库记录)')
        return
    limit = int(config.get('min_kb', MIN_TRAFFIC_BYTES // 1024) or 0) * 1024
    c = sqlite3.connect(DB, timeout=30)
    rows = []; cfhidden = 0; picks = []; smallhidden = 0; names = None
    try:
        hasweb = 'web' in [r[1] for r in c.execute('PRAGMA table_info(traffic)')]
        cols = [r[1] for r in c.execute('PRAGMA table_info(clients)')]
        sel = 'ip,country,city,isp,last_seen' if 'isp' in cols else 'ip,country,city,last_seen'
        tables = {r[0] for r in c.execute("select name from sqlite_master where type='table'")}
        if 'metadata' in tables:
            got = c.execute("SELECT value FROM metadata WHERE key='sample'").fetchone()
            try:
                stamp = float(got[0]) if got else 0
            except (TypeError, ValueError):
                stamp = 0
            if stamp > 0:
                print(col('数据更新于 %s（%s）' % (datetime.fromtimestamp(stamp, Z).strftime('%m-%d %H:%M'), ago_text(now - stamp)), D))
        opened = dict(c.execute('select ip,max(last) from sites where ts>? and hits>0 group by ip', (now - 604800,))) if ('sites' in tables and not web_only) else {}
        portmap = {}
        if 'ip_ports' in tables:
            for pip, pport in c.execute('select ip,port from ip_ports where last_seen>?', (now - 604800,)):
                portmap.setdefault(pip, set()).add(pport)
        bnets = blocked_networks(config.get('blocked') or [])
        bset = set()
        single_port = config['ports'][0] if len(config.get('ports') or []) == 1 else None
        raw_clients = list(c.execute(f'select {sel} from clients where last_seen>=? order by last_seen desc', (now - 604800,)))
        if config.get('geo', True) and sys.stdout.isatty():
            unresolved = [rec[0] for rec in raw_clients if not rec[1] and not rec[2]
                          and not str(rec[0]).startswith(HY_PREFIX) and not is_nat_ip(rec[0]) and not is_cloudflare(rec[0])]
            if unresolved:
                resolved_map = {}
                # 打开表格时顺手补查几个还没归属地的 IP：最多 2.5 秒，接口慢就先不等，
                # 剩下的后台每分钟会自己补上（以前最坏会卡住 45 秒才出表格）。
                deadline = time.time() + 2.5
                for uip in unresolved[:3]:
                    if time.time() > deadline:
                        break
                    try:
                        uco, uci, uisp = geo_lookup(uip, timeout=1.2)
                        resolved_map[uip] = (uco, uci, uisp)
                        c.execute('UPDATE clients SET country=?,city=?,isp=?,geo_due=? WHERE ip=?',
                                  (uco, uci, uisp, now + 30 * 86400, uip))
                    except Exception:
                        continue
                if resolved_map:
                    c.commit()
                    raw_clients = [
                        (rec[0],) + resolved_map[rec[0]] + (rec[-1],) if rec[0] in resolved_map else rec
                        for rec in raw_clients
                    ]
        for rec in raw_clients:
            ip, co, ci = rec[0], rec[1], rec[2]
            isp, ls = (rec[3], rec[4]) if len(rec) == 5 else ('', rec[3])
            d = diff(c, ip, now - 86400, now)
            w = diff(c, ip, now - 604800, now)
            wb = diff(c, ip, now - 604800, now, 'web') if hasweb else 0
            cf = is_cloudflare(ip) and wb > 0 and w - wb < WEB_MIN_BYTES
            if cf and not show_all:
                if w > 0:
                    cfhidden += 1
                continue
            if web_only:
                if wb <= 0:
                    continue
                d = diff(c, ip, now - 86400, now, 'web') if hasweb else 0
                w = wb
            elif not show_all and limit and w < limit:
                smallhidden += 1
                continue
            elif not show_all and not limit and not w - wb > 0 and wb < WEB_MIN_BYTES:
                continue
            kind = 'CF节点' if cf else '+'.join(k for k, ok in (('节点', w - wb >= WEB_MIN_BYTES), ('网站', wb >= WEB_MIN_BYTES or (web_only and wb > 0))) if ok) or ('网站' if wb > 0 and wb >= w - wb else '节点')
            ls = max(float(opened.get(ip) or 0), float(ls))
            age = max(0, now - float(ls))
            place = place_name(co, ci) or ('Cloudflare' if cf else ('内网' if is_nat_ip(ip) else '-'))
            net = isp_display(isp)
            plist = sorted(portmap.get(ip, ()))
            if ip.startswith(HY_PREFIX):
                if names is None:
                    names = hy_names()
                port = ip[len(HY_PREFIX):].split('/')[0]
                place = names.get(int(port)) if port.isdigit() else ''
                place = place or 'hy2 节点'
                net = '-'
                plist = [int(port)] if port.isdigit() else []
            elif not plist and single_port is not None and not web_only:
                plist = [single_port]
            if bnets and blocked_match(ip, bnets):
                bset.add(ip)
            rows.append((ip, net, place, d, w, ls, age, kind, plist))
        # 按最后使用时间从新到旧排序，同时间再按 7 天流量从高到低。
        rows.sort(key=lambda r: (-float(r[5]), -r[4]))
        scanhidden = 0
        if not show_all and not web_only:
            bad = scan_ips(c, [r for r in rows if r[7] != 'CF节点'], config, opened, now, hasweb)
            scanhidden = len(bad)
            rows = [r for r in rows if r[0] not in bad]
        blockedhidden = 0
        if not show_all:
            blockedhidden = len([r for r in rows if r[0] in bset])
            rows = [r for r in rows if r[0] not in bset]
        # 汇总隐藏项为紧凑的一行。
        hidden_parts = []
        if scanhidden:
            hidden_parts.append('%d 扫描' % scanhidden)
        if blockedhidden:
            hidden_parts.append('%d 屏蔽' % blockedhidden)
        if smallhidden:
            hidden_parts.append('%d 小流量(<%dKB)' % (smallhidden, limit // 1024))
        if cfhidden:
            hidden_parts.append('%d CF节点' % cfhidden)
        notes = []
        if hidden_parts:
            notes.append('已隐藏: ' + ' · '.join(hidden_parts) + '（liuliang --all 查看）')
        if any(r[0].startswith(HY_PREFIX) for r in rows):
            gw = nat_gateway()
            notes.append('提示: hy2 节点无法获取真实来源 IP（%s），按端口统计总流量' % ('NAT 网关 ' + gw if gw else '容器环境'))
        if (config.get('diag') or {}).get('udp') == 'hysteria' and not web_only:
            if names is None:
                names = hy_names()
            idle = [p for p in config['ports'] if p in names and not c.execute(
                'select 1 from traffic where ts>? and (ip=? or ip like ?) limit 1',
                (now - 604800, HY_PREFIX + str(p), HY_PREFIX + str(p) + '/%')).fetchone()]
            if idle:
                notes.append('无流量节点: ' + '、'.join('%d%s' % (p, '(%s)' % names[p] if names.get(p) else '') for p in idle))
        natips = [r[0] for r in rows if is_nat_ip(r[0])]
        if natips and len(natips) * 2 >= len(rows):
            notes.append('提示: 检测到 NAT 网关地址（%s），真实来源 IP 已被网关替换，仅能统计总流量' % '、'.join(natips[:2]))
        if rows and not any(r[8] for r in rows):
            notes.append('提示: 端口信息将在新连接建立后自动记录')
        if bset and show_all:
            notes.append('提示: [封] 为已屏蔽 IP（解除屏蔽: liuliang --unblock IP）')
        if not rows:
            if blockedhidden:
                print('(近7天有流量的 IP 都已屏蔽，查看: liuliang --all)')
            else:
                empty = '(近7天没有网站访客)' if web_only else ('(近7天无达到 %dKB 的流量记录' % (limit // 1024) if limit else '(近7天没有流量记录') + ('，也没有网站访客' if config.get('web') else '') + ')'
                print(empty)
            for t in notes:
                print(tip(t))
            if not web_only and not cfhidden and not scanhidden and not blockedhidden:
                for t in port_notes(config['ports']):
                    print(col('注意: ' + t, Y))
                for t in ('可能原因:', '  1. 暂无连接（有新访问后约 1~2 分钟显示）', '  2. 端口未加入统计或后台未运行: liuliang --doctor'):
                    print(col(t, D))
            for t in billing_lines(config, c, now):
                print(tip(t))
            if cfhidden and not c.execute("select 1 from metadata where key='realip_last'").fetchone():
                print(col('提示: 只看到 Cloudflare IP、没有真实访客，运行 liuliang --doctor 排查', Y))
            return
        hyonly = all(r[0].startswith(HY_PREFIX) for r in rows)
        showkind = (not web_only) and any(r[7] != '节点' for r in rows)
        # 终端宽度：够宽显示标准表（7 天流量后面带占比条）；太窄时不带 24 小时和占比条；--wide 显示全部。
        cols = shutil.get_terminal_size((80, 24)).columns if sys.stdout.isatty() else 120
        narrow = (not wide) and sys.stdout.isatty() and cols < 80
        total7 = sum(r[4] for r in rows if r[7] != 'CF节点') or 0
        if hyonly:
            if narrow:
                headers = ['#', '端口', '节点名称', '近7天', '最后使用']
                aligns = ['r', 'l', 'l', 'r', 'l']
            else:
                headers = ['#', '端口', '节点名称', '近24小时', '近7天', '最后使用']
                aligns = ['r', 'l', 'l', 'r', 'r', 'l']
        else:
            if wide:
                headers = ['#', '端口', 'IP', '城市', '运营商', '近24小时', '近7天', '最后使用'] + (['类型'] if showkind else [])
                aligns = ['r', 'l', 'l', 'l', 'l', 'r', 'r', 'l'] + (['l'] if showkind else [])
            elif narrow:
                headers = ['#', '端口', 'IP', '城市', '近7天', '最后使用']
                aligns = ['r', 'l', 'l', 'l', 'r', 'l']
            else:
                headers = ['#', '端口', 'IP', '城市', '近24小时', '近7天', '最后使用']
                aligns = ['r', 'l', 'l', 'l', 'r', 'r', 'l']
        trows = []
        tstyles = []
        for idx, (ip, net, pl, d, w, ls, age, kind, plist) in enumerate(rows, 1):
            ptxt = port_text(plist)
            ip_label = (hy_show(ip) if ip.startswith(HY_PREFIX) else ip_text(ip, wide)) + (' [封]' if ip in bset else '')
            city_txt = short(pl, 16 if wide else 12)
            # 宽表保留具体时间（方便对日志）；默认表用「3 分钟前」这种大白话，一眼看出谁刚用过。
            if wide:
                ts_txt = datetime.fromtimestamp(ls, Z).strftime('%m-%d %H:%M') if ls > 0 else '-'
            else:
                ts_txt = ago_text(age) if ls > 0 else '-'
            if narrow:
                week_txt = sz(w)
            else:
                pct = int(round(max(0, w) * 100.0 / total7)) if total7 > 0 else 0
                week_txt = '%s %s %3d%%' % (sz(w), pct_bar(w, total7), pct)
            dim_row = (d <= 0 and w <= 0) or kind == 'CF节点'
            st_num = [D, X] if dim_row else [D]
            st_port = [D, X] if dim_row else ([C] if ptxt != '-' else [D])
            st_ip = [D, X] if dim_row else ([B, G] if d > 0 else [B])
            st_city = [D, X] if dim_row else []
            st_net = [D, X] if dim_row else [D]
            st_d = [D, X] if dim_row else ([B, Y] if d >= 100 * 1024 ** 2 else ([D] if d <= 0 else []))
            st_w = [D, X] if dim_row else ([B, Y] if w >= 1024 ** 3 else ([B] if w > 0 else [D]))
            st_ts = [D, X] if dim_row else ([G] if age <= 3600 else ([D] if age > 259200 else []))
            st_kind = [D, X] if dim_row else [D]
            if hyonly:
                if narrow:
                    trows.append([str(idx), ptxt, city_txt, week_txt, ts_txt])
                    tstyles.append([st_num, st_port, st_ip, st_w, st_ts])
                else:
                    trows.append([str(idx), ptxt, city_txt, sz(d), week_txt, ts_txt])
                    tstyles.append([st_num, st_port, st_ip, st_d, st_w, st_ts])
            else:
                if wide:
                    row_v = [str(idx), ptxt, ip_label, city_txt, short(net, 16), sz(d), week_txt, ts_txt] + ([kind] if showkind else [])
                    row_s = [st_num, st_port, st_ip, st_city, st_net, st_d, st_w, st_ts] + ([st_kind] if showkind else [])
                    trows.append(row_v)
                    tstyles.append(row_s)
                elif narrow:
                    trows.append([str(idx), ptxt, ip_label, city_txt, week_txt, ts_txt])
                    tstyles.append([st_num, st_port, st_ip, st_city, st_w, st_ts])
                else:
                    trows.append([str(idx), ptxt, ip_label, city_txt, sz(d), week_txt, ts_txt])
                    tstyles.append([st_num, st_port, st_ip, st_city, st_d, st_w, st_ts])
        fmt_table(headers, trows, aligns, tstyles)
        real = [r for r in rows if r[7] != 'CF节点']
        unit = '个节点' if real and all(r[0].startswith(HY_PREFIX) for r in real) else '个 IP'
        extra = ''
        if showkind and not hyonly and real and not narrow:
            sites_n = sum(1 for r in real if '网站' in r[7])
            if 0 < sites_n < len(real):
                extra = '  ·  节点 %d · 网站 %d' % (len(real) - sites_n, sites_n)
        if narrow:
            summary = '合计  %d %s  │  近7天 %s' % (len(real), unit, sz(sum(r[4] for r in real)))
        else:
            summary = '合计  %d %s%s  │  近24小时 %s  │  近7天 %s' % (
                len(real), unit, extra, sz(sum(r[3] for r in real)), sz(sum(r[4] for r in real)))
        print(col(summary, B))
        for t in billing_lines(config, c, now):
            print(tip(t))
        if notes:
            print()
            for t in notes:
                print(tip(t))
        picks = [r[0] for r in rows]
    finally:
        c.close()
    if picks and sys.stdin.isatty() and sys.stdout.isatty():
        choose_ip(config, picks, show_all, wide)


# 表格下面等输入序号时，10 分钟没人输入就自动退出。
CHOOSE_IDLE = 600
# 终端上一次粘贴多行时多出来的行暂存在这里，下一次 read_line 直接取，不会卡住等回车。
_LINE_PENDING = ['']


def _read_tty_line(fd, timeout):
    """从终端原始读一行（绕过 Python 文本缓冲）。超时返回 None，EOF 返回空串。"""
    pending = _LINE_PENDING[0]
    if '\n' in pending:
        line, _LINE_PENDING[0] = pending.split('\n', 1)
        return line
    buf, _LINE_PENDING[0] = pending, ''
    while True:
        try:
            ready, _, _ = select.select([fd], [], [], timeout)
        except (OSError, ValueError):
            ready = [fd]
        if not ready:
            _LINE_PENDING[0] = buf
            return None
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            return ''
        if not chunk:
            return buf if buf else ''
        buf += chunk.decode('utf-8', 'replace')
        if '\n' in buf:
            line, _LINE_PENDING[0] = buf.split('\n', 1)
            return line


def read_line(prompt, timeout=CHOOSE_IDLE):
    sys.stdout.write(prompt); sys.stdout.flush()
    try:
        fd = sys.stdin.fileno()
    except (AttributeError, OSError, ValueError):
        fd = None
    if fd is not None and sys.stdin.isatty():
        line = _read_tty_line(fd, timeout)
        if line is None:
            print('\n（%d 分钟没有输入，已退出）' % (timeout // 60))
            raise EOFError
        if line == '':
            raise EOFError
        return line + '\n'
    try:
        ready, _, _ = select.select([sys.stdin], [], [], timeout)
    except (OSError, ValueError):
        ready = [sys.stdin]
    if not ready:
        print('\n（%d 分钟没有输入，已退出）' % (timeout // 60))
        raise EOFError
    line = sys.stdin.readline()
    if not line:
        raise EOFError
    return line


def choose_ip(config, picks, show_all=False, wide=False):
    offered = False
    while True:
        try:
            text = read_line('\n操作：输入序号/IP 查看网站明细 · 屏蔽 b序号 · 解封 u序号 · 回车退出 > ').strip()
        except (EOFError, KeyboardInterrupt, OSError):
            print()
            return
        if not text:
            return
        low = text.lower()
        action = None
        rest = ''
        if low[:1] in ('b', 'u') and len(low) > 1 and (low[1].isdigit() or low[1] == ' '):
            action, rest = low[0], low[1:].strip()
        elif text[:1] in ('封', '解') and len(text) > 1:
            action, rest = ('b' if text[0] == '封' else 'u'), text[1:].strip()
        if action:
            target = None
            if rest.isdigit() and 1 <= int(rest) <= len(picks):
                target = picks[int(rest) - 1]
            else:
                found = normalize_ip(rest)
                target = str(found) if found is not None else None
            if target is None or target.startswith(HY_PREFIX):
                print('没有这个序号，也不是有效的公网 IP')
                continue
            try:
                set_block(target, unblock=(action == 'u'))
            except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
                print('错误：' + str(exc))
            continue
        if text.isdigit() and 1 <= int(text) <= len(picks):
            ip = picks[int(text) - 1]
        else:
            ip = normalize_ip(text)
            if ip is None:
                print('没有这个序号，也不是有效的公网 IP')
                continue
        print()
        fixable = site_report(str(ip), config, show_all, wide)
        if fixable and not offered:
            offered = True
            try:
                answer = read_line('现在就打开访问记录吗？直接回车打开（代理会重启几秒），输入 n 跳过：').strip().lower()
            except (EOFError, KeyboardInterrupt, OSError):
                print()
                return
            if answer not in ('n', 'no'):
                try:
                    enable_log(assume_yes=True)
                except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
                    print('错误：' + str(exc))


def distribute_site_bytes(c, ip, rows, total, since, now):
    """把该 IP 总流量中未能按连接直接细分的差额（如历史 UDP/mux 流量或协议包头开销）
    尽可能按时间片与访问次数归属到对应域名上，让每个域名都能显示使用流量，不留「未知 / 其他（未细分）」。
    返回 [(host, bytes, hits, last)]。"""
    if not rows:
        return []
    out = [[host, int(b or 0), int(h or 0), float(last or 0)] for host, b, h, last in rows]
    counted = sum(item[1] for item in out)
    rem = int(total or 0) - counted
    if rem <= 0:
        return [(h, b, hits, last) for h, b, hits, last in out]
    # 1. 先按时间窗口（每 5 分钟一格）把 traffic 表里的流量优先分给同一时间格里字节为 0 的域名访问
    host_idx = {item[0]: i for i, item in enumerate(out)}
    zero_hosts = {item[0] for item in out if item[1] == 0}
    try:
        t_buckets = {}
        for ts, b in c.execute('SELECT ts, bytes FROM traffic WHERE ip=? AND ts>? AND ts<=?', (ip, since, now)):
            if b and b > 0:
                k = int(ts // 300)
                t_buckets[k] = t_buckets.get(k, 0) + int(b)
        s_buckets = {}
        s_known = {}
        for ts, host, b, h in c.execute('SELECT ts, host, bytes, hits FROM sites WHERE ip=? AND ts>?', (ip, since)):
            k = int(ts // 300)
            if b and b > 0:
                s_known[k] = s_known.get(k, 0) + int(b)
            elif h and h > 0 and host in host_idx:
                bh = s_buckets.setdefault(k, {})
                bh[host] = bh.get(host, 0) + int(h)
        for k, bh in s_buckets.items():
            avail = min(rem, max(0, t_buckets.get(k, 0) - s_known.get(k, 0)))
            if avail <= 0:
                continue
            tw = sum(bh.values()) or 1
            given = 0
            pairs = list(bh.items())
            for idx, (host, w) in enumerate(pairs, 1):
                part = (avail - given) if idx == len(pairs) else (avail * w // tw)
                given += part
                if part > 0:
                    out[host_idx[host]][1] += part
            rem -= given
            if rem <= 0:
                break
    except sqlite3.Error:
        pass
    # 2. 仍有剩余未归属流量时：优先分给还没有流量的域名（如 UDP/Hysteria2/mux 历史记录），否则按所有域名的权重分摊
    if rem > 0:
        targets = [item for item in out if item[0] in zero_hosts]
        if not targets or sum(item[2] for item in targets) <= 0:
            targets = out
        tw = sum(max(1, item[2]) for item in targets) or 1
        given = 0
        for idx, item in enumerate(targets, 1):
            w = max(1, item[2])
            part = (rem - given) if idx == len(targets) else (rem * w // tw)
            given += part
            item[1] += part
    return [(h, b, hits, last) for h, b, hits, last in out]


def site_report(ip, config=None, show_all=False, wide=False):
    """一个 IP 近7天访问的应用/网站：按应用归类，显示流量、访问次数和最近访问时间。
    没记录、且原因是 --enable-log 能修的日志问题时返回 True，其他情况返回 False。"""
    DB = str(DATA / 'history-v1.db')
    found = normalize_ip(ip)
    ip = str(found) if found is not None else str(ip).strip()
    now = time.time(); since = now - 604800
    if not os.path.exists(DB):
        print('无法读取流量数据，请使用 root 运行：liuliang' if DATA.exists() and not os.access(str(DATA), os.R_OK | os.X_OK) else '(暂无流量数据库记录)')
        return False
    c = sqlite3.connect(DB, timeout=30)
    try:
        tables = {r[0] for r in c.execute("select name from sqlite_master where type='table'")}
        raw_rows = list(c.execute('select host,sum(bytes),sum(hits),max(last) from sites where ip=? and ts>? group by host', (ip, since))) if 'sites' in tables else []
        total = diff(c, ip, since, now)
        rows = distribute_site_bytes(c, ip, raw_rows, total, since, now)
        info = c.execute('select * from clients where ip=?', (ip,)).fetchone()
        info = dict(zip([d[0] for d in c.execute('select * from clients limit 0').description], info)) if info else {}
        if (config is None or config.get('geo', True)) and sys.stdout.isatty() and not info.get('country') and not info.get('city') and not ip.startswith(HY_PREFIX) and not is_nat_ip(ip) and not is_cloudflare(ip):
            try:
                uco, uci, uisp = geo_lookup(ip)
                info['country'], info['city'], info['isp'] = uco, uci, uisp
                if 'clients' in tables:
                    c.execute('UPDATE clients SET country=?,city=?,isp=?,geo_due=? WHERE ip=?', (uco, uci, uisp, now + 30 * 86400, ip))
                    c.commit()
            except Exception:
                pass
        status = c.execute("select value from metadata where key='sites'").fetchone()
        iports = sorted(p for (p,) in c.execute('select port from ip_ports where ip=? and last_seen>?', (ip, since))) if 'ip_ports' in tables else []
    finally:
        c.close()
    city = place_name(info.get('country'), info.get('city'))
    isp = isp_display(info.get('isp')) if info.get('isp') else ''
    head_parts = [ip]
    if iports:
        head_parts.append('端口 ' + port_text(iports))
    if city:
        head_parts.append(city)
    if wide and isp and isp != '-':
        head_parts.append(isp)
    if config is not None and blocked_match(ip, blocked_networks(config.get('blocked') or [])):
        head_parts.append('已屏蔽')
    print(col(' · '.join(head_parts) + ' · 近7天访问记录', B, C))
    groups = {}
    for host, b, h, last in rows:
        g = groups.setdefault(site_label(host), [0, 0, 0, []])
        g[0] += b or 0; g[1] += h or 0; g[2] = max(g[2], last or 0); g[3].append((b or 0, h or 0, host))
    if not groups:
        if config is not None and not config.get('sites', True):
            print('访问的应用/网站记录已关闭（重装时加 --sites yes 打开）')
            return False
        try:
            status = json.loads(status[0]) if status else None
        except ValueError:
            status = None
        if status is None:
            print('还没有记录：后台更新到 ' + VERSION + ' 后，从新产生的连接开始记，等两分钟再看')
            return False
        notes = status.get('notes') or []
        if not status.get('sources'):
            print('看不到这个 IP 访问了哪些网站：liuliang 要读代理（Xray/sing-box/Hysteria2）自己的访问记录，现在读不到。')
            for note in notes:
                print('  原因：' + note)
            if can_enable([], notes):
                print('  ' + SITE_HELP)
                return True
            return False
        print('(近7天这个 IP 没有访问记录' + ('，总流量 ' + sz(total) if total else '') + ')')
        for note in notes:
            print('  原因：' + note)
        if notes_can_fix(notes):
            print('  ' + SITE_HELP)
            return True
        return False
    items = sorted(groups.items(), key=lambda kv: (-kv[1][0], -kv[1][1], -kv[1][2], kv[0]))
    limit = len(items) if show_all else 30
    shown, rest = items[:limit], items[limit:]
    counted = sum(g[0] for _name, g in items)
    def hosts_str(lst):
        lst = sorted(lst, key=lambda x: (-x[0], -x[1], x[2]))
        top = lst[0][2] if len(lst[0][2]) <= 36 else lst[0][2][:33] + '...'
        return top + (' 等%d个' % len(lst) if len(lst) > 1 else '')
    trows = []
    tstyles = []
    if wide:
        headers = ['#', '应用/网站', '域名', '流量', '次数', '最近访问']
        aligns = ['r', 'l', 'l', 'r', 'r', 'l']
        for idx, (name, g) in enumerate(shown, 1):
            big = g[0] >= 1024 ** 3
            trows.append([str(idx), name, hosts_str(g[3]), sz(g[0]) if g[0] else '< 1 KB', str(g[1]),
                          datetime.fromtimestamp(g[2], Z).strftime('%m-%d %H:%M') if g[2] else '-'])
            tstyles.append([[D], [B, G], [D], [B, Y] if big else ([B] if g[0] else [D]), [], [D]])
        if rest:
            trows.append(['', '其余 %d 个' % len(rest), 'liuliang --ip ' + ip + ' --all',
                          sz(sum(g[0] for _n, g in rest)), str(sum(g[1] for _n, g in rest)), ''])
            tstyles.append([[D, X]] * 6)
    else:
        headers = ['#', '应用/网站', '流量', '次数', '最近访问']
        aligns = ['r', 'l', 'r', 'r', 'l']
        for idx, (name, g) in enumerate(shown, 1):
            big = g[0] >= 1024 ** 3
            trows.append([str(idx), short(name, 18), sz(g[0]) if g[0] else '< 1 KB', str(g[1]),
                          datetime.fromtimestamp(g[2], Z).strftime('%m-%d %H:%M') if g[2] else '-'])
            tstyles.append([[D], [B, G], [B, Y] if big else ([B] if g[0] else [D]), [], [D]])
        if rest:
            trows.append(['', '其余 %d 个' % len(rest), sz(sum(g[0] for _n, g in rest)), str(sum(g[1] for _n, g in rest)), ''])
            tstyles.append([[D, X]] * 5)
    fmt_table(headers, trows, aligns, tstyles)
    print(col('合计  %d 个应用/网站  │  访问 %d 次  │  总流量 %s' % (
        len(items), sum(g[1] for _n, g in items), sz(max(total, counted))), B))
    if rest:
        print(col('查看全部: liuliang --ip %s --all' % ip, D))
    return False


# ===== 网页控制台（liuliang --serve）：数据组装 + 本地 HTTP 服务 =====
# 只读为主：读取和终端表格同一份 history-v1.db / config.json，口径与 report()/site_report() 一致；
# 唯一的写操作是屏蔽/解封（写回 config.json 的 blocked，和 liuliang --block 完全同一份名单）。
WEB_DEFAULT_PORT = 8787


def _web_stamp(ts):
    return datetime.fromtimestamp(ts, Z).strftime('%m-%d %H:%M')


def web_billing(config, c, now):
    """整块网卡用量（对账口径），字段与终端 billing_lines() 相同。没有网卡数据时返回 None。"""
    d = nic_usage(c, now - 86400, now)
    w = nic_usage(c, now - 604800, now)
    a, b = cycle_bounds(now, config.get('reset_day', 1))
    cyc = nic_usage(c, a, now)
    if not any(d + w + cyc):
        return None
    mode = config.get('billing', 'both')
    try:
        first = c.execute('SELECT min(ts) FROM traffic').fetchone()[0]
    except sqlite3.OperationalError:
        first = None
    since_note = ('%s 起记' % _web_stamp(first)) if (first and first > now - 604800 + 3600) else ''
    fig = lambda pair: {k: billing_figure(k, pair[0], pair[1]) for k in ('both', 'out', 'max')}
    return {
        'span': '%s~%s' % (datetime.fromtimestamp(a, Z).strftime('%m-%d'), datetime.fromtimestamp(b - 1, Z).strftime('%m-%d')),
        'mode': mode if mode in ('both', 'out', 'max') else 'all',
        'cycle': fig(cyc), 'day': fig(d), 'week': fig(w), 'since_note': since_note,
        'cycle_start': a, 'cycle_end': b,
    }


def web_overview(config, web_only=False, show_all=False, now=None):
    """网页控制台「流量总览」数据：筛选、排序、隐藏项、提示、合计都与终端表格 report() 一致。"""
    DB = str(DATA / 'history-v1.db')
    now = time.time() if now is None else float(now)
    ports = config.get('ports') or []
    web_ports = set(config.get('web') or [])
    if web_only:
        title = '网站访客'
    elif web_ports and web_ports >= set(ports):
        title = '网站流量'
    elif web_ports & set(ports):
        title = '节点 + 网站流量'
    else:
        title = '节点流量'
    blocked_cfg = list(config.get('blocked') or [])
    out = {
        'title': title, 'version': VERSION, 'now': now,
        'scope': {'ports': list(ports), 'web_ports': sorted(web_ports), 'web_only': bool(web_only), 'show_all': bool(show_all)},
        'config': {
            'reset_day': int(config.get('reset_day') or 1),
            'billing': config.get('billing', 'both'),
            'small_kb': int(config.get('min_kb', MIN_TRAFFIC_BYTES // 1024) or 0),
            'geo': bool(config.get('geo', True)),
            'sites': bool(config.get('sites', True)),
            'blocked': blocked_cfg,
        },
        'state': 'ok', 'message': '', 'updated': None,
        'rows': [], 'share_total': 0, 'totals': None,
        'hidden': {'scan': 0, 'blocked': 0, 'small': 0, 'cf': 0, 'parts': [], 'text': ''},
        'notes': [], 'billing': None, 'empty': None,
        'blocked_list': [{'target': t, 'place': '', 'network': '/' in str(t)} for t in blocked_cfg],
    }
    if not os.path.exists(DB):
        if DATA.exists() and not os.access(str(DATA), os.R_OK | os.X_OK):
            out['state'] = 'unreadable'
            out['message'] = '无法读取流量数据，请使用 root 运行：liuliang'
        else:
            out['state'] = 'no-db'
            out['message'] = '(暂无流量数据库记录)'
        return out
    limit = out['config']['small_kb'] * 1024
    c = sqlite3.connect(DB, timeout=30)
    rows = []
    cfhidden = 0
    smallhidden = 0
    names = None
    try:
        tables = {r[0] for r in c.execute("select name from sqlite_master where type='table'")}
        if 'metadata' in tables:
            got = c.execute("SELECT value FROM metadata WHERE key='sample'").fetchone()
            try:
                stamp = float(got[0]) if got else 0
            except (TypeError, ValueError):
                stamp = 0
            if stamp > 0:
                out['updated'] = {'ts': stamp, 'stamp': _web_stamp(stamp), 'age': max(0.0, now - stamp), 'stale': (now - stamp) > GAP}
        # 屏蔽名单附上能认出来的位置（和 liuliang --blocked 一样）。
        try:
            places = {ip: place_name(co, ci) for ip, co, ci in c.execute('select ip,country,city from clients')}
        except sqlite3.Error:
            places = {}
        out['blocked_list'] = [{'target': t, 'place': places.get(t, ''), 'network': '/' in str(t)} for t in blocked_cfg]
        hasweb = 'web' in [r[1] for r in c.execute('PRAGMA table_info(traffic)')]
        cols = [r[1] for r in c.execute('PRAGMA table_info(clients)')]
        sel = 'ip,country,city,isp,last_seen' if 'isp' in cols else 'ip,country,city,last_seen'
        opened = dict(c.execute('select ip,max(last) from sites where ts>? and hits>0 group by ip', (now - 604800,))) if ('sites' in tables and not web_only) else {}
        portmap = {}
        if 'ip_ports' in tables:
            for pip, pport in c.execute('select ip,port from ip_ports where last_seen>?', (now - 604800,)):
                portmap.setdefault(pip, set()).add(pport)
        bnets = blocked_networks(blocked_cfg)
        bset = set()
        single_port = ports[0] if len(ports) == 1 else None
        raw_clients = list(c.execute('select %s from clients where last_seen>=? order by last_seen desc' % sel, (now - 604800,)))
        for rec in raw_clients:
            ip, co, ci = rec[0], rec[1], rec[2]
            isp, ls = (rec[3], rec[4]) if len(rec) == 5 else ('', rec[3])
            d = diff(c, ip, now - 86400, now)
            w = diff(c, ip, now - 604800, now)
            wb = diff(c, ip, now - 604800, now, 'web') if hasweb else 0
            cf = is_cloudflare(ip) and wb > 0 and w - wb < WEB_MIN_BYTES
            if cf and not show_all:
                if w > 0:
                    cfhidden += 1
                continue
            if web_only:
                if wb <= 0:
                    continue
                d = diff(c, ip, now - 86400, now, 'web') if hasweb else 0
                w = wb
            elif not show_all and limit and w < limit:
                smallhidden += 1
                continue
            elif not show_all and not limit and not w - wb > 0 and wb < WEB_MIN_BYTES:
                continue
            kind = 'CF节点' if cf else '+'.join(k for k, ok in (('节点', w - wb >= WEB_MIN_BYTES), ('网站', wb >= WEB_MIN_BYTES or (web_only and wb > 0))) if ok) or ('网站' if wb > 0 and wb >= w - wb else '节点')
            ls = max(float(opened.get(ip) or 0), float(ls))
            age = max(0.0, now - float(ls))
            place = place_name(co, ci) or ('Cloudflare' if cf else ('内网' if is_nat_ip(ip) else '-'))
            net = isp_display(isp)
            plist = sorted(portmap.get(ip, ()))
            hy = ip.startswith(HY_PREFIX)
            if hy:
                if names is None:
                    names = hy_names()
                port = ip[len(HY_PREFIX):].split('/')[0]
                place = names.get(int(port)) if port.isdigit() else ''
                place = place or 'hy2 节点'
                net = '-'
                plist = [int(port)] if port.isdigit() else []
            elif not plist and single_port is not None and not web_only:
                plist = [single_port]
            if bnets and blocked_match(ip, bnets):
                bset.add(ip)
            rows.append((ip, net, place, d, w, ls, age, kind, plist, hy))
        # 按最后使用时间从新到旧排序，同时间再按 7 天流量从高到低。
        rows.sort(key=lambda r: (-float(r[5]), -r[4]))
        scanhidden = 0
        if not show_all and not web_only:
            bad = scan_ips(c, [r for r in rows if r[7] != 'CF节点'], config, opened, now, hasweb)
            scanhidden = len(bad)
            rows = [r for r in rows if r[0] not in bad]
        blockedhidden = 0
        if not show_all:
            blockedhidden = len([r for r in rows if r[0] in bset])
            rows = [r for r in rows if r[0] not in bset]
        hidden_parts = []
        if scanhidden:
            hidden_parts.append('%d 扫描' % scanhidden)
        if blockedhidden:
            hidden_parts.append('%d 屏蔽' % blockedhidden)
        if smallhidden:
            hidden_parts.append('%d 小流量(<%dKB)' % (smallhidden, limit // 1024))
        if cfhidden:
            hidden_parts.append('%d CF节点' % cfhidden)
        out['hidden'].update({'scan': scanhidden, 'blocked': blockedhidden, 'small': smallhidden, 'cf': cfhidden, 'parts': hidden_parts})
        if hidden_parts:
            out['hidden']['text'] = '已隐藏: ' + ' · '.join(hidden_parts)
        notes = []
        if any(r[9] for r in rows):
            gw = nat_gateway()
            notes.append('hy2 节点无法获取真实来源 IP（%s），按端口统计总流量' % ('NAT 网关 ' + gw if gw else '容器环境'))
        if (config.get('diag') or {}).get('udp') == 'hysteria' and not web_only:
            if names is None:
                names = hy_names()
            idle = [p for p in ports if p in names and not c.execute(
                'select 1 from traffic where ts>? and (ip=? or ip like ?) limit 1',
                (now - 604800, HY_PREFIX + str(p), HY_PREFIX + str(p) + '/%')).fetchone()]
            if idle:
                notes.append('无流量节点: ' + '、'.join('%d%s' % (p, '(%s)' % names[p] if names.get(p) else '') for p in idle))
        natips = [r[0] for r in rows if is_nat_ip(r[0])]
        if natips and len(natips) * 2 >= len(rows):
            notes.append('NAT 网关地址（%s）的真实来源 IP 已被网关替换，只能统计总流量' % '、'.join(natips[:2]))
        if rows and not any(r[8] for r in rows):
            notes.append('端口信息将在新连接建立后自动记录')
        if bset and show_all:
            notes.append('[封] 为已屏蔽 IP（解除屏蔽: liuliang --unblock IP）')
        out['notes'] = notes
        out['billing'] = web_billing(config, c, now)
        if not rows:
            out['state'] = 'empty'
            empty = {'kind': 'no-data', 'message': '', 'port_notes': [], 'reasons': [], 'hint': ''}
            if blockedhidden and not show_all:
                empty['kind'] = 'all-blocked'
                empty['message'] = '近7天有流量的 IP 都已屏蔽，查看: liuliang --all'
            else:
                if web_only:
                    empty['message'] = '近7天没有网站访客'
                else:
                    empty['message'] = ('近7天无达到 %dKB 的流量记录' % (limit // 1024) if limit else '近7天没有流量记录') + ('，也没有网站访客' if config.get('web') else '')
                if not web_only and not cfhidden and not scanhidden and not blockedhidden:
                    empty['port_notes'] = list(port_notes(ports))
                    empty['reasons'] = ['暂无连接（有新访问后约 1~2 分钟显示）', '端口未加入统计或后台未运行: liuliang --doctor']
                if cfhidden and not c.execute("select 1 from metadata where key='realip_last'").fetchone():
                    empty['hint'] = '只看到 Cloudflare IP、没有真实访客，运行 liuliang --doctor 排查'
            out['empty'] = empty
            return out
        hyonly = all(r[9] for r in rows)
        showkind = (not web_only) and any(r[7] != '节点' for r in rows)
        total7 = sum(r[4] for r in rows if r[7] != 'CF节点') or 0
        out['share_total'] = total7
        real = [r for r in rows if r[7] != 'CF节点']
        hasdata = [r for r in rows if not (r[3] <= 0 and r[4] <= 0) and r[7] != 'CF节点']
        for ip, net, pl, d, w, ls, age, kind, plist, hy in rows:
            dim_row = (d <= 0 and w <= 0) or kind == 'CF节点'
            pct = int(round(max(0, w) * 100.0 / total7)) if total7 > 0 else 0
            out['rows'].append({
                'ip': ip,
                'display': hy_show(ip) if hy else ip_text(ip, False),
                'full_ip': ip,
                'city': pl, 'isp': net if net != '-' else '',
                'ports': list(plist), 'port_text': port_text(plist),
                'day': int(d), 'week': int(w), 'week_pct': pct,
                'last_seen': ls, 'age': age, 'last_abs': _web_stamp(ls) if ls > 0 else '-',
                'kind': kind, 'blocked': ip in bset, 'is_hy': hy, 'is_cf': kind == 'CF节点',
                'has_node': '节点' in kind, 'has_site': '网站' in kind,
                'dim': dim_row, 'active': (not dim_row) and age <= 3600,
                'heavy': (not dim_row) and w >= 1024 ** 3,
                'day_hot': (not dim_row) and d >= 100 * 1024 ** 2,
                'can_block': (not hy) and normalize_block(ip) is not None,
            })
        unit = '个节点' if real and all(r[9] for r in real) else '个 IP'
        tot = {'count': len(real), 'unit': unit, 'day': sum(r[3] for r in real), 'week': sum(r[4] for r in real), 'show_kind': bool(showkind and not hyonly), 'nodes': 0, 'sites': 0}
        if tot['show_kind']:
            tot['sites'] = sum(1 for r in real if '网站' in r[7])
            tot['nodes'] = len(real) - tot['sites']
        out['totals'] = tot
        return out
    finally:
        c.close()


def web_ip_detail(ip, config=None, show_all=False, now=None):
    """网页控制台「IP 访问明细」：与终端 site_report() 同一套分组、分摊和空状态口径。"""
    DB = str(DATA / 'history-v1.db')
    now = time.time() if now is None else float(now)
    since = now - 604800
    config = config or {}
    raw = str(ip or '').strip()
    found = normalize_ip(raw)
    key = str(found) if found is not None else raw
    out = {
        'ip': key, 'now': now, 'state': 'ok', 'message': '', 'notes': [], 'can_fix': False, 'fix_hint': '',
        'all': bool(show_all), 'limit': 0 if show_all else 30, 'total_items': 0, 'shown': 0,
        'groups': [], 'rest': None, 'summary': None, 'info': None,
    }
    if not key or (found is None and not key.startswith(HY_PREFIX)):
        out['state'] = 'invalid'
        out['message'] = '不是有效的公网 IP 地址'
        return out
    out['info'] = {'display': key, 'ports': [], 'port_text': '-', 'city': '', 'isp': '', 'blocked': False, 'is_hy': key.startswith(HY_PREFIX), 'can_block': (not key.startswith(HY_PREFIX)) and normalize_block(key) is not None}
    if not os.path.exists(DB):
        if DATA.exists() and not os.access(str(DATA), os.R_OK | os.X_OK):
            out['state'] = 'unreadable'
            out['message'] = '无法读取流量数据，请使用 root 运行：liuliang'
        else:
            out['state'] = 'no-db'
            out['message'] = '(暂无流量数据库记录)'
        return out
    c = sqlite3.connect(DB, timeout=30)
    try:
        tables = {r[0] for r in c.execute("select name from sqlite_master where type='table'")}
        raw_rows = list(c.execute('select host,sum(bytes),sum(hits),max(last) from sites where ip=? and ts>? group by host', (key, since))) if 'sites' in tables else []
        week = diff(c, key, since, now)
        day = diff(c, key, now - 86400, now)
        hasweb = 'web' in [r[1] for r in c.execute('PRAGMA table_info(traffic)')]
        webb = diff(c, key, since, now, 'web') if hasweb else 0
        rows = distribute_site_bytes(c, key, raw_rows, week, since, now)
        info = {}
        cols = [r[1] for r in c.execute('PRAGMA table_info(clients)')]
        pick = [x for x in ('ip', 'country', 'city', 'isp', 'last_seen') if x in cols]
        if pick:
            rec = c.execute('select %s from clients where ip=?' % ','.join(pick), (key,)).fetchone()
            if rec:
                info = dict(zip(pick, rec))
        status = c.execute("select value from metadata where key='sites'").fetchone() if 'metadata' in tables else None
        iports = sorted(p for (p,) in c.execute('select port from ip_ports where ip=? and last_seen>?', (key, since))) if 'ip_ports' in tables else []
        blocked = blocked_match(key, blocked_networks(config.get('blocked') or []))
    finally:
        c.close()
    city = place_name(info.get('country'), info.get('city'))
    isp = isp_display(info.get('isp')) if info.get('isp') else ''
    ls = float(info.get('last_seen') or 0)
    out['info'].update({
        'display': hy_show(key) if key.startswith(HY_PREFIX) else key,
        'ports': iports, 'port_text': port_text(iports), 'city': city, 'isp': '' if isp == '-' else isp,
        'blocked': bool(blocked),
        'totals': {'week': int(week), 'day': int(day), 'web': int(webb), 'last_seen': ls,
                   'last_abs': _web_stamp(ls) if ls > 0 else '-', 'age': max(0.0, now - ls) if ls > 0 else None},
    })
    if blocked:
        out['info']['city'] = city or out['info']['city']
    groups = {}
    for host, b, h, last in rows:
        g = groups.setdefault(site_label(host), [0, 0, 0, []])
        g[0] += b or 0
        g[1] += h or 0
        g[2] = max(g[2], last or 0)
        g[3].append({'host': host, 'bytes': int(b or 0), 'hits': int(h or 0)})
    if not groups:
        if not config.get('sites', True):
            out['state'] = 'disabled'
            out['message'] = '访问的应用/网站记录已关闭（重装时加 --sites yes 打开）'
            return out
        try:
            status = json.loads(status[0]) if status else None
        except ValueError:
            status = None
        if status is None:
            out['state'] = 'pending'
            out['message'] = '还没有记录：后台更新到 ' + VERSION + ' 后，从新产生的连接开始记，等两分钟再看'
            return out
        notes = status.get('notes') or []
        out['notes'] = notes
        if not status.get('sources'):
            out['state'] = 'no-sources'
            out['message'] = '看不到这个 IP 访问了哪些网站：liuliang 要读代理（Xray/sing-box/Hysteria2）自己的访问记录，现在读不到。'
            if can_enable([], notes):
                out['can_fix'] = True
                out['fix_hint'] = SITE_HELP
            return out
        out['state'] = 'none'
        out['message'] = '近7天这个 IP 没有访问记录' + ('，总流量 ' + sz(week) if week else '')
        if notes_can_fix(notes):
            out['can_fix'] = True
            out['fix_hint'] = SITE_HELP
        return out
    items = sorted(groups.items(), key=lambda kv: (-kv[1][0], -kv[1][1], -kv[1][2], kv[0]))
    counted = sum(g[0] for _name, g in items)
    denom = max(week, counted)
    limit = len(items) if show_all else 30
    shown, rest = items[:limit], items[limit:]

    def group_obj(name, g):
        hosts = sorted(g[3], key=lambda x: (-x['bytes'], -x['hits'], x['host']))
        return {
            'name': name, 'bytes': int(g[0]), 'hits': int(g[1]), 'last': g[2],
            'last_text': _web_stamp(g[2]) if g[2] else '-',
            'last_age': max(0.0, now - g[2]) if g[2] else None,
            'share': int(round(max(0, g[0]) * 100.0 / denom)) if denom else 0,
            'hosts': hosts, 'hosts_text': hosts[0]['host'] + (' 等%d个' % len(hosts) if len(hosts) > 1 else ''),
            'big': g[0] >= 1024 ** 3,
        }

    out['groups'] = [group_obj(name, g) for name, g in shown]
    out['total_items'] = len(items)
    out['shown'] = len(shown)
    if rest:
        out['rest'] = {'count': len(rest), 'bytes': int(sum(g[0] for _n, g in rest)), 'hits': int(sum(g[1] for _n, g in rest))}
    out['summary'] = {'items': len(items), 'hits': int(sum(g[1] for _n, g in items)), 'bytes': int(denom)}
    return out


def web_block_action(value, unblock=False):
    """网页控制台的屏蔽/解封：写回 config.json 的 blocked，和 liuliang --block/--unblock 同一份名单。"""
    config = load_config()
    target = normalize_block(value)
    if target is None:
        raise ValueError('屏蔽目标要是 IP 或网段，如 1.2.3.4 或 1.2.3.0/24')
    blocked = list(config.get('blocked') or [])
    if unblock:
        if target not in blocked:
            raise ValueError('没有屏蔽过 ' + target)
        blocked.remove(target)
    else:
        if target in blocked:
            raise ValueError('已经屏蔽了 ' + target)
        if len(blocked) >= 1024:
            raise ValueError('屏蔽名单已满（1024 个），先解除几个再加')
        blocked.append(target)
    config['blocked'] = sorted(blocked)
    write_config(config)
    return target, config['blocked']


# ==== WEBUI ASSETS BEGIN ====
WEB_HTML = r'''<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="light dark">
<meta name="theme-color" content="#F8FAFC" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#0B1322" media="(prefers-color-scheme: dark)">
<meta name="csrf-token" content="{{CSRF}}">
<title>流量台 · liuliang</title>
<link rel="stylesheet" href="/assets/app.css?v={{VERSION}}">
</head>
<body>
<div id="app"></div>
<noscript><p class="noscript">流量台需要 JavaScript 才能显示；也可以在 VPS 终端直接运行 liuliang 查看表格。</p></noscript>
<script src="/assets/app.js?v={{VERSION}}" defer></script>
</body>
</html>'''
WEB_CSS = r'''/* ==========================================================================
   流量台 · liuliang 网页控制台
   风格：Minimalism & Swiss Style（UI/UX Pro Max styles.csv）
   配色：Analytics Dashboard（colors.csv：Blue data + amber highlights）
   材质：Liquid Glass 仅用于功能层（顶栏 / 浮层 / 弹窗 / 轻提示），内容层一律实底
   ========================================================================== */

:root {
  color-scheme: light dark;

  /* ---- 字体：系统字族（不依赖外网字体，VPS 离线可用） ---- */
  --font-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "HarmonyOS Sans SC", "MiSans", "Noto Sans CJK SC", "Noto Sans SC", "Microsoft YaHei", "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  --font-data: ui-monospace, "SF Mono", "JetBrains Mono", "Cascadia Mono", "Roboto Mono", Menlo, Consolas, "Noto Sans Mono CJK SC", "Liberation Mono", monospace;

  /* ---- 语义色 · 浅色 ---- */
  --bg: #F8FAFC;
  --surface: #FFFFFF;
  --surface-2: #EEF2F8;
  --surface-3: #E3E9F2;
  --line: #DCE4EF;
  --line-strong: #B9C6D8;

  --ink: #101B33;
  --ink-2: #44546B;
  --ink-3: #5B6C86;

  --primary: #1E40AF;
  --primary-hover: #1A3899;
  --primary-ink: #FFFFFF;
  --primary-text: #1D3FA8;
  --primary-soft: #E6ECFB;
  --primary-line: #B8C7F2;

  --accent: #D97706;
  --accent-text: #B45309;
  --accent-ink: #92400E;
  --accent-soft: #FDF1DC;

  --ok: #15803D;
  --ok-soft: #EDF8F1;
  --danger: #DC2626;
  --danger-ink: #B91C1C;
  --danger-soft: #FDEBEB;
  --danger-bg: #DC2626;
  --danger-bg-hover: #B91C1C;

  --bar-track: #E3E9F2;
  --bar: #1E40AF;
  --bar-heavy: #D97706;
  --track: #E3E9F2;
  --thumb: #FFFFFF;
  --hover: rgba(16, 27, 51, 0.055);
  --scrim: rgba(9, 14, 26, 0.48);
  --edge-fade: rgba(248, 250, 252, 0.82);
  --focus: #1E40AF;

  /* ---- Liquid Glass 令牌（regular glass；由文档规则 + Apple web-build 换算） ---- */
  --glass-fill: rgba(255, 255, 255, 0.72);
  --glass-fill-strong: rgba(255, 255, 255, 0.84);
  --glass-line: rgba(16, 27, 51, 0.10);
  --glass-highlight: rgba(255, 255, 255, 0.85);
  --glass-blur: 24px;
  --glass-sat: 180%;
  --glass-shadow: 0 1px 0 rgba(16, 27, 51, 0.05), 0 10px 28px -18px rgba(16, 27, 51, 0.35);
  --glass-shadow-lg: 0 24px 64px -20px rgba(9, 14, 26, 0.38), 0 2px 6px rgba(9, 14, 26, 0.08);

  /* ---- 阴影 / 圆角 / 间距 / 动效 ---- */
  --shadow-1: 0 1px 2px rgba(16, 27, 51, 0.05);
  --shadow-2: 0 8px 28px -16px rgba(16, 27, 51, 0.28), 0 1px 2px rgba(16, 27, 51, 0.05);
  --r-xs: 6px;
  --r-sm: 10px;
  --r-md: 14px;
  --r-lg: 18px;
  --r-xl: 22px;
  --r-pill: 999px;
  --maxw: 1180px;
  --topbar-h: calc(60px + env(safe-area-inset-top, 0px));
  --dur-1: 120ms;
  --dur-2: 200ms;
  --dur-3: 320ms;
  --ease-out: cubic-bezier(0.2, 0.8, 0.2, 1);
  --ease-in: cubic-bezier(0.4, 0, 1, 1);

  --z-bar: 30;
  --z-skip: 80;
  --z-overlay: 50;
  --z-float: 60;
  --z-toast: 70;
}

@media (prefers-color-scheme: dark) {
  :root {
    --bg: #0B1322;
    --surface: #111C30;
    --surface-2: #17253D;
    --surface-3: #1F3050;
    --line: #2A3F62;
    --line-strong: #3E567C;

    --ink: #F2F6FC;
    --ink-2: #A9B8CE;
    --ink-3: #8B9DB8;

    --primary: #2F5AD9;
    --primary-hover: #3B66E6;
    --primary-ink: #FFFFFF;
    --primary-text: #9DB8FF;
    --primary-soft: #182A52;
    --primary-line: #2E4585;

    --accent: #F59E0B;
    --accent-text: #FBBF24;
    --accent-ink: #FCD34D;
    --accent-soft: #3A2A0E;

    --ok: #4ADE80;
    --ok-soft: #102E22;
    --danger: #F87171;
    --danger-ink: #FCA5A5;
    --danger-soft: #3A1717;
    --danger-bg: #DC2626;
    --danger-bg-hover: #B91C1C;

    --bar-track: #1F3050;
    --bar: #7FA3FF;
    --bar-heavy: #F59E0B;
    --track: #1B2B47;
    --thumb: #36507C;
    --hover: rgba(255, 255, 255, 0.06);
    --scrim: rgba(3, 6, 14, 0.68);
    --edge-fade: rgba(11, 19, 34, 0.82);
    --focus: #9DB8FF;

    --glass-fill: rgba(17, 28, 48, 0.74);
    --glass-fill-strong: rgba(20, 32, 54, 0.86);
    --glass-line: rgba(255, 255, 255, 0.12);
    --glass-highlight: rgba(255, 255, 255, 0.14);
    --glass-shadow: 0 1px 0 rgba(0, 0, 0, 0.35), 0 12px 32px -16px rgba(0, 0, 0, 0.6);
    --glass-shadow-lg: 0 28px 72px -20px rgba(0, 0, 0, 0.72), 0 2px 8px rgba(0, 0, 0, 0.35);
    --shadow-1: 0 1px 2px rgba(0, 0, 0, 0.3);
    --shadow-2: 0 10px 30px -16px rgba(0, 0, 0, 0.6), 0 1px 2px rgba(0, 0, 0, 0.3);
  }
}

/* ---- 降级：不支持 backdrop-filter / 减少透明度 / 低端设备（data-fx=lite）→ 实底表面 ---- */
@supports not ((backdrop-filter: blur(1px)) or (-webkit-backdrop-filter: blur(1px))) {
  :root {
    --glass-fill: var(--surface);
    --glass-fill-strong: var(--surface);
    --glass-line: var(--line);
    --glass-highlight: transparent;
    --glass-blur: 0px;
    --glass-sat: 100%;
  }
}
@media (prefers-reduced-transparency: reduce) {
  :root {
    --glass-fill: var(--surface);
    --glass-fill-strong: var(--surface);
    --glass-line: var(--line);
    --glass-highlight: transparent;
    --glass-blur: 0px;
    --glass-sat: 100%;
  }
}
html[data-fx="lite"] {
  --glass-fill: var(--surface);
  --glass-fill-strong: var(--surface);
  --glass-line: var(--line);
  --glass-highlight: transparent;
  --glass-blur: 0px;
  --glass-sat: 100%;
}

@media (prefers-contrast: more) {
  :root {
    --ink-2: var(--ink);
    --ink-3: var(--ink);
    --line: var(--line-strong);
    --glass-fill: var(--surface);
    --glass-fill-strong: var(--surface);
    --glass-blur: 0px;
    --glass-sat: 100%;
    --glass-line: var(--line-strong);
    --glass-highlight: transparent;
  }
}

/* ==========================================================================
   Reset & base
   ========================================================================== */
*, *::before, *::after { box-sizing: border-box; }
html {
  -webkit-text-size-adjust: 100%;
  text-size-adjust: 100%;
  scroll-padding-top: calc(var(--topbar-h) + 84px);
  scrollbar-gutter: stable;
}
body {
  margin: 0;
  background: var(--bg);
  color: var(--ink);
  font-family: var(--font-sans);
  font-size: 1rem;
  line-height: 1.5;
  -webkit-font-smoothing: antialiased;
  -moz-osx-font-smoothing: grayscale;
  text-rendering: optimizeLegibility;
  min-height: 100dvh;
}
h1, h2, h3, p, dl, dd, dt, ul, ol, figure { margin: 0; }
ul, ol { padding: 0; list-style: none; }
button, input, select { font: inherit; color: inherit; }
button { background: none; border: 0; padding: 0; cursor: pointer; }
a { color: var(--primary-text); text-decoration: none; }
a:hover { text-decoration: underline; text-underline-offset: 3px; }
svg { display: block; flex: none; }
[hidden] { display: none !important; }
::selection { background: var(--primary-soft); color: var(--ink); }

:focus { outline: none; }
:focus-visible {
  outline: 3px solid var(--focus);
  outline-offset: 2px;
}
.btn--primary:focus-visible, .btn--danger:focus-visible, .toast__act:focus-visible {
  outline: none;
  box-shadow: 0 0 0 2px var(--surface), 0 0 0 5px var(--focus);
}
html { scrollbar-color: var(--line-strong) transparent; }

.sr-only {
  position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px;
  overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; border: 0;
}
.mono { font-family: var(--font-data); font-variant-numeric: tabular-nums; letter-spacing: -0.01em; }
.noscript { max-width: 560px; margin: 48px auto; padding: 0 20px; color: var(--ink-2); }

.skip-link {
  position: fixed; left: 12px; top: 10px; z-index: var(--z-skip);
  transform: translateY(-160%);
  background: var(--primary); color: var(--primary-ink);
  padding: 12px 16px; border-radius: var(--r-sm); font-weight: 600; font-size: 0.9375rem;
  transition: transform var(--dur-2) var(--ease-out);
}
.skip-link:focus-visible { transform: none; text-decoration: none; }

/* ==========================================================================
   Liquid Glass 基础类（只贴在功能层：顶栏 / 浮层 / 弹窗 / 轻提示）
   ========================================================================== */
.glass {
  background: var(--glass-fill);
  -webkit-backdrop-filter: blur(var(--glass-blur)) saturate(var(--glass-sat));
  backdrop-filter: blur(var(--glass-blur)) saturate(var(--glass-sat));
}
.glass--strong {
  background: var(--glass-fill-strong);
}
.glass-edge {
  border: 1px solid var(--glass-line);
  box-shadow: inset 0 1px 0 var(--glass-highlight), var(--glass-shadow-lg);
}

/* ==========================================================================
   顶部导航栏（唯一的常驻玻璃表面）
   ========================================================================== */
.topbar {
  position: sticky; top: 0; z-index: var(--z-bar);
  padding-top: env(safe-area-inset-top, 0px);
  border-bottom: 1px solid var(--glass-line);
  box-shadow: inset 0 1px 0 var(--glass-highlight), 0 1px 0 rgba(16, 27, 51, 0.04), 0 12px 28px -24px rgba(16, 27, 51, 0.5);
}
.topbar::after {
  content: ""; position: absolute; left: 0; right: 0; top: 100%; height: 16px; pointer-events: none;
  background: linear-gradient(to bottom, var(--edge-fade), transparent);
}
.topbar__inner {
  max-width: var(--maxw); margin: 0 auto; height: 60px;
  padding: 0 max(20px, env(safe-area-inset-right, 0px)) 0 max(20px, env(safe-area-inset-left, 0px));
  display: flex; align-items: center; gap: 16px;
}
.brand { display: flex; align-items: center; gap: 10px; min-width: 0; }
.brand__mark {
  width: 30px; height: 30px; border-radius: 9px; background: var(--primary);
  display: grid; place-items: center; color: #fff; flex: none;
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.22), 0 1px 2px rgba(16, 27, 51, 0.18);
}
.brand__mark svg { width: 18px; height: 18px; }
.brand__name { font-size: 1.0625rem; font-weight: 700; letter-spacing: -0.01em; white-space: nowrap; }
.brand__sub { font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-3); letter-spacing: 0; }

.nav {
  position: relative; display: flex; align-items: center; gap: 2px;
  margin: 0 auto; padding: 3px; border-radius: var(--r-pill);
  background: var(--hover); border: 1px solid var(--glass-line);
  max-width: 100%;
}
.nav__thumb {
  position: absolute; top: 3px; bottom: 3px; left: 3px;
  width: calc((100% - 6px) / var(--nav-count, 2));
  transform: translateX(calc(var(--nav-index, 0) * 100%));
  border-radius: var(--r-pill); background: var(--thumb);
  box-shadow: 0 1px 2px rgba(16, 27, 51, 0.14), inset 0 1px 0 rgba(255, 255, 255, 0.65);
  transition: transform var(--dur-3) var(--ease-out);
  pointer-events: none;
}
.nav__item {
  position: relative; z-index: 1; flex: 1 1 0;
  display: inline-flex; align-items: center; justify-content: center; gap: 6px;
  min-height: 32px; padding: 3px 16px; border-radius: var(--r-pill); line-height: 1.2;
  font-size: 0.875rem; font-weight: 550; color: var(--ink-2); white-space: nowrap;
  transition: color var(--dur-1) var(--ease-out);
}
.nav__item:hover { color: var(--ink); text-decoration: none; }
.nav__item[aria-current="page"] { color: var(--ink); font-weight: 650; }
.nav__count {
  font-family: var(--font-data); font-size: 0.6875rem; line-height: 1;
  padding: 3px 5px; border-radius: var(--r-pill); background: var(--hover); color: var(--ink-2);
}
.nav__item[aria-current="page"] .nav__count { background: var(--primary-soft); color: var(--primary-text); }

.topbar__actions { display: flex; align-items: center; gap: 8px; margin-left: auto; }
.nav + .topbar__actions { margin-left: 0; }

.iconbtn {
  width: 40px; height: 40px; display: inline-grid; place-items: center;
  border-radius: 12px; border: 1px solid var(--line); background: var(--surface);
  color: var(--ink-2);
  transition: background var(--dur-1) var(--ease-out), color var(--dur-1) var(--ease-out), border-color var(--dur-1) var(--ease-out), transform var(--dur-1) var(--ease-out);
}
.iconbtn:hover { background: var(--surface-2); color: var(--ink); border-color: var(--line-strong); }
.iconbtn:active { transform: scale(0.96); }
.iconbtn svg { width: 19px; height: 19px; }
.iconbtn[aria-expanded="true"] { background: var(--primary-soft); border-color: var(--primary-line); color: var(--primary-text); }
.iconbtn.is-busy svg { animation: spin 0.9s linear infinite; }
.iconbtn--glass {
  background: var(--glass-fill-strong); border-color: var(--glass-line);
  box-shadow: inset 0 1px 0 var(--glass-highlight), 0 1px 2px rgba(16, 27, 51, 0.08);
}
.iconbtn--plain { background: transparent; border-color: transparent; }
.iconbtn--plain:hover { background: var(--hover); border-color: transparent; }

.progress {
  position: absolute; left: 0; right: 0; bottom: -1px; height: 2px; overflow: hidden; pointer-events: none;
  opacity: 0; transition: opacity var(--dur-2) var(--ease-out);
}
.progress.is-on { opacity: 1; }
.progress span {
  position: absolute; top: 0; bottom: 0; width: 36%; left: -36%;
  background: var(--primary); border-radius: 2px;
  animation: indeterminate 1.1s var(--ease-out) infinite;
}
@keyframes indeterminate { from { left: -36%; } to { left: 100%; } }
@keyframes spin { to { transform: rotate(360deg); } }

/* ==========================================================================
   Page / masthead / KPI
   ========================================================================== */
.page {
  max-width: var(--maxw); margin: 0 auto;
  padding: 28px max(20px, env(safe-area-inset-right, 0px)) 56px max(20px, env(safe-area-inset-left, 0px));
}
.view { animation: viewIn var(--dur-3) var(--ease-out) both; }
@keyframes viewIn { from { opacity: 0; transform: translateY(6px); } to { opacity: 1; transform: none; } }

.masthead { padding-top: 2px; }
.eyebrow {
  display: flex; flex-wrap: wrap; align-items: center; gap: 6px 10px;
  font-size: 0.8125rem; font-weight: 600; letter-spacing: 0.02em; color: var(--ink-3);
}
.eyebrow__dot { width: 3px; height: 3px; border-radius: 50%; background: var(--line-strong); flex: none; }
.eyebrow__ports { font-family: var(--font-data); font-weight: 500; letter-spacing: 0; }
.masthead__row { display: flex; align-items: flex-end; justify-content: space-between; gap: 16px; margin-top: 10px; flex-wrap: wrap; }
.masthead__title { font-size: clamp(1.5rem, 1.25rem + 1vw, 1.875rem); font-weight: 700; letter-spacing: -0.025em; line-height: 1.15; }
.masthead__note { font-size: 0.875rem; color: var(--ink-2); padding-bottom: 4px; }

.kpis {
  display: grid; grid-template-columns: 1.45fr 1fr 1fr 1.05fr;
  margin-top: 20px; border-top: 1px solid var(--line-strong); border-bottom: 1px solid var(--line);
}
.kpi { padding: 18px 20px 16px; border-left: 1px solid var(--line); min-width: 0; }
.kpi:first-child { border-left: 0; padding-left: 0; }
.kpi__label { display: flex; align-items: center; gap: 6px; font-size: 0.8125rem; font-weight: 600; color: var(--ink-2); }
.kpi__value {
  margin-top: 6px; font-family: var(--font-data); font-variant-numeric: tabular-nums;
  font-size: clamp(1.625rem, 1.25rem + 1.2vw, 2.125rem); font-weight: 600; line-height: 1.08; letter-spacing: -0.035em; color: var(--ink);
  white-space: nowrap;
}
.kpi--hero .kpi__value { font-size: clamp(2.125rem, 1.5rem + 2.2vw, 2.875rem); letter-spacing: -0.045em; }
.kpi__cap { margin-top: 6px; font-size: 0.8125rem; color: var(--ink-3); line-height: 1.4; }
.kpi__cap .mono { color: var(--ink-2); }
.kpi__unit { font-family: var(--font-sans); font-size: 0.9375rem; font-weight: 550; letter-spacing: 0; color: var(--ink-2); margin-left: 2px; }
.kpi__value--text { font-family: var(--font-sans); font-size: 1.375rem; font-weight: 650; letter-spacing: -0.02em; line-height: 1.3; }
.kpi__stale { display: inline-flex; align-items: center; gap: 5px; color: var(--accent-text); font-weight: 600; }
.kpi__stale svg { width: 14px; height: 14px; }

/* ==========================================================================
   Controls（内容层实底控件行，不用玻璃）
   ========================================================================== */
.controls {
  display: flex; flex-wrap: wrap; align-items: center; gap: 10px 12px;
  padding: 14px 0; margin-top: 8px;
}
.seg {
  position: relative; display: grid; grid-auto-flow: column; grid-auto-columns: 1fr;
  padding: 3px; border-radius: 12px; background: var(--track); flex: none;
}
.seg__thumb {
  position: absolute; top: 3px; bottom: 3px; left: 3px;
  width: calc((100% - 6px) / var(--seg-count, 3));
  transform: translateX(calc(var(--seg-index, 0) * 100%));
  border-radius: 9px; background: var(--thumb);
  box-shadow: 0 1px 2px rgba(16, 27, 51, 0.14), inset 0 1px 0 rgba(255, 255, 255, 0.55);
  transition: transform var(--dur-3) var(--ease-out);
  pointer-events: none;
}
.seg__btn {
  position: relative; z-index: 1; min-height: 38px; padding: 7px 14px; line-height: 1.25;
  font-size: 0.875rem; font-weight: 550; color: var(--ink-2); border-radius: 9px; white-space: nowrap;
  transition: color var(--dur-1) var(--ease-out);
}
.seg__btn:hover { color: var(--ink); }
.seg__btn[aria-pressed="true"] { color: var(--ink); font-weight: 650; }

.search { position: relative; flex: 1 1 240px; max-width: 440px; min-width: 180px; }
.search__icon { position: absolute; left: 12px; top: 50%; transform: translateY(-50%); width: 17px; height: 17px; color: var(--ink-3); pointer-events: none; }
.search__input {
  width: 100%; min-height: 44px; padding: 9px 40px 9px 38px; line-height: 1.4;
  background: var(--surface); border: 1px solid var(--line-strong); border-radius: 12px;
  font-size: 0.9375rem; color: var(--ink);
  transition: border-color var(--dur-1) var(--ease-out), box-shadow var(--dur-1) var(--ease-out);
  -webkit-appearance: none; appearance: none;
}
.search__input::placeholder { color: var(--ink-3); opacity: 1; }
.search__input::-webkit-search-cancel-button { display: none; }
.search__input:hover { border-color: var(--ink-3); }
.search__input:focus-visible { border-color: var(--primary); }
.search__clear {
  position: absolute; right: 5px; top: 50%; transform: translateY(-50%);
  width: 34px; height: 34px; display: grid; place-items: center; border-radius: 9px; color: var(--ink-3);
}
.search__clear:hover { background: var(--surface-2); color: var(--ink); }
.search__clear svg { width: 16px; height: 16px; }

.chips { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; margin-left: auto; }
.chip {
  display: inline-flex; align-items: center; gap: 6px; min-height: 36px; padding: 6px 12px; line-height: 1.2;
  border-radius: var(--r-pill); border: 1px solid var(--line); background: transparent;
  font-size: 0.8125rem; font-weight: 550; color: var(--ink-2); white-space: nowrap;
  transition: background var(--dur-1) var(--ease-out), color var(--dur-1) var(--ease-out), border-color var(--dur-1) var(--ease-out);
}
.chip:hover { background: var(--surface-2); color: var(--ink); }
.chip[aria-pressed="true"] { background: var(--primary-soft); border-color: var(--primary-line); color: var(--primary-text); font-weight: 650; }
.chip__n { font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-3); }
.chip[aria-pressed="true"] .chip__n { color: var(--primary-text); }

.sortsel { display: none; align-items: center; gap: 8px; font-size: 0.8125rem; color: var(--ink-2); margin-left: auto; }
.selectwrap { position: relative; }
.selectwrap select {
  -webkit-appearance: none; appearance: none; min-height: 44px; padding: 9px 36px 9px 12px; line-height: 1.3;
  background: var(--surface); border: 1px solid var(--line-strong); border-radius: 12px;
  font-size: 0.875rem; font-weight: 550; color: var(--ink); cursor: pointer;
}
.selectwrap svg { position: absolute; right: 11px; top: 50%; transform: translateY(-50%); width: 16px; height: 16px; color: var(--ink-3); pointer-events: none; }

/* ==========================================================================
   Panel / table
   ========================================================================== */
.panel {
  background: var(--surface); border: 1px solid var(--line); border-radius: var(--r-lg);
  box-shadow: var(--shadow-1);
}
.table-panel { overflow: hidden; }
.ledger { width: 100%; border-collapse: separate; border-spacing: 0; table-layout: auto; }
.ledger th {
  padding: 11px 12px; text-align: left; font-size: 0.75rem; font-weight: 600; letter-spacing: 0.03em;
  color: var(--ink-3); border-bottom: 1px solid var(--line); white-space: nowrap; background: var(--surface);
}
.ledger th:first-child, .ledger td:first-child { padding-left: 20px; }
.ledger th:last-child, .ledger td:last-child { padding-right: 16px; }
.ledger th.num, .ledger td.num { text-align: right; }
.thbtn {
  display: inline-flex; align-items: center; gap: 4px; color: inherit; font: inherit; letter-spacing: inherit;
  height: 28px; margin: -4px -6px; padding: 0 6px; border-radius: 7px;
  transition: color var(--dur-1) var(--ease-out), background var(--dur-1) var(--ease-out);
}
.thbtn:hover { color: var(--ink); background: var(--surface-2); }
.thbtn[data-active="true"] { color: var(--ink); }
.thbtn .sortmark { width: 13px; height: 13px; opacity: 0.0; transition: opacity var(--dur-1) var(--ease-out); }
.thbtn[data-active="true"] .sortmark { opacity: 1; }
.thbtn[data-dir="asc"] .sortmark { transform: rotate(180deg); }

.ledger tbody td {
  padding: 9px 12px; border-bottom: 1px solid var(--line); vertical-align: middle;
  font-size: 0.875rem; color: var(--ink); line-height: 1.35;
}
.ledger tbody tr:last-child td { border-bottom: 0; }
.row { cursor: pointer; transition: background var(--dur-1) var(--ease-out); }
.row:hover td, .row:focus-within td { background: var(--surface-2); }
.row--dim td { color: var(--ink-3); }
.row--dim .ip, .row--dim .weeknum, .row--dim .num { color: var(--ink-3) !important; font-weight: 500; }

.c-id { min-width: 200px; }
.idbtn {
  display: inline-flex; flex-direction: column; align-items: flex-start; gap: 4px;
  text-align: left; border-radius: var(--r-sm); padding: 2px 4px; margin: -2px -4px; max-width: 100%;
}
.idline { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; }
.ip { font-size: 0.9375rem; font-weight: 650; letter-spacing: -0.02em; color: var(--ink); overflow-wrap: anywhere; }
.idbtn:hover .ip { color: var(--primary-text); }
.hy-name { font-size: 0.9375rem; font-weight: 650; color: var(--ink); }
.hy-sub { font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-3); }

.badges { display: inline-flex; align-items: center; flex-wrap: wrap; gap: 4px; }
.badge {
  display: inline-flex; align-items: center; height: 20px; padding: 0 6px; border-radius: 6px;
  font-size: 0.6875rem; font-weight: 650; letter-spacing: 0.01em; white-space: nowrap;
  background: var(--surface-2); color: var(--ink-2);
}
.badge--site { background: var(--primary-soft); color: var(--primary-text); }
.badge--blocked { background: var(--danger-soft); color: var(--danger-ink); }
.badge--cf { background: transparent; color: var(--ink-3); box-shadow: inset 0 0 0 1px var(--line-strong); }
.badge--blocked svg { width: 11px; height: 11px; margin-right: 2px; }

.c-loc { white-space: nowrap; }
.loc { display: block; font-size: 0.875rem; color: var(--ink); max-width: 170px; overflow: hidden; text-overflow: ellipsis; }
.isp { display: block; font-size: 0.75rem; color: var(--ink-3); max-width: 170px; overflow: hidden; text-overflow: ellipsis; }
.row--dim .loc { color: var(--ink-3); }

.c-port { white-space: nowrap; }
.port {
  display: inline-block; font-family: var(--font-data); font-size: 0.75rem; line-height: 1;
  padding: 4px 6px; border-radius: 6px; background: var(--surface-2); color: var(--ink-2);
  border: 1px solid var(--line);
}
.port + .port { margin-left: 4px; }
.port--more { background: transparent; border-style: dashed; color: var(--ink-3); }
.port--none { color: var(--ink-3); font-family: var(--font-data); font-size: 0.8125rem; }

.num { font-family: var(--font-data); font-variant-numeric: tabular-nums; letter-spacing: -0.015em; white-space: nowrap; }
td.num { font-size: 0.875rem; font-weight: 550; }
td.day-hot { color: var(--accent-text); font-weight: 650; }

.c-week { white-space: nowrap; min-width: 168px; }
.weeknum { display: block; font-family: var(--font-data); font-variant-numeric: tabular-nums; font-size: 0.9375rem; font-weight: 650; letter-spacing: -0.02em; color: var(--ink); }
.weeknum--heavy { color: var(--accent-text); }
.weekmeta { display: flex; align-items: center; justify-content: flex-end; gap: 8px; margin-top: 3px; }
.weekbar { width: 76px; height: 3px; border-radius: 2px; background: var(--bar-track); overflow: hidden; flex: none; }
.weekbar i { display: block; height: 100%; width: 0; border-radius: 2px; background: var(--bar); transition: width var(--dur-3) var(--ease-out); }
.weekbar i.is-heavy { background: var(--bar-heavy); }
.weekpct { font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-3); min-width: 32px; text-align: right; font-variant-numeric: tabular-nums; }

.c-last { white-space: nowrap; text-align: right; }
.ago { font-size: 0.8125rem; color: var(--ink-2); }
.ago--active { color: var(--ok); font-weight: 650; }
.ledger th.c-last .thbtn { justify-content: flex-end; }

.ledger td.c-act, .ledger th.c-act { width: 52px; padding-left: 0; text-align: right; }
.ledger th.c-act .sr-only { display: inline; }
.rowmenu {
  width: 36px; height: 36px; display: inline-grid; place-items: center; border-radius: 10px; color: var(--ink-3);
  transition: background var(--dur-1) var(--ease-out), color var(--dur-1) var(--ease-out);
}
.rowmenu:hover, .rowmenu[aria-expanded="true"] { background: var(--surface-3); color: var(--ink); }
.rowmenu svg { width: 18px; height: 18px; }

.hiddenbar {
  display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-wrap: wrap;
  padding: 8px 10px 8px 18px; margin-top: 10px; border-radius: var(--r-md); background: var(--surface-2);
  border-color: var(--line); box-shadow: none;
  font-size: 0.8125rem; color: var(--ink-2);
}
.hiddenbar__text { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.hiddenbar__text svg { width: 15px; height: 15px; color: var(--ink-3); }
.hiddenbar__text b { font-weight: 600; color: var(--ink); }
.linkbtn {
  display: inline-flex; align-items: center; gap: 2px; height: 32px; padding: 0 8px; border-radius: 8px;
  color: var(--primary-text); font-weight: 600; font-size: 0.8125rem; white-space: nowrap;
}
.linkbtn:hover { background: var(--primary-soft); }
.linkbtn svg { width: 15px; height: 15px; }

/* notes */
.notes { margin-top: 14px; display: grid; gap: 6px; }
.note { display: flex; align-items: flex-start; gap: 8px; font-size: 0.8125rem; line-height: 1.55; color: var(--ink-2); }
.note svg { width: 15px; height: 15px; margin-top: 2px; color: var(--ink-3); }

/* billing */
.billing { margin-top: 28px; padding: 18px 20px 16px; }
.billing__head { display: flex; align-items: baseline; justify-content: space-between; gap: 12px; flex-wrap: wrap; }
.billing__title { display: flex; align-items: center; gap: 8px; font-size: 0.9375rem; font-weight: 650; letter-spacing: -0.01em; }
.billing__span { font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-3); }
.modechip {
  display: inline-flex; align-items: center; height: 22px; padding: 0 8px; border-radius: 6px;
  background: var(--surface-2); color: var(--ink-2); font-size: 0.75rem; font-weight: 600;
}
.billing__grid { display: grid; grid-template-columns: repeat(3, 1fr); margin-top: 14px; border-top: 1px solid var(--line); }
.billing__cell { padding: 12px 16px 2px; border-left: 1px solid var(--line); min-width: 0; }
.billing__cell:first-child { border-left: 0; padding-left: 0; }
.billing__label { font-size: 0.75rem; color: var(--ink-3); font-weight: 550; }
.billing__val { margin-top: 4px; font-family: var(--font-data); font-variant-numeric: tabular-nums; font-size: 1.25rem; font-weight: 600; letter-spacing: -0.03em; color: var(--ink); white-space: nowrap; }
.billing__note { margin-top: 12px; font-size: 0.75rem; color: var(--ink-3); line-height: 1.5; }
.billing__table { width: 100%; margin-top: 12px; border-collapse: collapse; font-size: 0.8125rem; }
.billing__table th, .billing__table td { padding: 8px 8px; text-align: right; border-top: 1px solid var(--line); white-space: nowrap; }
.billing__table th:first-child, .billing__table td:first-child { text-align: left; padding-left: 0; }
.billing__table thead th { border-top: 0; font-size: 0.75rem; font-weight: 600; color: var(--ink-3); padding-top: 10px; }
.billing__table td { font-family: var(--font-data); font-variant-numeric: tabular-nums; font-weight: 550; }
.billing__table td:first-child { font-family: var(--font-sans); font-weight: 500; color: var(--ink-2); }

/* ==========================================================================
   Skeleton / states
   ========================================================================== */
.sk { position: relative; overflow: hidden; background: var(--surface-3); border-radius: 6px; height: 12px; }
.sk::after {
  content: ""; position: absolute; inset: 0; transform: translateX(-100%);
  background: linear-gradient(90deg, transparent, rgba(255, 255, 255, 0.45), transparent);
  animation: shimmer 1.5s var(--ease-out) infinite;
}
@media (prefers-color-scheme: dark) { .sk::after { background: linear-gradient(90deg, transparent, rgba(255, 255, 255, 0.08), transparent); } }
@keyframes shimmer { to { transform: translateX(100%); } }
.sk--w40 { width: 40%; } .sk--w55 { width: 55%; } .sk--w70 { width: 70%; } .sk--w25 { width: 25%; } .sk--w85 { width: 85%; }
.sk--title { width: 190px; height: 30px; margin-top: 12px; border-radius: 8px; }
.sk--kpi { width: 62%; height: 40px; margin-top: 12px; border-radius: 8px; }
.sk--kpi2 { width: 56%; height: 28px; margin-top: 12px; border-radius: 8px; }
.sk--seg { width: 258px; height: 44px; border-radius: 12px; }
.sk--input { width: 320px; max-width: 100%; height: 44px; border-radius: 12px; }
.statewrap { margin-top: 22px; }
.card__hint { font-size: 0.75rem; color: var(--primary-text); font-weight: 600; white-space: nowrap; }
.masthead__note { margin-top: 8px; max-width: 680px; line-height: 1.6; }
.skrow td { padding: 16px 12px; border-bottom: 1px solid var(--line); }
.skrow:last-child td { border-bottom: 0; }
.skrow:first-child td { padding-left: 20px; }
.sk-cards { display: none; }

.state { padding: 40px 24px 36px; text-align: center; display: flex; flex-direction: column; align-items: center; }
.state__icon { width: 52px; height: 52px; border-radius: 16px; display: grid; place-items: center; background: var(--surface-2); color: var(--ink-2); margin-bottom: 14px; }
.state__icon svg { width: 24px; height: 24px; }
.state__icon--danger { background: var(--danger-soft); color: var(--danger-ink); }
.state__icon--accent { background: var(--accent-soft); color: var(--accent-ink); }
.state__title { font-size: 1.125rem; font-weight: 650; letter-spacing: -0.015em; }
.state__text { margin-top: 6px; max-width: 560px; font-size: 0.875rem; color: var(--ink-2); line-height: 1.65; overflow-wrap: anywhere; }
.state__list { margin-top: 14px; text-align: left; display: grid; gap: 6px; max-width: 520px; font-size: 0.8125rem; color: var(--ink-2); }
.state__list li { display: flex; gap: 8px; align-items: flex-start; }
.state__list li::before { content: ""; width: 4px; height: 4px; border-radius: 50%; background: var(--line-strong); margin-top: 8px; flex: none; }
.state__list b { font-weight: 600; color: var(--ink); }
.state__actions { display: flex; flex-wrap: wrap; justify-content: center; gap: 10px; margin-top: 20px; }
.state .cmd { margin-top: 14px; text-align: left; }
.state--inline { padding: 26px 12px 20px; }
.state--inline .state__title { font-size: 1rem; }

.cmd {
  display: inline-flex; align-items: center; gap: 8px; max-width: 100%;
  padding: 6px 6px 6px 12px; border-radius: 10px; background: var(--surface-2); border: 1px solid var(--line);
  font-family: var(--font-data); font-size: 0.8125rem; color: var(--ink);
}
.cmd code { white-space: pre-wrap; overflow-wrap: anywhere; }
.cmd__copy { width: 32px; height: 32px; display: grid; place-items: center; border-radius: 8px; color: var(--ink-2); flex: none; }
.cmd__copy:hover { background: var(--surface-3); color: var(--ink); }
.cmd__copy svg { width: 15px; height: 15px; }

/* ==========================================================================
   Mobile cards（< 900px 的表格替身）
   ========================================================================== */
.cards { display: none; }
.card {
  display: block; width: 100%; text-align: left; padding: 14px 14px 12px; background: var(--surface); cursor: pointer;
  border: 1px solid var(--line); border-radius: var(--r-md); box-shadow: var(--shadow-1);
  transition: background var(--dur-1) var(--ease-out), border-color var(--dur-1) var(--ease-out);
}
.card:active { background: var(--surface-2); }
.card__top { display: flex; align-items: flex-start; justify-content: space-between; gap: 10px; }
.card__id { min-width: 0; display: flex; flex-direction: column; gap: 4px; }
.card__ip { font-size: 1rem; }
.card__loc { font-size: 0.8125rem; color: var(--ink-2); }
.card__loc span + span::before { content: " · "; color: var(--ink-3); }
.card__menu { width: 44px; height: 44px; margin: -10px -10px 0 0; flex: none; }
.card__metrics { display: grid; grid-template-columns: 1.25fr 1fr 1fr; gap: 10px; margin-top: 12px; padding-top: 12px; border-top: 1px solid var(--line); align-items: end; }
.metric__label { font-size: 0.75rem; color: var(--ink-3); font-weight: 550; }
.metric__value { margin-top: 3px; font-family: var(--font-data); font-variant-numeric: tabular-nums; font-size: 0.9375rem; font-weight: 650; letter-spacing: -0.02em; white-space: nowrap; }
.metric__value--lg { font-size: 1.0625rem; }
.metric__value--heavy { color: var(--accent-text); }
.metric__value--active { color: var(--ok); }
.metric--end { text-align: right; }
.card .weekbar { width: 100%; margin-top: 6px; }
.card__foot { display: flex; align-items: center; justify-content: space-between; gap: 8px; margin-top: 10px; }
.card--dim .metric__value, .card--dim .card__ip { color: var(--ink-3); font-weight: 550; }
.sk-cards { display: none; }

/* ==========================================================================
   Blocked list view
   ========================================================================== */
.form { padding: 18px 20px; margin-top: 20px; }
.field__label { display: block; font-size: 0.875rem; font-weight: 650; margin-bottom: 8px; }
.field__row { display: flex; gap: 10px; flex-wrap: wrap; }
.field__input {
  flex: 1 1 260px; min-height: 44px; padding: 9px 14px; background: var(--bg); border: 1px solid var(--line-strong); line-height: 1.4;
  border-radius: 12px; font-family: var(--font-data); font-size: 0.9375rem; color: var(--ink); min-width: 0;
  transition: border-color var(--dur-1) var(--ease-out), box-shadow var(--dur-1) var(--ease-out);
}
.field__input::placeholder { font-family: var(--font-sans); color: var(--ink-3); opacity: 1; }
.field__input:focus-visible { border-color: var(--primary); }
.field__input[aria-invalid="true"] { border-color: var(--danger); }
.field__hint { margin-top: 8px; font-size: 0.8125rem; color: var(--ink-3); line-height: 1.55; }
.field__error { margin-top: 8px; display: flex; align-items: flex-start; gap: 6px; font-size: 0.8125rem; color: var(--danger-ink); font-weight: 550; }
.field__error svg { width: 15px; height: 15px; margin-top: 1px; flex: none; }

.blocklist { margin-top: 16px; overflow: hidden; }
.blocklist__head { display: flex; align-items: baseline; justify-content: space-between; gap: 10px; padding: 14px 20px; border-bottom: 1px solid var(--line); flex-wrap: wrap; }
.blocklist__title { font-size: 0.9375rem; font-weight: 650; }
.blocklist__sub { font-size: 0.8125rem; color: var(--ink-3); }
.blockitem { display: flex; align-items: center; gap: 12px; padding: 12px 20px; border-bottom: 1px solid var(--line); flex-wrap: wrap; }
.blockitem:last-child { border-bottom: 0; }
.blockitem__main { flex: 1 1 200px; min-width: 0; display: flex; flex-direction: column; gap: 3px; }
.blockitem__target { font-family: var(--font-data); font-size: 0.9375rem; font-weight: 650; overflow-wrap: anywhere; }
.blockitem__meta { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; font-size: 0.8125rem; color: var(--ink-3); }
.blockitem__actions { display: flex; gap: 8px; align-items: center; }

/* ==========================================================================
   Buttons
   ========================================================================== */
.btn {
  display: inline-flex; align-items: center; justify-content: center; gap: 8px;
  min-height: 44px; padding: 8px 18px; border-radius: 12px; line-height: 1.3;
  font-size: 0.9375rem; font-weight: 600; letter-spacing: -0.005em; white-space: nowrap;
  transition: background var(--dur-1) var(--ease-out), border-color var(--dur-1) var(--ease-out), color var(--dur-1) var(--ease-out), transform var(--dur-1) var(--ease-out);
}
.btn:active { transform: scale(0.98); }
.btn svg { width: 17px; height: 17px; }
.btn--primary { background: var(--primary); color: var(--primary-ink); box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.16); }
.btn--primary:hover { background: var(--primary-hover); }
.btn--plain { background: var(--surface); border: 1px solid var(--line-strong); color: var(--ink); }
.btn--plain:hover { background: var(--surface-2); border-color: var(--ink-3); }
.btn--quiet { background: transparent; color: var(--primary-text); padding: 8px 12px; }
.btn--quiet:hover { background: var(--primary-soft); }
.btn--danger { background: var(--danger-bg); color: #FFFFFF; box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.14); }
.btn--danger:hover { background: var(--danger-bg-hover); }
.btn--danger-quiet { background: transparent; color: var(--danger-ink); border: 1px solid var(--line); padding: 8px 14px; }
.btn--danger-quiet:hover { background: var(--danger-soft); border-color: var(--danger-soft); }
.btn--small { min-height: 36px; padding: 6px 12px; font-size: 0.8125rem; border-radius: 10px; }
.btn[disabled], .btn.is-busy { opacity: 0.6; cursor: not-allowed; transform: none; }
.btn.is-busy svg { animation: spin 0.9s linear infinite; }

/* ==========================================================================
   Footer
   ========================================================================== */
.foot {
  max-width: var(--maxw); margin: 0 auto; padding: 18px 20px calc(28px + env(safe-area-inset-bottom));
  border-top: 1px solid var(--line); display: flex; flex-wrap: wrap; gap: 8px 20px;
  justify-content: space-between; font-size: 0.75rem; color: var(--ink-3); line-height: 1.6;
}
.foot__group { display: flex; flex-wrap: wrap; gap: 4px 14px; align-items: center; }
.foot code { font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-2); background: var(--surface-2); padding: 1px 5px; border-radius: 5px; }

/* ==========================================================================
   Overlays: scrim / sheet / dialog / menu / popover / toast
   ========================================================================== */
.overlay { position: fixed; inset: 0; z-index: var(--z-overlay); display: flex; }
.scrim {
  position: absolute; inset: 0; background: var(--scrim);
  animation: fadeIn var(--dur-2) var(--ease-out) both;
}
@keyframes fadeIn { from { opacity: 0; } to { opacity: 1; } }

/* ---- IP 明细：桌面右侧抽屉 / 移动底部抽屉 ---- */
.sheet {
  position: relative; margin-left: auto; height: 100vh; height: 100dvh; width: min(540px, 94vw);
  display: flex; flex-direction: column; background: var(--surface);
  border-left: 1px solid var(--line); box-shadow: -24px 0 64px -24px rgba(9, 14, 26, 0.45);
  animation: sheetIn var(--dur-3) var(--ease-out) both; overflow: hidden;
}
@keyframes sheetIn { from { transform: translateX(28px); opacity: 0; } to { transform: none; opacity: 1; } }
.sheet__bar {
  position: relative; z-index: 2; display: flex; align-items: center; gap: 12px;
  padding: 14px 14px 12px 20px; border-bottom: 1px solid var(--glass-line);
  box-shadow: inset 0 1px 0 var(--glass-highlight);
}
.sheet__titlewrap { flex: 1; min-width: 0; }
.sheet__eyebrow { font-size: 0.75rem; font-weight: 600; letter-spacing: 0.04em; color: var(--ink-3); line-height: 1.3; }
.sheet__title { margin-top: 4px; font-family: var(--font-data); font-size: 1.125rem; font-weight: 650; letter-spacing: -0.02em; overflow-wrap: anywhere; line-height: 1.3; }
.grabber { display: none; }
.sheet__body { flex: 1; min-height: 0; overflow-y: auto; padding: 18px 20px 24px; background: var(--surface); overscroll-behavior: contain; }
.sheet__foot {
  display: flex; gap: 10px; align-items: center; flex-wrap: wrap;
  padding: 12px 20px calc(12px + env(safe-area-inset-bottom)); border-top: 1px solid var(--line); background: var(--surface);
}
.sheet__foot .btn { flex: 1 1 auto; }
.sheet__foot-spacer { flex: 1; }

.ident { display: flex; flex-direction: column; gap: 8px; }
.ident__top { display: flex; align-items: flex-start; justify-content: space-between; gap: 10px; }
.ident__ip { font-family: var(--font-data); font-size: 1.375rem; font-weight: 650; letter-spacing: -0.025em; overflow-wrap: anywhere; line-height: 1.25; }
.ident__meta { display: flex; flex-wrap: wrap; align-items: center; gap: 6px 12px; font-size: 0.875rem; color: var(--ink-2); }
.ident__meta span { display: inline-flex; align-items: center; gap: 5px; }
.ident__meta svg { width: 14px; height: 14px; color: var(--ink-3); }

.tri { display: grid; grid-template-columns: repeat(3, 1fr); margin-top: 16px; border-top: 1px solid var(--line); border-bottom: 1px solid var(--line); }
.tri__cell { padding: 12px 14px; border-left: 1px solid var(--line); min-width: 0; }
.tri__cell:first-child { border-left: 0; padding-left: 0; }
.tri__label { font-size: 0.75rem; color: var(--ink-3); font-weight: 550; }
.tri__val { margin-top: 3px; font-family: var(--font-data); font-variant-numeric: tabular-nums; font-size: 1.0625rem; font-weight: 600; letter-spacing: -0.025em; white-space: nowrap; }
.tri__val--text { font-family: var(--font-sans); font-size: 0.9375rem; letter-spacing: -0.01em; line-height: 1.45; white-space: normal; }
.tri__val--active { color: var(--ok); }
.tri__val--heavy { color: var(--accent-text); }

.sect { margin-top: 22px; }
.sect__head { display: flex; align-items: baseline; justify-content: space-between; gap: 10px; margin-bottom: 4px; }
.sect__title { font-size: 0.8125rem; font-weight: 650; letter-spacing: 0.03em; color: var(--ink-3); }
.sect__meta { font-size: 0.75rem; color: var(--ink-3); }
.apps { margin-top: 4px; }
.appitem { padding: 12px 0 11px; border-bottom: 1px solid var(--line); }
.appitem:last-child { border-bottom: 0; }
.appitem__top { display: flex; align-items: baseline; justify-content: space-between; gap: 12px; }
.appitem__name { font-size: 0.9375rem; font-weight: 650; letter-spacing: -0.01em; overflow-wrap: anywhere; }
.appitem__bytes { font-family: var(--font-data); font-variant-numeric: tabular-nums; font-size: 0.9375rem; font-weight: 650; letter-spacing: -0.015em; white-space: nowrap; }
.appitem__bytes--big { color: var(--accent-text); }
.appitem__bar { height: 4px; border-radius: 2px; background: var(--bar-track); margin-top: 8px; overflow: hidden; }
.appitem__bar i { display: block; height: 100%; width: 0; border-radius: 2px; background: var(--bar); transition: width var(--dur-3) var(--ease-out); }
.appitem__bar i.is-heavy { background: var(--bar-heavy); }
.appitem__meta { display: flex; flex-wrap: wrap; align-items: center; gap: 4px 8px; margin-top: 7px; font-size: 0.75rem; color: var(--ink-3); }
.appitem__meta .sep { width: 2px; height: 2px; border-radius: 50%; background: var(--line-strong); }
.appitem__meta .mono { overflow-wrap: anywhere; }
.hosts { margin-top: 6px; }
.hosts summary { display: inline-flex; align-items: center; gap: 3px; cursor: pointer; font-size: 0.75rem; font-weight: 600; color: var(--primary-text); list-style: none; padding: 4px 0; border-radius: 6px; }
.hosts summary::-webkit-details-marker { display: none; }
.hosts summary svg { width: 13px; height: 13px; transition: transform var(--dur-1) var(--ease-out); }
.hosts[open] summary svg { transform: rotate(90deg); }
.hosts__list { margin-top: 4px; padding: 6px 10px; border-radius: 10px; background: var(--surface-2); display: grid; gap: 4px; }
.hostrow { display: flex; justify-content: space-between; gap: 12px; font-family: var(--font-data); font-size: 0.75rem; color: var(--ink-2); }
.hostrow span:first-child { overflow-wrap: anywhere; }
.hostrow span:last-child { white-space: nowrap; color: var(--ink-3); }
.sect__more { margin-top: 8px; display: flex; justify-content: center; }
.sect__summary { margin-top: 12px; padding-top: 12px; border-top: 1px solid var(--line-strong); display: flex; flex-wrap: wrap; gap: 4px 10px; font-size: 0.8125rem; color: var(--ink-2); }
.sect__summary b { font-weight: 600; color: var(--ink); font-family: var(--font-data); }

/* ---- Confirm dialog：整块 regular glass 面板 ---- */
.overlay--center { align-items: center; justify-content: center; padding: 20px; }
.overlay--center .scrim { position: fixed; }
.dialog {
  position: relative; width: min(430px, 100%); border-radius: var(--r-xl); padding: 24px 24px 20px;
  animation: dialogIn var(--dur-3) var(--ease-out) both;
}
@keyframes dialogIn { from { opacity: 0; transform: translateY(10px) scale(0.97); } to { opacity: 1; transform: none; } }
.dialog__icon { width: 44px; height: 44px; border-radius: 14px; display: grid; place-items: center; background: var(--danger-soft); color: var(--danger-ink); margin-bottom: 14px; }
.dialog__icon svg { width: 21px; height: 21px; }
.dialog__title { font-size: 1.1875rem; font-weight: 700; letter-spacing: -0.02em; line-height: 1.35; overflow-wrap: anywhere; }
.dialog__text { margin-top: 8px; font-size: 0.875rem; line-height: 1.65; color: var(--ink-2); }
.dialog__text code { font-family: var(--font-data); font-size: 0.8125rem; background: var(--surface-2); padding: 1px 5px; border-radius: 5px; color: var(--ink); overflow-wrap: anywhere; }
.dialog__actions { display: flex; justify-content: flex-end; gap: 10px; margin-top: 20px; flex-wrap: wrap; }

/* ---- Menu (row actions) / popover (about) ---- */
.menu, .popover {
  position: fixed; z-index: var(--z-float); border-radius: 16px;
}
.menu { min-width: 196px; padding: 6px; transform-origin: top right; animation: popIn 160ms var(--ease-out) both; }
@keyframes popIn { from { opacity: 0; transform: translateY(-4px) scale(0.97); } to { opacity: 1; transform: none; } }
.menu__item {
  display: flex; align-items: center; gap: 10px; width: 100%; min-height: 42px; padding: 8px 10px; border-radius: 10px; line-height: 1.3;
  font-size: 0.875rem; font-weight: 550; color: var(--ink); text-align: left;
  transition: background var(--dur-1) var(--ease-out);
}
.menu__item:hover { background: var(--hover); }
.menu__item:focus-visible { background: var(--hover); outline: 3px solid var(--focus); outline-offset: -3px; }
.menu__item svg { width: 16px; height: 16px; color: var(--ink-3); }
.menu__item--danger { color: var(--danger-ink); }
.menu__item--danger svg { color: var(--danger-ink); }
.menu__item[disabled] { color: var(--ink-3); cursor: not-allowed; }
.menu__sep { height: 1px; margin: 5px 8px; background: var(--glass-line); }
.menu__note { padding: 4px 10px 6px; font-size: 0.75rem; color: var(--ink-3); line-height: 1.5; }

.popover { width: 400px; max-width: calc(100vw - 24px); max-height: min(76dvh, 660px); overflow-y: auto; padding: 18px 18px 16px; transform-origin: top right; animation: popIn 180ms var(--ease-out) both; overscroll-behavior: contain; }
.popover__head { display: flex; align-items: flex-start; justify-content: space-between; gap: 12px; }
.popover__title { font-size: 1.0625rem; font-weight: 700; letter-spacing: -0.015em; }
.popover__sub { margin-top: 2px; font-size: 0.75rem; color: var(--ink-3); font-family: var(--font-data); }
.about { display: grid; gap: 16px; margin-top: 12px; }
.about__h { font-size: 0.75rem; font-weight: 650; letter-spacing: 0.04em; color: var(--ink-3); margin-bottom: 6px; }
.about__p { font-size: 0.8125rem; line-height: 1.65; color: var(--ink-2); }
.about__list { display: grid; gap: 5px; font-size: 0.8125rem; line-height: 1.6; color: var(--ink-2); }
.about__list li { display: flex; gap: 8px; }
.about__list li::before { content: ""; width: 4px; height: 4px; border-radius: 50%; background: var(--line-strong); margin-top: 8px; flex: none; }
.cfg { display: grid; grid-template-columns: 1fr 1fr; gap: 8px 14px; }
.cfg__row { display: flex; flex-direction: column; gap: 1px; min-width: 0; }
.cfg__k { font-size: 0.75rem; color: var(--ink-3); }
.cfg__v { font-size: 0.8125rem; font-weight: 600; color: var(--ink); overflow-wrap: anywhere; }
.cmds { display: grid; gap: 7px; }
.cmds__row { display: flex; align-items: center; gap: 10px; font-size: 0.8125rem; }
.cmds__code { font-family: var(--font-data); font-size: 0.75rem; background: var(--surface-2); border: 1px solid var(--line); padding: 3px 7px; border-radius: 7px; color: var(--ink); white-space: nowrap; flex: none; max-width: 62%; overflow: hidden; text-overflow: ellipsis; }
.cmds__desc { color: var(--ink-2); }
.about__tunnel { font-family: var(--font-data); font-size: 0.75rem; background: var(--surface-2); border: 1px solid var(--line); border-radius: 9px; padding: 8px 10px; overflow-wrap: anywhere; color: var(--ink); line-height: 1.55; }

/* ---- Toasts (glass pills) ---- */
.toasts {
  position: fixed; left: 50%; bottom: calc(20px + env(safe-area-inset-bottom)); transform: translateX(-50%);
  z-index: var(--z-toast); display: flex; flex-direction: column; align-items: center; gap: 8px;
  width: max-content; max-width: calc(100vw - 24px); pointer-events: none;
}
.toast {
  pointer-events: auto; display: flex; align-items: center; gap: 10px;
  min-height: 46px; padding: 6px 8px 6px 14px; border-radius: var(--r-pill);
  font-size: 0.875rem; font-weight: 550; color: var(--ink);
  animation: toastIn 240ms var(--ease-out) both; max-width: 100%;
}
@keyframes toastIn { from { opacity: 0; transform: translateY(12px) scale(0.96); } to { opacity: 1; transform: none; } }
.toast.is-leaving { animation: toastOut 180ms var(--ease-in) both; }
@keyframes toastOut { to { opacity: 0; transform: translateY(8px) scale(0.97); } }
.toast__icon { width: 18px; height: 18px; color: var(--ok); flex: none; }
.toast__icon--danger { color: var(--danger); }
.toast__msg { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.toast__act {
  display: inline-flex; align-items: center; height: 34px; padding: 0 12px; border-radius: var(--r-pill);
  font-size: 0.8125rem; font-weight: 650; color: var(--primary-text); flex: none;
}
.toast__act:hover { background: var(--hover); }

/* ==========================================================================
   响应式
   ========================================================================== */
@media (min-width: 900px) {
  .controls--sticky {
    position: sticky; top: var(--topbar-h); z-index: 20;
    background: var(--bg); margin-left: -20px; margin-right: -20px; padding-left: 20px; padding-right: 20px;
    box-shadow: 0 1px 0 var(--line);
  }
}

@media (max-width: 1023px) {
  .c-loc .isp { display: none; }
  .ledger th:nth-child(2), .ledger td:nth-child(2) { display: none; }
  .loc { max-width: 140px; }
}

@media (max-width: 899px) {
  .page { padding: 20px max(16px, env(safe-area-inset-right, 0px)) 44px max(16px, env(safe-area-inset-left, 0px)); }
  .topbar__inner { padding: 0 max(16px, env(safe-area-inset-right, 0px)) 0 max(16px, env(safe-area-inset-left, 0px)); gap: 10px; }
  .brand { flex: none; }
  .brand__sub { display: none; }
  .topbar__actions { flex: none; }
  .nav { margin: 0 auto; min-width: 0; }
  .nav__item { padding: 0 12px; }
  .kpis { grid-template-columns: 1fr 1fr; }
  .kpi { padding: 14px 14px 13px; border-left: 1px solid var(--line); }
  .kpi:first-child { grid-column: 1 / -1; border-left: 0; padding-left: 0; border-bottom: 1px solid var(--line); padding-bottom: 16px; }
  .kpi:nth-child(2) { border-left: 0; padding-left: 0; }
  .kpi:nth-child(4) { border-left: 0; padding-left: 0; border-top: 1px solid var(--line); grid-column: 1 / -1; display: flex; align-items: baseline; gap: 8px 14px; flex-wrap: wrap; }
  .kpi:nth-child(4) .kpi__value { margin-top: 0; }
  .kpi:nth-child(4) .kpi__label { flex: none; }
  .kpi:nth-child(4) .kpi__cap { margin-top: 0; }

  .table-panel { display: none; }
  .cards { display: grid; gap: 10px; }
  .sk-table { display: none; }
  .sk-cards { display: grid; gap: 10px; }
  .skcard { padding: 14px; background: var(--surface); border: 1px solid var(--line); border-radius: var(--r-md); display: grid; gap: 10px; }

  .controls { padding: 12px 0 4px; gap: 10px; }
  .seg { width: 100%; }
  .seg__btn { height: 42px; padding: 0 6px; }
  .search { max-width: none; flex: 1 1 100%; order: 2; }
  .controls .chips { order: 3; margin-left: 0; }
  .sortsel { display: flex; order: 4; margin-left: auto; }
  .sk--seg { width: 100%; }
  .sk--input { width: 100%; }
  .controls .chips:empty { display: none; }

  .billing__grid { grid-template-columns: 1fr 1fr 1fr; }
  .billing__cell { padding: 10px 10px 2px; }
  .billing__val { font-size: 1.0625rem; }

  .sheet {
    margin: auto 0 0 0; width: 100%; height: auto; max-height: 92dvh;
    border-left: 0; border-top: 1px solid var(--line); border-radius: var(--r-xl) var(--r-xl) 0 0;
    box-shadow: 0 -24px 64px -24px rgba(9, 14, 26, 0.5);
    animation: sheetUp var(--dur-3) var(--ease-out) both;
  }
  @keyframes sheetUp { from { transform: translateY(36px); opacity: 0; } to { transform: none; opacity: 1; } }
  .sheet__bar { padding-top: 22px; border-radius: var(--r-xl) var(--r-xl) 0 0; }
  .grabber { display: block; position: absolute; top: 8px; left: 50%; transform: translateX(-50%); width: 36px; height: 5px; border-radius: 3px; background: var(--line-strong); opacity: 0.7; }
  .toasts { bottom: calc(14px + env(safe-area-inset-bottom)); }

  .popover {
    left: 12px !important; right: 12px; top: auto !important; bottom: calc(12px + env(safe-area-inset-bottom));
    width: auto; max-height: 78dvh; transform-origin: bottom center;
  }
  .iconbtn { width: 48px; height: 48px; border-radius: 14px; }
  .rowmenu { width: 44px; height: 44px; }
  .chip { min-height: 44px; padding: 8px 14px; }
  .btn--small { min-height: 44px; padding: 8px 12px; }
  .nav { padding: 1px; }
  .nav__thumb { top: 1px; bottom: 1px; left: 1px; width: calc((100% - 2px) / var(--nav-count, 2)); }
  .nav__item { min-height: 44px; padding: 6px 14px; font-size: 0.875rem; }
  .seg__btn { min-height: 44px; padding: 9px 6px; }
  .search__clear { width: 40px; height: 40px; }
  .linkbtn { min-height: 44px; padding: 6px 10px; }
  .toast__act { min-height: 40px; padding: 4px 12px; }
  .hosts summary { padding: 10px 0; }
  .cmd__copy { width: 40px; height: 40px; }
}

@media (max-width: 400px) {
  .brand__name { display: none; }
  .topbar__inner { gap: 8px; }
  .nav__item { padding: 6px 12px; }
}

@media (max-width: 380px) {
  .nav__count { display: none; }
}

@media (max-width: 340px) {
  .topbar__inner { padding: 0 12px; gap: 6px; }
  .nav__item { padding: 6px 8px; font-size: 0.8125rem; }
  .iconbtn { width: 44px; height: 44px; }
  .topbar__actions { gap: 4px; }
}

@media (max-width: 560px) {
  .brand__mark { width: 28px; height: 28px; }
  .nav__item { font-size: 0.8125rem; }
  .card__metrics { display: flex; flex-wrap: wrap; gap: 10px 14px; align-items: flex-end; }
  .card__metrics .metric { flex: 1 1 92px; min-width: 0; }
  .card__metrics .metric:first-child { flex: 1.3 1 120px; }
  .card__metrics .metric--end { margin-left: auto; }
  .card { min-width: 0; }
  .cards { min-width: 0; }
  .billing { padding: 16px 16px 14px; }
  .billing__grid { grid-template-columns: 1fr; }
  .billing__cell { border-left: 0; padding: 10px 0 8px; border-top: 1px solid var(--line); display: flex; align-items: baseline; justify-content: space-between; gap: 12px; }
  .billing__cell:first-child { border-top: 0; }
  .billing__val { margin-top: 0; }
  .billing__table th, .billing__table td { padding: 8px 4px; font-size: 0.75rem; }
  .form { padding: 16px; }
  .blockitem { padding: 12px 16px; }
  .blocklist__head { padding: 12px 16px; }
  .state { padding: 32px 14px 28px; }
  .tri__cell { padding: 10px 10px; }
  .tri__val { font-size: 0.9375rem; }
  .ident__ip { font-size: 1.1875rem; }
  .foot { padding: 16px 16px calc(24px + env(safe-area-inset-bottom)); }
}

/* ==========================================================================
   偏好：减少动态效果 / 高对比
   ========================================================================== */
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after {
    animation-duration: 0.001ms !important;
    animation-iteration-count: 1 !important;
    transition-duration: 0.001ms !important;
    scroll-behavior: auto !important;
  }
  .sk::after { display: none; }
  .progress span { left: 0; width: 100%; opacity: 0.55; }
  .view { animation: none; }
}

@media (forced-colors: active) {
  .glass, .topbar, .dialog, .menu, .popover, .toast { background: Canvas; border: 1px solid CanvasText; }
  .badge, .chip, .port, .modechip { border: 1px solid CanvasText; }
  :focus-visible { outline: 3px solid Highlight; }
}'''
WEB_JS = r'''/* 流量台 · liuliang 网页控制台（无依赖 Vanilla JS，配合 Python 标准库服务端） */
(() => {
  'use strict';

  const CSRF = (document.querySelector('meta[name="csrf-token"]') || {}).content || '';
  const $ = (sel, root) => (root || document).querySelector(sel);
  const $$ = (sel, root) => Array.from((root || document).querySelectorAll(sel));
  const reduceMotion = () => window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /* ---------------- 图标（Lucide 风格内联 SVG：24×24、1.75 描边、圆角端点） ---------------- */
  const ICONS = {
    refresh: '<path d="M20 11a8 8 0 0 0-14.9-3M4 4v4h4"/><path d="M4 13a8 8 0 0 0 14.9 3M20 20v-4h-4"/>',
    info: '<circle cx="12" cy="12" r="9"/><path d="M12 11v5"/><path d="M12 7.5h.01"/>',
    search: '<circle cx="11" cy="11" r="6.5"/><path d="m20 20-4.2-4.2"/>',
    x: '<path d="M6 6l12 12M18 6 6 18"/>',
    chevronDown: '<path d="m6 9 6 6 6-6"/>',
    chevronRight: '<path d="m9 6 6 6-6 6"/>',
    arrowUp: '<path d="M12 19V5"/><path d="m6 11 6-6 6 6"/>',
    more: '<circle cx="5" cy="12" r="1.6" fill="currentColor" stroke="none"/><circle cx="12" cy="12" r="1.6" fill="currentColor" stroke="none"/><circle cx="19" cy="12" r="1.6" fill="currentColor" stroke="none"/>',
    copy: '<rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V6a2 2 0 0 1 2-2h9"/>',
    check: '<path d="m5 12.5 4.5 4.5L19 7.5"/>',
    shield: '<path d="M12 3 19 6v5c0 4.5-3 7.6-7 9-4-1.4-7-4.5-7-9V6z"/>',
    shieldOff: '<path d="M12 3 19 6v5c0 4.5-3 7.6-7 9-4-1.4-7-4.5-7-9V6z"/><path d="m9 9 6 6M15 9l-6 6"/>',
    activity: '<path d="M3 12h4l3-8 4 16 3-8h4"/>',
    inbox: '<path d="M4 13l2.5-8h11L20 13v5a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2z"/><path d="M4 13h5l1.5 3h3L15 13h5"/>',
    alert: '<path d="M12 4 21 20H3z"/><path d="M12 10v4"/><path d="M12 17.5h.01"/>',
    eyeOff: '<path d="M3 3l18 18"/><path d="M10.6 5.2A9.8 9.8 0 0 1 12 5c5 0 9 4.5 10 7-.4 1-1.3 2.5-2.7 3.8"/><path d="M6.6 6.8C4.6 8.2 2.9 10.4 2 12c1 2.5 5 7 10 7 1.6 0 3.1-.4 4.4-1.1"/><path d="M9.9 9.9a3 3 0 0 0 4.2 4.2"/>',
    undo: '<path d="M9 14 4 9l5-5"/><path d="M4 9h9a6 6 0 0 1 0 12h-3"/>',
    clock: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
    pin: '<path d="M12 21s7-5.6 7-11a7 7 0 1 0-14 0c0 5.4 7 11 7 11z"/><circle cx="12" cy="10" r="2.5"/>',
    globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18"/><path d="M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/>'
  };
  const icon = (name, cls) => `<svg${cls ? ` class="${cls}"` : ''} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICONS[name] || ''}</svg>`;
  const BRAND_SVG = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" aria-hidden="true"><path d="M6 7h12M6 12h8M6 17h4"/></svg>';

  /* ---------------- 小工具（与终端输出口径一致） ---------------- */
  const esc = (v) => String(v == null ? '' : v).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const clamp = (n, a, b) => Math.min(b, Math.max(a, n));

  function fmtBytes(n) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    let v = Math.max(0, Number(n) || 0);
    let i = 0;
    for (; i < units.length - 1; i++) {
      if (v < 1024) break;
      v /= 1024;
    }
    const q = units[i];
    if (q === 'B' || v >= 10) return Math.round(v) + ' ' + q;
    return v.toFixed(1) + ' ' + q;
  }

  function ago(seconds) {
    const s = Math.max(0, Math.floor(Number(seconds) || 0));
    if (s < 60) return '刚刚';
    if (s < 3600) return Math.floor(s / 60) + ' 分钟前';
    if (s < 86400) return Math.floor(s / 3600) + ' 小时前';
    return Math.floor(s / 86400) + ' 天前';
  }

  const fmtInt = (n) => Number(n || 0).toLocaleString('zh-CN');

  function cidrSize(target) {
    const m = /^(\d{1,3}(?:\.\d{1,3}){3})\/(\d{1,2})$/.exec(target);
    if (!m) return '';
    const p = parseInt(m[2], 10);
    if (p < 0 || p > 32) return '';
    const n = Math.pow(2, 32 - p);
    return n >= 1024 ? '约 ' + fmtInt(n) + ' 个地址' : n + ' 个地址';
  }

  /* ---------------- 状态 ---------------- */
  const state = {
    view: 'traffic',
    scope: 'default',
    kind: 'all',
    sort: 'recent',
    sortDir: 'desc',
    q: '',
    cache: {},
    data: null,
    dataAt: 0,
    loading: false,
    bgLoading: false,
    error: null,
    sheet: null,
    dialog: null,
    menu: null,
    about: false,
    toasts: [],
    formError: '',
    formValue: '',
    lastFocus: null,
    _overviewReq: null,
    _sheetReq: null
  };
  let toastSeq = 0;

  /* ---------------- API ---------------- */
  async function api(path) {
    let res;
    try {
      res = await fetch(path, { headers: { Accept: 'application/json' }, cache: 'no-store' });
    } catch (e) {
      throw new Error('无法连接到 liuliang 服务，请确认终端里的 liuliang --serve 仍在运行');
    }
    const body = await res.json().catch(() => null);
    if (!res.ok) {
      const err = new Error((body && (body.error || body.message)) || '请求失败（HTTP ' + res.status + '）');
      err.status = res.status;
      err.body = body;
      throw err;
    }
    return body;
  }

  async function postBlock(target, unblock) {
    let res;
    try {
      res = await fetch('/api/block', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': CSRF, Accept: 'application/json' },
        body: JSON.stringify({ target: target, unblock: !!unblock })
      });
    } catch (e) {
      throw new Error('无法连接到 liuliang 服务');
    }
    const body = await res.json().catch(() => null);
    if (!res.ok || !body || !body.ok) {
      throw new Error((body && body.error) || '操作失败（HTTP ' + res.status + '）');
    }
    return body;
  }

  /* ---------------- 焦点保持 ---------------- */
  function preserveFocus(fn) {
    const active = document.activeElement;
    let fid = null, s0 = null, s1 = null, scrolled = null;
    if (active && active.closest) {
      const holder = active.closest('[data-fid]');
      if (holder) fid = holder.getAttribute('data-fid');
      if (active.tagName === 'INPUT') {
        try { s0 = active.selectionStart; s1 = active.selectionEnd; } catch (e) { /* noop */ }
      }
    }
    fn();
    if (fid) {
      const el = document.querySelector('[data-fid="' + (window.CSS && CSS.escape ? CSS.escape(fid) : fid) + '"]');
      if (el && el !== document.activeElement) {
        try { el.focus({ preventScroll: true }); } catch (e) { el.focus(); }
        if (s0 !== null && el.tagName === 'INPUT') {
          try { el.setSelectionRange(s0, s1); } catch (e) { /* noop */ }
        }
      }
    }
    return scrolled;
  }

  /* ---------------- 渲染后的样式变量 / 进度条宽度（CSP：不用内联 style 属性） ---------------- */
  function setVars(root) {
    $$('.seg', root).forEach((el) => {
      const idx = { default: 0, web: 1, all: 2 }[state.scope] || 0;
      el.style.setProperty('--seg-index', String(idx));
      el.style.setProperty('--seg-count', '3');
    });
    $$('.nav', root).forEach((el) => {
      el.style.setProperty('--nav-count', '2');
      el.style.setProperty('--nav-index', state.view === 'blocked' ? '1' : '0');
    });
  }
  function applyBars(root) {
    $$('[data-w]', root).forEach((el) => {
      const n = clamp(parseFloat(el.getAttribute('data-w')) || 0, 0, 100);
      el.style.width = n + '%';
    });
  }
  function updateRelativeTimes(root) {
    const now = Date.now();
    $$('.js-ago', root).forEach((el) => {
      const base = parseFloat(el.getAttribute('data-age')) || 0;
      const at = parseFloat(el.getAttribute('data-at')) || now;
      el.textContent = ago(base + (now - at) / 1000);
    });
    $$('.js-updated', root).forEach((el) => {
      const base = parseFloat(el.getAttribute('data-age')) || 0;
      const at = parseFloat(el.getAttribute('data-at')) || now;
      const secs = base + (now - at) / 1000;
      el.textContent = ago(secs);
    });
    $$('.js-stale', root).forEach((el) => {
      const base = parseFloat(el.getAttribute('data-age')) || 0;
      const at = parseFloat(el.getAttribute('data-at')) || now;
      el.hidden = (base + (now - at) / 1000) <= 180;
    });
  }

  /* ---------------- 轻提示 ---------------- */
  function toast(msg, opts) {
    const o = opts || {};
    while (state.toasts.length >= 3) {
      const old = state.toasts.shift();
      if (old && old.timer) clearTimeout(old.timer);
    }
    const t = { id: ++toastSeq, msg: msg, type: o.type || 'ok', action: o.action || null, timer: null, leaving: false };
    state.toasts.push(t);
    renderToasts();
    t.timer = setTimeout(() => dismissToast(t.id), o.duration || 4800);
  }
  function dismissToast(id) {
    const t = state.toasts.find((x) => x.id === id);
    if (!t || t.leaving) return;
    if (t.timer) clearTimeout(t.timer);
    t.leaving = true;
    renderToasts();
    setTimeout(() => {
      state.toasts = state.toasts.filter((x) => x.id !== id);
      renderToasts();
    }, reduceMotion() ? 0 : 190);
  }
  function renderToasts() {
    const root = $('#toast-root');
    if (!root) return;
    root.innerHTML = state.toasts.map((t) => {
      const ic = t.type === 'danger' ? 'alert' : t.type === 'info' ? 'info' : 'check';
      return `<div class="toast glass glass--strong glass-edge${t.leaving ? ' is-leaving' : ''}" data-toast="${t.id}" role="status">
        ${icon(ic, 'toast__icon' + (t.type === 'danger' ? ' toast__icon--danger' : ''))}
        <span class="toast__msg">${esc(t.msg)}</span>
        ${t.action ? `<button class="toast__act" type="button" data-action="toast-act" data-id="${t.id}">${esc(t.action.label)}</button>` : ''}
      </div>`;
    }).join('');
  }

  /* ---------------- 剪贴板 ---------------- */
  function copyText(text) {
    const done = () => toast('已复制 ' + text);
    const fallback = () => {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      let ok = false;
      try { ok = document.execCommand('copy'); } catch (e) { ok = false; }
      document.body.removeChild(ta);
      if (!ok) throw new Error('copy failed');
    };
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(text).then(done).catch(() => {
        try { fallback(); done(); } catch (e) { toast('复制失败，请手动选择复制', { type: 'danger' }); }
      });
    } else {
      try { fallback(); done(); } catch (e) { toast('复制失败，请手动选择复制', { type: 'danger' }); }
    }
  }

  /* ==========================================================================
     外壳
     ========================================================================== */
  function buildShell() {
    const app = $('#app');
    app.innerHTML = `
    <a class="skip-link" href="#main">跳到主要内容</a>
    <header class="topbar glass" id="topbar">
      <div class="topbar__inner">
        <div class="brand">
          <span class="brand__mark" aria-hidden="true">${BRAND_SVG}</span>
          <span class="brand__name">流量台</span>
          <span class="brand__sub">liuliang</span>
        </div>
        <nav class="nav" aria-label="主导航">
          <span class="nav__thumb" aria-hidden="true"></span>
          <a class="nav__item" href="?view=traffic" data-nav="traffic" data-fid="nav-traffic">流量总览</a>
          <a class="nav__item" href="?view=blocked" data-nav="blocked" data-fid="nav-blocked">屏蔽名单<span class="nav__count" id="nav-blocked-count" hidden></span></a>
        </nav>
        <div class="topbar__actions">
          <button class="iconbtn iconbtn--glass" type="button" id="btn-refresh" data-action="refresh" data-fid="refresh" aria-label="刷新数据" title="刷新数据">${icon('refresh')}</button>
          <button class="iconbtn iconbtn--glass" type="button" id="btn-about" data-action="about" data-fid="about" aria-label="说明与终端命令" aria-haspopup="dialog" aria-expanded="false" aria-controls="about-pop" title="说明与终端命令">${icon('info')}</button>
        </div>
      </div>
      <div class="progress" id="progress" aria-hidden="true"><span></span></div>
    </header>
    <main id="main" class="page" tabindex="-1">
      <section id="view-traffic" class="view" aria-label="流量总览"></section>
      <section id="view-blocked" class="view" aria-label="屏蔽名单" hidden></section>
    </main>
    <footer class="foot" id="foot"></footer>`;
    document.body.insertAdjacentHTML('beforeend', '<div id="popover-root"></div><div id="overlay-root"></div><div id="toast-root" class="toasts" role="region" aria-label="通知" aria-live="polite"></div>');
    setVars(app);
  }

  function blockedData() {
    return (state.cache.default && state.cache.default.data) || (state.view === 'blocked' ? state.data : null);
  }

  function syncChrome() {
    const idx = state.view === 'blocked' ? 1 : 0;
    $$('.nav').forEach((el) => el.style.setProperty('--nav-index', String(idx)));
    $$('.nav__item').forEach((a) => {
      if (a.dataset.nav === state.view) a.setAttribute('aria-current', 'page');
      else a.removeAttribute('aria-current');
    });
    const d = blockedData() || state.data;
    const count = d && d.blocked_list ? d.blocked_list.length : 0;
    const badge = $('#nav-blocked-count');
    if (badge) {
      badge.textContent = count > 0 ? String(count) : '';
      badge.hidden = count <= 0;
    }
    const prog = $('#progress');
    if (prog) prog.classList.toggle('is-on', !!state.bgLoading);
    const btn = $('#btn-refresh');
    if (btn) {
      btn.classList.toggle('is-busy', !!state.bgLoading);
      btn.disabled = !!state.bgLoading;
    }
    const about = $('#btn-about');
    if (about) about.setAttribute('aria-expanded', state.about ? 'true' : 'false');
    const main = $('#main');
    if (main) main.setAttribute('aria-busy', state.loading ? 'true' : 'false');
  }

  function renderFoot() {
    const el = $('#foot');
    if (!el) return;
    const d = state.data;
    const ver = d && d.version ? d.version : '';
    el.innerHTML = `
      <div class="foot__group">
        <span>流量台${ver ? ' · liuliang v' + esc(ver) : ''}</span>
        <span>每 60 秒采样一次</span>
        <span>流量记录保留 8 天</span>
        <span>只统计字节数、端口、域名和归属地，不保存上网内容</span>
      </div>
      <div class="foot__group">
        <span>终端里也能看：<code>liuliang</code></span>
        <span><code>liuliang --doctor</code> 自检</span>
      </div>`;
  }

  /* ==========================================================================
     路由
     ========================================================================== */
  function parseUrl() {
    const p = new URLSearchParams(location.search);
    const scopes = ['default', 'web', 'all'];
    return {
      view: p.get('view') === 'blocked' ? 'blocked' : 'traffic',
      scope: scopes.includes(p.get('scope')) ? p.get('scope') : 'default',
      ip: p.get('ip') || ''
    };
  }
  function pushUrl(opts) {
    const p = new URLSearchParams();
    if (state.view === 'blocked') p.set('view', 'blocked');
    if (state.scope !== 'default') p.set('scope', state.scope);
    if (state.sheet) p.set('ip', state.sheet.ip);
    const qs = p.toString();
    const url = location.pathname + (qs ? '?' + qs : '');
    try {
      history[(opts && opts.replace) ? 'replaceState' : 'pushState']({}, '', url);
    } catch (e) { /* file:// 等环境忽略 */ }
  }

  function navigate(view) {
    if (state.view === view) return;
    state.view = view;
    pushUrl();
    render();
    try { window.scrollTo({ top: 0, behavior: 'auto' }); } catch (e) { /* noop */ }
    const main = $('#main');
    if (main) { try { main.focus({ preventScroll: true }); } catch (e) { /* noop */ } }
  }

  /* ==========================================================================
     数据加载
     ========================================================================== */
  const scopeQuery = (scope) => (scope === 'web' ? '?web=1' : scope === 'all' ? '?all=1' : '');

  async function loadOverview(scope, opts) {
    const o = opts || {};
    if (state._overviewReq === scope && !o.force) return;
    state._overviewReq = scope;
    const cached = state.cache[scope];
    const keep = !!(o.silent || o.keep);
    if (!cached && !keep && state.view === 'traffic' && state.scope === scope) {
      state.loading = true;
      state.error = null;
      render();
    }
    if (keep) {
      state.bgLoading = true;
      syncChrome();
    }
    try {
      const data = await api('/api/overview' + scopeQuery(scope));
      const at = Date.now();
      state.cache[scope] = { data: data, at: at };
      if (state.view === 'traffic' && state.scope === scope) {
        preserveFocus(() => {
          state.data = data;
          state.dataAt = at;
          state.error = null;
          state.loading = false;
          render();
        });
      } else if (state.view === 'blocked' && scope === 'default') {
        preserveFocus(() => render());
      }
      if (o.manual) {
        const upd = data.updated;
        toast(upd ? '已刷新 · 数据更新于 ' + upd.stamp : '已刷新');
      }
    } catch (e) {
      if (state.view === 'traffic' && state.scope === scope && !state.cache[scope]) {
        state.error = e.message || '读取失败';
        state.loading = false;
        render();
      } else if (!o.quiet) {
        toast('刷新失败：' + (e.message || '读取失败'), { type: 'danger' });
      }
    } finally {
      if (state._overviewReq === scope) state._overviewReq = null;
      state.loading = false;
      state.bgLoading = false;
      syncChrome();
    }
  }

  function ensureBlockedData() {
    if (!state.cache.default) loadOverview('default', { quiet: true });
  }

  async function loadSheet(ip, all, opts) {
    const o = opts || {};
    if (state._sheetReq === ip) return;
    state._sheetReq = ip;
    if (state.sheet && state.sheet.ip === ip && !o.silent) {
      state.sheet.loading = true;
      state.sheet.error = null;
      renderOverlay();
    }
    try {
      const data = await api('/api/ip/' + encodeURIComponent(ip) + (all ? '?all=1' : ''));
      if (!state.sheet || state.sheet.ip !== ip) return;
      state.sheet.data = data;
      state.sheet.error = null;
      state.sheet.all = !!all;
    } catch (e) {
      if (!state.sheet || state.sheet.ip !== ip) return;
      if (!o.silent || !state.sheet.data) state.sheet.error = e.message || '读取访问明细失败';
    } finally {
      if (state._sheetReq === ip) state._sheetReq = null;
      if (state.sheet && state.sheet.ip === ip) {
        state.sheet.loading = false;
        renderOverlay();
      }
    }
  }

  function invalidateAndRefresh() {
    state.cache = {};
    const scope = state.view === 'blocked' ? 'default' : state.scope;
    loadOverview(scope, { silent: true, quiet: true, force: true });
    if (state.sheet) {
      const s = state.sheet;
      setTimeout(() => { if (state.sheet && state.sheet.ip === s.ip) loadSheet(s.ip, s.all, { silent: true }); }, 0);
    }
  }

  function manualRefresh() {
    if (state.bgLoading || state.loading) return;
    state.cache = {};
    const scope = state.view === 'blocked' ? 'default' : state.scope;
    loadOverview(scope, { silent: true, manual: true, force: true });
    if (state.sheet) loadSheet(state.sheet.ip, state.sheet.all, { silent: true });
  }

  /* ==========================================================================
     总览：筛选 / 排序
     ========================================================================== */
  function searchFilter(rows) {
    const q = state.q.trim().toLowerCase();
    if (!q) return rows.slice();
    const toks = q.split(/\s+/).filter(Boolean);
    return rows.filter((r) => {
      const hay = [r.full_ip, r.display, r.city, r.isp, r.kind, r.is_hy ? 'hy2 节点' : '', (r.ports || []).join(' ')].join(' ').toLowerCase();
      return toks.every((t) => hay.includes(t));
    });
  }
  function visibleRows(d) {
    let rows = searchFilter(d.rows);
    if (state.kind === 'node') rows = rows.filter((r) => r.has_node);
    else if (state.kind === 'site') rows = rows.filter((r) => r.has_site);
    const dir = state.sortDir === 'asc' ? 1 : -1;
    const s = state.sort;
    rows.sort((a, b) => {
      if (s === 'week') return dir * (a.week - b.week) || b.last_seen - a.last_seen;
      if (s === 'day') return dir * (a.day - b.day) || b.week - a.week;
      return dir * (a.last_seen - b.last_seen) || b.week - a.week;
    });
    return rows;
  }
  const isMixed = (d) => d.rows.some((r) => r.has_node) && d.rows.some((r) => r.has_site);

  function setScope(scope) {
    if (state.scope === scope) return;
    state.scope = scope;
    state.kind = 'all';
    state.error = null;
    pushUrl({ replace: true });
    const c = state.cache[scope];
    state.data = c ? c.data : null;
    state.dataAt = c ? c.at : 0;
    state.loading = !c;
    render();
    if (!c) loadOverview(scope);
    else window.scrollTo({ top: 0, behavior: 'auto' });
    try { const m = $('#main'); if (m) m.focus({ preventScroll: true }); } catch (e) { /* noop */ }
  }
  function setKind(kind) {
    state.kind = kind;
    renderTrafficBody();
  }
  function setSort(field, dir) {
    if (dir) { state.sort = field; state.sortDir = dir; }
    else if (state.sort === field) { state.sortDir = state.sortDir === 'desc' ? 'asc' : 'desc'; }
    else { state.sort = field; state.sortDir = 'desc'; }
    renderTrafficBody();
  }
  function clearSearch(focus) {
    state.q = '';
    const input = $('#search-input');
    if (input) {
      input.value = '';
      const clr = $('.search__clear');
      if (clr) clr.hidden = true;
      if (focus) input.focus();
    }
    renderTrafficBody();
  }
  function resetFilters() {
    state.q = '';
    state.kind = 'all';
    state.sort = 'recent';
    state.sortDir = 'desc';
    renderTraffic();
  }

  /* ==========================================================================
     总览：HTML 拼装
     ========================================================================== */
  function eyebrowHtml(d) {
    const ports = d.scope && d.scope.ports && d.scope.ports.length ? '端口 ' + d.scope.ports.join(', ') : '';
    return `<div class="eyebrow"><span>近 7 天</span><span class="eyebrow__dot"></span><span>${esc(d.title)}</span>${ports ? `<span class="eyebrow__dot"></span><span class="eyebrow__ports">${esc(ports)}</span>` : ''}</div>`;
  }

  function statePanelHtml(o) {
    const list = o.list && o.list.length
      ? `<ul class="state__list">${o.list.map((x) => `<li>${x}</li>`).join('')}</ul>` : '';
    const cmd = o.cmd
      ? `<div class="cmd"><code>${esc(o.cmd)}</code><button class="cmd__copy" type="button" data-action="copy" data-copy="${esc(o.cmd)}" aria-label="复制命令 ${esc(o.cmd)}" title="复制命令">${icon('copy')}</button></div>` : '';
    return `<div class="state${o.inline ? ' state--inline' : ''}">
      <div class="state__icon${o.tone ? ' state__icon--' + o.tone : ''}">${icon(o.icon || 'inbox')}</div>
      <h2 class="state__title">${esc(o.title)}</h2>
      ${o.text ? `<p class="state__text">${o.text}</p>` : ''}
      ${list}${cmd}
      ${o.actions ? `<div class="state__actions">${o.actions}</div>` : ''}
    </div>`;
  }

  function skeletonView() {
    const skRow = `<tr class="skrow"><td><div class="sk sk--w55"></div></td><td><div class="sk sk--w40"></div></td><td><div class="sk sk--w25"></div></td><td><div class="sk sk--w40"></div></td><td><div class="sk sk--w55"></div></td><td><div class="sk sk--w40"></div></td></tr>`;
    const skCard = `<div class="skcard"><div class="sk sk--w55"></div><div class="sk sk--w40"></div><div class="sk sk--w85"></div></div>`;
    return `<header class="masthead">
        <div class="sk sk--w25"></div>
        <div class="sk sk--title" aria-hidden="true"></div>
        <p class="sr-only" role="status">正在加载流量数据…</p>
        <div class="kpis">
          <div class="kpi kpi--hero"><div class="sk sk--w25"></div><div class="sk sk--kpi"></div><div class="sk sk--w40"></div></div>
          <div class="kpi"><div class="sk sk--w40"></div><div class="sk sk--kpi2"></div><div class="sk sk--w55"></div></div>
          <div class="kpi"><div class="sk sk--w40"></div><div class="sk sk--kpi2"></div><div class="sk sk--w55"></div></div>
          <div class="kpi"><div class="sk sk--w40"></div><div class="sk sk--kpi2"></div><div class="sk sk--w55"></div></div>
        </div>
      </header>
      <div class="controls"><div class="sk sk--seg"></div><div class="sk sk--input"></div></div>
      <div class="panel table-panel sk-table"><table class="ledger"><tbody>${skRow.repeat(6)}</tbody></table></div>
      <div class="sk-cards">${skCard.repeat(4)}</div>`;
  }

  function errorView() {
    return `<header class="masthead"><h1 class="masthead__title" id="page-title">流量总览</h1></header>
      <div class="panel statewrap">${statePanelHtml({
        tone: 'danger', icon: 'alert', title: '读取流量数据失败', text: esc(state.error || '未知错误'),
        list: ['确认终端里的 liuliang --serve 仍在运行。', '也可以在 VPS 上直接运行 liuliang 查看终端表格。'],
        actions: `<button class="btn btn--primary" type="button" data-action="retry" data-fid="retry">${icon('refresh')}重试</button>`,
        cmd: 'liuliang --serve'
      })}</div>`;
  }

  function kpisHtml(d) {
    const t = d.totals;
    const up = d.updated;
    const dayPct = t.week > 0 ? Math.min(100, Math.round(t.day * 100 / t.week)) : 0;
    const activeN = d.rows.filter((r) => r.active).length;
    let cap1 = t.unit === '个节点' ? `${t.count} 个节点` : `${t.count} 个 IP`;
    if (t.show_kind) cap1 += ` · 节点 ${t.nodes} · 网站 ${t.sites}`;
    const upAt = up ? state.dataAt : 0;
    const updHtml = up
      ? `<div class="kpi__value kpi__value--text"><span class="js-updated" data-age="${Math.round(up.age)}" data-at="${upAt}">${esc(ago(up.age))}</span></div>
         <div class="kpi__cap"><span class="mono">${esc(up.stamp)}</span> 更新 <span class="kpi__stale js-stale" data-age="${Math.round(up.age)}" data-at="${upAt}"${up.stale ? '' : ' hidden'}>${icon('alert')}可能滞后</span></div>`
      : `<div class="kpi__value kpi__value--text">—</div><div class="kpi__cap">后台尚未采样</div>`;
    return `<dl class="kpis">
      <div class="kpi kpi--hero"><dt class="kpi__label">近 7 天总流量</dt><dd><div class="kpi__value">${fmtBytes(t.week)}</div><div class="kpi__cap">${esc(cap1)}</div></dd></div>
      <div class="kpi"><dt class="kpi__label">近 24 小时</dt><dd><div class="kpi__value">${fmtBytes(t.day)}</div><div class="kpi__cap">占近 7 天的 ${dayPct}%</div></dd></div>
      <div class="kpi"><dt class="kpi__label">近 1 小时活跃</dt><dd><div class="kpi__value">${activeN}<span class="kpi__unit"> 个</span></div><div class="kpi__cap">按最近使用时间倒序</div></dd></div>
      <div class="kpi"><dt class="kpi__label">数据更新</dt><dd>${updHtml}</dd></div>
    </dl>`;
  }

  function controlsHtml(d) {
    const mixed = isMixed(d);
    const base = searchFilter(d.rows);
    const counts = { all: base.length, node: base.filter((r) => r.has_node).length, site: base.filter((r) => r.has_site).length };
    const seg = ['default', 'web', 'all'].map((s, i) => {
      const label = { default: '正常流量', web: '网站访客', all: '含隐藏项' }[s];
      const title = {
        default: '默认视图：自动隐藏扫描 IP、小流量、Cloudflare 节点与已屏蔽 IP',
        web: '只看走网站端口的访客（等同 liuliang --web）',
        all: '显示全部记录，包括被隐藏的（等同 liuliang --all）'
      }[s];
      return `<button class="seg__btn" type="button" data-action="scope" data-scope="${s}" data-fid="seg-${s}" aria-pressed="${state.scope === s}" title="${title}">${label}</button>`;
    }).join('');
    const chip = (k, label) => `<button class="chip" type="button" data-action="kind" data-kind="${k}" data-fid="kind-${k}" aria-pressed="${state.kind === k}">${label}<span class="chip__n">${counts[k]}</span></button>`;
    const sortOpt = (v, label) => `<option value="${v}"${state.sort === v ? ' selected' : ''}>${label}</option>`;
    return `
      <div class="seg" role="group" aria-label="查看范围"><span class="seg__thumb" aria-hidden="true"></span>${seg}</div>
      <div class="search">
        <span class="search__icon">${icon('search')}</span>
        <input class="search__input" id="search-input" type="search" inputmode="search" autocomplete="off" spellcheck="false" placeholder="搜索 IP、城市、端口" aria-label="搜索 IP、城市或端口" value="${esc(state.q)}" data-fid="search">
        <button class="search__clear" type="button" data-action="clear-search" aria-label="清除搜索" data-fid="search-clear"${state.q ? '' : ' hidden'}>${icon('x')}</button>
      </div>
      <div class="chips" role="group" aria-label="按类型筛选"${mixed ? '' : ' hidden'}>
        ${chip('all', '全部')}${chip('node', '节点')}${chip('site', '网站')}
      </div>
      <label class="sortsel" for="sort-select"><span>排序</span><span class="selectwrap">
        <select id="sort-select" data-fid="sort" aria-label="排序方式">${sortOpt('recent', '最近使用')}${sortOpt('week', '近 7 天流量')}${sortOpt('day', '近 24 小时流量')}</select>${icon('chevronDown')}
      </span></label>`;
  }

  function portChips(ports) {
    if (!ports || !ports.length) return '<span class="port--none">—</span>';
    const shown = ports.slice(0, 2).map((p) => `<span class="port">${esc(String(p))}</span>`).join('');
    const more = ports.length > 2 ? `<span class="port port--more" title="全部端口：${esc(ports.join(', '))}">+${ports.length - 2}</span>` : '';
    return shown + more;
  }

  function badgesHtml(r, compact) {
    const out = [];
    if (r.is_cf) out.push('<span class="badge badge--cf">CF 节点</span>');
    if (r.has_node && !r.is_cf) out.push('<span class="badge">节点</span>');
    if (r.has_site) out.push('<span class="badge badge--site">网站</span>');
    if (r.blocked) out.push(`<span class="badge badge--blocked">${compact ? '' : icon('shield')}已屏蔽</span>`);
    return out.length ? `<span class="badges">${out.join('')}</span>` : '';
  }

  function idHtml(r) {
    if (r.is_hy) {
      return `<span class="hy-name">${esc(r.city || 'hy2 节点')}</span><span class="hy-sub">${esc(r.display)}</span>`;
    }
    return `<span class="ip mono" title="${esc(r.full_ip)}">${esc(r.display)}</span>`;
  }

  function tableHtml(rows, d) {
    const sortBtn = (field, label, extraCls) => {
      const active = state.sort === field;
      return `<button class="thbtn${extraCls ? ' ' + extraCls : ''}" type="button" data-action="sort-col" data-sort="${field}" data-fid="sort-${field}" data-active="${active}" data-dir="${active ? state.sortDir : 'desc'}">${label}${icon('arrowUp', 'sortmark')}</button>`;
    };
    const ariaSort = (field) => (state.sort === field ? (state.sortDir === 'asc' ? 'ascending' : 'descending') : 'none');
    const body = rows.map((r) => {
      const weekCls = 'weeknum' + (r.heavy && !r.dim ? ' weeknum--heavy' : '');
      const agoCls = 'ago js-ago' + (r.active && !r.dim ? ' ago--active' : '');
      return `<tr class="row${r.dim ? ' row--dim' : ''}" data-ip="${esc(r.full_ip)}">
        <td class="c-id"><button class="idbtn" type="button" data-action="open" data-ip="${esc(r.full_ip)}" data-fid="row-${esc(r.full_ip)}" aria-label="查看 ${esc(r.full_ip)} 的访问明细"><span class="idline">${idHtml(r)}${badgesHtml(r)}</span></button></td>
        <td class="c-loc"><span class="loc" title="${esc(r.city)}">${esc(r.city)}</span>${r.isp ? `<span class="isp" title="${esc(r.isp)}">${esc(r.isp)}</span>` : ''}</td>
        <td class="c-port">${portChips(r.ports)}</td>
        <td class="num${r.day_hot && !r.dim ? ' day-hot' : ''}">${fmtBytes(r.day)}</td>
        <td class="num c-week"><span class="${weekCls}">${fmtBytes(r.week)}</span><span class="weekmeta"><span class="weekbar" aria-hidden="true"><i data-w="${r.week_pct}"${r.heavy && !r.dim ? ' class="is-heavy"' : ''}></i></span><span class="weekpct">${r.week_pct}%</span></span></td>
        <td class="c-last"><span class="${agoCls}" data-age="${Math.round(r.age)}" data-at="${state.dataAt}" title="${esc(r.last_abs)}">${ago(r.age)}</span></td>
        <td class="c-act"><button class="rowmenu" type="button" data-action="menu" data-ip="${esc(r.full_ip)}" data-fid="menu-${esc(r.full_ip)}" aria-label="${esc(r.full_ip)} 的更多操作" aria-haspopup="menu" aria-expanded="false">${icon('more')}</button></td>
      </tr>`;
    }).join('');
    return `<table class="ledger">
      <caption class="sr-only">流量明细表，当前 ${rows.length} 条，按${state.sort === 'recent' ? '最近使用' : state.sort === 'week' ? '近 7 天流量' : '近 24 小时流量'}${state.sortDir === 'asc' ? '升序' : '降序'}排列</caption>
      <thead><tr>
        <th scope="col">IP / 节点</th>
        <th scope="col">位置</th>
        <th scope="col">端口</th>
        <th scope="col" class="num" aria-sort="${ariaSort('day')}">${sortBtn('day', '近 24 小时')}</th>
        <th scope="col" class="num" aria-sort="${ariaSort('week')}">${sortBtn('week', '近 7 天 · 占比')}</th>
        <th scope="col" class="num c-last" aria-sort="${ariaSort('recent')}">${sortBtn('recent', '最近使用')}</th>
        <th scope="col" class="c-act"><span class="sr-only">操作</span></th>
      </tr></thead>
      <tbody>${body}</tbody>
    </table>`;
  }

  function cardsHtml(rows) {
    return rows.map((r) => {
      const weekCls = 'metric__value metric__value--lg' + (r.heavy && !r.dim ? ' metric__value--heavy' : '');
      const agoCls = 'metric__value js-ago' + (r.active && !r.dim ? ' metric__value--active' : '');
      return `<div class="card${r.dim ? ' card--dim' : ''}" data-ip="${esc(r.full_ip)}">
        <div class="card__top">
          <button class="card__id idbtn" type="button" data-action="open" data-ip="${esc(r.full_ip)}" data-fid="card-${esc(r.full_ip)}" aria-label="查看 ${esc(r.full_ip)} 的访问明细">
            <span class="idline">${r.is_hy ? `<span class="hy-name">${esc(r.city || 'hy2 节点')}</span>` : `<span class="ip mono card__ip">${esc(r.display)}</span>`}${badgesHtml(r, true)}</span>
            <span class="card__loc">${r.is_hy ? `<span>${esc(r.display)}</span>` : ''}<span>${esc(r.city)}</span>${r.isp ? `<span>${esc(r.isp)}</span>` : ''}</span>
          </button>
          <button class="rowmenu card__menu" type="button" data-action="menu" data-ip="${esc(r.full_ip)}" data-fid="card-menu-${esc(r.full_ip)}" aria-label="${esc(r.full_ip)} 的更多操作" aria-haspopup="menu" aria-expanded="false">${icon('more')}</button>
        </div>
        <div class="card__metrics">
          <div class="metric"><div class="metric__label">近 7 天 · ${r.week_pct}%</div><div class="${weekCls}">${fmtBytes(r.week)}</div><div class="weekbar" aria-hidden="true"><i data-w="${r.week_pct}"${r.heavy && !r.dim ? ' class="is-heavy"' : ''}></i></div></div>
          <div class="metric"><div class="metric__label">近 24 小时</div><div class="metric__value${r.day_hot && !r.dim ? ' metric__value--heavy' : ''}">${fmtBytes(r.day)}</div></div>
          <div class="metric metric--end"><div class="metric__label">最近使用</div><div class="${agoCls}" data-age="${Math.round(r.age)}" data-at="${state.dataAt}" title="${esc(r.last_abs)}">${ago(r.age)}</div></div>
        </div>
        <div class="card__foot">${portChips(r.ports)}<span class="card__hint" aria-hidden="true">查看明细 ›</span></div>
      </div>`;
    }).join('');
  }

  function hiddenbarHtml(d) {
    if (!d.hidden || !d.hidden.parts || !d.hidden.parts.length) return '';
    return `<div class="hiddenbar panel">
      <div class="hiddenbar__text">${icon('eyeOff')}<span>${esc(d.hidden.text)}</span></div>
      <button class="linkbtn" type="button" data-action="scope" data-scope="all" data-fid="hidden-all">查看全部（含隐藏项）${icon('chevronRight')}</button>
    </div>`;
  }

  function notesHtml(d) {
    if (!d.notes || !d.notes.length) return '';
    return `<div class="notes">${d.notes.map((n) => `<p class="note">${icon('info')}<span>${esc(n)}</span></p>`).join('')}</div>`;
  }

  function billingHtml(b) {
    if (!b) return '';
    const names = { both: '进+出', out: '出站', max: '取大', all: '三种口径' };
    let body = '';
    if (b.mode === 'all') {
      body = `<table class="billing__table">
        <thead><tr><th scope="col">口径</th><th scope="col">${esc(b.span)} 本周期</th><th scope="col">近 24 小时</th><th scope="col">近 7 天</th></tr></thead>
        <tbody>${['out', 'both', 'max'].map((k) => `<tr><td>${names[k]}</td><td>${fmtBytes(b.cycle[k])}</td><td>${fmtBytes(b.day[k])}</td><td>${fmtBytes(b.week[k])}</td></tr>`).join('')}</tbody>
      </table>
      <p class="billing__note">核对服务商后台后，在 VPS 运行 <b>liuliang --billing</b> 设置计费方式。${b.since_note ? ' · ' + esc(b.since_note) : ''}</p>`;
    } else {
      const m = b.mode;
      body = `<div class="billing__grid">
          <div class="billing__cell"><div class="billing__label">本周期 ${esc(b.span)}</div><div class="billing__val">${fmtBytes(b.cycle[m])}</div></div>
          <div class="billing__cell"><div class="billing__label">近 24 小时</div><div class="billing__val">${fmtBytes(b.day[m])}</div></div>
          <div class="billing__cell"><div class="billing__label">近 7 天</div><div class="billing__val">${fmtBytes(b.week[m])}</div></div>
        </div>
        ${b.since_note ? `<p class="billing__note">${esc(b.since_note)}</p>` : ''}`;
    }
    return `<section class="panel billing" aria-labelledby="billing-title">
      <div class="billing__head">
        <h2 class="billing__title" id="billing-title">整机网卡 · 对账 <span class="modechip">计费口径：${names[b.mode] || names.both}</span></h2>
        <span class="billing__span">${esc(b.span)} · 每月 ${esc(String((state.data && state.data.config && state.data.config.reset_day) || 1))} 号重置</span>
      </div>
      ${body}
    </section>`;
  }

  function extraHtml(d) {
    return notesHtml(d) + billingHtml(d.billing);
  }

  function bodyHtml(d, rows) {
    if (!rows.length) {
      const hasFilter = state.q.trim() || state.kind !== 'all';
      const actions = hasFilter
        ? `${state.q.trim() ? `<button class="btn btn--primary" type="button" data-action="clear-search" data-fid="clear-search-btn">${icon('x')}清除搜索</button>` : ''}<button class="btn btn--plain" type="button" data-action="reset-filters" data-fid="reset-filters">${icon('refresh')}重置筛选</button>`
        : '';
      const text = state.q.trim()
        ? `没有找到匹配「${esc(state.q.trim())}」的 IP。试试 IP 的一段、城市名或端口号。`
        : '当前类型筛选下没有记录，换一个类型或查看全部。';
      return `<div class="panel">${statePanelHtml({ inline: true, icon: 'search', title: '没有匹配的结果', text: text, actions: actions })}</div>`;
    }
    return `<div class="panel table-panel">${tableHtml(rows, d)}</div>
      <div class="cards">${cardsHtml(rows)}</div>
      ${hiddenbarHtml(d)}`;
  }

  function emptyTrafficHtml(d) {
    const e = d.empty || { kind: 'no-data', message: '', port_notes: [], reasons: [], hint: '' };
    let title = '近 7 天还没有流量记录';
    if (e.kind === 'all-blocked') title = '有流量的 IP 都已屏蔽';
    else if (d.scope && d.scope.web_only) title = '近 7 天还没有网站访客';
    else if (d.config && d.config.small_kb > 0) title = '近 7 天还没有达到门槛的流量';
    const list = [];
    (e.port_notes || []).forEach((t) => list.push('<b>端口提示</b>：' + esc(t)));
    (e.reasons || []).forEach((t, i) => list.push(`<b>可能原因 ${i + 1}</b>：${esc(t)}`));
    if (d.hidden && d.hidden.parts && d.hidden.parts.length) list.push('<b>' + esc(d.hidden.text) + '</b>');
    const actions = [];
    if (e.kind === 'all-blocked') actions.push(`<button class="btn btn--primary" type="button" data-action="switch-blocked">${icon('shield')}打开屏蔽名单</button>`);
    if (d.hidden && d.hidden.parts && d.hidden.parts.length && state.scope !== 'all') actions.push(`<button class="btn btn--plain" type="button" data-action="scope" data-scope="all">${icon('eyeOff')}查看含隐藏项</button>`);
    actions.push(`<button class="btn btn--plain" type="button" data-action="refresh">${icon('refresh')}重新检查</button>`);
    let html = `<div class="panel statewrap">${statePanelHtml({
      icon: 'inbox', title: title, text: esc(e.message || ''), list: list,
      cmd: e.kind === 'all-blocked' ? '' : 'liuliang --doctor', actions: actions.join('')
    })}</div>`;
    if (e.hint) html += `<div class="notes"><p class="note">${icon('alert')}<span>${esc(e.hint)}</span></p></div>`;
    html += notesHtml(d) + billingHtml(d.billing);
    return html;
  }

  function dbProblemHtml(d) {
    const unreadable = d.state === 'unreadable';
    return `<header class="masthead">${eyebrowHtml(d)}<div class="masthead__row"><h1 class="masthead__title" id="page-title">流量总览</h1></div></header>
      <div class="panel statewrap">${statePanelHtml({
        tone: unreadable ? 'danger' : 'accent', icon: unreadable ? 'alert' : 'inbox',
        title: unreadable ? '无法读取流量数据' : '还没有流量数据库',
        text: esc(d.message || ''),
        list: unreadable
          ? ['liuliang 需要 root 权限才能读 /var/lib/liuliang/history-v1.db。', '请用 root 重新运行 liuliang --serve。']
          : ['确认已经在 VPS 上运行一键安装脚本，并且后台服务在运行。', '有新访问后约 1~2 分钟，这里就会出现记录。'],
        cmd: 'liuliang --doctor',
        actions: `<button class="btn btn--primary" type="button" data-action="refresh">${icon('refresh')}重新检查</button>`
      })}</div>`;
  }

  function trafficHtml(d) {
    const head = `<header class="masthead">${eyebrowHtml(d)}<div class="masthead__row"><h1 class="masthead__title" id="page-title">流量总览</h1></div>`;
    if (d.state === 'no-db' || d.state === 'unreadable') return dbProblemHtml(d);
    if (d.state === 'empty') {
      return head + `</header><div id="traffic-body">${emptyTrafficHtml(d)}</div>`;
    }
    const rows = visibleRows(d);
    return `${head}${kpisHtml(d)}</header>
      <div class="controls controls--sticky" id="controls">${controlsHtml(d)}</div>
      <div id="traffic-body">${bodyHtml(d, rows)}</div>
      <div id="traffic-extra">${extraHtml(d)}</div>`;
  }

  function renderTraffic() {
    const el = $('#view-traffic');
    if (!el) return;
    const d = state.data;
    if (!d) {
      el.innerHTML = state.error ? errorView() : skeletonView();
      if (state.error && $('#page-title')) { /* title present */ }
      return;
    }
    el.innerHTML = trafficHtml(d);
    setVars(el);
    applyBars(el);
    updateRelativeTimes(el);
  }

  function renderTrafficBody() {
    const d = state.data;
    const host = $('#traffic-body');
    if (!d || d.state !== 'ok' || !host) return;
    const rows = visibleRows(d);
    const extra = $('#traffic-extra');
    preserveFocus(() => {
      host.innerHTML = bodyHtml(d, rows);
      if (extra) extra.innerHTML = extraHtml(d);
    });
    applyBars(host);
    if (extra) applyBars(extra);
    const sel = $('#sort-select');
    if (sel) sel.value = state.sort;
    updateChipCounts();
    syncExpanded();
  }

  function updateChipCounts() {
    const d = state.data;
    if (!d || d.state !== 'ok') return;
    const base = searchFilter(d.rows);
    const counts = { all: base.length, node: base.filter((r) => r.has_node).length, site: base.filter((r) => r.has_site).length };
    $$('.chip[data-kind]').forEach((btn) => {
      const n = btn.querySelector('.chip__n');
      if (n) n.textContent = String(counts[btn.dataset.kind] || 0);
      btn.setAttribute('aria-pressed', state.kind === btn.dataset.kind ? 'true' : 'false');
    });
  }
  function syncExpanded() {
    if (state.menu) {
      $$('[data-action="menu"][data-ip="' + (window.CSS && CSS.escape ? CSS.escape(state.menu.ip) : state.menu.ip) + '"]').forEach((btn) => btn.setAttribute('aria-expanded', 'true'));
    }
  }

  /* ==========================================================================
     屏蔽名单视图
     ========================================================================== */
  function blockedHtml() {
    const d = blockedData();
    const list = (d && d.blocked_list) || [];
    const blockedCount = list.length;
    const items = list.map((b) => {
      const meta = [];
      if (b.network) meta.push('<span class="badge">网段</span>');
      if (b.place) meta.push(`<span>${esc(b.place)}</span>`);
      if (!b.place && !b.network) meta.push('<span>暂无归属地记录</span>');
      return `<div class="blockitem">
        <div class="blockitem__main"><span class="blockitem__target">${esc(b.target)}</span><span class="blockitem__meta">${meta.join('')}</span></div>
        <div class="blockitem__actions"><button class="btn btn--plain btn--small" type="button" data-action="unblock" data-target="${esc(b.target)}" data-fid="unblock-${esc(b.target)}">${icon('shieldOff')}解除屏蔽</button></div>
      </div>`;
    }).join('');
    const errHtml = state.formError
      ? `<p class="field__error" id="block-error" role="alert">${icon('alert')}<span>${esc(state.formError)}</span></p>`
      : '';
    return `<header class="masthead">
        <div class="eyebrow"><span>访问控制</span><span class="eyebrow__dot"></span><span>只在表格里隐藏，不影响实际连接</span></div>
        <div class="masthead__row"><h1 class="masthead__title" id="blocked-title">屏蔽名单</h1></div>
        <p class="masthead__note">屏蔽等同于终端命令 <span class="mono">liuliang --block IP</span>：名单里的 IP 不会出现在「正常流量」里，实际连接照常，随时可以解除。</p>
      </header>
      <form class="panel form" id="block-form" novalidate>
        <label class="field__label" for="block-input">添加屏蔽</label>
        <div class="field__row">
          <input class="field__input" id="block-input" name="target" type="text" inputmode="text" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="IP 或网段，如 1.2.3.4 或 1.2.3.0/24" value="${esc(state.formValue)}" aria-describedby="block-hint${state.formError ? ' block-error' : ''}" aria-invalid="${state.formError ? 'true' : 'false'}" data-fid="block-input">
          <button class="btn btn--plain" type="submit" data-fid="block-submit">${icon('shield')}屏蔽</button>
        </div>
        <p class="field__hint" id="block-hint">支持单个 IP 或 CIDR 网段；支持内网地址（如 NAT 网关）。回环、组播等地址会被拒绝。</p>
        ${errHtml}
      </form>
      <section class="panel blocklist" aria-labelledby="blocklist-title">
        <div class="blocklist__head">
          <h2 class="blocklist__title" id="blocklist-title">已屏蔽 ${blockedCount} 个</h2>
          <span class="blocklist__sub">在「流量总览」选「含隐藏项」仍可看到它们</span>
        </div>
        ${items || statePanelHtml({ inline: true, icon: 'shield', title: '没有屏蔽任何 IP', text: '在「流量总览」的行菜单或 IP 明细里可以屏蔽，也可以在上方输入 IP 或网段。' })}
      </section>`;
  }

  function renderBlocked() {
    const el = $('#view-blocked');
    if (!el) return;
    const d = blockedData();
    if (!d) {
      el.innerHTML = `<header class="masthead"><div class="sk sk--w25"></div><div class="sk sk--title"></div><p class="sr-only" role="status">正在加载屏蔽名单…</p></header><div class="panel"><div class="state"><div class="sk sk--w55"></div></div></div>`;
      return;
    }
    el.innerHTML = blockedHtml();
  }

  /* ==========================================================================
     总入口渲染
     ========================================================================== */
  function syncTitle() {
    let title = '流量台 · liuliang';
    if (state.sheet) {
      const info = state.sheet.data && state.sheet.data.info;
      title = (info && info.display ? info.display : state.sheet.ip) + ' 访问明细 · 流量台';
    } else if (state.view === 'blocked') {
      title = '屏蔽名单 · 流量台';
    } else {
      title = '流量总览 · 流量台';
    }
    document.title = title;
  }

  function render() {
    const vt = $('#view-traffic');
    const vb = $('#view-blocked');
    if (!vt || !vb) return;
    vt.hidden = state.view !== 'traffic';
    vb.hidden = state.view !== 'blocked';
    if (state.view === 'traffic') renderTraffic();
    else { ensureBlockedData(); renderBlocked(); }
    syncChrome();
    renderFoot();
    renderPopover();
    renderMenu();
    syncTitle();
  }

  /* ==========================================================================
     浮层：IP 明细抽屉
     ========================================================================== */
  function sheetHtml(s, inert) {
    const ip = s.ip;
    const data = s.data;
    const info = data && data.info;
    const title = (info && info.display) || ip;
    let body = '';
    let foot = '';
    if (s.loading && !data) {
      body = `<div class="ident"><div class="sk sk--w55"></div><div class="sk sk--w40"></div></div>
        <div class="tri"><div class="tri__cell"><div class="sk sk--w55"></div><div class="sk sk--w70"></div></div><div class="tri__cell"><div class="sk sk--w55"></div><div class="sk sk--w70"></div></div><div class="tri__cell"><div class="sk sk--w55"></div><div class="sk sk--w70"></div></div></div>
        <div class="sect"><div class="sk sk--w40"></div><p class="sr-only" role="status">正在加载访问明细…</p></div>
        ${[0, 1, 2, 3].map(() => `<div class="appitem"><div class="sk sk--w55"></div><div class="sk sk--w85"></div><div class="sk sk--w40"></div></div>`).join('')}`;
    } else if (s.error) {
      body = statePanelHtml({
        inline: true, tone: 'danger', icon: 'alert', title: '读取访问明细失败', text: esc(s.error),
        actions: `<button class="btn btn--primary" type="button" data-action="sheet-retry">${icon('refresh')}重试</button>`
      });
    } else if (data) {
      const inf = data.info || {};
      const meta = [];
      if (inf.city) meta.push(`<span>${icon('pin')}${esc(inf.city)}</span>`);
      if (inf.isp) meta.push(`<span>${icon('globe')}${esc(inf.isp)}</span>`);
      if (inf.ports && inf.ports.length) meta.push(`<span>${icon('activity')}端口 ${esc(inf.ports.join(', '))}</span>`);
      else meta.push(`<span>${icon('activity')}端口未记录</span>`);
      const tot = inf.totals || {};
      const weekHeavy = (tot.week || 0) >= 1024 * 1024 * 1024;
      body = `<div class="ident">
          <div class="ident__top">
            <div class="ident__ip">${esc(inf.display || ip)}</div>
            <button class="btn btn--plain btn--small" type="button" data-action="copy" data-copy="${esc(inf.display || ip)}" data-fid="sheet-copy">${icon('copy')}复制</button>
          </div>
          ${inf.blocked ? `<div class="badges"><span class="badge badge--blocked">${icon('shield')}已屏蔽 · 正常流量里不显示</span></div>` : ''}
          <div class="ident__meta">${meta.join('')}</div>
        </div>
        <div class="tri">
          <div class="tri__cell"><div class="tri__label">近 7 天</div><div class="tri__val${weekHeavy ? ' tri__val--heavy' : ''}">${fmtBytes(tot.week)}</div></div>
          <div class="tri__cell"><div class="tri__label">近 24 小时</div><div class="tri__val">${fmtBytes(tot.day)}</div></div>
          <div class="tri__cell"><div class="tri__label">最近使用</div><div class="tri__val tri__val--text${(tot.age != null && tot.age <= 3600) ? ' tri__val--active' : ''}">${tot.age != null ? `<span class="js-ago" data-age="${Math.round(tot.age)}" data-at="${state.sheetAt || Date.now()}">${ago(tot.age)}</span>` : '—'}</div></div>
        </div>`;
      if (data.state === 'ok') {
        const groups = data.groups || [];
        body += `<section class="sect" aria-labelledby="apps-title">
          <div class="sect__head"><h3 class="sect__title" id="apps-title">访问的应用 / 网站</h3><span class="sect__meta">${data.total_items} 个 · 访问 ${fmtInt((data.summary || {}).hits || 0)} 次</span></div>
          <ul class="apps">${groups.map((g) => {
            const hosts = g.hosts || [];
            const hostDetails = hosts.length > 1
              ? `<details class="hosts"><summary>${esc(g.hosts_text)}${icon('chevronRight')}</summary><ul class="hosts__list">${hosts.map((h) => `<li class="hostrow"><span>${esc(h.host)}</span><span>${fmtBytes(h.bytes)} · ${fmtInt(h.hits)} 次</span></li>`).join('')}</ul></details>`
              : `<div class="appitem__meta"><span class="mono">${esc(hosts.length ? hosts[0].host : '')}</span></div>`;
            return `<li class="appitem">
              <div class="appitem__top"><span class="appitem__name">${esc(g.name)}</span><span class="appitem__bytes${g.big ? ' appitem__bytes--big' : ''}">${g.bytes > 0 ? fmtBytes(g.bytes) : '< 1 KB'}</span></div>
              <div class="appitem__bar" aria-hidden="true"><i data-w="${clamp(g.share, 0, 100)}"${g.big ? ' class="is-heavy"' : ''}></i></div>
              <div class="appitem__meta"><span>${g.share}%</span><span class="sep"></span><span>${fmtInt(g.hits)} 次</span><span class="sep"></span><span>最近 ${esc(g.last_text)}</span></div>
              ${hostDetails}
            </li>`;
          }).join('')}</ul>
          ${data.rest ? `<div class="sect__more"><button class="btn btn--plain btn--small" type="button" data-action="sheet-all" data-fid="sheet-all">显示其余 ${data.rest.count} 个（共 ${data.total_items} 个）</button></div>` : ''}
          <div class="sect__summary"><span>合计 <b>${data.total_items}</b> 个应用/网站</span><span>访问 <b>${fmtInt((data.summary || {}).hits || 0)}</b> 次</span><span>总流量 <b>${fmtBytes((data.summary || {}).bytes || 0)}</b></span></div>
        </section>`;
      } else {
        const stMap = {
          disabled: { icon: 'eyeOff', title: '访问记录已关闭' },
          pending: { icon: 'clock', title: '访问记录还没准备好' },
          'no-sources': { icon: 'alert', title: '读不到代理的访问记录' },
          none: { icon: 'inbox', title: '近 7 天没有访问应用/网站记录' }
        };
        const sm = stMap[data.state] || { icon: 'inbox', title: '暂无访问记录' };
        const list = (data.notes || []).map((n) => '<b>原因</b>：' + esc(n));
        body += `<section class="sect" aria-labelledby="apps-title">
          <div class="sect__head"><h3 class="sect__title" id="apps-title">访问的应用 / 网站</h3></div>
          ${statePanelHtml({
            inline: true, icon: data.state === 'no-sources' ? 'alert' : sm.icon, tone: data.state === 'no-sources' ? 'accent' : '',
            title: sm.title, text: esc(data.message || ''), list: list,
            cmd: data.can_fix ? 'liuliang --enable-log' : '',
            actions: data.can_fix ? '' : ''
          })}
        </section>`;
      }
      const btnBlock = inf.can_block
        ? (inf.blocked
          ? `<button class="btn btn--plain" type="button" data-action="unblock" data-target="${esc(inf.display || ip)}" data-from="sheet" data-fid="sheet-block">${icon('shieldOff')}解除屏蔽</button>`
          : `<button class="btn btn--danger-quiet" type="button" data-action="block" data-target="${esc(inf.display || ip)}" data-from="sheet" data-fid="sheet-block">${icon('shield')}屏蔽此 IP</button>`)
        : `<span class="field__hint">hy2 节点按端口汇总，不能单独屏蔽</span>`;
      foot = `${btnBlock}<span class="sheet__foot-spacer"></span><button class="btn btn--primary" type="button" data-action="copy" data-copy="${esc(inf.display || ip)}">${icon('copy')}复制 IP</button>`;
    }
    return `<div class="overlay" data-overlay="sheet">
      <div class="scrim" data-action="close-sheet"></div>
      <aside class="sheet" role="dialog" aria-modal="true" aria-labelledby="sheet-title" tabindex="-1" data-autofocus${inert ? ' inert' : ''}>
        <header class="sheet__bar glass">
          <span class="grabber" aria-hidden="true"></span>
          <div class="sheet__titlewrap"><div class="sheet__eyebrow">IP 访问明细</div><h2 class="sheet__title" id="sheet-title">${esc(title)}</h2></div>
          <button class="iconbtn iconbtn--plain" type="button" data-action="close-sheet" data-fid="sheet-close" aria-label="关闭明细">${icon('x')}</button>
        </header>
        <div class="sheet__body">${body}</div>
        ${foot ? `<footer class="sheet__foot">${foot}</footer>` : ''}
      </aside>
    </div>`;
  }

  /* ---------------- 确认弹窗 ---------------- */
  function dialogText(dg) {
    if (dg.network) {
      const size = cidrSize(dg.target);
      return `屏蔽后，<code>${esc(dg.target)}</code> 整个网段的 IP 都不会出现在「正常流量」表格里${size ? '（' + esc(size) + '）' : ''}。实际连接不受影响，随时可以在屏蔽名单里解除。`;
    }
    return `屏蔽后，<code>${esc(dg.target)}</code> 不会出现在「正常流量」表格里；实际连接不受影响，可以随时在屏蔽名单里解除。`;
  }
  function dialogHtml(dg) {
    return `<div class="overlay overlay--center" data-overlay="dialog">
      <div class="scrim" data-action="cancel-dialog"></div>
      <div class="dialog glass glass--strong glass-edge" role="alertdialog" aria-modal="true" aria-labelledby="dlg-title" aria-describedby="dlg-desc">
        <div class="dialog__icon">${icon('shield')}</div>
        <h2 class="dialog__title" id="dlg-title">屏蔽 ${esc(dg.target)}？</h2>
        <p class="dialog__text" id="dlg-desc">${dialogText(dg)}</p>
        ${dg.error ? `<p class="field__error" role="alert">${icon('alert')}<span>${esc(dg.error)}</span></p>` : ''}
        <div class="dialog__actions">
          <button class="btn btn--plain" type="button" data-action="cancel-dialog" data-fid="dlg-cancel" data-autofocus${dg.busy ? ' disabled' : ''}>取消</button>
          <button class="btn btn--danger${dg.busy ? ' is-busy' : ''}" type="button" data-action="confirm-block" data-fid="dlg-confirm"${dg.busy ? ' disabled' : ''}>${dg.busy ? '屏蔽中…' : '屏蔽'}</button>
        </div>
      </div>
    </div>`;
  }

  function renderOverlay() {
    const root = $('#overlay-root');
    if (!root) return;
    const s = state.sheet, dg = state.dialog;
    if (!s && !dg) {
      root.innerHTML = '';
      updateInert();
      syncTitle();
      return;
    }
    const activeId = document.activeElement && document.activeElement.getAttribute ? document.activeElement.getAttribute('data-fid') : null;
    let html = '';
    if (s) html += sheetHtml(s, !!dg);
    if (dg) html += dialogHtml(dg);
    root.innerHTML = html;
    applyBars(root);
    updateRelativeTimes(root);
    updateInert();
    syncTitle();
    const scopeEl = dg ? root.querySelector('[data-overlay="dialog"]') : root.querySelector('[data-overlay="sheet"]');
    const focusTarget = scopeEl ? scopeEl.querySelector('[data-autofocus]') : null;
    const current = document.activeElement;
    const keep = activeId && scopeEl ? scopeEl.querySelector('[data-fid="' + (window.CSS && CSS.escape ? CSS.escape(activeId) : activeId) + '"]') : null;
    if (keep && !keep.disabled) { try { keep.focus({ preventScroll: true }); } catch (e) { keep.focus(); } }
    else if (focusTarget && (!current || !root.contains(current) || !scopeEl.contains(current))) {
      if (!focusTarget.disabled) { try { focusTarget.focus({ preventScroll: true }); } catch (e) { try { focusTarget.focus(); } catch (e2) { /* noop */ } } }
    }
  }

  function updateInert() {
    const modal = !!(state.sheet || state.dialog);
    const app = $('#app');
    const foot = $('#foot');
    if (app) app.inert = modal;
    if (foot) foot.inert = modal;
    const sheet = document.querySelector('.sheet');
    if (sheet) sheet.inert = !!state.dialog;
    document.body.style.overflow = modal ? 'hidden' : '';
    ['#view-traffic', '#view-blocked'].forEach((sel) => {
      const n = $(sel);
      if (n) { if (modal) n.setAttribute('aria-hidden', 'true'); else n.removeAttribute('aria-hidden'); }
    });
  }

  function openSheet(ip, opts) {
    const o = opts || {};
    if (state.sheet && state.sheet.ip === ip) return;
    closeMenu(false);
    closeAbout(false);
    state.lastFocus = document.activeElement;
    state.sheet = { ip: ip, data: null, error: null, loading: true, all: false, pushed: !!o.push };
    state.sheetAt = Date.now();
    if (o.push) pushUrl();
    renderOverlay();
    loadSheet(ip, false);
  }
  function closeSheet() {
    if (!state.sheet) return;
    const pushed = state.sheet.pushed;
    state.sheet = null;
    renderOverlay();
    if (pushed) history.back();
    else pushUrl({ replace: true });
    restoreFocus();
  }
  function restoreFocus() {
    const lf = state.lastFocus;
    state.lastFocus = null;
    if (lf && document.contains(lf) && !lf.closest('[inert]')) {
      try { lf.focus({ preventScroll: true }); return; } catch (e) { /* noop */ }
    }
    const cands = $$('#traffic-body .idbtn').filter((el) => el.offsetParent !== null);
    if (cands.length) { try { cands[0].focus({ preventScroll: true }); } catch (e) { /* noop */ } }
  }

  /* ---------------- 屏蔽 / 解封 ---------------- */
  function askBlock(target, from) {
    if (!target) return;
    closeMenu(false);
    if (from !== 'menu') state.lastFocus = document.activeElement;
    state.dialog = { target: target, network: target.indexOf('/') >= 0, busy: false, error: '', from: from || '' };
    renderOverlay();
  }
  function closeDialog() {
    if (!state.dialog) return;
    state.dialog = null;
    if (state.sheet) { renderOverlay(); return; }
    renderOverlay();
    restoreFocus();
  }
  async function confirmBlock() {
    const dg = state.dialog;
    if (!dg || dg.busy) return;
    dg.busy = true;
    dg.error = '';
    renderOverlay();
    try {
      await postBlock(dg.target, false);
      state.dialog = null;
      if (dg.from === 'form') { state.formValue = ''; state.formError = ''; }
      if (state.sheet) renderOverlay(); else { renderOverlay(); restoreFocus(); }
      toast('已屏蔽 ' + dg.target, { action: { label: '撤销', fn: () => doUnblock(dg.target, true) } });
      invalidateAndRefresh();
    } catch (e) {
      if (state.dialog) { state.dialog.busy = false; state.dialog.error = e.message || '操作失败'; renderOverlay(); }
      else toast('屏蔽失败：' + (e.message || '操作失败'), { type: 'danger' });
    }
  }
  async function doUnblock(target, isUndo) {
    try {
      await postBlock(target, true);
      toast((isUndo ? '已撤销屏蔽 ' : '已解除屏蔽 ') + target);
      invalidateAndRefresh();
    } catch (e) {
      toast('解除失败：' + (e.message || '操作失败'), { type: 'danger' });
    }
  }
  function submitBlockForm() {
    const input = $('#block-input');
    const raw = (input ? input.value : state.formValue || '').trim();
    state.formValue = raw;
    if (!raw) {
      state.formError = '请输入要屏蔽的 IP 或网段，如 1.2.3.4 或 1.2.3.0/24';
      renderBlockedPreserve();
      const el = $('#block-input');
      if (el) el.focus();
      return;
    }
    state.formError = '';
    askBlock(raw, 'form');
  }
  function renderBlockedPreserve() {
    preserveFocus(() => { if (state.view === 'blocked') renderBlocked(); });
  }

  /* ---------------- 行菜单 ---------------- */
  function openMenu(ip, btn) {
    if (state.menu && state.menu.ip === ip) { closeMenu(true); return; }
    closeAbout(false);
    state.lastFocus = btn || document.activeElement;
    state.menu = { ip: ip, at: (window.performance && performance.now ? performance.now() : Date.now()) };
    renderMenu();
    const menu = $('#menu');
    if (!menu) return;
    const r = btn.getBoundingClientRect();
    const mr = menu.getBoundingClientRect();
    let left = clamp(r.right - mr.width, 10, window.innerWidth - mr.width - 10);
    let top = r.bottom + 6;
    if (top + mr.height > window.innerHeight - 10) top = Math.max(10, r.top - mr.height - 6);
    menu.style.left = left + 'px';
    menu.style.top = top + 'px';
    $$('[data-action="menu"][data-ip="' + (window.CSS && CSS.escape ? CSS.escape(ip) : ip) + '"]').forEach((b) => b.setAttribute('aria-expanded', 'true'));
    const first = menu.querySelector('.menu__item:not([disabled])');
    if (first) { try { first.focus({ preventScroll: true }); } catch (e) { first.focus(); } }
  }
  function closeMenu(restoreFocusFlag) {
    if (!state.menu) return;
    const ip = state.menu.ip;
    state.menu = null;
    renderMenu();
    const btns = $$('[data-action="menu"][data-ip="' + (window.CSS && CSS.escape ? CSS.escape(ip) : ip) + '"]');
    btns.forEach((b) => b.setAttribute('aria-expanded', 'false'));
    const visible = btns.find((b) => b.offsetParent !== null) || btns[0];
    if (restoreFocusFlag) {
      if (visible) visible.focus();
      else restoreFocus();
    }
  }
  function menuHtml() {
    if (!state.menu) return '';
    const d = state.data;
    const r = d && d.rows ? d.rows.find((x) => x.full_ip === state.menu.ip) : null;
    if (!r) return '';
    const target = r.full_ip;
    const blockItem = r.can_block
      ? (r.blocked
        ? `<button class="menu__item" type="button" role="menuitem" data-action="unblock" data-target="${esc(target)}" data-from="menu">${icon('shieldOff')}解除屏蔽</button>`
        : `<button class="menu__item menu__item--danger" type="button" role="menuitem" data-action="block" data-target="${esc(target)}" data-from="menu">${icon('shield')}屏蔽此 IP</button>`)
      : `<button class="menu__item" type="button" role="menuitem" disabled>${icon('shield')}屏蔽此 IP</button><div class="menu__note">hy2 节点按端口汇总，不能单独屏蔽</div>`;
    return `<div class="menu glass glass--strong glass-edge" id="menu" role="menu" aria-label="${esc(target)} 的操作">
      <button class="menu__item" type="button" role="menuitem" data-action="open" data-ip="${esc(target)}" data-from="menu">${icon('activity')}查看访问明细</button>
      <button class="menu__item" type="button" role="menuitem" data-action="copy" data-copy="${esc(target)}">${icon('copy')}复制 IP</button>
      <div class="menu__sep" role="separator"></div>
      ${blockItem}
    </div>`;
  }
  function renderMenu() {
    const root = $('#popover-root');
    if (!root) return;
    const existing = $('#menu');
    if (!state.menu) { if (existing) existing.remove(); return; }
    const html = menuHtml();
    if (!html) { if (existing) existing.remove(); return; }
    if (existing) existing.outerHTML = html;
    else root.insertAdjacentHTML('beforeend', html);
  }

  /* ---------------- 说明气泡 ---------------- */
  function renderPopover() {
    const root = $('#popover-root');
    if (!root) return;
    const existing = $('#about-pop');
    if (!state.about) { if (existing) existing.remove(); return; }
    const d = blockedData() || state.data;
    const cfg = d && d.config;
    const ver = d && d.version ? d.version : '';
    const ports = d && d.scope ? d.scope.ports.join(', ') : '';
    const webPorts = d && d.scope ? d.scope.web_ports.join(', ') : '';
    const modeNames = { both: '进+出（双向）', out: '只算出站', max: '进和出取大', all: '三种口径都显示' };
    const cmds = [
      ['liuliang', '默认流量表格（终端）'],
      ['liuliang --wide', '宽表：运营商、具体时间'],
      ['liuliang --web', '只看网站访客'],
      ['liuliang --all', '包含被隐藏的记录'],
      ['liuliang --ip IP', '查看某个 IP 的访问明细'],
      ['liuliang --block IP', '屏蔽 IP / 网段（仅隐藏）'],
      ['liuliang --unblock IP', '解除屏蔽'],
      ['liuliang --billing', '设置服务商计费方式'],
      ['liuliang --small on|off', '隐藏 / 显示 800KB 以下小流量'],
      ['liuliang --doctor', '自检：排查看不到访客 IP']
    ];
    const html = `<div class="popover glass glass--strong glass-edge" id="about-pop" role="dialog" aria-labelledby="about-title" tabindex="-1">
      <div class="popover__head">
        <div><h2 class="popover__title" id="about-title">关于流量台</h2><div class="popover__sub">liuliang${ver ? ' v' + esc(ver) : ''} · 只监听本机 127.0.0.1</div></div>
        <button class="iconbtn iconbtn--plain" type="button" data-action="close-about" data-fid="about-close" aria-label="关闭说明">${icon('x')}</button>
      </div>
      <div class="about">
        <div>
          <div class="about__h">数据说明</div>
          <ul class="about__list">
            <li>和终端表格读同一份流量记录：后台每 60 秒采样一次，记录保留 8 天。</li>
            <li>只统计字节数、端口、域名和归属地，不保存上网内容；时间按北京时间（UTC+8）。</li>
            <li>屏蔽只在表格里隐藏，不拦截连接；实际连接不受影响。</li>
          </ul>
        </div>
        ${cfg ? `<div>
          <div class="about__h">当前配置</div>
          <div class="cfg">
            <div class="cfg__row"><span class="cfg__k">统计端口</span><span class="cfg__v mono">${esc(ports || '—')}</span></div>
            <div class="cfg__row"><span class="cfg__k">网站端口</span><span class="cfg__v mono">${esc(webPorts || '—')}</span></div>
            <div class="cfg__row"><span class="cfg__k">计费口径</span><span class="cfg__v">${esc(modeNames[cfg.billing] || esc(cfg.billing || '进+出'))}</span></div>
            <div class="cfg__row"><span class="cfg__k">每月重置日</span><span class="cfg__v">${esc(String(cfg.reset_day))} 号</span></div>
            <div class="cfg__row"><span class="cfg__k">小流量门槛</span><span class="cfg__v">${cfg.small_kb > 0 ? '低于 ' + esc(String(cfg.small_kb)) + ' KB 隐藏' : '不隐藏'}</span></div>
            <div class="cfg__row"><span class="cfg__k">屏蔽名单</span><span class="cfg__v">${esc(String((cfg.blocked || []).length))} 个</span></div>
          </div>
        </div>` : ''}
        <div>
          <div class="about__h">终端命令速查</div>
          <div class="cmds">${cmds.map((c) => `<div class="cmds__row"><code class="cmds__code">${esc(c[0])}</code><span class="cmds__desc">${esc(c[1])}</span></div>`).join('')}</div>
        </div>
        <div>
          <div class="about__h">在远程 VPS 上使用</div>
          <p class="about__p">面板只监听本机，不对外网开放。在 VPS 上运行 <b>liuliang --serve</b> 后，在自己电脑的终端里建一条 SSH 隧道：</p>
          <div class="about__tunnel">ssh -L 8787:127.0.0.1:8787 root@你的服务器IP</div>
          <p class="about__p">然后在自己电脑浏览器打开 http://127.0.0.1:8787 即可。</p>
        </div>
      </div>
    </div>`;
    if (existing) existing.outerHTML = html; else root.insertAdjacentHTML('beforeend', html);
    const pop = $('#about-pop');
    const btn = $('#btn-about');
    if (pop && btn) {
      if (window.matchMedia('(min-width: 900px)').matches) {
        const r = btn.getBoundingClientRect();
        const pr = pop.getBoundingClientRect();
        let left = clamp(r.right - pr.width, 12, window.innerWidth - pr.width - 12);
        let top = r.bottom + 10;
        if (top + pr.height > window.innerHeight - 12) top = Math.max(12, r.top - pr.height - 10);
        pop.style.left = left + 'px';
        pop.style.top = top + 'px';
      }
    }
    if (btn) btn.setAttribute('aria-expanded', state.about ? 'true' : 'false');
  }
  function toggleAbout() {
    state.about = !state.about;
    if (state.about) { closeMenu(false); renderPopover(); const pop = $('#about-pop'); if (pop) pop.focus({ preventScroll: true }); }
    else { renderPopover(); const btn = $('#btn-about'); if (btn) btn.focus(); }
  }
  function closeAbout(restore) {
    if (!state.about) return;
    state.about = false;
    renderPopover();
    if (restore) { const btn = $('#btn-about'); if (btn) btn.focus(); }
  }

  /* ==========================================================================
     事件
     ========================================================================== */
  document.addEventListener('click', (e) => {
    const nav = e.target.closest('[data-nav]');
    if (nav) { e.preventDefault(); navigate(nav.dataset.nav); return; }
    const actEl = e.target.closest('[data-action]');
    if (actEl) {
      const action = actEl.dataset.action;
      if (action === 'open') {
        const fromMenu = actEl.dataset.from === 'menu';
        const ip = actEl.dataset.ip;
        if (fromMenu) closeMenu(false);
        openSheet(ip, { push: true });
        return;
      }
      if (action === 'copy') { const inMenu = !!actEl.closest('#menu'); copyText(actEl.dataset.copy || ''); if (inMenu) closeMenu(true); return; }
      if (action === 'menu') { e.stopPropagation(); openMenu(actEl.dataset.ip, actEl); return; }
      if (action === 'refresh') { manualRefresh(); return; }
      if (action === 'retry') { state.error = null; state._overviewReq = null; state.loading = true; render(); loadOverview(state.scope); return; }
      if (action === 'about') { toggleAbout(); return; }
      if (action === 'close-about') { closeAbout(true); return; }
      if (action === 'scope') { const sc = actEl.dataset.scope; if (state.view !== 'traffic') { state.scope = sc; state.view = 'traffic'; pushUrl({ replace: true }); const c = state.cache[sc]; state.data = c ? c.data : null; state.loading = !c; render(); if (!c) loadOverview(sc); } else setScope(sc); return; }
      if (action === 'kind') { setKind(actEl.dataset.kind); return; }
      if (action === 'sort-col') { setSort(actEl.dataset.sort); return; }
      if (action === 'clear-search') { if (actEl.classList.contains('search__clear') || actEl.dataset.fid === 'clear-search-btn') { clearSearch(true); } else clearSearch(false); return; }
      if (action === 'reset-filters') { resetFilters(); return; }
      if (action === 'close-sheet') { closeSheet(); return; }
      if (action === 'sheet-retry') { if (state.sheet) loadSheet(state.sheet.ip, state.sheet.all); return; }
      if (action === 'sheet-all') { if (state.sheet) loadSheet(state.sheet.ip, true); return; }
      if (action === 'block') { askBlock(actEl.dataset.target, actEl.dataset.from); return; }
      if (action === 'unblock') {
        const from = actEl.dataset.from;
        if (from === 'menu') closeMenu(false);
        doUnblock(actEl.dataset.target, false);
        return;
      }
      if (action === 'cancel-dialog') { if (state.dialog && !state.dialog.busy) closeDialog(); return; }
      if (action === 'confirm-block') { confirmBlock(); return; }
      if (action === 'switch-blocked') { navigate('blocked'); return; }
      if (action === 'toast-act') {
        const id = parseInt(actEl.dataset.id, 10);
        const t = state.toasts.find((x) => x.id === id);
        if (t && t.action) { const fn = t.action.fn; dismissToast(id); fn(); }
        return;
      }
      return;
    }
    // 行点击（鼠标友好；键盘走行内按钮）
    const row = e.target.closest('tr.row');
    if (row && !e.target.closest('button, a, input, select, summary, details')) { openSheet(row.dataset.ip, { push: true }); return; }
    const card = e.target.closest('.card');
    if (card && !e.target.closest('button, a, input, select')) { openSheet(card.dataset.ip, { push: true }); return; }
    // 点外关闭浮层
    if (state.menu && !e.target.closest('#menu')) closeMenu(false);
    if (state.about && !e.target.closest('#about-pop') && !e.target.closest('#btn-about')) closeAbout(false);
  });

  document.addEventListener('input', (e) => {
    const t = e.target;
    if (t && t.id === 'search-input') {
      state.q = t.value;
      const clr = document.querySelector('.search__clear');
      if (clr) clr.hidden = !t.value;
      updateChipCounts();
      renderTrafficBody();
      return;
    }
    if (t && t.id === 'block-input') {
      state.formValue = t.value;
      if (state.formError) {
        state.formError = '';
        t.setAttribute('aria-invalid', 'false');
        t.setAttribute('aria-describedby', 'block-hint');
        const er = document.querySelector('#block-error');
        if (er) er.remove();
      }
    }
  });

  document.addEventListener('change', (e) => {
    const t = e.target;
    if (t && t.id === 'sort-select') { state.sort = t.value; state.sortDir = 'desc'; renderTrafficBody(); }
  });

  document.addEventListener('submit', (e) => {
    if (e.target && e.target.id === 'block-form') { e.preventDefault(); submitBlockForm(); }
  });

  document.addEventListener('keydown', (e) => {
    const key = e.key;
    const t = e.target;
    const inField = t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.tagName === 'SELECT' || t.isContentEditable);
    if (key === 'Escape') {
      if (state.dialog) { if (!state.dialog.busy) { e.preventDefault(); closeDialog(); } return; }
      if (state.sheet) { e.preventDefault(); closeSheet(); return; }
      if (state.menu) { e.preventDefault(); closeMenu(true); return; }
      if (state.about) { e.preventDefault(); closeAbout(true); return; }
      if (inField && t.id === 'search-input' && t.value) { e.preventDefault(); clearSearch(true); return; }
      return;
    }
    if (key === 'Tab') {
      const dlg = document.querySelector('.dialog');
      if (dlg) { trapTab(e, dlg); return; }
      const sheet = document.querySelector('.sheet');
      if (sheet) { trapTab(e, sheet); return; }
      return;
    }
    if (state.menu && ['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(key)) {
      const items = $$('.menu__item:not([disabled])', $('#menu'));
      if (!items.length) return;
      e.preventDefault();
      const cur = items.indexOf(document.activeElement);
      let next = 0;
      if (key === 'ArrowDown') next = (cur + 1) % items.length;
      else if (key === 'ArrowUp') next = (cur - 1 + items.length) % items.length;
      else if (key === 'End') next = items.length - 1;
      try { items[next].focus({ preventScroll: true }); } catch (e) { items[next].focus(); }
      return;
    }
    if (key === '/' && !inField && !state.sheet && !state.dialog) {
      const input = $('#search-input');
      if (input) { e.preventDefault(); input.focus(); input.select(); }
    }
  });

  function trapTab(e, container) {
    const items = $$('a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])', container)
      .filter((el) => el.offsetParent !== null || el === document.activeElement);
    if (!items.length) { e.preventDefault(); return; }
    const first = items[0], last = items[items.length - 1];
    const active = document.activeElement;
    if (e.shiftKey) {
      if (active === first || !container.contains(active)) { e.preventDefault(); last.focus(); }
    } else if (active === last || !container.contains(active)) {
      e.preventDefault(); first.focus();
    }
  }

  // 轻提示悬停 / 聚焦时暂停计时
  document.addEventListener('mouseover', (e) => {
    const el = e.target.closest && e.target.closest('.toast');
    if (!el) return;
    const t = state.toasts.find((x) => String(x.id) === el.dataset.toast);
    if (t && t.timer) { clearTimeout(t.timer); t.timer = null; }
  });
  document.addEventListener('mouseout', (e) => {
    const el = e.target.closest && e.target.closest('.toast');
    if (!el) return;
    if (e.relatedTarget && el.contains(e.relatedTarget)) return;
    const t = state.toasts.find((x) => String(x.id) === el.dataset.toast);
    if (t && !t.timer && !t.leaving) t.timer = setTimeout(() => dismissToast(t.id), 2400);
  });
  document.addEventListener('focusin', (e) => {
    const el = e.target.closest && e.target.closest('.toast');
    if (!el) return;
    const t = state.toasts.find((x) => String(x.id) === el.dataset.toast);
    if (t && t.timer) { clearTimeout(t.timer); t.timer = null; }
  });
  document.addEventListener('focusout', (e) => {
    // 延迟一拍再判断焦点落在哪里：鼠标按下时焦点可能先短暂落到 body 再进菜单，不能误关。
    setTimeout(() => {
      const a = document.activeElement;
      if (state.menu) {
        const menu = $('#menu');
        const onMenuBtn = a && a.closest && a.closest('[data-action="menu"]');
        if (menu && !onMenuBtn && !(a && menu.contains(a))) closeMenu(false);
      }
      if (state.about) {
        const pop = $('#about-pop');
        const onBtn = a && (a.id === 'btn-about' || (a.closest && a.closest('#btn-about')));
        if (pop && !onBtn && !(a && pop.contains(a))) closeAbout(false);
      }
    }, 0);
  });

  window.addEventListener('popstate', () => {
    const u = parseUrl();
    const changed = u.view !== state.view || u.scope !== state.scope;
    state.view = u.view;
    if (u.scope !== state.scope) {
      state.scope = u.scope; state.kind = 'all'; state.error = null;
      const c = state.cache[u.scope];
      state.data = c ? c.data : null;
      state.dataAt = c ? c.at : 0;
      state.loading = !c;
      if (!c) loadOverview(u.scope);
    }
    if (u.ip) {
      if (!state.sheet || state.sheet.ip !== u.ip) openSheet(u.ip, { push: false });
    } else if (state.sheet) {
      state.sheet = null;
      renderOverlay();
      restoreFocus();
    }
    if (changed) render();
  });

  window.addEventListener('resize', () => {
    if (state.menu) closeMenu(false);
    if (state.about) renderPopover();
  });
  window.addEventListener('scroll', () => {
    if (!state.menu) return;
    const nowMs = window.performance && performance.now ? performance.now() : Date.now();
    if (nowMs - state.menu.at > 250) closeMenu(false);   // 刚打开时的程序性滚动不误关
  }, true);

  /* ---------------- 定时：相对时间 / 自动刷新 ---------------- */
  function tick() {
    updateRelativeTimes(document);
    if (document.hidden || state.dialog || state.bgLoading) return;
    const staleMs = Date.now() - (state.dataAt || 0);
    if (state.view === 'traffic' && state.data && staleMs > 60000) {
      loadOverview(state.scope, { silent: true, quiet: true });
      if (state.sheet) loadSheet(state.sheet.ip, state.sheet.all, { silent: true });
    }
  }
  document.addEventListener('visibilitychange', () => { if (!document.hidden) tick(); });

  /* ---------------- 启动 ---------------- */
  function boot() {
    // 低端设备 / 省流量偏好：自动关掉毛玻璃，走实底降级
    try {
      const mem = navigator.deviceMemory, cpu = navigator.hardwareConcurrency;
      if ((typeof mem === 'number' && mem <= 2) || (typeof cpu === 'number' && cpu <= 2)) document.documentElement.setAttribute('data-fx', 'lite');
      if (new URLSearchParams(location.search).get('fx') === 'lite') document.documentElement.setAttribute('data-fx', 'lite');
    } catch (e) { /* noop */ }
    buildShell();
    const u = parseUrl();
    state.view = u.view;
    state.scope = u.scope;
    render();
    syncChrome();
    loadOverview(state.scope);
    if (u.ip) openSheet(u.ip, { push: false });
    setInterval(tick, 15000);
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();'''
# ==== WEBUI ASSETS END ====


def _web_make_server(port=WEB_DEFAULT_PORT, announce=False):
    """组装网页控制台的本地 HTTP 服务（只监听 127.0.0.1；远程 VPS 用 SSH 端口转发访问）。"""
    try:
        port = int(port)
    except (TypeError, ValueError):
        raise ValueError('端口要是 1–65535 之间的数字')
    if port < 1 or port > 65535:
        raise ValueError('端口要是 1–65535 之间的数字')
    import http.server
    import secrets
    import socketserver
    import urllib.parse
    load_config()  # 没装好或配置坏了，启动前就用大白话报错
    csrf = secrets.token_urlsafe(24)
    html = WEB_HTML.replace('{{CSRF}}', csrf).replace('{{VERSION}}', VERSION).encode('utf-8')
    css = WEB_CSS.encode('utf-8')
    js = WEB_JS.encode('utf-8')
    csp = ("default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
           "connect-src 'self'; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        server_version = 'liuliang'
        sys_version = ''

        def version_string(self):
            return 'liuliang/' + VERSION

        def log_message(self, fmt, *args):
            if announce:
                sys.stderr.write('[%s] %s\n' % (self.log_date_time_string(), fmt % args))

        def _host_ok(self):
            host = (self.headers.get('Host') or '').strip()
            try:
                name = (urllib.parse.urlsplit('//' + host).hostname or '').lower()
            except ValueError:
                return False
            return name in ('127.0.0.1', 'localhost', '::1')

        def _send(self, code, body, ctype, extra=None):
            if isinstance(body, str):
                body = body.encode('utf-8')
            self.send_response(code)
            self.send_header('Content-Type', ctype)
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.send_header('X-Content-Type-Options', 'nosniff')
            self.send_header('Referrer-Policy', 'no-referrer')
            self.send_header('X-Frame-Options', 'DENY')
            self.send_header('Cross-Origin-Resource-Policy', 'same-origin')
            self.send_header('Content-Security-Policy', csp)
            for key, val in (extra or {}).items():
                self.send_header(key, val)
            self.end_headers()
            if self.command != 'HEAD':
                try:
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        def _json(self, code, obj):
            self._send(code, json.dumps(obj, ensure_ascii=False).encode('utf-8'), 'application/json; charset=utf-8')

        def _query(self):
            parsed = urllib.parse.urlsplit(self.path)
            qs = urllib.parse.parse_qs(parsed.query)
            flag = lambda name: (qs.get(name) or ['0'])[0] in ('1', 'true', 'yes', 'on')
            return parsed.path, flag

        def do_GET(self):
            if not self._host_ok():
                return self._json(403, {'ok': False, 'error': '只允许通过 127.0.0.1 或 localhost 访问'})
            path, flag = self._query()
            try:
                if path in ('/', '/index.html'):
                    return self._send(200, html, 'text/html; charset=utf-8')
                if path == '/assets/app.css':
                    return self._send(200, css, 'text/css; charset=utf-8')
                if path == '/assets/app.js':
                    return self._send(200, js, 'text/javascript; charset=utf-8')
                if path == '/favicon.ico':
                    return self._send(204, b'', 'image/x-icon')
                if path == '/api/health':
                    return self._json(200, {'ok': True, 'version': VERSION})
                if path == '/api/overview':
                    data = web_overview(load_config(), web_only=flag('web'), show_all=flag('all'))
                    return self._json(200, data)
                if path.startswith('/api/ip/'):
                    ip = urllib.parse.unquote(path[len('/api/ip/'):])
                    data = web_ip_detail(ip, load_config(), show_all=flag('all'))
                    return self._json(200 if data.get('state') != 'invalid' else 400, data)
                return self._json(404, {'ok': False, 'error': '没有这个页面'})
            except PermissionError:
                return self._json(403, {'ok': False, 'error': '请使用 root 运行 liuliang --serve'})
            except (OSError, ValueError, RuntimeError, sqlite3.Error) as exc:
                return self._json(500, {'ok': False, 'error': str(exc)})

        def do_HEAD(self):
            return self.do_GET()

        def do_POST(self):
            if not self._host_ok():
                return self._json(403, {'ok': False, 'error': '只允许通过 127.0.0.1 或 localhost 访问'})
            path, _flag = self._query()
            token = self.headers.get('X-CSRF-Token') or ''
            if not secrets.compare_digest(token, csrf):
                return self._json(403, {'ok': False, 'error': '页面已过期，刷新后再试'})
            ctype = (self.headers.get('Content-Type') or '').split(';')[0].strip().lower()
            if ctype != 'application/json':
                return self._json(415, {'ok': False, 'error': '请求格式不对'})
            try:
                length = int(self.headers.get('Content-Length') or 0)
            except ValueError:
                length = 0
            if length <= 0 or length > 4096:
                return self._json(400, {'ok': False, 'error': '请求内容太大或为空'})
            try:
                body = json.loads(self.rfile.read(length).decode('utf-8'))
            except (ValueError, UnicodeDecodeError):
                return self._json(400, {'ok': False, 'error': '请求内容不是有效的 JSON'})
            if not isinstance(body, dict):
                return self._json(400, {'ok': False, 'error': '请求内容不对'})
            if path == '/api/block':
                try:
                    target, blocked = web_block_action(body.get('target'), unblock=bool(body.get('unblock')))
                except ValueError as exc:
                    return self._json(400, {'ok': False, 'error': str(exc)})
                except PermissionError:
                    return self._json(403, {'ok': False, 'error': '请使用 root 运行 liuliang --serve 才能修改屏蔽名单'})
                except (OSError, RuntimeError) as exc:
                    return self._json(500, {'ok': False, 'error': str(exc)})
                return self._json(200, {'ok': True, 'target': target, 'unblock': bool(body.get('unblock')), 'blocked': blocked})
            return self._json(404, {'ok': False, 'error': '没有这个操作'})

        def do_PUT(self):
            return self._json(405, {'ok': False, 'error': '只支持读取和屏蔽操作'})

        do_DELETE = do_PATCH = do_PUT

    class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    try:
        httpd = Server(('127.0.0.1', port), Handler)
    except OSError as exc:
        code = getattr(exc, 'errno', None)
        if code in (48, 98, 10048, 10013):
            raise RuntimeError('端口 %d 已被占用，换一个：liuliang --serve %d' % (port, port + 1))
        raise RuntimeError('启动网页控制台失败：%s' % exc)
    return httpd


def _web_serve(port=WEB_DEFAULT_PORT, announce=True):
    """启动网页控制台并一直运行，直到 Ctrl+C（端口、配置有问题时用大白话报错）。"""
    httpd = _web_make_server(port, announce=announce)
    real = httpd.server_address[1]
    url = 'http://127.0.0.1:%d' % real
    if announce:
        print('liuliang 网页控制台已启动（只监听本机，不对外网开放）')
        print('  本机打开:  ' + url)
        print('  远程 VPS:  在自己电脑上运行  ssh -L %d:127.0.0.1:%d root@你的服务器IP' % (real, real))
        print('             然后在自己电脑浏览器打开上面的地址；Ctrl+C 停止')
        sys.stdout.flush()
    try:
        httpd.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        if announce:
            print('\n已停止网页控制台')
    finally:
        httpd.server_close()
    return httpd


def serve(port=WEB_DEFAULT_PORT):
    return _web_serve(port, announce=True)


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        print('\n已取消', file=sys.stderr)
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.CalledProcessError) as exc:
        print('错误：'+str(exc), file=sys.stderr)
        if isinstance(exc, subprocess.CalledProcessError) and exc.stderr:
            print(exc.stderr, file=sys.stderr)
        sys.exit(1)
LIULIANG_PYTHON
python3 "$jobdir/liuliang.py" --install "$@"
