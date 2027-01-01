#!/bin/sh
# U60Pro新面孔 · 屏幕端「一键更新」桥  (v0.3.8.11：分块+断点续传下载)
#
# 为什么需要它：屏幕「关于本机」页最下面的「一键更新屏幕」按钮，是自定义 act
# （act:nfup:go / act:nfup:local）。官方/自编译屏幕程序都不认识这个 act，
# 但它会把点击连同 act 串写进 /tmp/u60pro-devui.log（"tap: click x,y page=... act=..."）。
# 本脚本盯着这份日志，一看到就真去执行更新，再把进度/结果「烙」回 sys.html。
#
# 流程（在线）：
#   1) 拉 latest.json（多源回退）→ 比版本号
#   2) 下载安装包（明文 tar.gz）→ 与清单 sha 比对
#   3) 校验：gzip -t / tar 解包 / 必需文件 / SHA256SUMS
#   4) 调包内 install.sh --update（无授权码，直接安装）
#   5) 重烙页面 → 显示新版本号
#
# 流程（本机）：从 /sdcard/Download 或 /data/local/tmp 里找最新的
#   U60Pro-newface-*.tar.gz / U60Pro新面孔-*.tar.gz，走同一套校验后安装
#
# 用法： sh screen-update.sh start|stop|status|bake|check|online|local
set -u
D=/data/plugins/u60pro-devui
PAGE="$D/ui/subpages/sys.html"
# ── 【低功耗联动 v0.4.6.2】息屏（背光=0）、无 USB 网卡，且 WiFi 侧「无客户端或连续无实际流量」──
# 原版只认「无任何 Station」，常连但整夜不用的设备会一直拦住休眠。
# 现改为逐 Station 累加 rx_bytes+tx_bytes 做差分：只用客户端自己的计数，
# 不受本机后台进程（datad / ping / DNS / 统计）流量污染。
# 连续时长仍由下方 nf_ws_tick 的 NFWS_SINCE + wifi_sleep_min 统一计时：
#   持续满足本条件满 wifi_sleep_min 分钟即休眠；一旦客户端出现真实流量立即重置计时。
# 任一条件读不到 / 命令缺失一律返回「非空闲」(1)，异常时保持原行为。
NF_TR_RATE=${NF_TR_RATE:-2048}   # 客户端总速率阈值（字节/秒），低于此视为无实际流量
NF_TR_LAST=0                     # 上次客户端累计字节
NF_TR_TS=0                       # 上次采样 unix 秒

nf_client_bytes() {   # 输出所有 wlan0~3 Station 的 rx+tx 字节总和；iw 不可用返回 1
    _nf_iw=/usr/sbin/iw
    [ -x "$_nf_iw" ] || _nf_iw=$(which iw 2>/dev/null)
    [ -n "$_nf_iw" ] || return 1
    { for _nf_w in wlan0 wlan1 wlan2 wlan3; do
          [ -d "/sys/class/net/$_nf_w" ] || continue
          "$_nf_iw" dev "$_nf_w" station dump 2>/dev/null
      done; } | grep -E '^[[:space:]]*(rx|tx) bytes:' | awk '{print $NF}' | {
        _s=0
        while read -r _n; do
            case "$_n" in ''|*[!0-9]*) ;; *) _s=$((_s + _n)) ;; esac
        done
        echo "$_s"
    }
}

nf_client_idle() {    # 0=无客户端或无实际流量；1=客户端有实际流量 / 无法判定
    _now=$(date +%s)
    _b=$(nf_client_bytes) || return 1
    [ -n "$_b" ] || return 1
    if [ "$NF_TR_TS" -le 0 ]; then    # 首轮只记基线，避免把历史累计量当成本轮流量
        NF_TR_LAST=$_b; NF_TR_TS=$_now
        [ "$_b" -eq 0 ] && return 0   # 本来就无客户端，可直接算空闲
        return 1
    fi
    _dt=$((_now - NF_TR_TS))
    [ "$_dt" -le 0 ] && return 1
    _delta=$((_b - NF_TR_LAST))
    NF_TR_LAST=$_b; NF_TR_TS=$_now
    [ "$_delta" -lt 0 ] && _delta=0   # 客户端断开导致累计值回落：按无新增流量处理
    [ "$((_delta / _dt))" -ge "$NF_TR_RATE" ] && return 1
    return 0
}

nf_idle() {
    _nf_b=$(cat /sys/class/leds/led:lcd/brightness 2>/dev/null | tr -dc '0-9')
    case "$_nf_b" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_nf_b" -eq 0 ] || return 1
    for _nf_n in rndis0 ecm0; do
        [ "$(cat "/sys/class/net/$_nf_n/carrier" 2>/dev/null)" = "1" ] && return 1
    done
    nf_client_idle
}

# ── 【休眠断网】按屏幕「省电 > WiFi 休眠」(devui.conf wifi_sleep_min 分钟) 执行 ──
# 屏幕程序只把这个值存进 devui.conf、从来没人执行；这里补上官方语义：
#   息屏且没有任何 WiFi/USB 客户端持续到设定分钟数 → 关 WiFi 总开关 + 关移动数据；
#   亮屏（背光>0）或 USB 网卡接入 → 立即恢复。
# 状态文件 /data/.nf-wifisleep 记录「哪些是我们关的」：只恢复自己关的，用户手动关的不碰。
# 放 /data 且不在 $D 里面：既扛「休眠中重启/断电」，也躲开 install.sh 更新时整目录切换把它删掉。
# 关闭/打开沿用屏幕程序与后台插件同一套接口：
#   WiFi  : uci wireless.zte_mbb.wifi_onoff(0/1) + uci commit wireless + ubus zwrt_wlan reload
#   数据  : ubus zwrt_data set_wwaniface {"enable":0/1,"source_module":"WEBUI","cid":1}
NFWS_STATE=/data/.nf-wifisleep
NFWS_SINCE=0
nf_sleep_min() {   # 分钟；没写按屏幕程序默认 30；0 = 从不休眠
    _nf_m=$(sed -n 's/^wifi_sleep_min=//p' "$D/devui.conf" 2>/dev/null | head -1 | tr -dc '0-9')
    [ -n "$_nf_m" ] || _nf_m=30
    echo "$_nf_m"
}
nf_wifi_cur() {    # WiFi 总开关当前值（1/0/空），兼容两代 uci 键名
    _nf_c=$(uci -q get wireless.zte_mbb.wifi_onoff 2>/dev/null)
    [ -n "$_nf_c" ] || _nf_c=$(uci -q get zte_mbb.wifi.wifi_onoff 2>/dev/null)
    echo "$_nf_c"
}
nf_wifi_set() {    # $1=1 开 / 0 关；reload 放后台，不挡 1 秒轮询
    if uci -q get wireless.zte_mbb.wifi_onoff >/dev/null 2>&1; then
        uci set wireless.zte_mbb.wifi_onoff=$1 2>/dev/null || return 1
        uci -q get wireless.zte_mbb.wifi_onoff_by_user >/dev/null 2>&1 \
            && uci set wireless.zte_mbb.wifi_onoff_by_user=$1 2>/dev/null
        _nf_cfg=wireless
    elif uci -q get zte_mbb.wifi.wifi_onoff >/dev/null 2>&1; then
        uci set zte_mbb.wifi.wifi_onoff=$1 2>/dev/null || return 1
        _nf_cfg=zte_mbb
    else
        return 1
    fi
    uci commit $_nf_cfg 2>/dev/null
    ( ubus call zwrt_wlan reload '{}' >/dev/null 2>&1 & )
    return 0
}
nf_data_cur() {    # 移动数据开关：1/0；get_wwaniface 读不出字段时按有无默认路由退化判断
    _nf_j=$(ubus -t 3 call zwrt_data get_wwaniface '{"source_module":"WEBUI","cid":1}' 2>/dev/null)
    _nf_d=$(printf '%s' "$_nf_j" | tr -d ' \t\r\n' | grep -o '"enable":[01]' | head -1 | tr -dc '01')
    if [ -z "$_nf_d" ]; then
        if ip route 2>/dev/null | grep -q '^default .*rmnet'; then _nf_d=1; else _nf_d=0; fi
    fi
    echo "$_nf_d"
}
nf_data_set() {    # $1=1 开 / 0 关
    ubus -t 10 call zwrt_data set_wwaniface "{\"enable\":$1,\"source_module\":\"WEBUI\",\"cid\":1}" >/dev/null 2>&1
}
nf_ws_wakecheck() {   # 0=该唤醒（亮屏 / USB 网卡接入）；背光读不到也按唤醒，不能一直睡着
    _nf_b=$(cat /sys/class/leds/led:lcd/brightness 2>/dev/null | tr -dc '0-9')
    case "$_nf_b" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_nf_b" -gt 0 ] && return 0
    for _nf_n in rndis0 ecm0; do
        [ "$(cat /sys/class/net/$_nf_n/carrier 2>/dev/null)" = "1" ] && return 0
    done
    return 1
}
nf_ws_keeponline() {   # 0=保持在线、不进休眠断网：插着充电器 / WiFi 中继已开启
    # 充电器判定同 guard.sh 的 plugged()：给外设供电（Type-C 作为 source）不算；
    # 直供电放电期间 usb/online 可能为 0，所以再看 charger_zte/present_mbb。
    _nf_pr=
    read -r _nf_pr 2>/dev/null < /sys/class/typec/port0/power_role
    case "$_nf_pr" in
        *'[source]'*) ;;
        *)
            _nf_c=0; read -r _nf_c 2>/dev/null < /sys/class/power_supply/usb/online
            [ "$_nf_c" = 1 ] && return 0
            _nf_c=0; read -r _nf_c 2>/dev/null < /sys/class/power_supply/charger_zte/present_mbb
            [ "$_nf_c" = 1 ] && return 0
            ;;
    esac
    # 中继开着（含在线 / 连接中 / 重连中 / 网页认证等待）：关 WiFi 会直接切断中继
    [ -f /data/plugins/u60-wifi-repeater/enabled ] && return 0
    return 1
}
nf_ws_enter() {    # 进休眠：关 WiFi + 关移动数据，记下「哪些是我们关的」
    _nf_w=$(nf_wifi_cur); _nf_wm=0
    if [ "$_nf_w" = "1" ]; then nf_wifi_set 0 && _nf_wm=1; fi
    _nf_d=$(nf_data_cur); _nf_dm=0
    if [ "$_nf_d" = "1" ]; then nf_data_set 0 && _nf_dm=1; fi
    if [ "$_nf_wm" = 1 ] || [ "$_nf_dm" = 1 ]; then
        printf 'NFWS_WIFI=%s\nNFWS_DATA=%s\n' "$_nf_wm" "$_nf_dm" > "$NFWS_STATE" 2>/dev/null
        _nf_iw=/usr/sbin/iw; [ -x "$_nf_iw" ] || _nf_iw=$(which iw 2>/dev/null)
        _nf_st=0
        if [ -n "$_nf_iw" ]; then
            for _nf_w in wlan0 wlan1 wlan2 wlan3; do
                [ -d "/sys/class/net/$_nf_w" ] || continue
                _nf_st=$((_nf_st + $("$_nf_iw" dev "$_nf_w" station dump 2>/dev/null | grep -c '^Station')))
            done
        fi
        [ "$_nf_st" -gt 0 ] && _nf_why="no-traffic(clients=$_nf_st)" || _nf_why="no-client"
        say "wifi-sleep: enter wifi=$_nf_wm data=$_nf_dm why=$_nf_why"
    else
        say "wifi-sleep: nothing to switch (wifi=${_nf_w:--} data=${_nf_d:--})"
    fi
    NFWS_SINCE=0
}
nf_ws_wake() {     # 唤醒：只恢复我们关掉的那部分
    _nf_ww=$(sed -n 's/^NFWS_WIFI=//p' "$NFWS_STATE" 2>/dev/null | tr -dc '01')
    _nf_dd=$(sed -n 's/^NFWS_DATA=//p' "$NFWS_STATE" 2>/dev/null | tr -dc '01')
    rm -f "$NFWS_STATE" 2>/dev/null
    [ "${_nf_ww:-0}" = 1 ] && nf_wifi_set 1
    [ "${_nf_dd:-0}" = 1 ] && nf_data_set 1
    NFWS_SINCE=0
    say "wifi-sleep: wake wifi=${_nf_ww:-0} data=${_nf_dd:-0}"
}
nf_ws_boot() {    # 开机/进程重启：上次休眠还没唤醒（断电/重启）就把 WiFi/数据还回去
    if [ -f "$NFWS_STATE" ]; then
        say "wifi-sleep: left-over state found, recover"
        nf_ws_wake
    fi
}
# 夜间深度省电开关（默认开启；/data/.nf-deepsleep-off 存在 = 已关闭）
# 断网时段（/data/.nf-deepsleep-win 里存 "开始时 结束时"，0-23；缺省 23 7）
#   - 仅时段内执行断网；到点（时段结束）自动恢复 WiFi/数据
#   - 起止相同 = 全天生效；起 > 止 视为跨零点（如 23 7）
# 关闭后 nf_ws_tick 不再自动断网（息屏也保持 WiFi / 移动数据在线）。
NFDEEP_OFF=/data/.nf-deepsleep-off
NFDEEP_WIN=/data/.nf-deepsleep-win
deepsleep_on() { [ -f "$NFDEEP_OFF" ] && return 1; return 0; }
nf_deep_win() {   # 输出 "开始 结束"（0-23）；文件缺失或内容非法回退 23 7
    _ds=23; _de=7
    if [ -f "$NFDEEP_WIN" ]; then
        read -r _s0 _e0 2>/dev/null < "$NFDEEP_WIN"
        case "${_s0:-}" in ''|*[!0-9]*) ;; *) [ "$_s0" -ge 0 ] && [ "$_s0" -le 23 ] && _ds=$_s0 ;; esac
        case "${_e0:-}" in ''|*[!0-9]*) ;; *) [ "$_e0" -ge 0 ] && [ "$_e0" -le 23 ] && _de=$_e0 ;; esac
    fi
    echo "$_ds $_de"
}
deep_window_on() {   # 0=当前处于断网时段内；1=不在时段内
    _dh=$(date +%H 2>/dev/null | tr -dc '0-9')
    _dh=${_dh#0}; [ -n "$_dh" ] || _dh=0
    set -- $(nf_deep_win); _ws=$1; _we=$2
    [ "$_ws" -eq "$_we" ] && return 0          # 起止相同 = 全天
    if [ "$_ws" -lt "$_we" ]; then
        [ "$_dh" -ge "$_ws" ] && [ "$_dh" -lt "$_we" ] && return 0 || return 1
    fi
    [ "$_dh" -ge "$_ws" ] || [ "$_dh" -lt "$_we" ]   # 跨零点
}
nf_deep_active() {   # 0=当前允许断网（开关开 + 在时段内）
    [ -f "$NFDEEP_OFF" ] && return 1
    deep_window_on
}
nf_ws_tick() {
    if [ -f "$NFWS_STATE" ]; then
        if nf_ws_wakecheck || ! nf_deep_active || nf_ws_keeponline; then nf_ws_wake; fi
        return 0
    fi
    if ! nf_deep_active; then NFWS_SINCE=0; return 0; fi
    if [ "${_idle_on:-0}" != 1 ]; then NFWS_SINCE=0; return 0; fi
    # 【不断网豁免】插着充电器 / WiFi 中继开着：不进休眠断网（屏幕照常自动息屏）
    if nf_ws_keeponline; then NFWS_SINCE=0; return 0; fi
    _nf_now=$(date +%s)
    # 首次进入空闲记起点；系统时间回拨（NTP 校时）时重记，避免永远等不到
    [ "${NFWS_SINCE:-0}" -gt 0 ] || NFWS_SINCE=$_nf_now
    [ "$NFWS_SINCE" -gt "$_nf_now" ] && NFWS_SINCE=$_nf_now
    _nf_lim=$(nf_sleep_min)
    if [ "$_nf_lim" -gt 0 ] && [ $((_nf_now - NFWS_SINCE)) -ge $((_nf_lim * 60)) ]; then
        nf_ws_enter
    fi
}

LOG=/tmp/u60pro-devui.log
PID=/tmp/u60pro-nfupd.pid
SELF=/tmp/u60pro-nfupd.sh
PLOG=/tmp/u60pro-nfupd.log
ST=/tmp/u60pro-nfupd.state
WORK=/tmp/nfupd
# 更新源（逗号分隔，按顺序回退）。与面板「在线安装 / 更新」同源。
# v0.3.8.16：分发站优先——跨境直连源站常被掐在 0.1MB 不动（实测），
#  当前服务器稳得多；源站 + 路由器本机地址保留作兜底，挂掉也能更新。
# v0.3.8.55 patch: 旧源全部下线，只保留当前服务器。
# 公开源（无需授权码）：GitHub 仓库源码归档 + jsDelivr 版本文件
NF_GH_OWNER_REPO="qqqmyj/m7k2p9x"
NF_GH_BRANCH="main"
NF_VERSION_URLS="https://cdn.jsdelivr.net/gh/${NF_GH_OWNER_REPO}@${NF_GH_BRANCH}/VERSION https://raw.githubusercontent.com/${NF_GH_OWNER_REPO}/${NF_GH_BRANCH}/VERSION https://fastly.jsdelivr.net/gh/${NF_GH_OWNER_REPO}@${NF_GH_BRANCH}/VERSION"
NF_ARCHIVE_URLS="https://codeload.github.com/${NF_GH_OWNER_REPO}/tar.gz/refs/heads/${NF_GH_BRANCH} https://gh-proxy.com/https://github.com/${NF_GH_OWNER_REPO}/archive/refs/heads/${NF_GH_BRANCH}.tar.gz https://cdn.gh-proxy.com/https://github.com/${NF_GH_OWNER_REPO}/archive/refs/heads/${NF_GH_BRANCH}.tar.gz"
SRC_LIST="${NFUPD_SRC:-http://192.168.0.1:8898}"
NF_PKG_FALLBACK_PASS="${NF_PKG_FALLBACK_PASS:-UaL0xT5X3guUNekWqvRhU7OQ0rVB}"

say() { echo "[$(date '+%F %T')] $*" >> "$PLOG" 2>/dev/null; }

# ── 状态存盘：供页面显示 / 防止重启后丢进度 ─────────────────────────────
st_set() {   # $1=阶段 $2=文案 $3=百分比(可空，老调用兼容)
    printf '%s\n%s\n%s\n' "$1" "$2" "${3:-}" > "$ST.$$" 2>/dev/null && mv -f "$ST.$$" "$ST" 2>/dev/null
}
st_phase() { sed -n '1p' "$ST" 2>/dev/null; }
st_msg()   { sed -n '2p' "$ST" 2>/dev/null; }
st_pct()   { sed -n '3p' "$ST" 2>/dev/null | tr -dc '0-9'; }
st_busy() {
    case "$(st_phase)" in
        dl|verify|install) return 0 ;;
    esac
    return 1
}

