#!/bin/sh
# ============================================================================
# 部署自检：换板子 / 换镜像 / 换 SD 卡之后，先跑这个再谈功能
# ============================================================================
# 为什么需要它：这套系统里有几项「不属于代码」的现场状态，代码部署对了
# 也不代表板子能跑。实测踩过的坑：
#   1. 官网新镜像的 /mnt/data/sensor_cfg.ini 默认是 4M_30FPS，与 720P 取流
#      不匹配 -> I2C 能扫到 0x29，但 vi_init rc=-1，相机起不来
#   2. 不同批次镜像内核版本后缀不同（5.10.4-tag- / 5.10.4-tag-20261109），
#      精确比较会把正常板子判成 WRONG_KERNEL
#   3. UART1 引脚复用是易失寄存器，每次上电都要重写成 0x6
#   4. 相机排线没插到底时 I2C 全地址 Remote I/O error，看起来像驱动问题
#
# 用法：sh tools/deploy_check.sh
# 返回：0 = 全部通过，1 = 有项目失败（失败项会明确标出来）
# ============================================================================

ROOT=/code/fly_LicheeRV
FAIL=0
pass() { printf '  [ OK ] %s\n' "$1"; }
fail() { printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL + 1)); }
warn() { printf '  [WARN] %s\n' "$1"; }

echo "=============================================================="
echo " 部署自检 $(date '+%Y-%m-%d %H:%M:%S')"
echo "=============================================================="

# ---- 1. 内核版本 ----------------------------------------------------------
echo ""
echo "[1] 内核版本"
KREL=$(uname -r)
case "$KREL" in
    5.10.4-tag*) pass "内核 $KREL" ;;
    *)           fail "内核 $KREL 不是 5.10.4-tag 系列" ;;
esac

# ---- 2. 程序文件完整性 ----------------------------------------------------
echo ""
echo "[2] 程序文件"
for f in camera start.sh stop.sh; do
    if [ -x "$ROOT/$f" ]; then
        # 用 wc -c 而不是 stat -c %s：busybox 的 stat 参数支持因版本而异，实测有板子返回空
        SZ=$(wc -c <"$ROOT/$f" 2>/dev/null | tr -d ' \r')
        pass "$f (${SZ:-?} 字节, 可执行)"
    else
        fail "$f 缺失或不可执行"
    fi
done
for f in camera system record uart track; do
    if [ -r "$ROOT/config/$f.yaml" ]; then
        pass "config/$f.yaml"
    else
        fail "config/$f.yaml 缺失"
    fi
done
if [ -x /etc/init.d/S99flycamera ]; then
    pass "自启动 /etc/init.d/S99flycamera"
else
    fail "自启动脚本缺失"
fi

# ---- 3. 传感器配置（最容易漏的一项）--------------------------------------
echo ""
echo "[3] 传感器配置 /mnt/data/sensor_cfg.ini"
SENSOR_CFG=/mnt/data/sensor_cfg.ini
if [ -r "$SENSOR_CFG" ]; then
    SNAME=$(grep -E '^name[[:space:]]*=' "$SENSOR_CFG" 2>/dev/null | head -1 | sed 's/.*=[[:space:]]*//')
    case "$SNAME" in
        *720P_60FPS*) pass "sensor=$SNAME" ;;
        *4M_30FPS*)   fail "sensor=$SNAME 是 4M 模式，必须改成 720P_60FPS（见 config/camera.yaml 头部说明）" ;;
        "")           fail "读不到 sensor name" ;;
        *)            warn "sensor=$SNAME（非预期的 720P_60FPS，请确认）" ;;
    esac
    SBUS=$(grep -E '^bus_id[[:space:]]*=' "$SENSOR_CFG" 2>/dev/null | head -1 | sed 's/.*=[[:space:]]*//')
    SADDR=$(grep -E '^sns_i2c_addr[[:space:]]*=' "$SENSOR_CFG" 2>/dev/null | head -1 | sed 's/.*=[[:space:]]*//')
    [ "$SBUS" = "4" ] && [ "$SADDR" = "29" ] && pass "bus_id=$SBUS sns_i2c_addr=$SADDR" \
                                            || fail "bus_id=$SBUS sns_i2c_addr=$SADDR（期望 4 / 29）"
else
    fail "$SENSOR_CFG 不存在"
fi

# ---- 4. I2C 传感器应答（判断排线是否插好）--------------------------------
echo ""
echo "[4] I2C 传感器应答（排线检查）"
if command -v i2cdetect >/dev/null 2>&1; then
    I2C_HIT=$(i2cdetect -y -r 4 2>/dev/null | grep -c ' 29 ')
    if [ "$I2C_HIT" -ge 1 ]; then
        pass "bus 4 地址 0x29 有应答"
    else
        fail "bus 4 地址 0x29 无应答 —— 检查相机排线是否插到底、金手指方向"
    fi
else
    warn "板端没有 i2cdetect，跳过"
fi

