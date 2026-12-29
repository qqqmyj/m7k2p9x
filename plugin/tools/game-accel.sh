#!/bin/sh
# U60Pro 新面孔 · 游戏加速（设备端内置）
#
# 机制沿用 UFI「游戏加速器」插件，改成设备端自带、不依赖浏览器 localStorage：
#   ipset uu_game（游戏服务器 IPv4/CIDR 集合）
#     → iptables mangle 的 OUTPUT / PREROUTING 命中集合后打 fwmark（默认 0x166）
#     → ip rule: fwmark 0x166 lookup table 356
#     → table 356 的 default 走「加速出口网关」（旁路由 / 代理机 / 隧道对端）
# 关闭时完整清理 ipset / iptables / ip rule / 路由表，可反复启停。
#
# 设备端文件：
#   /data/plugins/u60-game-accel/conf          参数（gw / game / mark / table / pref）
#   /data/plugins/u60-game-accel/rules/*.txt   规则：每行一条 IPv4 或 CIDR，# 为注释
#                                              game 可取单组名、多组（逗号/空格分隔）或 all（全部）
#   /data/plugins/u60-game-accel/enabled       存在=开启（开机 / 周期按它自动恢复）
#
# 命令：
#   state     屏幕端用：输出 on <条数> / off / unconfigured
#   status    多行 key=value
#   enable    校验后下发并写 enabled 标记
#   disable   停用并清理（删 enabled 标记）
#   toggle    屏幕开关：生效中→停用，否则→启用
#   apply     按当前 conf/rules 重下发（会写 enabled 标记）
#   restore   开机：有 enabled 标记则重新下发
#   ensure    周期自愈：有 enabled 标记但内核表项缺失时重新下发
#   confset <key> <value>   改 conf 的 gw / game（校验后写回；启用中会自动重载）
#                           gw 写 auto = 自动取当前默认网关
#   count [组名]            该组（或 game= 当前值）的有效规则条数
#
# 调试：可 export GAMEACC_ROOT=/tmp/xxx 指向临时数据目录（不动设备上的配置）。
PATH="$PATH:/usr/sbin:/usr/bin:/sbin:/bin"
ROOT=${GAMEACC_ROOT:-/data/plugins/u60-game-accel}
CONF="$ROOT/conf"
RULES="$ROOT/rules"
FLAG="$ROOT/enabled"
LOG=/tmp/u60-game-accel.log
IPSET=uu_game
DEF_MARK=0x166
DEF_TABLE=356
DEF_PREF=1888

say() { echo "[$(date '+%F %T' 2>/dev/null)] $*" >> "$LOG" 2>/dev/null; }

# conf：一行 key=value，# 开头为注释；值里的行尾注释与首尾空白都去掉
cfg() {
    [ -f "$CONF" ] || return 0
    awk -v k="$1" '
      { sub(/\r$/, "") }
      /^[ \t]*#/ { next }
      {
        i = index($0, "=")
        if (i == 0) next
        kk = substr($0, 1, i - 1)
        gsub(/[ \t]/, "", kk)
        if (kk != k) next
        v = substr($0, i + 1)
        sub(/[ \t]*#.*$/, "", v)
        gsub(/^[ \t]+|[ \t]+$/, "", v)
        r = v
      }
      END { if (r != "") print r }
    ' "$CONF" 2>/dev/null
}

is_ipv4() {
    printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    printf '%s' "$1" | awk -F. '{ for (i = 1; i <= 4; i++) if ($i + 0 > 255) exit 1; exit 0 }'
}

# mark 归一化成 0x 十六进制小写；非法返回 1
norm_mark() {
    _gam=$1
    case "$_gam" in
        0x*|0X*) _gam="0x${_gam#0[xX]}"
                 case "${_gam#0x}" in ''|*[!0-9a-fA-F]*) return 1 ;; esac ;;
        '') return 1 ;;
        *) case "$_gam" in *[!0-9]*) return 1 ;; esac ;;
    esac
    _gav=$(( _gam )) 2>/dev/null || return 1
    [ "$_gav" -gt 0 ] 2>/dev/null || return 1
    printf '0x%x' "$_gav"
}

have_tools() {
    command -v ipset >/dev/null 2>&1 || return 1
    command -v iptables >/dev/null 2>&1 || return 1
    command -v ip >/dev/null 2>&1 || return 1
    return 0
}