# ── 把状态烙进关于本机页（死文本，屏幕程序不认任何令牌也能显示）──────────
bake() {
    [ -f "$PAGE" ] || return 1
    _msg=$(st_msg); [ -n "${_msg:-}" ] || _msg="点下方按钮检查并更新屏幕程序"
    # 「最新」一栏 = max(远端清单版本, 本机已装版本)。
    # 只显示远端会有个坑：更新服务器上还是旧号（比如 8.4m）时，页面会写「当前 8.5 /
    # 最新 8.4m」，看着像装了个次新版；只显示本机又永远「已是最新」看不出版本推进。
    # 取两者较大值，语义就是「这台设备可用的最新版本」。
    _cur_v=$(cat "$D/VERSION" 2>/dev/null)
    _rmt_v=$(cat /tmp/u60pro-nfupd.remote 2>/dev/null)
    _last="$_cur_v"
    if [ -n "${_rmt_v:-}" ] && ver_newer "$_rmt_v" "${_cur_v:-}"; then _last="$_rmt_v"; fi
    [ -n "${_last:-}" ] || _last="--"
    _tmp="$PAGE.nfupd.$$"
    _card="/tmp/nfupd.card.$$"
    # 【v0.4.7.8】恢复出厂「二次确认」窗口判定：交给 shell 算，awk 里没有 systime()
    _frarm=0
    if [ -f "$FR_FLAG" ]; then
        _ft=$(cat "$FR_FLAG" 2>/dev/null)
        case "${_ft:-}" in ''|*[!0-9]*) _ft=0 ;; esac
        if [ "$_ft" -gt 0 ] && [ $(( $(date +%s) - _ft )) -le 30 ]; then _frarm=1; fi
    fi
    # 仅在下载 / 校验 / 安装阶段显示进度条（百分比来自状态文件第 3 行）。
    # 用内联 style 而非改 style.css：安装器对 v-nfupd.css 是「缺 .nfuprow 才追加」，
    # 老设备不会重铺 CSS；进度条跟着 bake() 烙进 sys.html，升级脚本即生效。
    _ph=$(st_phase)
    _prog=''
    case "$_ph" in
        dl|verify|install)
            _pv=$(st_pct)
            case "$_pv" in ''|*[!0-9]*) _pv=0 ;; esac
            [ "$_pv" -le 100 ] 2>/dev/null || _pv=0
            case "$_ph" in
                dl)      _plbl='下载安装包' ;;
                verify)  _plbl='解包校验安装包' ;;
                install) _plbl='安装套件（服务将重启）' ;;
            esac
            _prog='    <div class="nfupprog" id="nfupprog" style="margin:3px 0 0;overflow:hidden;">'
            _prog="$_prog<div style=\"overflow:hidden;font-size:9px;line-height:12px;\">"
            _prog="$_prog<span style=\"float:left;\">$_plbl</span>"
            _prog="$_prog<span style=\"float:right;font-weight:bold;\">${_pv}%</span>"
            _prog="$_prog</div>"
            _prog="$_prog<div style=\"margin-top:2px;height:5px;border-radius:3px;background:rgba(127,127,127,.25);overflow:hidden;\">"
            _prog="$_prog<div style=\"height:5px;width:${_pv}%;background:#2cc7b8;border-radius:3px;\"></div>"
            _prog="$_prog</div></div>"
            ;;
    esac
    # 整块重建「NFUPD-BEGIN … NFUPD-END」之间的卡片。
    # 不能用「按行替换内联标记」那套：标记与 HTML 同行时会把该行其余内容吃掉，
    # 真机上实测直接把「最新」行和两个按钮吞掉（页面只剩「当前」）。整块重建最稳。
    {
        printf '%s\n' '  <!--NFUPD-BEGIN-->'
        printf '%s\n' '  <div class="card abup" id="nfupcard">'
        printf '%s\n' '    <div class="k abt">屏幕更新</div>'
        printf '%s\n' '    <div class="nfuprow"><span class="k">当前</span><span class="v n" id="nfupnow">{{ABDEVUI}}</span></div>'
        printf '    <div class="nfuprow"><span class="k">最新</span><span class="v n" id="nfuplast">%s</span></div>\n' "$_last"
        printf '    <div class="nfupmsg" id="nfupmsg">%s</div>\n' "$_msg"
        [ -n "$_prog" ] && printf '%s\n' "$_prog"
        printf '%s\n' '    <div class="nfupbtns">'
        printf '%s\n' '      <a href="act:nfup:go" class="bsbtn abupd" id="nfupgo">一键更新</a>'
        printf '%s\n' '      <a href="act:nfup:local" class="bsbtn abupd ghost" id="nfuplc">本机更新</a>'
        printf '%s\n' '    </div>'
        printf '%s\n' '  </div>'
        printf '%s\n' '  <!--NFUPD-END-->'
        # 【v0.3.8.53】恢复出厂卡片：独立标记块，同样整块重写（保证全页只有一份）。
        # 若正处于「二次确认」窗口就不重写，否则每 20 秒的 bake 会把「再点一次」
        # 的提示冲回默认文案，用户永远点不成。
        printf '%s\n' '  <!--NFFR-BEGIN-->'
        if [ "$_frarm" != 1 ]; then
            printf '%s\n' '  <div class="card abfr" id="nffrcard">'
            printf '%s\n' '    <div class="k abt">恢复出厂设置</div>'
            printf '%s\n' '    <div class="abfrtip">清除全部设置与已安装的软件，设备将重启。此操作不可撤销，请提前备份。</div>'
            printf '%s\n' '    <div class="nfupbtns">'
            printf '%s\n' '      <a href="act:nfreset:confirm" class="bsbtn abfrc" id="nffrgo">恢复出厂设置</a>'
            printf '%s\n' '    </div>'
            printf '%s\n' '    <div class="nfupmsg" id="nffrmsg">点上方按钮进入二次确认</div>'
            printf '%s\n' '  </div>'
        fi
        printf '%s\n' '  <!--NFFR-END-->'
    } > "$_card"
    awk -v card="$_card" '
        /<!--NFUPD-BEGIN-->/ { inblk=1; while ((getline ln < card) > 0) print ln; close(card); next }
        /<!--NFUPD-END-->/   { inblk=0; next }
        /<!--NFFR-BEGIN-->/  { inblk=1; next }
        /<!--NFFR-END-->/    { inblk=0; next }
        { if (!inblk) print }
    ' "$PAGE" > "$_tmp" 2>/dev/null
    rm -f "$_card" 2>/dev/null
    if [ -s "$_tmp" ]; then
        # 内容没变就不覆盖：保持页面 mtime，避免每 20 秒触发屏幕重载页面而卡一下
        if cmp -s "$_tmp" "$PAGE" 2>/dev/null; then
            rm -f "$_tmp" 2>/dev/null
        else
            mv -f "$_tmp" "$PAGE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
        fi
    else
        rm -f "$_tmp" 2>/dev/null
    fi
}
ver_norm() { printf '%s' "$1" | tr -d ' \r\n\t' | sed 's/^[vV]//'; }
# 远程比本机新吗？（只比数字段，后缀字母忽略；不同则视为不同版本）
ver_newer() {
    _a=$(ver_norm "$1"); _b=$(ver_norm "$2")
    [ -z "$_a" ] && return 1
    [ "$_a" = "$_b" ] && return 1
    _an=$(printf '%s' "$_a" | sed 's/[^0-9.].*$//')
    _bn=$(printf '%s' "$_b" | sed 's/[^0-9.].*$//')
    [ -z "$_an" ] && return 1
    [ -z "$_bn" ] && return 0
    _i=1
    while [ $_i -le 4 ]; do
        _x=$(printf '%s' "$_an" | cut -d. -f$_i); [ -n "$_x" ] || _x=0
        _y=$(printf '%s' "$_bn" | cut -d. -f$_i); [ -n "$_y" ] || _y=0
        [ "$_x" -gt "$_y" ] 2>/dev/null && return 0
        [ "$_x" -lt "$_y" ] 2>/dev/null && return 1
        _i=$((_i+1))
    done
    return 1
}

