#!/bin/sh
# U60Pro 新面孔 · 长按电源菜单「重启至 OpenWrt」触摸旁路（v0.4.6.7）
# 仿 openwrt-Mu5250 native-screen/src/stock_hook.c 的思路，但不 hook 任何二进制。
#
# 为什么需要它（反汇编 u60pro-devui 确认）：
#   屏幕程序有两套点击分发——
#     · 普通页面（0x404a70）：先写 "tap: click x,y page=… act=…" 到
#       /tmp/u60pro-devui.log，再处理；桥(screen-update.sh)靠这行收 act。
#     · 长按电源弹出的 menu.html（0x4028c0）：不写日志，且只识别
#       act:close / act:poweroff / act:reboot 三个原生动作（带两连击确认），
#       其它 act:… 一律忽略。
#   所以 menu.html 里的 act:owrt:go 永远到不了桥，点击日志一片空白。
#
# 本脚本做的事（和原厂 stock_hook 一样直接读 /dev/input）：
#   1) 监听电源键 KEY_POWER：按住 >= 1.5s 再松手（长按菜单已弹出）→ 进入「待命」；
#   2) 待命后第一次「点击」（触摸停留 <= 0.9s、位移 <= 30px）：
#        · 落点在菜单最底部「重启至 OpenWrt」按钮矩形内
#          （逻辑坐标 320x480：x 18..302，y 408..462；面板倒装 → 原始坐标 180° 翻转）；
#        · 且这次点击没有在 devui 日志里新增 "tap: click"（正常页面一定会写，
#          菜单页不会）→ 判定为点了 OpenWrt 按钮 → 执行与 owrt_switch 相同动作：
#          u60-bootctl persistent（失败则写状态兜底）→ sync → 1 秒后 reboot；
#   3) 落点不对（关机/重启/取消）或日志里出现 tap: click（普通页面）→ 只清「待命」。
#
# 失败安全：必须同时满足「刚长按过电源键 + 点在按钮矩形 + 无 tap: click 日志」才动作；
#           找不到 u60-bootctl 时只记日志不重启。
# 耗电：亮屏时 20Hz 轮询两个缓冲文件（不重开设备）；息屏 1Hz 睡眠，几乎为零。
#
# 调试日志：/tmp/u60-owrt-tap.log
# 可调环境变量：NF_OWRT_TAP_DEV / NF_OWRT_TAP_PWR / NF_OWRT_TAP_BL / NF_OWRT_TAP_DVLOG
#
# SPDX-License-Identifier: MIT
# 版权声明：本文件为「U60Pro 新面孔」套件（作者：新面孔 / 爱哭小鬼）的一部分，
# 未经许可不得摘除本声明或用于闭源再分发。

D=/data/plugins/u60pro-devui
DEV=${NF_OWRT_TAP_DEV:-/dev/input/event3}
PWR=${NF_OWRT_TAP_PWR:-}
BL=${NF_OWRT_TAP_BL:-/sys/class/leds/led:lcd/brightness}
DVLOG=${NF_OWRT_TAP_DVLOG:-/tmp/u60pro-devui.log}
CTL=/data/openwrt-custom/bin/u60-bootctl
BASE=/data/openwrt-custom
LOG=/tmp/u60-owrt-tap.log
BUF=/tmp/u60-owrt-tap.buf
PBUF=/tmp/u60-owrt-tap.pbuf
PIDF=/tmp/u60-owrt-tap.pid
CATF=/tmp/u60-owrt-tap.catpid
PCATF=/tmp/u60-owrt-tap.pcatpid

# 按钮矩形（逻辑坐标，320x480）。menu.html 的 .sheet 底部锚定：
# bottom:10 + padding-bottom:12 + .pwo 高 46 → 按钮 y=412..458；左右 padding 12 → x=22..298。
# 取 ±4px 容差。{{QBMENU}} 恒为空串（二进制里该 token 替换值就是空），不影响位置。
RX1=${NF_OWRT_TAP_RX1:-18}
RX2=${NF_OWRT_TAP_RX2:-302}
RY1=${NF_OWRT_TAP_RY1:-408}
RY2=${NF_OWRT_TAP_RY2:-462}