# 当前默认网关（优先看实际出口 ip route get，失败再退回默认路由首条）
default_gw() {
    _dg=
    if command -v ip >/dev/null 2>&1; then
        _dg=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* via \([0-9.]*\) .*/\1/p' | head -n 1)
        is_ipv4 "$_dg" 2>/dev/null || \
            _dg=$(ip route show default 2>/dev/null | sed -n 's/^default via \([0-9.]*\).*/\1/p' | head -n 1)
    fi
    is_ipv4 "$_dg" 2>/dev/null || return 1
    printf '%s' "$_dg"
}

# 网关是否与本机直连（同网段）：手填网关必须直连才能当下一跳，否则 ip route add 会失败
gw_onlink() {
    _gl=$(ip route get "$1" 2>/dev/null | head -n 1)
    # 取不到输出（旧版 ip 不支持 route get 等）无法判断 → 视为通过，保留手填值
    [ -n "$_gl" ] || return 0
    case "$_gl" in *" via "*) return 1 ;; esac
    case "$_gl" in *" dev "*) return 0 ;; esac
    return 0
}

# 解析出口网关（结果：_gr_raw conf 原值 / _gr_gw 生效值 / _gr_mode manual|auto|fallback）
#   gw 留空或写 auto → 自动取当前默认网关
#   手填但当前网络不可达（不在直连网段）→ 自动回退到默认网关（不改 conf，页面提示）
gw_resolve() {
    _gr_raw=$(cfg gw)
    case "$_gr_raw" in
        ''|[aA][uU][tT][oO])
            _gr_mode=auto; _gr_gw=$(default_gw 2>/dev/null) ;;
        *)
            _gr_mode=manual; _gr_gw=$_gr_raw
            if have_tools && ! gw_onlink "$_gr_gw"; then
                _gr_def=$(default_gw 2>/dev/null)
                if [ -n "$_gr_def" ] && [ "$_gr_def" != "$_gr_gw" ]; then
                    _gr_mode=fallback; _gr_gw=$_gr_def
                fi
            fi
            ;;
    esac
    return 0
}

# 解析规则文件 → 合法、去重、截断到 20000 条的 CIDR 列表
rules_parse() {
    [ -f "$1" ] || return 0
    awk '
      function ok4(s,   a, n, i) {
        n = split(s, a, ".")
        if (n != 4) return 0
        for (i = 1; i <= 4; i++) {
          if (a[i] !~ /^[0-9][0-9]?[0-9]?$/ || a[i] + 0 > 255) return 0
        }
        return 1
      }
      {
        sub(/\r$/, "")
        sub(/#.*/, "")
        gsub(/^[ \t]+|[ \t]+$/, "")
        if ($0 == "") next
        if (length($0) > 64) next
        line = $0
        j = index(line, "/")
        if (j > 0) {
          p = substr(line, j + 1)
          line = substr(line, 1, j - 1)
          if (p !~ /^[0-9]+$/ || p + 0 > 32) next
        }
        if (!ok4(line)) next
        if (!seen[$0]++) print $0
      }' "$1" 2>/dev/null | head -n 20000
}

# 把 conf 的 game 解析成规则组名列表（每行一个，已去重）：
#   wangzhe        单组 → rules/wangzhe.txt
#   wangzhe,peace  多组叠加（逗号 / 分号 / 空格分隔，去重）
#   all            全部 → rules/*.txt
# 组名只允许 [A-Za-z0-9_-]；非法返回 1（V_WHY=badgame）
resolve_games() {
    _rg_raw=$1
    [ -n "$_rg_raw" ] || _rg_raw=wangzhe
    case "$_rg_raw" in
        [aA][lL][lL])
            [ -d "$RULES" ] || return 1
            for _rg_f in "$RULES"/*.txt; do
                [ -f "$_rg_f" ] || continue
                _rg_b=${_rg_f##*/}
                _rg_b=${_rg_b%.txt}
                case "$_rg_b" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
                echo "$_rg_b"
            done
            return 0
            ;;
    esac
    _rg_list=$(printf '%s' "$_rg_raw" | tr ',;' '  ')
    set -f
    for _rg_b in $_rg_list; do
        case "$_rg_b" in ''|*[!A-Za-z0-9_-]*) set +f; return 1 ;; esac
        echo "$_rg_b"
    done
    set +f
}

# 多组合并解析：逐文件 rules_parse → 合并去重 → 最多 20000 条
rules_files_parse() {
    for _rf_n in $1; do
        rules_parse "$RULES/$_rf_n.txt"
    done | awk '!seen[$0]++' | head -n 20000
}