# JSON 取字段（单行/多行都能取，只认字符串与数字）
jget() {
    tr -d '\n\r' < "$1" 2>/dev/null | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1
}
jgetn() {
    tr -d '\n\r' < "$1" 2>/dev/null | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n1
}

# 无授权码：下载不再需要签名，直接用明文链接。
nf_dl_url() {   # $1=基址 $2=文件名
    printf '%s/%s' "$1" "$2"
}

# ── 安装包解包：明文 .tar.gz 与加密 .nfenc 都支持 ─────────────────────────
# 加密包格式："NFENC1\n" + AES-256-CBC(PBKDF2/HMAC-SHA256,10000 轮) 密文。
# 口令只写在本机已装的 install.sh（NF_PKG_PASS）里，所以包离了这台设备的安装器
# 就打不开；解开后仍是标准 tarball，继续走 gzip/tar/SHA256SUMS 三段校验。
unpack_pkg() {   # $1=包路径 $2=目标目录
    _pk="$1"; _dst="$2"
    rm -rf "$_dst"; mkdir -p "$_dst" || return 1
    if head -c 16 "$_pk" 2>/dev/null | grep -q 'NFENC1'; then
        _pw=""
        for _pf in "$D/install.sh" /data/plugins/u60pro-devui/install.sh; do
            [ -f "$_pf" ] || continue
            _pw=$(sed -n "s/^NF_PKG_PASS='\([^']*\)'.*/\1/p" "$_pf" 2>/dev/null | head -n1)
            [ -n "${_pw:-}" ] && break
        done
        # 【v0.3.8.8 修复】老设备的 install.sh（v0.3.8.8 之前所有版本）里并没有
        # NF_PKG_PASS 这一行，只看本机安装器就会误报「没有口令」而拒绝安装。
        # 这里保留本机口令为首选，再回落到当前发布口令，任一能解开即可。
        _ok=0
        for _try in "${_pw:-}" "${NF_PKG_FALLBACK_PASS:-}"; do
            [ -n "$_try" ] || continue
            # 头部 'NFENC1\n' 占 7 字节，密文从第 8 字节起
            tail -c +8 "$_pk" \
                | openssl enc -d -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 \
                          -pass "pass:$_try" 2>/dev/null \
                | tar -xzf - -C "$_dst" 2>/dev/null && { _ok=1; break; }
            rm -rf "$_dst"; mkdir -p "$_dst"
        done
        [ "$_ok" = 1 ] || { st_set err "加密包无法解开（本机安装器没有口令，或包已损坏）"; return 1; }
    else
        tar -xzf "$_pk" -C "$_dst" 2>/dev/null || return 1
    fi
    _top=$(ls "$_dst" 2>/dev/null | head -n1)
    if [ -n "${_top:-}" ] && [ -d "$_dst/$_top" ] && [ ! -f "$_dst/install.sh" ]; then
        mv "$_dst/$_top"/* "$_dst"/ 2>/dev/null
        rmdir "$_dst/$_top" 2>/dev/null
    fi
    [ -f "$_dst/install.sh" ] && [ -d "$_dst/plugin" ]
}

pkg_check() {   # $1=解包后的目录
    _d="$1"
    [ -f "$_d/install.sh" ] || { st_set err "包不完整（缺 install.sh）"; return 1; }
    [ -d "$_d/plugin" ] || { st_set err "包不完整（缺 plugin/）"; return 1; }
    # 存在性用 -f 就够：tar 包里的执行位不一定带（不同打包工具/网盘下载都可能丢），
    # 判 -x 会把「包明明是好的」误判成坏包（真机踩过，面板同款问题）。
    # v0.3.8.16：屏幕程序改为「可选」。精准增量包按设计不含 plugin/u60pro-devui
    # （装了会让安装器认定二进制不同而触发整装、覆盖 UI），这里若强求存在，
    # 增量包一律被拒成「包不完整（缺屏幕程序）」。是否整装/增量由 install.sh 内部判定。
    if [ ! -f "$_d/plugin/u60pro-devui" ]; then
        # 没有屏幕程序 => 必须是增量包形态：至少有 UI 与面板主体，否则才是真残缺
        if [ ! -d "$_d/plugin/ui" ] && [ ! -d "$_d/plugin/tools" ]; then
            st_set err "包不完整（既无屏幕程序也无 UI/工具目录）"; return 1
        fi
        say "pkg_check: 无屏幕程序（增量包形态），跳过二进制校验"
    fi
    st_set verify "正在校验安装包内容…" 72; bake
    if [ -f "$_d/SHA256SUMS" ]; then
        ( cd "$_d" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ) || {
            st_set err "内容校验失败（SHA256SUMS 不匹配）"; return 1; }
    fi
    return 0
}

# 从下载目录里挑要装的包
#   · 版本高的优先；
#   · 同名版本时取修改时间最新的 —— 以前只比版本号，同版本时按通配符顺序取，
#     会把用户目录里的旧包装进去，表现为「页面反而退回旧版」，真机踩过。
pick_local() {
    _best=""; _bv=""; _bt=0
    for _f in /sdcard/Download/U60Pro-newface-*.tar.gz /sdcard/Download/U60Pro-newface-*.nfenc \
              /sdcard/Download/U60Pro新面孔-*.tar.gz /sdcard/Download/U60Pro新面孔-*.nfenc \
              /data/local/tmp/U60Pro-newface-*.tar.gz /data/local/tmp/U60Pro-newface-*.nfenc \
              /data/local/tmp/U60Pro新面孔-*.tar.gz /data/local/tmp/U60Pro新面孔-*.nfenc; do
        [ -f "$_f" ] || continue
        _v=$(basename "$_f" | sed -n 's/.*-\([vV][0-9][0-9.]*[a-z0-9]*\)\.\(tar\.gz\|nfenc\)$/\1/p')
        [ -n "${_v:-}" ] || continue
        _t=$(stat -c %Y "$_f" 2>/dev/null || echo 0)
        if [ -z "$_bv" ]; then
            _bv="$_v"; _best="$_f"; _bt="$_t"
        elif ver_newer "$_v" "$_bv"; then
            _bv="$_v"; _best="$_f"; _bt="$_t"
        elif [ "$_v" = "$_bv" ] && [ "$_t" -gt "$_bt" ] 2>/dev/null; then
            _bv="$_v"; _best="$_f"; _bt="$_t"
        fi
    done
    [ -n "$_best" ] && printf '%s' "$_best"
}

do_install() {   # $1=解包后的目录
    _d="$1"
    st_set install "正在安装…" 80
    bake
    say "install from $_d"
    _log=/tmp/nfupd-install.log
    : > "$_log"
    # 后台盯 install.log 的里程碑，让屏幕在安装/服务重启期间也有真实进度
    ( _it0=$(date +%s); _iq=80
      while :; do
          sleep 4
          [ -f "$_log" ] || break
          grep -q -e 'INSTALL-OK' -e 'INSTALL-WARN' -e 'FATAL' "$_log" 2>/dev/null && break
          _np=80
          grep -q -e 'PANEL-TARGET' -e 'PANEL-DB' "$_log" 2>/dev/null && _np=84
          grep -q -e 'NFPLUG-INSTALL' -e 'NFPLUG-OK' "$_log" 2>/dev/null && _np=88
          grep -q -e 'PKG-BINARY-OK' -e 'BACKUP-OK' -e 'KEEP-BINARY' -e 'SCREEN-OK' "$_log" 2>/dev/null && _np=92
          grep -q -e 'TOOLS-OK' -e 'RCLOCAL-OK' -e 'PANEL-OK' -e 'NETOPT-OK' "$_log" 2>/dev/null && _np=96
          [ $(( $(date +%s) - _it0 )) -ge 180 ] && [ "$_np" -lt 97 ] && _np=97
          if [ "$_np" -gt "$_iq" ]; then
              st_set install "正在安装… 已等待 $(( $(date +%s) - _it0 )) 秒" "$_np"; bake
              _iq=$_np
          fi
      done
    ) >/dev/null 2>&1 </dev/null &
    _ipid=$!
    ( cd "$_d" && sh install.sh --update > "$_log" 2>&1 )
    kill "$_ipid" 2>/dev/null
    # 结论判定（无授权码版本）：
    #   · install.sh 出 INSTALL-OK       → 完全成功
    #   · INSTALL-WARN 或 WARN: 屏幕程序仍未运行 → 文件已装好，只差屏幕重启
    #   · 其它视为失败
    if grep -q 'INSTALL-OK' "$_log" 2>/dev/null; then
        _nv=$(cat "$D/VERSION" 2>/dev/null)
        st_set ok "已更新到 ${_nv:-新版本}"
        say "install ok -> $_nv"
        return 0
    fi
    if ! grep -q 'FATAL' "$_log" 2>/dev/null && grep -q -e 'INSTALL-WARN' -e 'WARN:' "$_log" 2>/dev/null; then
        _nv=$(cat "$D/VERSION" 2>/dev/null)
        st_set ok "已更新到 ${_nv:-新版本}（屏幕程序需重启后生效）"
        say "install done with WARN -> $_nv"
        return 0
    fi
    _why=$(grep -m1 -e 'FATAL' "$_log" 2>/dev/null | cut -c1-60)
    st_set err "安装失败：${_why:-见设备日志}"
    say "install fail: $_why"
    return 1
}

# ── 分块 + 断点续传下载（v0.3.8.10）─────────────────────────────────────
# 为什么不用整包单连接：联通/电信等移动网络会在跨境明文 HTTP 长连接中途掐断
# （服务器日志实测大量「200 只吐 5MB / 9.8MB 就结束」），设备端表现为下到 92%
# 卡死后 curl rc=28。整包 + 失败从 0 重来，在这种网络下永远下不完。
# 这里改成 512KB 一段的 Range 请求：单段失败重试 8 次，连续失败自动缩块到 32KB，
# 已下部分保留续传（再点一次就是接着下，不是从头来），下完由调用方做 SHA256。
dl_chunked() {   # $1=url $2=out $3=total(可空) $4=文案前缀(可空)
    _u=$1; _o=$2; _t=${3:-0}; _tag=${4:-正在下载}
    case "$_t" in ''|*[!0-9]*) _t=0 ;; esac
    if [ "$_t" -le 0 ]; then
        _h=$(curl -skSLI -m 20 "$_u" 2>/dev/null | tr -d '\r' \
             | awk 'tolower($1)=="content-length:"{print $2}' | tail -1)
        case "$_h" in ''|*[!0-9]*) _h=0 ;; esac
        _t=$_h
    fi
    # codeload / gh-proxy 现用 chunked 传输，HEAD 不返回 Content-Length，
    # 且忽略 Range 直接回整包 —— 因此实际基本都走下面这条「未知总长」分支。
    # 【v0.4.7.8 修复】以前这里是同步 curl -m 240 × 3 次：一次阻塞 4 分钟，
    # 期间只烙一次「正在下载 x…」，屏幕上一直不动，买家以为卡死；三源轮完
    # 最长 36 分钟。现改为后台 curl + 每 2 秒轮询已收字节，实时烙百分比与
    # 已收 MB；单次超时降到 100 秒、每源最多 2 次，卡住可明确提示并换源。
    if [ "$_t" -le 0 ]; then
        _ref=${NF_PKG_SIZE_REF:-14000000}
        _try=0
        while [ "$_try" -lt 2 ]; do
            _try=$((_try + 1))
            rm -f "$_o" "$_o.rc"
            st_set dl "$_tag… 连接源 ${_try}/2" 1; bake
            ( curl -skSL --connect-timeout 10 -m 100 -o "$_o" "$_u" 2>/dev/null; echo $? > "$_o.rc" ) >/dev/null 2>&1 </dev/null &
            _t0=$(date +%s); _lastbake=$_t0; _lastsz=0; _stall=0; _q=5
            while :; do
                sleep 2
                _sz=$(stat -c %s "$_o" 2>/dev/null || echo 0)
                case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
                _pct=$((_sz * 58 / _ref))
                [ "$_pct" -gt 58 ] && _pct=58
                [ "$_pct" -lt 1 ] && _pct=1
                _mb=$((_sz / 1048576)).$(( (_sz % 1048576) * 10 / 1048576 ))
                if [ "$_sz" -le "$_lastsz" ]; then _stall=$((_stall + 2)); else _stall=0; fi
                _lastsz=$_sz
                _warn=''
                if [ "$_stall" -ge 30 ] && [ "$_sz" -lt 100000 ]; then
                    _warn='（源响应慢，超时后自动换源）'
                fi
                _now=$(date +%s)
                if [ "$_pct" -ge "$_q" ] || [ $((_now - _lastbake)) -ge 8 ] || [ -n "$_warn" ]; then
                    st_set dl "$_tag… ${_pct}%（已收 ${_mb}MB）$_warn" "$_pct"; bake
                    _q=$((_pct + 5)); _lastbake=$_now
                fi
                [ -f "$_o.rc" ] && break
                [ $((_now - _t0)) -ge 105 ] && break
            done
            [ -f "$_o.rc" ] && _rc=$(cat "$_o.rc" 2>/dev/null) || _rc=28
            _sz=$(stat -c %s "$_o" 2>/dev/null || echo 0)
            case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
            if [ "$_rc" = "0" ] && [ "$_sz" -gt 100000 ] && gzip -t "$_o" 2>/dev/null; then
                st_set dl "$_tag 完成（$((_sz / 1048576)).$(( (_sz % 1048576) * 10 / 1048576 ))MB）" 60; bake
                return 0
            fi
            say "dl_chunked: try $_try rc=${_rc:-?} size=$_sz url=$_u"
            rm -f "$_o" "$_o.rc"
            [ "$_try" -lt 2 ] && sleep 1
        done
        return 7
    fi
    # 已知总长：512KB 分段 Range 续传，每 10% 烙一次百分比
    _seg=524288
    _have=$(stat -c %s "$_o" 2>/dev/null || echo 0)
    case "$_have" in ''|*[!0-9]*) _have=0 ;; esac
    if [ "$_have" -gt "$_t" ]; then rm -f "$_o"; _have=0; fi
    _q=10
    while [ "$_have" -lt "$_t" ]; do
        _end=$((_have + _seg - 1))
        [ "$_end" -ge "$_t" ] && _end=$((_t - 1))
        _want=$((_end - _have + 1))
        _try=0; _ok=0
        while [ "$_try" -lt 8 ]; do
            _try=$((_try + 1))
            rm -f "$_o.part"
            curl -skSL --connect-timeout 10 -m 90 -r "$_have-$_end" \
                 -o "$_o.part" "$_u" 2>/dev/null
            _ps=$(stat -c %s "$_o.part" 2>/dev/null || echo 0)
            case "$_ps" in ''|*[!0-9]*) _ps=0 ;; esac
            if [ "$_ps" = "$_want" ]; then _ok=1; break; fi
            # 服务器忽略 Range 且从 0 开始：直接落整包，交给下面的长度校验
            if [ "$_have" = "0" ] && [ "$_ps" = "$_t" ]; then
                mv -f "$_o.part" "$_o"; _have=$_t; _ok=1; break
            fi
            if [ "$_try" -ge 2 ] && [ "$_seg" -gt 32768 ]; then
                _seg=$((_seg / 2)); [ "$_seg" -lt 32768 ] && _seg=32768
                _end=$((_have + _seg - 1)); [ "$_end" -ge "$_t" ] && _end=$((_t - 1))
                _want=$((_end - _have + 1))
            fi
            if [ "$_try" -gt 3 ]; then sleep 2; else sleep 1; fi
        done
        [ "$_ok" = "1" ] || { rm -f "$_o.part"; return 7; }
        if [ -f "$_o.part" ]; then
            cat "$_o.part" >> "$_o" 2>/dev/null || { rm -f "$_o.part"; return 7; }
            rm -f "$_o.part"
        fi
        _have=$(stat -c %s "$_o" 2>/dev/null || echo 0)
        case "$_have" in ''|*[!0-9]*) _have=0 ;; esac
        _pct=$((_have * 58 / _t))
        [ "$_pct" -gt 58 ] && _pct=58
        if [ "$_pct" -ge "$_q" ]; then
            st_set dl "$_tag ${_pct}%（$((_have / 1048576)).$(( (_have % 1048576) * 10 / 1048576 ))MB / $((_t / 1048576))MB）" "$_pct"
            bake
            _q=$((_pct + 10))
        fi
    done
    st_set dl "$_tag 完成（$((_t / 1048576))MB）" 60; bake
    return 0
}

online_update() {
    if st_busy; then say "busy"; return 0; fi
    rm -rf "$WORK"; mkdir -p "$WORK" || { st_set err "临时目录不可写"; bake; return 1; }
    st_set dl "正在检查更新…" 2; bake
    # 1) 取远端版本号（公开源，无需授权）
    # 【多源汇总取最高】各源缓存节奏不同（jsDelivr 的 @main 分支缓存最长 12h），只认第一个
    # 成功的源会在它滞后时误报「已是最新」。这里每个源都查，取版本号最大的那个。
    _rv=""
    for _u in $NF_VERSION_URLS; do
        _v=$(curl -skL --connect-timeout 10 --max-time 25 "$_u?t=$(date +%s)" 2>/dev/null | head -c 64 | tr -d ' \r\n\t')
        case "${_v:-}" in
            v[0-9]*)
                if [ -z "$_rv" ] || ver_newer "$_v" "$_rv"; then _rv="$_v"; fi
                ;;
        esac
    done
    if [ -z "${_rv:-}" ]; then
        st_set err "连不上公开更新源，请检查网络"; bake; return 1
    fi
    printf '%s' "$_rv" > /tmp/u60pro-nfupd.remote 2>/dev/null
    _cur=$(cat "$D/VERSION" 2>/dev/null); [ -n "${_cur:-}" ] || _cur="--"
    if ! ver_newer "$_rv" "$_cur"; then
        st_set ok "已是最新版本（$_cur）"; bake; return 0
    fi
    st_set dl "正在下载 $_rv…" 3; bake
    rm -f "$WORK/pkg"
    # 2) 从公开归档地址下载（多源回退，分块续传）
    _dlrc=1
    for _u in $NF_ARCHIVE_URLS; do
        rm -f "$WORK/pkg"
        dl_chunked "$_u" "$WORK/pkg" "" "正在下载 $_rv"
        _dlrc=$?
        _sz=$(stat -c %s "$WORK/pkg" 2>/dev/null || echo 0)
        if [ "$_dlrc" = "0" ] && [ "$_sz" -gt 100000 ]; then break; fi
    done
    _sz=$(stat -c %s "$WORK/pkg" 2>/dev/null || echo 0)
    if [ "$_sz" -lt 100000 ]; then
        st_set err "下载失败（已收 ${_sz} 字节），请检查网络后重试"; bake; return 1
    fi
    st_set verify "正在解包…" 65; bake
    if ! unpack_pkg "$WORK/pkg" "$WORK/stage"; then
        st_set err "安装包无法解开（包损坏或格式不对）"; bake; return 1
    fi
    pkg_check "$WORK/stage" || { bake; return 1; }
    do_install "$WORK/stage"
    _rc=$?
    rm -rf "$WORK"
    bake
    return $_rc
}

local_update() {
    if st_busy; then say "busy"; return 0; fi
    _f=$(pick_local)
    if [ -z "${_f:-}" ]; then
        st_set err "本机下载目录里没有安装包（U60Pro-newface-*.tar.gz）"; bake; return 1
    fi
    say "pick local: $_f size=$(stat -c %s "$_f" 2>/dev/null || echo 0) mtime=$(date -r "$_f" '+%F %T' 2>/dev/null || echo -)"
    st_set verify "正在解包 $(basename "$_f")…" 65; bake
    rm -rf "$WORK"; mkdir -p "$WORK"
    if ! unpack_pkg "$_f" "$WORK/stage"; then
        st_set err "安装包无法解开（包损坏或格式不对）"; bake; return 1
    fi
    pkg_check "$WORK/stage" || { bake; return 1; }
    do_install "$WORK/stage"
    _rc=$?
    rm -rf "$WORK"
    bake
    return $_rc
}

# ── 恢复出厂设置（v0.3.8.53）────────────────────────────────────────────
# 屏幕程序不认任何自定义 act，点击只会被写进 /tmp/u60pro-devui.log，
# 所以和「一键更新」一样由本脚本监听日志来真正执行。
# 二次确认：第一次点 -> 只把卡片文案换成「再点一次」并记下时间戳；
#           30 秒内再点一次才执行，超时自动撤销。避免误触把设备清了。
FR_FLAG=/tmp/u60pro-nfreset.arm
fr_bake() {   # $1=提示文案 $2=按钮文字
    [ -f "$PAGE" ] || return 1
    _tmp="$PAGE.nffr.$$"
    awk -v msg="$1" -v btn="$2" '
        /id="nffrmsg"/ {
            sub(/>[^<]*</, ">" msg "<")
        }
        /id="nffrgo"/ {
            sub(/>[^<]*</, ">" btn "<")
        }
        { print }
    ' "$PAGE" > "$_tmp" 2>/dev/null
    [ -s "$_tmp" ] && mv -f "$_tmp" "$PAGE" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
}

factory_reset_click() {
    _now=$(date +%s)
    _arm=0
    if [ -f "$FR_FLAG" ]; then
        _t=$(cat "$FR_FLAG" 2>/dev/null)
        case "${_t:-}" in ''|*[!0-9]*) _t=0 ;; esac
        # 30 秒有效窗口
        if [ "$_t" -gt 0 ] && [ $(( _now - _t )) -le 30 ]; then _arm=1; fi
    fi
    if [ "$_arm" != "1" ]; then
        printf '%s' "$_now" > "$FR_FLAG" 2>/dev/null
        fr_bake "⚠ 再点一次确认恢复出厂，30 秒内有效" "确认恢复出厂"
        say "factory: armed"
        return 0
    fi
    rm -f "$FR_FLAG" 2>/dev/null
    say "factory: CONFIRMED, wiping"
    fr_bake "正在清除数据并重启，请勿断电…" "正在恢复…"
    # 先把界面刷出来再动手
    sync
    # 停掉自己的守护，避免清理过程中被它再拉起
    [ -f "$PID" ] && kill "$(cat "$PID" 2>/dev/null)" 2>/dev/null
    # 标准 OpenWrt 恢复出厂：擦除 overlay 并重启
    # -y 免交互；-r 立即重启
    if command -v firstboot >/dev/null 2>&1; then
        ( sleep 2; firstboot -y -r ) >/dev/null 2>&1 &
    else
        ( sleep 2; jffs2reset -y -r ) >/dev/null 2>&1 &
    fi
    return 0
}

# ── 重启至 OpenWrt（原厂系统 → /data/openwrt-custom 的 OpenWrt）──────────────
# 长按电源菜单里的「重启至 OpenWrt」按钮 href=act:owrt:go；屏幕程序只把点击写进
# /tmp/u60pro-devui.log，由本脚本监听到后执行（与 openwrt-Mu5250 的
# `u60-bootctl persistent && reboot` 等价）。没装 OpenWrt 时（找不到 bootctl）只记日志，不动设备。
OWRT_CTL=/data/openwrt-custom/bin/u60-bootctl
OWRT_BASE=/data/openwrt-custom
owrt_switch() {
    if [ ! -x "$OWRT_CTL" ]; then
        say "owrt: $OWRT_CTL not found, skip"
        return 0
    fi
    say "owrt: persistent + reboot"
    if ! "$OWRT_CTL" persistent >> "$PLOG" 2>&1; then
        # 与 native-screen stock_hook.c 的兜底一致：bootctl 异常时直接写状态文件
        rm -f "$OWRT_BASE/DISABLE" "$OWRT_BASE/state/poweroff_charger_once" 2>/dev/null
        mkdir -p "$OWRT_BASE/state" 2>/dev/null
        echo 0 > "$OWRT_BASE/state/boot_fail_count" 2>/dev/null
        echo persistent > "$OWRT_BASE/state/boot_mode" 2>/dev/null
        say "owrt: bootctl failed, wrote state directly"
    fi
    sync
    ( sleep 1; /sbin/reboot 2>/dev/null || reboot 2>/dev/null || /sbin/reboot -f ) >/dev/null 2>&1 &
}

# ── 菜单按钮按需显示 ──────────────────────────────────────────────────────
# 没装 OpenWrt（/data/openwrt-custom/bin/u60-bootctl 不存在/不可执行）时，长按电源菜单
# 里不显示「重启至 OpenWrt」整行，避免点了毫无反应被当成按钮坏了；装了以后自动补回。
# 幂等：文件状态已正确就不写盘，避免屏幕反复刷新。
OWRT_MENU="$D/ui/menu.html"
OWRT_MENU_LINE='    <div class="pwo"><a class="owrt" href="act:owrt:go">重启至 OpenWrt</a></div>'
nf_owrt_menu() {
    [ -f "$OWRT_MENU" ] || return 0
    if [ -x "$OWRT_CTL" ]; then
        grep -q 'act:owrt:go' "$OWRT_MENU" 2>/dev/null && return 0
        # 已装 OpenWrt 但页面没按钮：在 {{QBMENU}} 行前补回（用 index() 避开 awk 正则转义坑）
        awk -v line="$OWRT_MENU_LINE" \
            'index($0,"{{QBMENU}}") && !done { print line; done=1 } { print }' \
            "$OWRT_MENU" > "$OWRT_MENU.nfowrt.$$" 2>/dev/null \
            && mv -f "$OWRT_MENU.nfowrt.$$" "$OWRT_MENU" 2>/dev/null \
            && say "owrt-ui: show button"
    else
        grep -q 'act:owrt:go' "$OWRT_MENU" 2>/dev/null || return 0
        grep -v 'act:owrt:go' "$OWRT_MENU" > "$OWRT_MENU.nfowrt.$$" 2>/dev/null \
            && mv -f "$OWRT_MENU.nfowrt.$$" "$OWRT_MENU" 2>/dev/null \
            && say "owrt-ui: hide button"
    fi
    return 0
}

# ── 游戏加速一键开关（v0.4.7.4 起：内置 ipset + 策略路由，替换原 Game_mode 切换）────
# 加速机制来自 UFI「游戏加速器」插件，设备端脚本 tools/game-accel.sh：
#   ipset uu_game + mangle MARK + ip rule/table → 加速出口网关（见 /data/plugins/u60-game-accel/）
# 屏幕「WiFi 设置」页「高铁模式」下方一条开关，点击 act:gameacc:toggle 启停；
# 点左侧文字进子页 subpages/gameacc.html 调参数（act:ga:*）：
#   出口网关（自绘数字键盘输入 IPv4，写 conf 的 gw=）与规则组（点选多组，写 conf 的 game=）
# 开关状态取脚本 state：on <条数> / off / unconfigured。
GAME_HTML="$D/ui/subpages/wifiset.html"
GAME_SH="$D/tools/game-accel.sh"
GAME_FLAG=/data/plugins/u60-game-accel/enabled
GAME_DIR=/data/plugins/u60-game-accel
GAME_LINE_ON='  <div class="card wfentry wfrow"><a href="act:sub:gameacc.html" class="wfent-tx" style="text-decoration:none;color:inherit;"><span class="et">游戏加速</span><span class="k">已开启 · {N} 条规则</span></a><a href="act:gameacc:toggle" class="sw on"><span class="kn"></span></a></div>'
GAME_LINE_OFF='  <div class="card wfentry wfrow"><a href="act:sub:gameacc.html" class="wfent-tx" style="text-decoration:none;color:inherit;"><span class="et">游戏加速</span><span class="k">未开启 · 点按启用</span></a><a href="act:gameacc:toggle" class="sw off"><span class="kn"></span></a></div>'
GAME_LINE_NOCFG='  <div class="card wfentry wfrow"><a href="act:sub:gameacc.html" class="wfent-tx" style="text-decoration:none;color:inherit;"><span class="et">游戏加速</span><span class="k">未配置 · 填出口网关</span></a><a href="act:gameacc:toggle" class="sw off"><span class="kn"></span></a></div>'
GA_PAGE="$D/ui/subpages/gameacc.html"
GA_EDIT=/tmp/nf-ga-edit
GA_MSG=/tmp/nf-ga-msg
nf_game_bake() {
    [ -f "$GAME_HTML" ] || return 0
    grep -q '<!--NFGAME-BEGIN-->' "$GAME_HTML" 2>/dev/null || return 0
    # 周期自愈：有开启标记但内核表项缺失（重连/刷新路由后）→ 重新下发
    if [ -f "$GAME_SH" ] && [ -f "$GAME_FLAG" ]; then
        sh "$GAME_SH" ensure >> "$PLOG" 2>&1
    fi
    _gs=$(sh "$GAME_SH" state 2>/dev/null | tail -n 1)
    case "$_gs" in
        on*)            _gn=${_gs#on }; _gn=${_gn:-0}
                        _gline=$(printf '%s' "$GAME_LINE_ON" | sed "s/{N}/$_gn/") ;;
        unconfigured*)  _gline="$GAME_LINE_NOCFG" ;;
        *)              _gline="$GAME_LINE_OFF" ;;
    esac
    _cur=$(awk '/<!--NFGAME-BEGIN-->/{f=1;next} /<!--NFGAME-END-->/{f=0} f && NF{print;exit}' "$GAME_HTML" 2>/dev/null)
    [ "$_cur" = "$_gline" ] && return 0
    awk -v line="$_gline" '
        /<!--NFGAME-BEGIN-->/ { inb=1; print; print line; next }
        /<!--NFGAME-END-->/   { inb=0; print; next }
        { if (!inb) print }
    ' "$GAME_HTML" > "$GAME_HTML.nfg.$$" 2>/dev/null \
        && mv -f "$GAME_HTML.nfg.$$" "$GAME_HTML" 2>/dev/null \
        && say "gameacc-ui: $_gs"
    return 0
}
gameacc_toggle() {
    say "gameacc: toggle"
    rm -f "$GA_MSG" 2>/dev/null
    if [ -f "$GAME_SH" ]; then
        sh "$GAME_SH" toggle >> "$PLOG" 2>&1
        sleep 1
        nf_game_bake
        nf_ga_bake
    else
        say "gameacc: game-accel.sh missing"
    fi
}

# ── 游戏加速参数子页（subpages/gameacc.html；点 WiFi 设置页「游戏加速」文字进入）──
# 页面块 <!--NFGA-BEGIN-->…<!--NFGA-END--> 由 nf_ga_bake 整块重写（内容不变不写，
# 保持 mtime，避免屏幕无谓重载）。编辑网关时页面换成输入框 + 自绘数字键盘；
# 点按事件 act:ga:* 写进 /tmp/u60pro-devui.log，由主循环捕获：
#   act:ga:gw        进入网关编辑（缓冲 /tmp/nf-ga-edit，初值=当前 gw）
#   act:ga:dk:<k>    键盘：0-9 / dot / del / clr
#   act:ga:save      校验 IPv4 → game-accel.sh confset gw <ip>（启用中自动重载）
#   act:ga:cancel    放弃编辑
#   act:ga:grp:<组>  规则组多选切换 → game-accel.sh confset game <逗号列表>
ga_stat()  { sh "$GAME_SH" status 2>/dev/null | sed -n "s/^$1=//p" | head -n 1; }
ga_state() { sh "$GAME_SH" state 2>/dev/null | tail -n 1; }
ga_gname() {
    case "$1" in
        wangzhe) echo '王者荣耀' ;;
        peace)   echo '和平精英' ;;
        *)       echo "$1" ;;
    esac
}
ga_sel_list() {   # 当前选中的规则组（每行一个）
    _gv=$(ga_stat game)
    case "$_gv" in
        ''|[aA][lL][lL])
            for _gf in "$GAME_DIR"/rules/*.txt; do
                [ -f "$_gf" ] || continue
                _gb=${_gf##*/}; _gb=${_gb%.txt}
                case "$_gb" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
                echo "$_gb"
            done
            ;;
        *)
            printf '%s\n' "$_gv" | tr ',;' '  ' | tr ' ' '\n' | awk 'NF && !seen[$0]++'
            ;;
    esac
}
ga_msg_get() {   # 输出 "ok|err<TAB>文本"；超过 30 秒不显示
    [ -f "$GA_MSG" ] || return 0
    _mm=$(stat -c %Y "$GA_MSG" 2>/dev/null || echo 0)
    _mn=$(date +%s 2>/dev/null || echo 0)
    case "$_mm$_mn" in ''|*[!0-9]*) return 0 ;; esac
    [ $((_mn - _mm)) -le 30 ] || return 0
    head -n 1 "$GA_MSG" 2>/dev/null
}
ga_msg_set() { printf '%s\t%s\n' "$1" "$2" > "$GA_MSG" 2>/dev/null; }
nf_ga_bake() {
    [ -f "$GA_PAGE" ] || return 0
    grep -q '<!--NFGA-BEGIN-->' "$GA_PAGE" 2>/dev/null || return 0
    _gt=/tmp/nf-ga-page.$$
    _go=/tmp/nf-ga-old.$$
    if [ ! -f "$GAME_SH" ]; then
        {
            printf '  <div class="card gac gac-top">\n'
            printf '    <div class="gac-st"><div class="gac-stt">游戏加速</div><div class="gac-sts">不可用 · 缺少 game-accel.sh</div></div>\n'
            printf '  </div>\n'
            printf '  <div class="card gac"><div class="gac-tip">未找到 tools/game-accel.sh，请重新安装套件。</div></div>\n'
        } > "$_gt" 2>/dev/null
    elif [ -f "$GA_EDIT" ]; then
        # ===== 编辑态：出口网关键盘 =====
        _buf=$(cat "$GA_EDIT" 2>/dev/null | tr -d '\r\n')
        {
            printf '  <div class="card gac gac-edt">\n'
            printf '    <div class="gac-h"><span class="gac-tt">出口网关</span><span class="gac-th">编辑中</span></div>\n'
            if [ -n "$_buf" ]; then
                printf '    <div class="gac-in">%s<span class="gac-cur"></span></div>\n' "$_buf"
            else
                printf '    <div class="gac-in"><span class="ph">输入 IPv4 地址</span><span class="gac-cur"></span></div>\n'
            fi
            printf '    <div class="gac-tip">例如 192.168.1.10；清空保存 = 自动取默认网关</div>\n'
            printf '  </div>\n'
            _msg=$(ga_msg_get)
            [ -n "$_msg" ] && printf '  <div class="gac-msg %s">%s</div>\n' "${_msg%%	*}" "${_msg#*	}"
            printf '  <div class="card gakwrap">\n'
            printf '    <div class="gakline"><a class="gak" href="act:ga:dk:1">1</a><a class="gak" href="act:ga:dk:2">2</a><a class="gak" href="act:ga:dk:3">3</a><a class="gak fn" href="act:ga:dk:del">删除</a></div>\n'
            printf '    <div class="gakline"><a class="gak" href="act:ga:dk:4">4</a><a class="gak" href="act:ga:dk:5">5</a><a class="gak" href="act:ga:dk:6">6</a><a class="gak fn" href="act:ga:dk:clr">清空</a></div>\n'
            printf '    <div class="gakline"><a class="gak" href="act:ga:dk:7">7</a><a class="gak" href="act:ga:dk:8">8</a><a class="gak" href="act:ga:dk:9">9</a><a class="gak fn" href="act:ga:cancel">取消</a></div>\n'
            printf '    <div class="gakline"><a class="gak" href="act:ga:dk:dot">.</a><a class="gak" href="act:ga:dk:0">0</a><a class="gak go wide" href="act:ga:save">保存</a></div>\n'
            printf '  </div>\n'
        } > "$_gt" 2>/dev/null
    else
        # ===== 浏览态：状态 + 网关 + 规则组 + 高级参数 =====
        _gs=$(ga_state)
        _on=0; _unconf=0; _cnt=0
        case "$_gs" in
            on*)           _on=1; _cnt=${_gs#on }; _cnt=${_cnt:-0} ;;
            unconfigured*) _unconf=1 ;;
        esac
        _gwv=$(ga_stat gw)
        _gwm=$(ga_stat gwmode)
        _gwc=$(ga_stat gwcfg)
        _why=$(ga_stat why)
        _markv=$(ga_stat markv); [ -n "$_markv" ] || _markv=0x166
        _table=$(ga_stat table); [ -n "$_table" ] || _table=356
        _prefv=$(ga_stat pref);  [ -n "$_prefv" ] || _prefv=1888
        if [ "$_on" = 1 ]; then
            _stxt="已开启 · ${_cnt} 条规则"; _swcls=on
        elif [ "$_unconf" = 1 ]; then
            _swcls=off
            case "$_why" in
                nogw|badgw)     _stxt="未配置 · 请先设置出口网关" ;;
                norules)        _stxt="未配置 · 规则为空" ;;
                badgame)        _stxt="未配置 · 规则组无效" ;;
                notools)        _stxt="不可用 · 缺少 ipset/iptables" ;;
                badmark|badspec) _stxt="未配置 · 高级参数有误" ;;
                *)              _stxt="未配置 · 配置不完整" ;;
            esac
        else
            _stxt="未开启 · 点右侧开关启用"; _swcls=off
        fi
        _sel=$(ga_sel_list)
        _seln=$(printf '%s\n' "$_sel" | awk 'NF' | wc -l | tr -d ' ')
        _total=$(sh "$GAME_SH" count 2>/dev/null | tail -n 1)
        case "$_total" in ''|*[!0-9]*) _total=0 ;; esac
        {
            printf '  <div class="card gac gac-top">\n'
            printf '    <div class="gac-st"><div class="gac-stt">游戏加速</div><div class="gac-sts">%s</div></div>\n' "$_stxt"
            printf '    <a href="act:gameacc:toggle" class="sw %s"><span class="kn"></span></a>\n' "$_swcls"
            printf '  </div>\n'
            _msg=$(ga_msg_get)
            [ -n "$_msg" ] && printf '  <div class="gac-msg %s">%s</div>\n' "${_msg%%	*}" "${_msg#*	}"
            printf '  <div class="card gac">\n'
            printf '    <div class="gac-h"><span class="gac-tt">出口网关</span><span class="gac-th">策略路由出口</span></div>\n'
            if [ -n "$_gwv" ]; then
                if [ "$_gwm" = auto ] || [ "$_gwm" = fallback ]; then
                    printf '    <a href="act:ga:gw" class="gac-gw"><span class="gac-gwv">自动 · %s</span><span class="gac-go">›</span></a>\n' "$_gwv"
                else
                    printf '    <a href="act:ga:gw" class="gac-gw"><span class="gac-gwv">%s</span><span class="gac-go">›</span></a>\n' "$_gwv"
                fi
            else
                printf '    <a href="act:ga:gw" class="gac-gw"><span class="gac-gwv dim">未设置 · 点此填写</span><span class="gac-go">›</span></a>\n'
            fi
            if [ "$_gwm" = fallback ]; then
                printf '    <div class="gac-tip">原填网关 %s 当前不可达，已自动改用默认网关</div>\n' "${_gwc:-—}"
            elif [ "$_gwm" = auto ]; then
                printf '    <div class="gac-tip">已按当前默认网关自动设置；点按可改为手动地址</div>\n'
            else
                printf '    <div class="gac-tip">命中规则的流量经策略路由发往该 IP；清空保存 = 自动取默认网关</div>\n'
            fi
            printf '  </div>\n'
            printf '  <div class="card gac">\n'
            printf '    <div class="gac-h"><span class="gac-tt">规则组</span><span class="gac-th">已选 %s 组 · %s 条</span></div>\n' "$_seln" "$_total"
            printf '    <div class="gac-grps">\n'
            _anyg=0
            for _gf in "$GAME_DIR"/rules/*.txt; do
                [ -f "$_gf" ] || continue
                _gb=${_gf##*/}; _gb=${_gb%.txt}
                case "$_gb" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
                _anyg=1
                _gc=$(sh "$GAME_SH" count "$_gb" 2>/dev/null | tail -n 1)
                case "$_gc" in ''|*[!0-9]*) _gc=0 ;; esac
                _gon=""; _gmk=""
                if printf '%s\n' "$_sel" | grep -qx "$_gb"; then _gon=" on"; _gmk="✓ "; fi
                printf '      <a href="act:ga:grp:%s" class="gag%s">%s%s · %s</a>\n' "$_gb" "$_gon" "$_gmk" "$(ga_gname "$_gb")" "$_gc"
            done
            [ "$_anyg" = 1 ] || printf '      <div class="gac-tip">rules/ 目录下没有规则文件（新建 组名.txt 后自动出现）</div>\n'
            printf '    </div>\n'
            printf '    <div class="gac-tip">点按添加 / 取消（可多选），保存后立即生效</div>\n'
            printf '  </div>\n'
            printf '  <div class="card gac gac-adv"><span class="gac-advt">高级参数</span><span class="gac-advv">mark %s · table %s · pref %s（改 conf）</span></div>\n' "$_markv" "$_table" "$_prefv"
        } > "$_gt" 2>/dev/null
    fi
    awk '/<!--NFGA-BEGIN-->/{f=1;next} /<!--NFGA-END-->/{f=0} f' "$GA_PAGE" 2>/dev/null > "$_go"
    if cmp -s "$_gt" "$_go" 2>/dev/null; then
        rm -f "$_gt" "$_go" 2>/dev/null
        return 0
    fi
    awk -v newf="$_gt" '
        /<!--NFGA-BEGIN-->/ { print; while ((getline line < newf) > 0) print line; close(newf); skip=1; next }
        /<!--NFGA-END-->/   { skip=0; print; next }
        { if (!skip) print }
    ' "$GA_PAGE" > "$GA_PAGE.nfga.$$" 2>/dev/null \
        && mv -f "$GA_PAGE.nfga.$$" "$GA_PAGE" 2>/dev/null \
        && say "ga-page: updated"
    rm -f "$GA_PAGE.nfga.$$" "$_gt" "$_go" 2>/dev/null
    return 0
}
nf_ga_edit_start() {
    ga_stat gw | tr -d '\r\n' > "$GA_EDIT" 2>/dev/null
    rm -f "$GA_MSG" 2>/dev/null
    nf_ga_bake
}
nf_ga_key() {
    case "$1" in ''|*[!a-z0-9]*) return 0 ;; esac
    [ -f "$GA_EDIT" ] || return 0
    _buf=$(cat "$GA_EDIT" 2>/dev/null | tr -d '\r\n')
    case "$1" in
        del) _buf=$(printf '%s' "$_buf" | sed 's/.$//') ;;
        clr) _buf="" ;;
        dot)
            _dn=$(printf '%s' "$_buf" | awk -F. '{ print NF - 1 }')
            if [ -n "$_buf" ] && [ "$_dn" -lt 3 ] && [ "${#_buf}" -lt 15 ]; then
                _buf="${_buf}."
            fi
            ;;
        *)
            _last=${_buf##*.}
            if [ "${#_buf}" -lt 15 ] && [ "${#_last}" -lt 3 ]; then
                _buf="${_buf}$1"
            fi
            ;;
    esac
    printf '%s' "$_buf" > "$GA_EDIT" 2>/dev/null
    rm -f "$GA_MSG" 2>/dev/null
    nf_ga_bake
}
nf_ga_save() {
    [ -f "$GA_EDIT" ] || return 0
    _buf=$(cat "$GA_EDIT" 2>/dev/null | tr -d '\r\n \t')
    if [ -z "$_buf" ]; then
        # 清空保存 = 恢复自动（取当前默认网关）
        _or=$(sh "$GAME_SH" confset gw auto 2>&1 | tail -n 1)
        case "$_or" in
            OK*)
                rm -f "$GA_EDIT" 2>/dev/null
                _nga=$(ga_stat gw)
                if [ -n "$_nga" ]; then
                    case "$_or" in
                        *reloaded=1*) ga_msg_set ok "已设为自动（默认网关 ${_nga}），已生效" ;;
                        *)            ga_msg_set ok "已设为自动，当前默认网关：${_nga}" ;;
                    esac
                else
                    ga_msg_set err "已设为自动，但当前未检测到默认网关"
                fi
                ;;
            WARN*)
                rm -f "$GA_EDIT" 2>/dev/null
                ga_msg_set err "已设为自动，但重新下发失败（稍后自动重试）"
                ;;
            *) ga_msg_set err "保存失败：${_or#ERR }" ;;
        esac
        nf_game_bake
        nf_ga_bake
        return 0
    fi
    _or=$(sh "$GAME_SH" confset gw "$_buf" 2>&1 | tail -n 1)
    case "$_or" in
        OK*)
            rm -f "$GA_EDIT" 2>/dev/null
            case "$_or" in
                *reloaded=1*) ga_msg_set ok "已保存并生效：$_buf" ;;
                *)            ga_msg_set ok "已保存：$_buf" ;;
            esac
            ;;
        WARN*)
            rm -f "$GA_EDIT" 2>/dev/null
            ga_msg_set err "已保存，但重新下发失败（稍后自动重试）"
            ;;
        *)
            case "$_or" in
                ERR\ badgw*|ERR\ nogw*) ga_msg_set err "地址无效：$_buf（需形如 192.168.1.10）" ;;
                *) ga_msg_set err "保存失败：${_or#ERR }" ;;
            esac
            ;;
    esac
    nf_game_bake
    nf_ga_bake
}
nf_ga_cancel() {
    rm -f "$GA_EDIT" 2>/dev/null
    ga_msg_set ok "已取消编辑"
    nf_ga_bake
}
nf_ga_grp() {
    _g=$1
    case "$_g" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
    rm -f "$GA_MSG" 2>/dev/null
    if [ ! -f "$GAME_DIR/rules/$_g.txt" ]; then
        ga_msg_set err "规则组不存在：$_g"
        nf_ga_bake
        return 0
    fi
    _cur=$(ga_sel_list | tr '\n' ' ')
    _hit=0
    for _x in $_cur; do [ "$_x" = "$_g" ] && _hit=1; done
    if [ "$_hit" = 1 ]; then
        _new=""
        for _x in $_cur; do [ "$_x" = "$_g" ] || _new="$_new $_x"; done
        _new=$(printf '%s' "$_new" | sed 's/^ *//; s/ *$//')
        if [ -z "$_new" ]; then
            ga_msg_set err "至少保留一个规则组"
            nf_ga_bake
            return 0
        fi
    else
        _new=$(printf '%s' "$_cur" | sed 's/^ *//; s/ *$//')
        _new="${_new:+$_new }$_g"
    fi
    _newc=$(printf '%s' "$_new" | tr ' ' ',')
    _or=$(sh "$GAME_SH" confset game "$_newc" 2>&1 | tail -n 1)
    case "$_or" in
        OK*)
            case "$_or" in
                *reloaded=1*) ga_msg_set ok "规则组已更新并生效" ;;
                *)            ga_msg_set ok "规则组已保存（${_newc}）" ;;
            esac
            ;;
        WARN*) ga_msg_set err "已保存，但重新下发失败（稍后自动重试）" ;;
        *)     ga_msg_set err "保存失败：${_or#ERR }" ;;
    esac
    nf_game_bake
    nf_ga_bake
}

