#!/bin/sh
# 透明玻璃效果开关：往 ui/style.css 末尾幂等增删「纯色覆盖」块，并同步
# /tmp/nf-noglass（屏幕程序据此跳过 glass3d 绘制）。渲染器只在启动时读一次
# noglass 标志，所以切换后由 screen-update.sh 重启屏幕程序生效。
# 状态标记：/data/.nf-glass-off（存在 = 关闭玻璃，纯色外观；升级/重启不丢）
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd) || exit 1
F="$ROOT/ui/style.css"
OFF=/data/.nf-glass-off
TMPFLAG=/tmp/nf-noglass
fail() { echo "ERROR: $*" >&2; exit 1; }
[ -s "$F" ] || fail 'style.css missing'
case "${1:-}" in
read)
  if [ -f "$OFF" ]; then echo off; else echo on; fi
  exit 0;;
apply) ;;
off)
  : > "$OFF" 2>/dev/null || fail 'cannot write state'
  ;;
on)
  rm -f "$OFF" 2>/dev/null
  ;;
*) fail 'use read | apply | on | off';;
esac
# 屏幕程序的 3D 玻璃总开关（/tmp 重启会清空，start.sh 每次启动也会按 OFF 恢复）
if [ -f "$OFF" ]; then : > "$TMPFLAG" 2>/dev/null; else rm -f "$TMPFLAG" 2>/dev/null; fi

LOCK="$ROOT/ui/.appearance-lock"
mkdir "$LOCK" 2>/dev/null || fail 'busy; retry later'
T="$F.glass-tmp.$$"
trap 'rm -f "$T"; rmdir "$LOCK" 2>/dev/null' EXIT
trap 'exit 1' HUP INT TERM
# 标记块必须成对（0 对或 1 对），损坏则不动文件
awk '/NF-GLASS-OFF-BEGIN/{b++} /NF-GLASS-OFF-END/{e++} END{exit !((b==0 && e==0)||(b==1 && e==1))}' "$F" || fail 'invalid markers'
awk '/NF-GLASS-OFF-BEGIN/{p=1;next} /NF-GLASS-OFF-END/{p=0;next} !p{print}' "$F" > "$T" || fail 'write failed'
if [ -f "$OFF" ]; then
cat >> "$T" <<'NFGLASSEOF'
/* ==== NF-GLASS-OFF-BEGIN ==== */
/* 透明玻璃效果关闭：由 tools/glass-mode.sh 按 /data/.nf-glass-off 自动增删。
 * 卡片/弹窗/通知面板/返回键等改为不透明纯色，不再走半透明渐变玻璃合成。 */