load_raw() {
    gw_resolve
    GW=$_gr_gw; GWMODE=$_gr_mode; GWCFG=$_gr_raw
    GAME=$(cfg game); [ -n "$GAME" ] || GAME=wangzhe
    MARK=$(cfg mark); [ -n "$MARK" ] || MARK=$DEF_MARK
    TABLE=$(cfg table); [ -n "$TABLE" ] || TABLE=$DEF_TABLE
    PREF=$(cfg pref); [ -n "$PREF" ] || PREF=$DEF_PREF
    _nm=$(norm_mark "$MARK" 2>/dev/null) && MARK=$_nm || MARK=$DEF_MARK
    case "$TABLE" in ''|*[!0-9]*) TABLE=$DEF_TABLE ;; esac
    case "$PREF" in ''|*[!0-9]*) PREF=$DEF_PREF ;; esac
}

# 校验配置；通过返回 0，否则 V_WHY 给原因（nogw / badgw / norules / badgame / b盘...）
validate_config() {
    V_WHY=""
    gw_resolve
    V_GW=$_gr_gw; V_GWMODE=$_gr_mode; V_GWCFG=$_gr_raw
    V_GAME=$(cfg game); [ -n "$V_GAME" ] || V_GAME=wangzhe
    V_MARK=$(cfg mark); [ -n "$V_MARK" ] || V_MARK=$DEF_MARK
    V_TABLE=$(cfg table); [ -n "$V_TABLE" ] || V_TABLE=$DEF_TABLE
    V_PREF=$(cfg pref); [ -n "$V_PREF" ] || V_PREF=$DEF_PREF

    have_tools || { V_WHY=notools; return 1; }

    V_GNAMES=$(resolve_games "$V_GAME") || { V_WHY=badgame; return 1; }
    [ -n "$V_GNAMES" ] || { V_WHY=norules; return 1; }
    for _vg_n in $V_GNAMES; do
        [ -f "$RULES/$_vg_n.txt" ] || { V_WHY=norules; return 1; }
    done
    V_GAME=$(printf '%s\n' "$V_GNAMES" | awk 'BEGIN{ORS=""} {print (NR>1?",":"") $0}')
    _nm=$(norm_mark "$V_MARK" 2>/dev/null) || { V_WHY=badmark; return 1; }
    V_MARK="$_nm"
    case "$V_TABLE" in ''|*[!0-9]*) V_WHY=badspec; return 1 ;; esac
    [ "$V_TABLE" -ge 1 ] && [ "$V_TABLE" -le 4095 ] || { V_WHY=badspec; return 1; }
    case "$V_PREF" in ''|*[!0-9]*) V_WHY=badspec; return 1 ;; esac
    [ "$V_PREF" -ge 1 ] && [ "$V_PREF" -le 32766 ] || { V_WHY=badspec; return 1; }

    [ -n "$V_GW" ] || { V_WHY=nogw; return 1; }
    is_ipv4 "$V_GW" || { V_WHY=badgw; return 1; }

    V_COUNT=$(rules_files_parse "$V_GNAMES" | wc -l | tr -d ' ')
    case "$V_COUNT" in ''|*[!0-9]*) V_COUNT=0 ;; esac
    [ "$V_COUNT" -gt 0 ] || { V_WHY=norules; return 1; }
    return 0
}

set_exists()  { ipset list -n 2>/dev/null | grep -qx "$IPSET"; }
rule_exists() { ip rule show 2>/dev/null | grep -q "fwmark $MARK "; }
mark_exists() { iptables -w 2 -t mangle -S OUTPUT 2>/dev/null | grep -q -- "--match-set $IPSET "; }
is_active()   { set_exists && rule_exists && mark_exists; }

entries() {
    _gae=$(ipset list "$IPSET" -t 2>/dev/null | awk '/Number of entries/ { print $4; exit }')
    case "$_gae" in ''|*[!0-9]*) _gae=0 ;; esac
    echo "$_gae"
}

pkts() {
    _gap=$(iptables -w 2 -t mangle -L OUTPUT -v -n -x 2>/dev/null | awk -v s="$IPSET" '$0 ~ "match-set " s { print $1; exit }')
    case "$_gap" in ''|*[!0-9]*) _gap=0 ;; esac
    echo "$_gap"
}

do_clean() {
    # mangle 规则逐条删（可能因重复启用留了多条）；set 不存在时这里自然失败退出
    while iptables -w 2 -t mangle -D OUTPUT -m set --match-set "$IPSET" dst -j MARK --set-mark "$MARK" 2>/dev/null; do :; done
    while iptables -w 2 -t mangle -D PREROUTING -m set --match-set "$IPSET" dst -j MARK --set-mark "$MARK" 2>/dev/null; do :; done
    while ip rule del fwmark "$MARK" lookup "$TABLE" 2>/dev/null; do :; done
    ip route flush table "$TABLE" 2>/dev/null || true
    ipset destroy "$IPSET" 2>/dev/null || true
}