# ── 夜间深度省电开关（默认开启；屏幕「省电」页，点击 act:nfdeep:toggle）────
# 开启：沿用 wifi_sleep_min + 空闲判定 → 息屏无流量满分钟数同时关 WiFi 和移动数据；
# 关闭：息屏不再自动断网（/data/.nf-deepsleep-off 存在即关闭，升级/重装不丢）。
DEEP_HTML="$D/ui/subpages/power.html"
DEEP_LINE_ON='  <div class="card wfentry wfrow"><span class="wfent-tx"><span class="et">夜间深度省电</span><span class="k">已开启 · 无流量断网</span></span><a href="act:nfdeep:toggle" class="sw on"><span class="kn"></span></a></div>'
DEEP_LINE_OFF='  <div class="card wfentry wfrow"><span class="wfent-tx"><span class="et">夜间深度省电</span><span class="k">已关闭 · 息屏不断网</span></span><a href="act:nfdeep:toggle" class="sw off"><span class="kn"></span></a></div>'
nf_deep_bake() {   # 整块重写 NFDEEP 块（开关行 + 起止时间步进器），内容不变则不写
    [ -f "$DEEP_HTML" ] || return 0
    grep -q '<!--NFDEEP-BEGIN-->' "$DEEP_HTML" 2>/dev/null || return 0
    set -- $(nf_deep_win); _ds=$1; _de=$2
    _dsh=$(printf '%02d:00' "$_ds"); _deh=$(printf '%02d:00' "$_de")
    if [ -f "$NFDEEP_OFF" ]; then _dline="$DEEP_LINE_OFF"; _dstate=off; else _dline="$DEEP_LINE_ON"; _dstate=on; fi
    _bt=/tmp/nfdeep.blk.$$; _cur=/tmp/nfdeep.cur.$$
    {
        printf '%s\n' "$_dline"
        printf '  <div class="card bset">\n'
        printf '    <div class="cstp"><span class="cstl">开始时间</span><a href="act:nfdeep:sh:d" class="cstb">－</a><span class="cstv t">%s</span><a href="act:nfdeep:sh:u" class="cstb">＋</a></div>\n' "$_dsh"
        printf '    <div class="cstp"><span class="cstl">结束时间</span><a href="act:nfdeep:eh:d" class="cstb">－</a><span class="cstv t">%s</span><a href="act:nfdeep:eh:u" class="cstb">＋</a></div>\n' "$_deh"
        printf '    <div class="k cbl">仅在该时段内断网，到点自动恢复；起止相同 = 全天</div>\n'
        printf '  </div>\n'
    } > "$_bt" 2>/dev/null || { rm -f "$_bt" 2>/dev/null; return 0; }
    awk '/<!--NFDEEP-BEGIN-->/{f=1;next} /<!--NFDEEP-END-->/{f=0} f' "$DEEP_HTML" > "$_cur" 2>/dev/null
    if [ "$(cat "$_bt" 2>/dev/null)" = "$(cat "$_cur" 2>/dev/null)" ]; then rm -f "$_bt" "$_cur" 2>/dev/null; return 0; fi
    awk -v bf="$_bt" '
        /<!--NFDEEP-BEGIN-->/ { inb=1; print; while ((getline l < bf) > 0) print l; close(bf); next }
        /<!--NFDEEP-END-->/   { inb=0; print; next }
        { if (!inb) print }
    ' "$DEEP_HTML" > "$DEEP_HTML.nfd.$$" 2>/dev/null \
        && mv -f "$DEEP_HTML.nfd.$$" "$DEEP_HTML" 2>/dev/null \
        && say "deepsleep-ui: $_dstate $_dsh-$_deh"
    rm -f "$_bt" "$_cur" "$DEEP_HTML.nfd.$$" 2>/dev/null
    return 0
}
deepsleep_toggle() {
    if [ -f "$NFDEEP_OFF" ]; then
        rm -f "$NFDEEP_OFF" 2>/dev/null
        say "deepsleep: on"
    else
        : > "$NFDEEP_OFF" 2>/dev/null
        say "deepsleep: off"
        if [ -f "$NFWS_STATE" ]; then nf_ws_wake; fi
    fi
    NFWS_SINCE=0
    nf_deep_bake
}
nf_deep_step() {   # $1=sh|eh（开始/结束） $2=±1 小时；循环 0-23
    _which=$1; _delta=$2
    set -- $(nf_deep_win); _ws=$1; _we=$2
    if [ "$_which" = "sh" ]; then _ws=$(( (_ws + _delta + 24) % 24 )); else _we=$(( (_we + _delta + 24) % 24 )); fi
    printf '%s %s\n' "$_ws" "$_we" > "$NFDEEP_WIN" 2>/dev/null
    NFWS_SINCE=0
    if [ -f "$NFWS_STATE" ] && ! nf_deep_active; then nf_ws_wake; fi
    say "deepsleep-win: $_ws-$_we"
    nf_deep_bake
}