# ---- 5. 相机参数（现场实测值，不是代码默认值）---------------------------
echo ""
echo "[5] 相机参数（应为现场实测值）"
CAMCFG=$ROOT/config/camera.yaml
getkv() { grep -E "^$1[[:space:]]*:" "$CAMCFG" 2>/dev/null | head -1 | sed 's/.*:[[:space:]]*//' | tr -d ' \r'; }
EXP=$(getkv manual_exposure_us)
AG=$(getkv manual_analog_gain_x1024)
DG=$(getkv manual_digital_gain_x1024)
JPEG=$(getkv jpeg_quality)
CROP=$(getkv cam_crop_width)
[ "$EXP" = "8000" ] && pass "manual_exposure_us=$EXP" || warn "manual_exposure_us=$EXP（实测值 8000）"
[ "$AG" = "4096" ]  && pass "manual_analog_gain=$AG"  || warn "manual_analog_gain=$AG（实测值 4096）"
[ "$DG" = "2048" ]  && pass "manual_digital_gain=$DG" || warn "manual_digital_gain=$DG（实测值 2048）"
[ "$JPEG" = "75" ]  && pass "jpeg_quality=$JPEG"       || warn "jpeg_quality=$JPEG（实测值 75）"
[ "$CROP" = "0" ]   && pass "cam_crop_width=$CROP（满幅）" || warn "cam_crop_width=$CROP（实测值 0）"

# ---- 6. 时钟与引脚复用 ----------------------------------------------------
echo ""
echo "[6] 时钟与引脚复用"
CLK=$(devmem 0x030028c4 32 2>/dev/null)
case "$CLK" in
    0x00200001) pass "时钟寄存器=$CLK（原始值）" ;;
    0x00210001) warn "时钟寄存器=$CLK（工作值，上次未恢复；start.sh 会自动恢复）" ;;
    *)          fail "时钟寄存器=$CLK（未知值）" ;;
esac
PARENT=$(cat /sys/kernel/debug/clk/clk_cam0pll/clk_rate 2>/dev/null)
if [ -n "$PARENT" ] && [ "$PARENT" -gt 1187000000 ] && [ "$PARENT" -lt 1189000000 ]; then
    pass "父时钟 clk_cam0pll=$PARENT"
else
    fail "父时钟 clk_cam0pll=$PARENT（期望 ~1188MHz）"
fi
A18=$(devmem 0x03001068 32 2>/dev/null)
A19=$(devmem 0x03001064 32 2>/dev/null)
[ "$A18" = "0x00000006" ] && [ "$A19" = "0x00000006" ] \
    && pass "UART1 引脚复用 A18=$A18 A19=$A19" \
    || warn "UART1 引脚复用 A18=$A18 A19=$A19（启动 start.sh 会自动改成 0x6）"

# ---- 7. 存储与内存 --------------------------------------------------------
echo ""
echo "[7] 存储与内存"
for m in / /tmp; do
    AVAIL=$(df -k "$m" 2>/dev/null | tail -1 | awk '{print $4}')
    if [ -n "$AVAIL" ] && [ "$AVAIL" -gt 8192 ]; then
        pass "$m 可用 $((AVAIL / 1024))MB"
    else
        fail "$m 可用空间不足（$((AVAIL / 1024))MB）"
    fi
done
if touch "$ROOT/.wt" 2>/dev/null; then
    rm -f "$ROOT/.wt"
    pass "$ROOT 可写"
else
    fail "$ROOT 只读（SD 卡可能已进入只读保护，检查 dmesg 的 I/O error）"
fi
MEMAVAIL=$(grep MemAvailable /proc/meminfo 2>/dev/null | awk '{print int($2 / 1024)}')
[ -n "$MEMAVAIL" ] && [ "$MEMAVAIL" -gt 30 ] \
    && pass "内存可用 ${MEMAVAIL}MB" \
    || warn "内存可用 ${MEMAVAIL}MB（偏低）"

# ---- 8. 内核 I/O 错误（SD 卡健康）----------------------------------------
echo ""
echo "[8] SD 卡健康（内核 I/O 错误）"
IOERR=$(dmesg 2>/dev/null | grep -ciE 'I/O error|Aborting journal|Remounting filesystem read-only')
if [ "$IOERR" -eq 0 ]; then
    pass "dmesg 无 I/O 错误"
else
    fail "dmesg 有 $IOERR 条 I/O/只读重挂记录 —— 这块卡不可信，建议更换"
    dmesg 2>/dev/null | grep -iE 'I/O error|Aborting journal|Remounting filesystem read-only' | tail -3 | sed 's/^/         /'
fi

# ---- 9. 温度 --------------------------------------------------------------
echo ""
echo "[9] 温度"
TEMP=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
if [ -n "$TEMP" ]; then
    T=$((TEMP / 1000))
    if [ "$TEMP" -lt 70000 ]; then
        pass "温度 ${T}C"
    elif [ "$TEMP" -lt 74500 ]; then
        warn "温度 ${T}C（偏高，70000 以上 start.sh 会拒绝启动）"
    else
        fail "温度 ${T}C（超过 74500 硬限）"
    fi
else
    fail "读不到温度"
fi

# ---- 汇总 ----------------------------------------------------------------
echo ""
echo "=============================================================="
if [ "$FAIL" -eq 0 ]; then
    echo " 结论：全部通过，可以启动相机"
    echo "=============================================================="
    exit 0
else
    echo " 结论：$FAIL 项失败，先修好再启动"
    echo "=============================================================="
    exit 1
fi