do_status() {
    load_raw
    _s=0; _r=0; _m=0; _e=0; _p=0
    if have_tools; then
        set_exists  && _s=1
        rule_exists && _r=1
        mark_exists && _m=1
        [ "$_e" = 0 ] && [ "$_s" = 1 ] && _e=$(entries)
        [ "$_m" = 1 ] && _p=$(pkts)
    fi
    _en=0; [ "$_s" = 1 ] && [ "$_r" = 1 ] && [ "$_m" = 1 ] && _en=1
    _why=""
    validate_config >/dev/null 2>&1 || _why="$V_WHY"
    _flag=0; [ -f "$FLAG" ] && _flag=1
    echo "enabled=$_en"
    echo "flag=$_flag"
    echo "set=$_s"
    echo "rule=$_r"
    echo "mark=$_m"
    echo "entries=$_e"
    echo "pkts=$_p"
    echo "gw=$GW"
    echo "gwmode=$GWMODE"
    echo "gwcfg=$GWCFG"
    echo "game=$GAME"
    echo "markv=$MARK"
    echo "table=$TABLE"
    echo "pref=$PREF"
    echo "why=$_why"
}

do_state() {
    load_raw
    if have_tools && is_active; then
        echo "on $(entries)"
        return 0
    fi
    if validate_config >/dev/null 2>&1; then
        echo "off"
    else
        echo "unconfigured"
    fi
    return 0
}

do_enable() {
    validate_config || { say "enable fail: $V_WHY"; echo "ERR $V_WHY"; return 1; }
    GW=$V_GW; MARK=$V_MARK; TABLE=$V_TABLE; PREF=$V_PREF; GAME=$V_GAME
    [ "$V_GWMODE" = fallback ] && say "gw $V_GWCFG 不在直连网段，自动回退默认网关 $V_GW"
    [ "$V_GWMODE" = auto ] && say "gw 自动取默认网关 $V_GW"

    _tmp=/tmp/.u60-gameacc.$$
    rules_files_parse "$V_GNAMES" > "$_tmp" 2>/dev/null || { rm -f "$_tmp"; say "enable fail: parse"; echo "ERR parse"; return 1; }
    _n=$(wc -l < "$_tmp" 2>/dev/null | tr -d ' ')
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    if [ "$_n" -le 0 ]; then
        rm -f "$_tmp"; say "enable fail: rules empty"; echo "ERR norules"; return 1
    fi
    {
        echo "create $IPSET hash:net family inet counters -exist"
        echo "flush $IPSET"
        sed "s|^|add $IPSET |" "$_tmp"
    } > "$_tmp.set" 2>/dev/null
    rm -f "$_tmp"

    do_clean
    if ! ipset restore < "$_tmp.set" 2>/dev/null; then
        rm -f "$_tmp.set"; say "enable fail: ipset restore"; do_clean; echo "ERR ipset"; return 1
    fi
    rm -f "$_tmp.set"
    if ! iptables -w 2 -t mangle -I OUTPUT 1 -m set --match-set "$IPSET" dst -j MARK --set-mark "$MARK" 2>/dev/null; then
        say "enable fail: iptables OUTPUT"; do_clean; echo "ERR iptables"; return 1
    fi
    if ! iptables -w 2 -t mangle -I PREROUTING 1 -m set --match-set "$IPSET" dst -j MARK --set-mark "$MARK" 2>/dev/null; then
        say "enable fail: iptables PREROUTING"; do_clean; echo "ERR iptables"; return 1
    fi
    if ! ip rule add fwmark "$MARK" lookup "$TABLE" pref "$PREF" 2>/dev/null; then
        say "enable fail: ip rule add"; do_clean; echo "ERR iprule"; return 1
    fi
    if ! ip route replace default via "$GW" table "$TABLE" 2>/dev/null; then
        say "enable fail: ip route replace via $GW table $TABLE"; do_clean; echo "ERR iproute"; return 1
    fi
    if ! is_active; then
        say "enable fail: verify"; do_clean; echo "ERR verify"; return 1
    fi
    mkdir -p "$ROOT" 2>/dev/null
    : > "$FLAG" 2>/dev/null
    say "enabled: gw=$GW mark=$MARK table=$TABLE pref=$PREF game=$GAME rules=$_n"
    echo "OK enabled rules=$_n"
    return 0
}