# ── 双击亮屏开关（屏幕「省电」页，点击 act:nfdtap:toggle）────
# 状态由 $D/nodtap 标记决定：存在 = 关闭（默认，安装时自动创建）；不存在 = 开启。
# 关闭：写 nodtap、chmod -x dtap、停掉在跑的 dtap；开启：删 nodtap、chmod 755 dtap、拉起 dtap。
# 开机自启 install-autostart.sh 同样按 nodtap 判定，重启后保持选择。
DTAP_HTML="$D/ui/subpages/power.html"
DTAP_LINE_ON='  <div class="card wfentry wfrow"><span class="wfent-tx"><span class="et">双击亮屏</span><span class="k">已开启 · 双击点亮</span></span><a href="act:nfdtap:toggle" class="sw on"><span class="kn"></span></a></div>'
DTAP_LINE_OFF='  <div class="card wfentry wfrow"><span class="wfent-tx"><span class="et">双击亮屏</span><span class="k">已关闭 · 默认省电</span></span><a href="act:nfdtap:toggle" class="sw off"><span class="kn"></span></a></div>'
nf_dtap_on() {   # 0=已开启（无 nodtap 且 dtap 可执行）；1=已关闭
    [ -f "$D/nodtap" ] && return 1
    [ -x "$D/dtap" ] || return 1
    return 0
}
nf_dtap_alive() {
    _dp=$(cat /tmp/u60-dtap.pid 2>/dev/null)
    [ -n "$_dp" ] && kill -0 "$_dp" 2>/dev/null \
        && tr '\0' ' ' 2>/dev/null < /proc/$_dp/cmdline | grep -q "dtap"
}
nf_dtap_bake() {
    [ -f "$DTAP_HTML" ] || return 0
    grep -q '<!--NFDTAP-BEGIN-->' "$DTAP_HTML" 2>/dev/null || return 0
    if nf_dtap_on; then _tline="$DTAP_LINE_ON"; _tst=on; else _tline="$DTAP_LINE_OFF"; _tst=off; fi
    _tcur=$(awk '/<!--NFDTAP-BEGIN-->/{f=1;next} /<!--NFDTAP-END-->/{f=0} f && NF{print;exit}' "$DTAP_HTML" 2>/dev/null)
    [ "$_tcur" = "$_tline" ] && return 0
    awk -v line="$_tline" '
        /<!--NFDTAP-BEGIN-->/ { inb=1; print; print line; next }
        /<!--NFDTAP-END-->/   { inb=0; print; next }
        { if (!inb) print }
    ' "$DTAP_HTML" > "$DTAP_HTML.nft.$$" 2>/dev/null \
        && mv -f "$DTAP_HTML.nft.$$" "$DTAP_HTML" 2>/dev/null \
        && say "dtap-ui: $_tst"
    return 0
}
nf_dtap_toggle() {
    if [ -f "$D/nodtap" ]; then
        rm -f "$D/nodtap" 2>/dev/null
        chmod 755 "$D/dtap" 2>/dev/null
        if [ -x "$D/dtap" ] && ! nf_dtap_alive; then
            nohup "$D/dtap" >/dev/null 2>&1 </dev/null &
        fi
        say "dtap: on"
    else
        : > "$D/nodtap" 2>/dev/null
        chmod -x "$D/dtap" 2>/dev/null
        _dp=$(cat /tmp/u60-dtap.pid 2>/dev/null)
        if [ -n "$_dp" ] && kill -0 "$_dp" 2>/dev/null \
           && tr '\0' ' ' 2>/dev/null < /proc/$_dp/cmdline | grep -q "dtap"; then
            kill "$_dp" 2>/dev/null
        fi
        say "dtap: off"
    fi
    nf_dtap_bake
}