HOLD_MS=${NF_OWRT_TAP_HOLD_MS:-1500}   # 长按电源键判据（菜单长按阈值约 1.4s，取 1.5s 更稳）
ARM_MS=${NF_OWRT_TAP_ARM_MS:-20000}   # 「待命」有效期
TAP_MS=${NF_OWRT_TAP_TAP_MS:-900}     # 点击判定：按下到抬起上限
MOVE_PX=${NF_OWRT_TAP_MOVE_PX:-30}    # 点击判定：最大位移（超过算滑动，忽略）
LOGCHK_MS=${NF_OWRT_TAP_LOGCHK_MS:-300}  # 抬手后等 devui 写 tap: click 的时间

log() {
    printf '%s %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$LOG" 2>/dev/null
    [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 32768 ] && { tail -c 16384 "$LOG" > "$LOG.n" 2>/dev/null && mv -f "$LOG.n" "$LOG" 2>/dev/null; }
    return 0
}

now_ms() {
    t=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
    case "$t" in ''|*[!0-9.]*) echo 0; return ;; esac
    s=${t%%.*}; f=${t#*.}
    while [ ${#f} -lt 3 ]; do f="${f}0"; done
    f=$(printf '%s' "$f" | cut -c1-3)
    echo $((s * 1000 + f))
}

bl_on() {
    v=
    read -r v < "$BL" 2>/dev/null
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    [ "$v" -gt 0 ]
}

# 找电源键设备：/sys/class/input/eventN/device/name 里带 keys/power/pwr/kpd 的优先
find_pwr() {
    for f in /sys/class/input/event*/device/name; do
        [ -r "$f" ] || continue
        nm=$(cat "$f" 2>/dev/null)
        ev=$(basename "$(dirname "$(dirname "$f")")")
        case "$nm" in
            *[Pp]ower*|*[Pp]wr*|*[Kk]ey*|*[Kk]pd*|*gpio-keys*|*[Gg][Pp][Ii][Oo]*)
                case "$nm" in *ouch*|*[Tt]ouch*|*[Ss]ensor*|*[Aa]ccel*|*[Hh]all*) continue ;; esac
                [ "$ev" = "$(basename "$DEV")" ] && continue
                echo "/dev/input/$ev"; return 0
                ;;
        esac
    done
    return 1
}

cat_alive() {  # $1 catpid 文件 $2 缓冲文件 $3 设备
    cp=
    read -r cp < "$1" 2>/dev/null
    if [ -n "$cp" ] && kill -0 "$cp" 2>/dev/null; then return 0; fi
    cat "$3" >>"$2" 2>/dev/null &
    echo $! >"$1"
    log "CAT_RESTART dev=$3 pid=$(cat "$1" 2>/dev/null)"
}

cleanup() {
    [ -f "$CATF" ] && kill -9 "$(cat "$CATF" 2>/dev/null)" 2>/dev/null
    [ -f "$PCATF" ] && kill -9 "$(cat "$PCATF" 2>/dev/null)" 2>/dev/null
    rm -f "$PIDF"
    log "EXIT"
}