do_disable() {
    load_raw
    if have_tools; then do_clean; fi
    rm -f "$FLAG" 2>/dev/null
    say "disabled (mark=$MARK table=$TABLE)"
    echo "OK disabled"
    return 0
}

do_toggle() {
    load_raw
    if have_tools && is_active; then
        do_disable
    else
        do_enable
    fi
}

do_restore() {
    [ -f "$FLAG" ] || { echo "skip: not enabled"; return 0; }
    do_enable
}

do_ensure() {
    [ -f "$FLAG" ] || return 0
    have_tools || return 0
    load_raw
    if is_active; then return 0; fi
    validate_config || return 0
    say "ensure: missing state, re-apply"
    do_enable
}

# 写回 conf 的单项（保留注释与其它行；没有该键则追加）
# 返回输出：OK saved <key>=<val> [reloaded=1] / WARN saved ... reload failed / ERR <why>
do_confset() {
    _ck=${1:-}; _cv=${2:-}
    case "$_ck" in
        gw)
            case "$_cv" in
                [aA][uU][tT][oO]) _cv=auto ;;
                *) is_ipv4 "$_cv" || { echo "ERR badgw"; return 1; } ;;
            esac
            ;;
        game)
            _cg=$(resolve_games "$_cv") || { echo "ERR badgame"; return 1; }
            [ -n "$_cg" ] || { echo "ERR norules"; return 1; }
            for _cn in $_cg; do
                [ -f "$RULES/$_cn.txt" ] || { echo "ERR norules"; return 1; }
            done
            _cc=$(rules_files_parse "$_cg" | wc -l | tr -d ' ')
            case "$_cc" in ''|*[!0-9]*) _cc=0 ;; esac
            [ "$_cc" -gt 0 ] || { echo "ERR norules"; return 1; }
            ;;
        *) echo "ERR badkey"; return 2 ;;
    esac
    [ -f "$CONF" ] || { mkdir -p "$ROOT" 2>/dev/null; : > "$CONF" 2>/dev/null; }
    _ct=/tmp/.u60-gameacc.conf.$$
    awk -v k="$_ck" -v v="$_cv" '
      BEGIN { done = 0 }
      { sub(/\r$/, "") }
      /^[ \t]*#/ || index($0, "=") == 0 { print; next }
      {
        kk = substr($0, 1, index($0, "=") - 1)
        gsub(/[ \t]/, "", kk)
        if (kk == k) { if (!done) { print k "=" v; done = 1 } ; next }
        print
      }
      END { if (!done) print k "=" v }
    ' "$CONF" > "$_ct" 2>/dev/null && mv -f "$_ct" "$CONF" 2>/dev/null || {
        rm -f "$_ct" 2>/dev/null
        echo "ERR write"
        return 1
    }
    say "confset $_ck=$_cv"
    if [ -f "$FLAG" ]; then
        _cored=$(do_enable 2>&1); _corc=$?
        if [ "$_corc" -ne 0 ]; then
            say "confset saved but reload failed: $_cored"
            echo "WARN saved $_ck=$_cv reload=$_cored"
            return 3
        fi
        echo "OK saved $_ck=$_cv reloaded=1"
        return 0
    fi
    echo "OK saved $_ck=$_cv reloaded=0"
    return 0
}

do_count() {
    _cg=$(resolve_games "${1:-}") || { echo 0; return 0; }
    if [ -z "${1:-}" ]; then
        load_raw
        _cg=$(resolve_games "$GAME") || { echo 0; return 0; }
    fi
    [ -n "$_cg" ] || { echo 0; return 0; }
    for _cn in $_cg; do
        [ -f "$RULES/$_cn.txt" ] || { echo 0; return 0; }
    done
    _cc=$(rules_files_parse "$_cg" | wc -l | tr -d ' ')
    case "$_cc" in ''|*[!0-9]*) _cc=0 ;; esac
    echo "$_cc"
}

case "${1:-status}" in
    state)   do_state ;;
    status)  do_status ;;
    enable)  do_enable ;;
    disable) do_disable ;;
    toggle)  do_toggle ;;
    apply|reload) do_enable ;;
    restore) do_restore ;;
    ensure)  do_ensure ;;
    confset) do_confset "$2" "$3" ;;
    count)   do_count "$2" ;;
    clean)   load_raw; have_tools && do_clean ;;
    *) echo "usage: $0 state|status|enable|disable|toggle|apply|restore|ensure|confset <key> <val>|count [game]" >&2; exit 2 ;;
esac