# ── 透明玻璃效果开关（屏幕「设置 → 外观」页，点击 act:nfglass:toggle）────
# 状态文件 /data/.nf-glass-off（存在 = 关闭玻璃，纯色外观；升级/重启不丢）。
# 实际改样式由 tools/glass-mode.sh 完成：往 style.css 末尾幂等增删纯色覆盖块，
# 并同步 /tmp/nf-noglass；屏幕程序只在启动时读一次 noglass 标志，所以切换后
# 重启屏幕程序生效（与彩环/字色修改后的做法一致）。
GLASS_HTML="$D/ui/subpages/appearance.html"
GLASS_OFF=/data/.nf-glass-off
GLASS_LINE_ON='  <a href="act:nfglass:toggle" class="card tgw"><span class="sw on"><span class="kn"></span></span><span class="tl">透明玻璃效果</span><span class="k">已开启 · 半透明玻璃</span></a>'
GLASS_LINE_OFF='  <a href="act:nfglass:toggle" class="card tgw"><span class="sw off"><span class="kn"></span></span><span class="tl">透明玻璃效果</span><span class="k">已关闭 · 纯色省电</span></a>'
nf_glass_bake() {
    [ -f "$GLASS_HTML" ] || return 0
    grep -q '<!--NFGLASS-BEGIN-->' "$GLASS_HTML" 2>/dev/null || return 0
    if [ -f "$GLASS_OFF" ]; then _gline="$GLASS_LINE_OFF"; _gst=off; else _gline="$GLASS_LINE_ON"; _gst=on; fi
    _gcur=$(awk '/<!--NFGLASS-BEGIN-->/{f=1;next} /<!--NFGLASS-END-->/{f=0} f && NF{print;exit}' "$GLASS_HTML" 2>/dev/null)
    [ "$_gcur" = "$_gline" ] && return 0
    awk -v line="$_gline" '
        /<!--NFGLASS-BEGIN-->/ { inb=1; print; print line; next }
        /<!--NFGLASS-END-->/   { inb=0; print; next }
        { if (!inb) print }
    ' "$GLASS_HTML" > "$GLASS_HTML.nfgl.$$" 2>/dev/null \
        && mv -f "$GLASS_HTML.nfgl.$$" "$GLASS_HTML" 2>/dev/null \
        && say "glass-ui: $_gst"
    rm -f "$GLASS_HTML.nfgl.$$" 2>/dev/null
    return 0
}
nf_glass_restart() {
    # 延后 1 秒再停屏幕，保证本函数返回、日志写完；随后按面板同款方式重新拉起
    ( sleep 1; killall u60pro-devui 2>/dev/null
      sleep 2
      nohup sh "$D/start.sh" >/dev/null 2>&1 </dev/null ) >/dev/null 2>&1 </dev/null &
}
nf_glass_toggle() {
    if [ -f "$GLASS_OFF" ]; then _gtgt=on; else _gtgt=off; fi
    if [ -f "$D/tools/glass-mode.sh" ]; then
        sh "$D/tools/glass-mode.sh" "$_gtgt" >> "$PLOG" 2>&1 || say "glass: mode script failed"
    else
        # 兜底：至少切状态与 noglass 标志（没有 glass-mode.sh 时不做样式覆盖）
        if [ "$_gtgt" = off ]; then : > "$GLASS_OFF" 2>/dev/null; : > /tmp/nf-noglass 2>/dev/null
        else rm -f "$GLASS_OFF" 2>/dev/null; rm -f /tmp/nf-noglass 2>/dev/null; fi
    fi
    say "glass: $_gtgt"
    nf_glass_bake
    nf_glass_restart
}