# 从缓冲文件按 24 字节一条读事件：设置 EV_T(类型) EV_C(码) EV_V(值，有符号32位)
read_ev() {   # $1 缓冲文件 $2 第几条（0 起）
    dd if="$1" of=/tmp/u60-owrt-tap.ev bs=24 count=1 skip="$2" 2>/dev/null
    # shellcheck disable=SC2046
    set -- $(od -An -tu1 -v -w24 /tmp/u60-owrt-tap.ev 2>/dev/null | tr -d '\n')
    [ $# -ge 24 ] || return 1
    EV_T=$(( ${17} + ${18} * 256 ))
    EV_C=$(( ${19} + ${20} * 256 ))
    EV_V=$(( ${21} + ${22} * 256 + ${23} * 65536 + ${24} * 16777216 ))
    [ "${24}" -ge 128 ] && EV_V=$(( EV_V - 4294967296 ))
    return 0
}

do_switch() {
    if [ ! -x "$CTL" ]; then
        log "SKIP 未安装 OpenWrt（$CTL 不可执行），不重启"
        return 0
    fi
    log "SWITCH u60-bootctl persistent"
    if ! "$CTL" persistent >>"$LOG" 2>&1; then
        # 与 stock_hook.c / owrt_switch 一致：bootctl 异常时直接写状态文件兜底
        rm -f "$BASE/DISABLE" "$BASE/state/poweroff_charger_once" 2>/dev/null
        mkdir -p "$BASE/state" 2>/dev/null
        echo 0 >"$BASE/state/boot_fail_count" 2>/dev/null
        echo persistent >"$BASE/state/boot_mode" 2>/dev/null
        log "bootctl failed, wrote state directly"
    fi
    sync
    log "REBOOT in 1s"
    ( sleep 1; /sbin/reboot 2>/dev/null || reboot 2>/dev/null || /sbin/reboot -f ) >/dev/null 2>&1 &
}

# 判定命中后：等 0.3s 看 devui 有没有写 tap: click
verify_and_fire() {   # $1 逻辑 x  $2 逻辑 y  $3 原始 x  $4 原始 y
    sleep 0.3 2>/dev/null
    sz=$(wc -c < "$DVLOG" 2>/dev/null); [ -n "$sz" ] || sz=0
    if [ "$sz" -lt "$base_log" ]; then
        log "ABORT 日志被截断无法核对（size=$sz base=$base_log） raw=$3,$4"
        return 0
    fi
    if [ "$sz" -gt "$base_log" ]; then
        if tail -c +$((base_log + 1)) "$DVLOG" 2>/dev/null | grep -q 'tap: click'; then
            log "ABORT 本次点击有 tap: click（普通页面，非菜单） raw=$3,$4 logical=$1,$2"
            return 0
        fi
    fi
    log "HIT 菜单 OpenWrt 按钮 raw=$3,$4 logical=$1,$2"
    do_switch
}

# 一次触摸结束（抬起）时评判：仅「待命」状态下、点击形态、落在按钮矩形内才算
eval_tap() {   # $1 来源标记（日志用）
    [ "$arm" = 1 ] || return 0
    arm=0
    dur=$(( $(now_ms) - down_ms ))
    # 极短触摸可能没带坐标，退回最后已知坐标
    [ "$max_x" -lt 0 ] && { min_x=$raw_x; max_x=$raw_x; }
    [ "$max_y" -lt 0 ] && { min_y=$raw_y; max_y=$raw_y; }
    dx=$((max_x - min_x)); dy=$((max_y - min_y))
    if [ "$dur" -gt "$TAP_MS" ] || [ "$dx" -gt "$MOVE_PX" ] || [ "$dy" -gt "$MOVE_PX" ]; then
        log "IGNORE 非点击($1) dur=${dur}ms move=$dx,$dy"
        return 0
    fi
    # 180° 翻转（与 stock_hook.c 一致：U60 Pro 面板倒装）
    lx=$((319 - raw_x)); ly=$((479 - raw_y))
    if [ "$lx" -ge "$RX1" ] && [ "$lx" -le "$RX2" ] \
       && [ "$ly" -ge "$RY1" ] && [ "$ly" -le "$RY2" ]; then
        log "CAND($1) raw=$raw_x,$raw_y logical=$lx,$ly dur=${dur}ms move=$dx,$dy"
        verify_and_fire "$lx" "$ly" "$raw_x" "$raw_y"
    else
        log "TAP($1) 落点在按钮外 logical=$lx,$ly raw=$raw_x,$raw_y"
    fi
    return 0
}

# ── 前置检查 ──────────────────────────────────────────────────────────
[ -r "$DEV" ] || { log "FATAL 触摸设备不可读 $DEV"; exit 1; }
[ -e "$BL" ]  || { log "FATAL 背光节点不存在 $BL"; exit 1; }

if [ -f "$PIDF" ]; then
    old=$(cat "$PIDF" 2>/dev/null)
    if [ -n "$old" ] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null \
       && tr '\0' ' ' 2>/dev/null < /proc/$old/cmdline | grep -q "owrt-tap"; then
        log "ALREADY_RUNNING pid=$old"
        exit 0
    fi
fi
echo $$ >"$PIDF" 2>/dev/null
# 收到 TERM/INT 时先清理再显式退出（只 trap cleanup 不会结束主循环，进程会残留）
trap 'cleanup; trap - EXIT INT TERM; exit 0' INT TERM
trap cleanup EXIT

[ -n "$PWR" ] || PWR=$(find_pwr)
log "START pid=$$ dev=$DEV pwr=${PWR:-NONE} rect=$RX1..$RX2,$RY1..$RY2 hold=$HOLD_MS"
# 把输入设备名记进日志，方便排查设备名不匹配
for f in /sys/class/input/event*/device/name; do
    [ -r "$f" ] && log "  input $(basename "$(dirname "$(dirname "$f")")")=$(cat "$f" 2>/dev/null)"
done

rm -f "$BUF"
cat "$DEV" >>"$BUF" 2>/dev/null &
echo $! >"$CATF"
if [ -n "$PWR" ] && [ -r "$PWR" ]; then
    rm -f "$PBUF"
    cat "$PWR" >>"$PBUF" 2>/dev/null &
    echo $! >"$PCATF"
else
    log "WARN 未找到电源键设备：菜单内触摸无法武装（功能等于关闭，不影响其它）"
fi

# ── 状态 ──────────────────────────────────────────────────────────────
toff=0; poff=0
arm=0; arm_ms=0; base_log=0
pwr_down=0; pwr_down_ms=0
touching=0; down_ms=0; min_x=0; max_x=0; min_y=0; max_y=0
raw_x=0; raw_y=0
lastev_size=0

offtick=0
while :; do
    # 亮屏判定：息屏时只做 1Hz 心跳（几乎不耗电），缓冲直接清空
    if ! bl_on; then
        if [ "$arm" = 1 ]; then arm=0; log "DISARM 息屏"; fi
        if [ -f "$BUF" ]; then : >"$BUF" 2>/dev/null; fi
        if [ -f "$PBUF" ]; then : >"$PBUF" 2>/dev/null; fi
        toff=0; poff=0; touching=0; arm=0
        offtick=$((offtick + 1))
        if [ $((offtick % 10)) = 0 ]; then   # 每 10 秒确认一次采集进程还活着
            cat_alive "$CATF" "$BUF" "$DEV"
            if [ -n "$PWR" ] && [ -r "$PWR" ]; then cat_alive "$PCATF" "$PBUF" "$PWR"; fi
        fi
        sleep 1 2>/dev/null
        continue
    fi
    offtick=0
    cat_alive "$CATF" "$BUF" "$DEV"
    if [ -n "$PWR" ] && [ -r "$PWR" ]; then cat_alive "$PCATF" "$PBUF" "$PWR"; fi

    # 过期清待命
    if [ "$arm" = 1 ]; then
        t=$(now_ms)
        [ $((t - arm_ms)) -gt "$ARM_MS" ] && { arm=0; log "DISARM 超时"; }
    fi

    # ── 电源键缓冲解析 ──
    psz=0
    if [ -n "$PWR" ] && [ -f "$PBUF" ]; then
        psz=$(stat -c %s "$PBUF" 2>/dev/null); case "$psz" in ''|*[!0-9]*) psz=0 ;; esac
        if [ "$psz" -lt "$poff" ]; then poff=0; fi
        while [ $((psz - poff)) -ge 24 ]; do
            if read_ev "$PBUF" $((poff / 24)); then
                poff=$((poff + 24))
                if [ "$EV_T" = 1 ] && [ "$EV_C" = 116 ]; then
                    if [ "$EV_V" = 1 ]; then
                        pwr_down=1; pwr_down_ms=$(now_ms)
                    elif [ "$EV_V" = 0 ] && [ "$pwr_down" = 1 ]; then
                        held=$(( $(now_ms) - pwr_down_ms ))
                        pwr_down=0
                        if [ "$held" -ge "$HOLD_MS" ]; then
                            # 长按电源键：菜单已弹出 → 待命，记录当前 devui 日志长度作为基线
                            arm=1; arm_ms=$(now_ms)
                            base_log=$(wc -c < "$DVLOG" 2>/dev/null); case "$base_log" in ''|*[!0-9]*) base_log=0 ;; esac
                            log "ARM 电源键长按 ${held}ms base_log=$base_log"
                        fi
                    fi
                fi
            else
                break
            fi
        done
        if [ "$poff" -gt 131072 ]; then : >"$PBUF" 2>/dev/null; poff=0; fi
    fi

    # ── 触摸缓冲解析 ──
    tsz=$(stat -c %s "$BUF" 2>/dev/null); case "$tsz" in ''|*[!0-9]*) tsz=0 ;; esac
    if [ "$tsz" -lt "$toff" ]; then toff=0; touching=0; fi
    while [ $((tsz - toff)) -ge 24 ]; do
        if ! read_ev "$BUF" $((toff / 24)); then break; fi
        toff=$((toff + 24))
        case "$EV_T" in
            3)  # EV_ABS
                case "$EV_C" in
                    53) raw_x=$EV_V
                        if [ "$touching" = 1 ]; then
                            [ "$EV_V" -lt "$min_x" ] && min_x=$EV_V
                            [ "$EV_V" -gt "$max_x" ] && max_x=$EV_V
                        fi
                        ;;
                    54) raw_y=$EV_V
                        if [ "$touching" = 1 ]; then
                            [ "$EV_V" -lt "$min_y" ] && min_y=$EV_V
                            [ "$EV_V" -gt "$max_y" ] && max_y=$EV_V
                        fi
                        ;;
                    57) # ABS_MT_TRACKING_ID：>=0 按下，-1 抬起
                        if [ "$EV_V" -ge 0 ]; then
                            if [ "$touching" = 0 ]; then
                                touching=1; down_ms=$(now_ms)
                                min_x=99999; max_x=-1; min_y=99999; max_y=-1
                            fi
                        elif [ "$touching" = 1 ]; then
                            touching=0
                            eval_tap "trk"
                        fi
                        ;;
                esac
                ;;
            1)  # EV_KEY
                if [ "$EV_C" = 330 ]; then  # BTN_TOUCH
                    if [ "$EV_V" = 1 ]; then
                        if [ "$touching" = 0 ]; then
                            touching=1; down_ms=$(now_ms)
                            min_x=99999; max_x=-1; min_y=99999; max_y=-1
                        fi
                    elif [ "$touching" = 1 ]; then
                        touching=0
                        eval_tap "btn"
                    fi
                fi
                ;;
        esac
    done
    if [ "$toff" -gt 131072 ]; then : >"$BUF" 2>/dev/null; toff=0; fi

    # 没有新事件就短睡；设备上触摸事件很少，绝大多数时间停在这里
    if [ $((tsz - toff)) -lt 24 ] && [ $((psz - poff)) -lt 24 ]; then
        sleep 0.05 2>/dev/null || sleep 1
    fi
done
