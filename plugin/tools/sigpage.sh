#!/bin/sh
# 【v0.4.7.8】网络页 4G/5G 制式自适应（配合 ui/03-signal.html 的 NFSIG-* 标记块）
#
# 背景：联通卡只驻留 4G LTE（B3）时，03-signal.html 里写死的「5G信号」标题
# 以及取 5G NR 字段的 {{RSRQ}} / {{ARFCN}} / {{PCI}} 会变成「5G信号 +
# RSRQ 0 dB + ARFCN/PCI 0 · 0」的假象；而「频段 / 带宽」已经切到了 LTE。
# u60pro-devui 的 read_template_cached() 每次按文件 mtime 重读模板，所以
# 这里按 datad(9470)/state 的真实制式维护三个标记块，无需改二进制、无需重启屏幕：
#   · 5G：恢复原始「5G信号」与 {{RSRQ}} / {{ARFCN}} / {{PCI}} 占位符（实时）
#   · 4G：标题改「4G信号」，RSRQ 优先取 lte_rsrq，ARFCN/PCI 取 LTE 频点/PCI；
#         无有效值时显示 --，绝不把 0 当测量值显示
# 由 guard.sh 每 10 秒调用一次；cmp -s 保证无变化不写文件、不触发重绘。
#
# 环境覆盖（便于离线桩测）：SIGPAGE_STATE / SIGPAGE_TPL

D=/data/plugins/u60pro-devui
TPL="${SIGPAGE_TPL:-$D/ui/03-signal.html}"
STATE_URL="${SIGPAGE_STATE:-http://127.0.0.1:9470/state}"
[ -f "$TPL" ] || exit 0
grep -q '<!--NFSIG-T-->' "$TPL" 2>/dev/null || exit 0

jval() { # $1=json $2=key -> 首个非空标量值
    printf '%s' "$1" | tr ',{}' '\n\n\n' \
        | sed -n 's/^[[:space:]]*"\{0,1\}'"$2"'"\{0,1\}[[:space:]]*:[[:space:]]*"\{0,1\}\([^",[:space:]]*\).*/\1/p' \
        | grep -v '^$' | head -1
}

jvalid() { # 排除空 / 0 / -- / null 等无效占位
    _v="$1"
    [ -n "$_v" ] || return 1
    case "$_v" in
        0|0.0|0.00|--|null|none|N/A|n/a) return 1 ;;
    esac
    return 0
}

jfirst() { # 依次尝试多个候选字段名，跳过 0 / -- 等无效占位
    _j="$1"; shift
    for _k in "$@"; do
        _v="$(jval "$_j" "$_k")"
        if jvalid "$_v"; then printf '%s' "$_v"; return 0; fi
    done
    return 1
}

# 读 datad 状态快照；取不到就不动模板（宁可保持原样，也不误切）
if [ -f "$STATE_URL" ]; then
    JSON="$(cat "$STATE_URL" 2>/dev/null)"
else
    JSON="$(curl -s -m 2 "$STATE_URL" 2>/dev/null)"
fi
[ -n "$JSON" ] || exit 0

WAN="$(jfirst "$JSON" wan_status current_wan_status radio_network_type network_type)"
NRBAND="$(jfirst "$JSON" radio_nr_band nr_band)"
LTEBAND="$(jfirst "$JSON" radio_lte_bands lte_bands)"
MODE=""
case "$WAN" in
    *5G*|*NR*|*SA*|*NSA*) MODE=5g ;;
    *4G*|*LTE*)          MODE=4g ;;
esac
if [ -z "$MODE" ]; then
    if [ -n "$NRBAND" ] && [ "$NRBAND" != 0 ] && [ "$NRBAND" != -- ]; then
        MODE=5g
    elif [ -n "$LTEBAND" ] && [ "$LTEBAND" != 0 ] && [ "$LTEBAND" != -- ]; then
        MODE=4g
    else
        exit 0
    fi
fi

T_5G='5G信号'
Q_5G='<span class="nfx2b"><i class="good" style="width:{{RSRQ_W}}%"></i></span><span class="nfx2v">{{RSRQ}}<em>dB</em></span>'
A_5G='<span class="nfxllv">{{ARFCN}} · {{PCI}}</span>'

if [ "$MODE" = 5g ]; then
    T_NEW="$T_5G"; Q_NEW="$Q_5G"; A_NEW="$A_5G"
else
    T_NEW='4G信号'
    RSRQ="$(jfirst "$JSON" radio_lte_rsrq lte_rsrq)"
    if printf '%s' "$RSRQ" | grep -Eq '^-[0-9]+(\.[0-9]+)?$' \
       && [ "$(printf '%s' "$RSRQ" | awk '{print ($1>=-30 && $1<=-1)?1:0}')" = 1 ]; then
        PW="$(printf '%s' "$RSRQ" | awk '{w=int(($1+25)*4); print (w<0?0:(w>100?100:w))}')"
        Q_NEW="<span class=\"nfx2b\"><i class=\"good\" style=\"width:${PW}%\"></i></span><span class=\"nfx2v\">${RSRQ}<em>dB</em></span>"
    else
        Q_NEW='<span class="nfx2b"><i class="good" style="width:0%"></i></span><span class="nfx2v">--<em></em></span>'
    fi
    FCN="$(jfirst "$JSON" radio_lte_channel lte_action_channel Lte_fcn lte_fcn earfcn)"
    PCI="$(jfirst "$JSON" radio_lte_pci lte_pci Lte_pci)"
    [ -n "$FCN" ] && [ "$FCN" != 0 ] && [ "$FCN" != -- ] || FCN='--'
    [ -n "$PCI" ] && [ "$PCI" != 0 ] && [ "$PCI" != -- ] || PCI='--'
    A_NEW="<span class=\"nfxllv\">${FCN} · ${PCI}</span>"
fi

sed_sub() { # $1=file $2=begin $3=end $4=replacement
    _r="$(printf '%s' "$4" | sed 's/[\\&|]/\\&/g')"
    sed "s|$2.*$3|$2${_r}$3|" "$1"
}

T1="$TPL.nf1.$$"; T2="$TPL.nf2.$$"; TMP="$TPL.nf.$$"
if sed_sub "$TPL" '<!--NFSIG-T-->' '<!--NFSIG-TE-->' "$T_NEW" > "$T1" 2>/dev/null \
   && sed_sub "$T1" '<!--NFSIG-Q-->' '<!--NFSIG-QE-->' "$Q_NEW" > "$T2" 2>/dev/null \
   && sed_sub "$T2" '<!--NFSIG-A-->' '<!--NFSIG-AE-->' "$A_NEW" > "$TMP" 2>/dev/null; then
    if [ -s "$TMP" ] && grep -q '<!--NFSIG-T-->' "$TMP" \
       && grep -q '<!--NFSIG-Q-->' "$TMP" && grep -q '<!--NFSIG-A-->' "$TMP"; then
        cmp -s "$TPL" "$TMP" || mv -f "$TMP" "$TPL"
    fi
fi
rm -f "$T1" "$T2" "$TMP"