# ── 中继「断网自动回落流量」开关（屏幕「WiFi 中继」页，点击 act:nfrlfall:toggle）──
# 状态文件 /data/plugins/u60-wifi-repeater/no-fallback：存在 = 关闭（上游断网时只重连 WiFi，
# 不切到 SIM 卡流量）；不存在 = 开启（默认，保持原来的自动回落行为）。
# 由 backend.sh auto-fallback on|off 维护；画面上的开关行由这里烙进 uplink.html。
RLFALL_HTML="$D/ui/subpages/uplink.html"
RLFALL_FLAG=/data/plugins/u60-wifi-repeater/no-fallback
RLFALL_LINE_ON='    <a href="act:nfrlfall:toggle" class="rlfall"><span class="rlf-t">断网自动回落流量</span><span class="rlf-s">已开启 · 断网时切到 SIM 流量</span><span class="sw on"><span class="kn"></span></span></a>'
RLFALL_LINE_OFF='    <a href="act:nfrlfall:toggle" class="rlfall"><span class="rlf-t">断网自动回落流量</span><span class="rlf-s">已关闭 · 断网只重连 WiFi，不走 SIM 流量</span><span class="sw off"><span class="kn"></span></span></a>'
nf_rlfall_bake() {
    [ -f "$RLFALL_HTML" ] || return 0
    grep -q '<!--NFRLFALL-BEGIN-->' "$RLFALL_HTML" 2>/dev/null || return 0
    if [ -f "$RLFALL_FLAG" ]; then _fline="$RLFALL_LINE_OFF"; _fst=off; else _fline="$RLFALL_LINE_ON"; _fst=on; fi
    _fcur=$(awk '/<!--NFRLFALL-BEGIN-->/{f=1;next} /<!--NFRLFALL-END-->/{f=0} f && NF{print;exit}' "$RLFALL_HTML" 2>/dev/null)
    [ "$_fcur" = "$_fline" ] && return 0
    awk -v line="$_fline" '
        /<!--NFRLFALL-BEGIN-->/ { inb=1; print; print line; next }
        /<!--NFRLFALL-END-->/   { inb=0; print; next }
        { if (!inb) print }
    ' "$RLFALL_HTML" > "$RLFALL_HTML.nfrl.$$" 2>/dev/null \
        && mv -f "$RLFALL_HTML.nfrl.$$" "$RLFALL_HTML" 2>/dev/null \
        && say "rlfall-ui: $_fst"
    rm -f "$RLFALL_HTML.nfrl.$$" 2>/dev/null
    return 0
}
nf_rlfall_toggle() {
    if [ -f "$RLFALL_FLAG" ]; then _ftgt=on; else _ftgt=off; fi
    mkdir -p "${RLFALL_FLAG%/*}" 2>/dev/null || true
    if [ -f /data/plugins/u60-wifi-repeater/backend.sh ]; then
        sh /data/plugins/u60-wifi-repeater/backend.sh auto-fallback "$_ftgt" >/dev/null 2>&1 || true
    fi
    # 兜底：backend 不在/失败时也保证标记文件与界面一致（on=恢复自动回落）
    if [ "$_ftgt" = off ]; then : > "$RLFALL_FLAG" 2>/dev/null; chmod 600 "$RLFALL_FLAG" 2>/dev/null
    else rm -f "$RLFALL_FLAG" 2>/dev/null; fi
    say "rlfall: $_ftgt"
    nf_rlfall_bake
    # 页面被屏幕程序缓存，切换后与玻璃开关一样重启屏幕程序让新开关行生效
    nf_glass_restart
}