body.dark  .card { background: #1e2128 !important; }
body.light .card { background: #f5f7fb !important; }
body.dark  .card.hsrmode { background: #1c2627 !important; }
body.light .card.hsrmode { background: #e9f5f5 !important; }
body.dark  .card.warn { background: #6b271f !important; }
body.light .card.warn { background: #fce4df !important; }
body.dark  .card.info { background: #1a3a63 !important; }
body.light .card.info { background: #e0ecfd !important; }
body.dark  .card.tile.on, body.dark .card.wide { background: #243e6e !important; }
body.light .card.tile.on, body.light .card.wide { background: #d9e7ff !important; }
body.dark  .card.nbr-arm, body.dark .card.tl2.busy, body.dark .card.blnow.warn { background: #652520 !important; }
body.light .card.nbr-arm, body.light .card.tl2.busy, body.light .card.blnow.warn { background: #fee4df !important; }
body.dark  .card.txo.on, body.light .card.txo.on { background: #2f6fe0 !important; }
body.dark  .card.rlpt2, body.dark .card.rlwc { background: #3a332c !important; }
body.light .card.rlpt2, body.light .card.rlwc { background: #f4efe6 !important; }
body.dark  .card.setcard, body.dark.wifi .card.setcard { background: #2b2f38 !important; }
body.light .card.setcard, body.light.wifi .card.setcard { background: #e9edf5 !important; }
body.dark  .card.rltop, body.dark .card.rlmenu, body.dark .card.rlcfg, body.dark .card.rlhero { background: #1e2128 !important; }
body.light .card.rltop, body.light .card.rlmenu, body.light .card.rlcfg, body.light .card.rlhero { background: #f5f7fb !important; }
body.dark  .card.wmh.m0 { background: #2a4a7f !important; }
body.dark  .card.wmh.m1 { background: #1a605d !important; }
body.dark  .card.wmh.m2 { background: #20633e !important; }
body.dark  .card.wmh.m3 { background: #74531c !important; }
body.dark  .card.wmh.m4 { background: #145d6d !important; }
body.dark  .card.wmh.m5 { background: #703156 !important; }
body.light .card.wmh.m0 { background: #c6defc !important; }
body.light .card.wmh.m1 { background: #a6f5e6 !important; }
body.light .card.wmh.m2 { background: #c2f6d5 !important; }
body.light .card.wmh.m3 { background: #fae79a !important; }
body.light .card.wmh.m4 { background: #b0f2fa !important; }
body.light .card.wmh.m5 { background: #f9d3e9 !important; }
body.dark .card.qrcard, body.light .card.qrcard, .card.qrcard, body.wifi .qrc .card.qrcard { background: #1a6ee0 !important; }
body.dark  .subback { background: #1c1f26 !important; }
body.light .subback { background: #f1f4f9 !important; }
body.dark  a.kp { background: #1c1f26 !important; }
body.light a.kp { background: #f1f4f9 !important; }
body.dark  .bk { background: #6b7078 !important; }
body.light .bk { background: #f7f9fc !important; }
.prsheet.dark { background: #1f222a !important; }
.prsheet.light { background: #f6f8fa !important; }
.prsheet:before { background: #3c414d !important; }
.prsheet.light:before { background: #e3e7ee !important; }
body.dark  .lwopt { background: #1e2128 !important; }
body.light .lwopt { background: #f5f7fb !important; }
.simrow .simcard, body.dark .simrow .simcard, .simrow .simcard.active, body.dark .simrow .simcard.active { background: #1e2128 !important; }
body.light .simrow .simcard, body.light .simrow .simcard.active { background: #f5f7fb !important; }
body.dark  .nbp { background: #1a1c23 !important; }
body.light .nbp { background: #f6f8fb !important; }
body.dark  .nbp .nbqt, body.dark .nbp .nbqt.on, body.dark .nbp .nbc, body.dark .nbp .nbcf, body.dark .nbp .nbfb { background: #1f222a !important; }
body.light .nbp .nbqt, body.light .nbp .nbqt.on, body.light .nbp .nbc, body.light .nbp .nbcf, body.light .nbp .nbfb { background: #f6f8fb !important; }
body.dark  .nbp .nbfb.p { background: #236fd8 !important; }
body.light .nbp .nbfb.p { background: #236fd8 !important; }
.dark .sheet { background: #16181e !important; }
.light .sheet { background: #fafbfd !important; }
body.dark  .adc .cb { background: #568fe8 !important; }
body.light .adc .cb { background: #5f98ea !important; }
body.wifi .l24 { background: #3a7ff0 !important; }
body.wifi .l5 { background: #629bf0 !important; }
body.wifi .lp { background: #44a8ef !important; }
body.wifi .ln { background: #3db290 !important; }
body.wifi .lc { background: #4a8fef !important; }
body.wifi .la { background: #f08245 !important; }
body.wifi .lm { background: #9555ef !important; }
body.wifi .ld { background: #44b8ef !important; }
/* ==== NF-GLASS-OFF-END ==== */
NFGLASSEOF
[ "$?" -eq 0 ] || fail 'append failed'
fi
if cmp -s "$T" "$F" 2>/dev/null; then
  # 内容没变就不覆盖，保持 style.css 的 mtime，避免屏幕程序无谓重载
  if [ -f "$OFF" ]; then echo GLASS_OFF; else echo GLASS_ON; fi
  exit 0
fi
cp -p "$F" "$F.glass-backup" 2>/dev/null || fail 'backup failed'
chmod 644 "$T" && mv -f "$T" "$F" || fail 'replace failed'
if [ -f "$OFF" ]; then echo GLASS_OFF; else echo GLASS_ON; fi