quick_check() {
    [ -f "$ST" ] || return 0
    _age=$(( $(date +%s) - $(stat -c %Y "$ST" 2>/dev/null || echo 0) ))
    [ "$_age" -lt 600 ] && return 0
    st_busy && return 0
    printf 'idle\n点下方按钮检查并更新屏幕程序\n' > "$ST" 2>/dev/null
}

run() {
    echo $$ > "$PID"
    say "start pid=$$"
    nf_ws_boot
    nf_owrt_menu
    nf_game_bake
    nf_ga_bake
    nf_deep_bake
    nf_dtap_bake
    nf_glass_bake
    nf_rlfall_bake
    [ -f "$D/tools/glass-mode.sh" ] && sh "$D/tools/glass-mode.sh" apply >/dev/null 2>&1
    bake
    off=0
    [ -f "$LOG" ] && off=$(wc -c < "$LOG" 2>/dev/null)
    [ -n "${off:-}" ] || off=0
    # 【点击提速】亮屏时日志轮询 0.4 秒（原来 1 秒，点击响应从最多约 1 秒降到约 0.4 秒）；
    # 息屏且无客户端仍降到 3 秒。空闲复核按 3 秒、周期刷新按 20 秒（息屏 60 秒）
    # 用时间判断，不随轮询变快而变频繁；BusyBox sleep 不支持小数时自动退回 1 秒。
    if sleep 0.4 2>/dev/null; then _nf_sl_lo=0.4; else _nf_sl_lo=1; fi
    _nf_now=$(date +%s 2>/dev/null); case "$_nf_now" in ''|*[!0-9]*) _nf_now=0 ;; esac
    _nf_last=$_nf_now
    _nf_idle=$_nf_now
    _idle_on=0
    while :; do
        _nf_now=$(date +%s 2>/dev/null); case "$_nf_now" in ''|*[!0-9]*) _nf_now=0 ;; esac
        # 【低功耗联动】息屏且无客户端：降到 3 秒轮询（每 3 秒复核一次，避免频繁调 iw）
        if [ "$_nf_now" -ge "$_nf_idle" ]; then
            if nf_idle; then _idle_on=1; else _idle_on=0; fi
            _nf_idle=$((_nf_now + 3))
        fi
        if [ "$_idle_on" = 1 ]; then sleep 3; else sleep "$_nf_sl_lo"; fi
        nf_ws_tick     # 【休眠断网】到点关 WiFi/移动数据；亮屏立即恢复
        if [ -f "$LOG" ]; then
            sz=$(wc -c < "$LOG" 2>/dev/null); [ -n "${sz:-}" ] || sz=0
            if [ "$sz" -lt "$off" ]; then off=0; fi
            if [ "$sz" -gt "$off" ]; then
                # 注意两个坑（与 adblock-bridge.sh 同源）：
                #  1) BusyBox grep 不支持 BRE 的 \| 交替，必须多个 -e
                #  2) 日志里是 act=act:nfup:go（act= 前缀 + href 原值）
                # v0.3.8.53：同时匹配 act:nfup:* 与 act:nfreset:*
                hit=$(tail -c +$((off + 1)) "$LOG" 2>/dev/null \
                      | grep -o -e 'act:nfup:[a-z]*' -e 'act:nfreset:[a-z]*' -e 'act:owrt:[a-z]*' -e 'act:gameacc:[a-z]*' -e 'act:ga:[A-Za-z0-9:_-]*' -e 'act:sub:gameacc\.html' -e 'act:nfdeep:[a-z0-9:]*' -e 'act:nfdtap:[a-z]*' -e 'act:nfglass:[a-z]*' -e 'act:nfrlfall:[a-z]*' | tail -n 1)
                off=$sz
                case "${hit:-}" in
                    act:nfup:go)         say "tap go";    online_update ;;
                    act:nfup:local)      say "tap local"; local_update ;;
                    act:nfreset:confirm) say "tap factory"; factory_reset_click ;;
                    act:owrt:go)         say "tap owrt";   owrt_switch ;;
                    act:gameacc:toggle)  say "tap gameacc"; gameacc_toggle ;;
                    act:sub:gameacc.html) say "tap ga-page"; rm -f "$GA_EDIT" "$GA_MSG" 2>/dev/null; nf_ga_bake ;;
                    act:ga:gw)           say "tap ga-gw";   nf_ga_edit_start ;;
                    act:ga:dk:*)         say "tap ga-key";  nf_ga_key "${hit#act:ga:dk:}" ;;
                    act:ga:save)         say "tap ga-save"; nf_ga_save ;;
                    act:ga:cancel)       say "tap ga-cancel"; nf_ga_cancel ;;
                    act:ga:grp:*)        say "tap ga-grp";  nf_ga_grp "${hit#act:ga:grp:}" ;;
                    act:nfdeep:toggle)   say "tap nfdeep";  deepsleep_toggle ;;
                    act:nfdeep:sh:d)     say "tap deep-";    nf_deep_step sh -1 ;;
                    act:nfdeep:sh:u)     say "tap deep+";    nf_deep_step sh 1 ;;
                    act:nfdeep:eh:d)     say "tap deep-";    nf_deep_step eh -1 ;;
                    act:nfdeep:eh:u)     say "tap deep+";    nf_deep_step eh 1 ;;
                    act:nfdtap:toggle)   say "tap dtap";    nf_dtap_toggle ;;
                    act:nfglass:toggle)  say "tap glass";   nf_glass_toggle ;;
                    act:nfrlfall:toggle) say "tap rlfall";  nf_rlfall_toggle ;;
                    *) : ;;
                esac
            fi
        fi
        # 每 20 秒刷新一次页面状态（下载/安装可能跑很久，让用户看到进度）；
        # 息屏时保持原来的 60 秒一次，避免多耗电。
        _nf_gap=$(( _nf_now - _nf_last ))
        if { [ "$_idle_on" = 1 ] && [ "$_nf_gap" -ge 60 ]; } || { [ "$_idle_on" != 1 ] && [ "$_nf_gap" -ge 20 ]; }; then
            bake; nf_owrt_menu; nf_game_bake; nf_ga_bake; nf_deep_bake; nf_dtap_bake; nf_glass_bake; nf_rlfall_bake
            _nf_last=$_nf_now
        fi
    done
}

case "${1:-run}" in
    start)
        if [ -f "$PID" ]; then
            p=$(cat "$PID" 2>/dev/null)
            if [ -n "${p:-}" ] && kill -0 "$p" 2>/dev/null; then echo "nfupd 已在运行 (pid=$p)"; exit 0; fi
        fi
        cp -f "$0" "$SELF" 2>/dev/null || SELF="$0"
        nohup sh "$SELF" run >/dev/null 2>&1 </dev/null &
        echo "nfupd started"
        ;;
    stop)
        [ -f "$PID" ] && kill "$(cat "$PID" 2>/dev/null)" 2>/dev/null
        rm -f "$PID" 2>/dev/null
        echo "nfupd stopped"
        ;;
    bake)
        bake && echo "nfupd bake ok" || echo "nfupd bake fail"
        ;;
    check)   quick_check ;;
    # 调试入口：手动走一次在线/本机更新，便于不点屏幕也能验证下载/校验链路
    online)  online_update ;;
    local)   local_update ;;
    status)
        echo "pid=$(cat "$PID" 2>/dev/null || echo -) phase=$(st_phase) msg=$(st_msg)"
        ;;
    *)
        run
        ;;
esac
