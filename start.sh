#!/bin/sh
# Standalone GC4653 / 80 FPS / 3000us; optional native MJPEG AVI recording.
set -eu
# 原样记住调用参数：auto_restart 时用 exec 重新执行自己，要能把参数带过去
ORIG_ARGS="$*"
# 自己是谁（绝对路径）。auto_restart 用 exec 重跑时必须用绝对路径：
#   `exec "$0"` 在 $0 是裸文件名（如 `sh start.sh` 时的 `start.sh`）时，
#   exec 会去 PATH 里找而不是当前目录，直接 rc=127 失败（实测踩过）。
SELF="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")"
ROOT=/code/fly_LicheeRV
# 配置按模块拆分到 config/ 目录，每个模块一个文件：
#   camera.yaml  曝光/增益/黑电平/JPEG 画质/裁剪
#   track.yaml   内参/光轴补偿/多目标筛选/卡尔曼
#   uart.yaml    串口
#   record.yaml  记录与自动重启
#   system.yaml  运行时长/预览/检测/OSD/诊断
# 可用 FLY_CONFIG_DIR 指向别的目录（测试用）；只读该目录下的 *.yaml。
# 配置只有一个来源：config/ 目录下的模块文件（camera/track/uart/record/system）。
# 用 FLY_CONFIG_DIR 可以指向别的目录（调试变体配置用）。
CONFIG_DIR=${FLY_CONFIG_DIR:-$ROOT/config}
CONFIG="$CONFIG_DIR"   # 日志里显示用

# Limited flat-YAML reader: no eval/source, no nested structures, no silent typos.
config_error() { echo "CONFIG_ERROR: $*" >&2; exit 2; }
validate_integer() {
    key=$1; value=$2; low=$3; high=$4
    case "$value" in ''|*[!0-9]*) config_error "$key must be an integer ($low..$high)";; esac
    [ "$value" -ge "$low" ] && [ "$value" -le "$high" ] || config_error "$key outside $low..$high"
}
validate_auto_gain() {
    key=$1; value=$2; high=$3
    validate_integer "$key" "$value" 0 "$high"
    [ "$value" -eq 0 ] || [ "$value" -ge 1024 ] || config_error "$key must be 0 or at least 1024"
}
# 浮点校验：接受 -12.5 / 12.5 / .5 / 12 / -0.001；拒绝空串、纯符号、多个小数点。
# 不支持科学计数法（本配置不需要）。范围校验由 camera 的 env_f32 兜底。
validate_float() {
    key=$1; value=$2
    case "$value" in
        '') config_error "$key must be a number";;
        -*) rest=${value#-};;
        *)  rest=$value;;
    esac
    case "$rest" in
        ''|.|*[!0-9.]*|*.*.*) config_error "$key must be a number (got '$value')";;
    esac
}
EXPOSURE_MODE=manual
MANUAL_EXP_US=3000
MANUAL_AGAIN=1024
MANUAL_DGAIN=1024
MANUAL_ISPGAIN=1024
AUTO_EXP_MAX_US=0
AUTO_AGAIN_MAX=0
AUTO_DGAIN_MAX=0
AUTO_ISPGAIN_MAX=0
BLC_MODE=manual
BLC_R=256
BLC_GR=256
BLC_GB=256
BLC_B=256
JPEG_QUALITY=85
# 宽度裁剪（像素，0 = 不裁）。用于裁掉保护盖造成的左右黑边，减小录像体积。
# 居中裁：左右各去 (1280-w)/2。高度不裁。会自动对齐到 16 的倍数。
CAM_CROP_WIDTH=0
RUN_SECONDS=120
RECORD_ENABLE=false
RECORDING=0
DISPLAY_ENABLE=true
# 网页服务（MJPEG 预览/抓图）。关掉可省 CPU，但录像不受影响
HTTP_ENABLE=true
# 网页预览限速（fps）：0 = 不限速（跟满采集帧率），>0 = 限制到该值。
# 浏览器/显示器通常 60Hz，推 80fps 只会让浏览器丢帧、白占 USB 带宽。
# 采集、检测、编码、录像都不受这个限制影响，只限制「发给浏览器」的帧率。
PREVIEW_FPS_LIMIT=60
# 录像帧率上限：只限制「写进 AVI 的帧率」，取流/检测/串口/frames.csv 仍跑满 80fps。
# 依据 commit 4dc8d50 的归因实测：真正的瓶颈是写 SD 卡的 fwrite 延迟抖动
# （-4fps、2.5% 丢帧），不是编码算力（硬件 VENC 不占 CPU）。
# 降到 60 可减少约 25% 的写卡字节数，从而缓解抖动。0 = 不限制（旧行为）。
RECORD_FPS_LIMIT=60
DETECT_SAMPLE_STEPS=2
DETECT_STRIDE=1
DETECT_ENABLE=true
# OSD：把电控状态烧进画面左上角（录像里也能看到），默认关
OSD_ENABLE=false
OSD_SCALE=2
# ---- 阶段1：目标跟踪 + 角度 + 串口（默认值与 camera.cpp 保持一致）----
TRACK_ENABLE=true
CAM_FX=1023.2
CAM_FY=1022.2
CAM_CX=643.8
CAM_CY=382.8
OPTICAL_YAW_DEG=0.0
OPTICAL_PITCH_DEG=0.0
CAM_INVERT_YAW=false
CAM_INVERT_PITCH=false
TARGET_DIAMETER_M=0.05
TARGET_UP_OFFSET_FACTOR=1.5
SEL_CONF_WEIGHT=0.5
SEL_MAX_ASPECT=1.5
SEL_MAX_DIST_DEG=60.0
SEL_MAX_CANDIDATES=8
SEL_CONFIRM_FRAMES=5
SEL_LOST_FRAMES=10
KF_PROCESS_NOISE=50.0
KF_MEASURE_NOISE=0.001
KF_INIT_POS_VAR=10.0
KF_INIT_VEL_VAR=2.0
UART_ENABLE=false
UART_TX_ENABLE=true
UART_DEVICE=/dev/ttyS1
UART_BAUD=115200
UART_RATE_HZ=50
UART_FORMAT=ascii
UART_RX_PRINT=true
UART_RX_PRINT_HZ=10
# ---- 飞行数据记录（机型 default 与 camera.cpp 一致）----
# 录像统一开关：record_mode = off | trigger | continuous | avi
# 由它推导出内部的 LOG_ENABLE / LOG_MODE / RECORDING，用户不用再关心组合。
RECORD_MODE=trigger
LOG_ENABLE=false
LOG_MODE=trigger
LOG_DIR=
LOG_PREROLL_MS=3000
# 视频预录（毫秒）。0 = 不缓冲视频帧：触发时无需一次性写几十 MB,
# 编码线程不阻塞，起飞后一帧不丢。代价是视频从触发那一刻开始。
# 设成 >0 会带回「起飞后视频空档」问题（实测 1.1~2.5 秒），除非改成异步写盘。
VIDEO_PREROLL_MS=0
LOG_POSTROLL_MS=1000
LOG_MAX_SECONDS=30
# 落地后的触发抑制窗口（毫秒）：挡住落地弹跳/碰撞引起的假起飞边沿。
# 电控侧虽有 ~10s 间隔保护，但不依赖对方固件，这里自己再兜一层。
LOG_RETRIGGER_GUARD_MS=5000
# 会话保留上限：防止录像目录无限增长把磁盘吃光（0 = 不限）
LOG_MAX_SESSIONS=20
# 录像目录总字节上限（0 = 不限）。默认 1GB。
LOG_MAX_RECORD_MB=1024
LOG_MCU_STREAM=false
# 一次飞行（会话）归档完就退出进程，不常驻待命（省电降温）
EXIT_AFTER_LAND=false
# 落地归档后自动重启（配合 exit_after_land=true 做不断电二次起飞）
AUTO_RESTART=false
AUTO_RESTART_MAX=0        # 最多跑到第几轮：0 = 不限，1 = 只跑一轮（等于不重启）
AUTO_RESTART_DELAY_S=3    # 相机退出后等几秒再拉起
AUTO_RESTART_COOL_MILLIC=70000   # 重启前若温度高于此值，先等它降下来
# 超时（run_seconds 到点）要不要重启。默认 false：
# 用户要的是「落地才重启」，不是「每 N 秒空转重启一轮」。
AUTO_RESTART_ON_TIMEOUT=false
AUTO_RESTART_MIN_RUN_S=20         # 一轮运行短于此值算「快速失败」
AUTO_RESTART_MAX_SHORT=3          # 连续快速失败超过此次数就放弃重启（防死循环）
AUTO_RESTART_WAIT_SESSION_S=60    # 重启前最多等会话收尾多少秒（避免切断飞行）
# ---- 诊断：分类打印开关（默认全开，等于与改动前一样）+ 运行状态历史目录 ----
STATE_DIR=
PRINT_ENABLE=true
PRINT_BOOT=true
PRINT_ISP=true
PRINT_TARGET=true
PRINT_PERF=true
PRINT_UART=true
PRINT_MCU=true
PRINT_LOG=true
PRINT_AVI=true

[ -d "$CONFIG_DIR" ] || config_error "missing config dir $CONFIG_DIR"
CONFIG_FILES=$(ls -1 "$CONFIG_DIR"/*.yaml 2>/dev/null || true)
[ -n "$CONFIG_FILES" ] || config_error "no *.yaml found in $CONFIG_DIR"
# 每个键整套配置里只能出现一次：跨文件重复也报错（防止两个模块写同一个键）
seen=' '
for cfg in $CONFIG_FILES; do
    [ -r "$cfg" ] || config_error "unreadable $cfg"
    while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '\r')
    line=${line%%#*}
    case "$line" in *[![:space:]]*) ;; *) continue;; esac
    case "$line" in *:*) ;; *) config_error "expected key: value in $cfg";; esac
    key=$(printf '%s' "${line%%:*}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    value=$(printf '%s' "${line#*:}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$value" ] || config_error "empty value for $key (in $cfg)"
    case "$value" in *:*) config_error "nested/complex YAML is unsupported for $key";; esac
    case "$seen" in *" $key "*) config_error "duplicate key $key (in $cfg)";; esac
    seen="$seen$key "
    case "$key" in
        exposure_mode) EXPOSURE_MODE=$value;;
        manual_exposure_us) MANUAL_EXP_US=$value;;
        manual_analog_gain_x1024) MANUAL_AGAIN=$value;;
        manual_digital_gain_x1024) MANUAL_DGAIN=$value;;
        manual_isp_gain_x1024) MANUAL_ISPGAIN=$value;;
        auto_exposure_max_us) AUTO_EXP_MAX_US=$value;;
        auto_analog_gain_max_x1024) AUTO_AGAIN_MAX=$value;;
        auto_digital_gain_max_x1024) AUTO_DGAIN_MAX=$value;;
        auto_isp_gain_max_x1024) AUTO_ISPGAIN_MAX=$value;;
        black_level_mode) BLC_MODE=$value;;
        black_level_r) BLC_R=$value;;
        black_level_gr) BLC_GR=$value;;
        black_level_gb) BLC_GB=$value;;
        black_level_b) BLC_B=$value;;
        jpeg_quality) JPEG_QUALITY=$value;;
        cam_crop_width) CAM_CROP_WIDTH=$value;;
        run_seconds) RUN_SECONDS=$value;;
        record_enable) RECORD_ENABLE=$value;;   # 兼容旧配置：true 等价于 record_mode=avi
        display_enable) DISPLAY_ENABLE=$value;;
        http_enable) HTTP_ENABLE=$value;;
        preview_fps_limit) PREVIEW_FPS_LIMIT=$value;;
record_fps_limit) RECORD_FPS_LIMIT=$value;;
        detect_sample_steps) DETECT_SAMPLE_STEPS=$value;;
        detect_stride) DETECT_STRIDE=$value;;
        detect_enable) DETECT_ENABLE=$value;;
        osd_enable) OSD_ENABLE=$value;;
        osd_scale) OSD_SCALE=$value;;
        track_enable) TRACK_ENABLE=$value;;
        cam_fx) CAM_FX=$value;;
        cam_fy) CAM_FY=$value;;
        cam_cx) CAM_CX=$value;;
        cam_cy) CAM_CY=$value;;
        optical_yaw_deg) OPTICAL_YAW_DEG=$value;;
        optical_pitch_deg) OPTICAL_PITCH_DEG=$value;;
        cam_invert_yaw) CAM_INVERT_YAW=$value;;
        cam_invert_pitch) CAM_INVERT_PITCH=$value;;
        target_diameter_m) TARGET_DIAMETER_M=$value;;
        target_up_offset_factor) TARGET_UP_OFFSET_FACTOR=$value;;
        sel_conf_weight) SEL_CONF_WEIGHT=$value;;
        sel_max_aspect) SEL_MAX_ASPECT=$value;;
        sel_max_dist_deg) SEL_MAX_DIST_DEG=$value;;
        sel_max_candidates) SEL_MAX_CANDIDATES=$value;;
        sel_confirm_frames) SEL_CONFIRM_FRAMES=$value;;
        sel_lost_frames) SEL_LOST_FRAMES=$value;;
        kf_process_noise) KF_PROCESS_NOISE=$value;;
        kf_measure_noise) KF_MEASURE_NOISE=$value;;
        kf_init_pos_var) KF_INIT_POS_VAR=$value;;
        kf_init_vel_var) KF_INIT_VEL_VAR=$value;;
        uart_enable) UART_ENABLE=$value;;
        uart_device) UART_DEVICE=$value;;
        uart_baud) UART_BAUD=$value;;
        uart_rate_hz) UART_RATE_HZ=$value;;
        uart_format) UART_FORMAT=$value;;
        uart_rx_print) UART_RX_PRINT=$value;;
        uart_rx_print_hz) UART_RX_PRINT_HZ=$value;;
        uart_tx_enable) UART_TX_ENABLE=$value;;
        log_enable) LOG_ENABLE=$value;;
        log_mode) LOG_MODE=$value;;
        record_mode) RECORD_MODE=$value;;
        log_dir) LOG_DIR=$value;;
        log_preroll_ms) LOG_PREROLL_MS=$value;;
        video_preroll_ms) VIDEO_PREROLL_MS=$value;;
        log_postroll_ms) LOG_POSTROLL_MS=$value;;
        log_max_seconds) LOG_MAX_SECONDS=$value;;
log_retrigger_guard_ms) LOG_RETRIGGER_GUARD_MS=$value;;
log_max_sessions) LOG_MAX_SESSIONS=$value;;
log_max_record_mb) LOG_MAX_RECORD_MB=$value;;
        log_mcu_stream) LOG_MCU_STREAM=$value;;
        exit_after_land) EXIT_AFTER_LAND=$value;;
        auto_restart) AUTO_RESTART=$value;;
        auto_restart_max) AUTO_RESTART_MAX=$value;;
        auto_restart_delay_s) AUTO_RESTART_DELAY_S=$value;;
        auto_restart_cool_millic) AUTO_RESTART_COOL_MILLIC=$value;;
        auto_restart_on_timeout) AUTO_RESTART_ON_TIMEOUT=$value;;
        auto_restart_min_run_s) AUTO_RESTART_MIN_RUN_S=$value;;
        auto_restart_max_short) AUTO_RESTART_MAX_SHORT=$value;;
        auto_restart_wait_session_s) AUTO_RESTART_WAIT_SESSION_S=$value;;
        state_dir) STATE_DIR=$value;;
        print_enable) PRINT_ENABLE=$value;;
        print_boot) PRINT_BOOT=$value;;
        print_isp) PRINT_ISP=$value;;
        print_target) PRINT_TARGET=$value;;
        print_perf) PRINT_PERF=$value;;
        print_uart) PRINT_UART=$value;;
        print_mcu) PRINT_MCU=$value;;
        print_log) PRINT_LOG=$value;;
        print_avi) PRINT_AVI=$value;;
        *) config_error "unknown key $key (in $cfg)";;
    esac
    done < "$cfg"
done

case "$EXPOSURE_MODE" in manual|auto) ;; *) config_error 'exposure_mode must be manual or auto';; esac
case "$RECORD_ENABLE" in true|false) ;; *) config_error 'record_enable must be true or false';; esac
case "$DISPLAY_ENABLE" in true|false) ;; *) config_error 'display_enable must be true or false';; esac
case "$HTTP_ENABLE" in true|false) ;; *) config_error 'http_enable must be true or false';; esac
validate_integer preview_fps_limit "$PREVIEW_FPS_LIMIT" 0 120
validate_integer record_fps_limit "$RECORD_FPS_LIMIT" 0 120
validate_integer detect_sample_steps "$DETECT_SAMPLE_STEPS" 1 4
validate_integer detect_stride "$DETECT_STRIDE" 1 10
case "$DETECT_ENABLE" in true|false) ;; *) config_error 'detect_enable must be true or false';; esac
case "$OSD_ENABLE" in true|false) ;; *) config_error 'osd_enable must be true or false';; esac
validate_integer osd_scale "$OSD_SCALE" 1 3
case "$BLC_MODE" in manual|default) ;; *) config_error 'black_level_mode must be manual or default';; esac

# ---- 阶段1：目标跟踪 / 标定 / 串口 校验 ----
case "$TRACK_ENABLE" in true|false) ;; *) config_error 'track_enable must be true or false';; esac
case "$CAM_INVERT_YAW" in true|false) ;; *) config_error 'cam_invert_yaw must be true or false';; esac
case "$CAM_INVERT_PITCH" in true|false) ;; *) config_error 'cam_invert_pitch must be true or false';; esac
case "$UART_ENABLE" in true|false) ;; *) config_error 'uart_enable must be true or false';; esac
# 帧格式：ascii = v1 文本帧（$GT,...）；binary = v2 定长二进制帧（A5 5A ... CRC16，28 字节）
case "$UART_FORMAT" in ascii|binary) ;; *) config_error 'uart_format must be ascii or binary';; esac
case "$UART_RX_PRINT" in true|false) ;; *) config_error 'uart_rx_print must be true or false';; esac
validate_integer uart_rx_print_hz "$UART_RX_PRINT_HZ" 1 100
validate_float cam_fx "$CAM_FX"
validate_float cam_fy "$CAM_FY"
validate_float cam_cx "$CAM_CX"
validate_float cam_cy "$CAM_CY"
validate_float optical_yaw_deg "$OPTICAL_YAW_DEG"
validate_float optical_pitch_deg "$OPTICAL_PITCH_DEG"
validate_float target_diameter_m "$TARGET_DIAMETER_M"
validate_float target_up_offset_factor "$TARGET_UP_OFFSET_FACTOR"
validate_float sel_conf_weight "$SEL_CONF_WEIGHT"
validate_float sel_max_aspect "$SEL_MAX_ASPECT"
validate_float sel_max_dist_deg "$SEL_MAX_DIST_DEG"
validate_float kf_process_noise "$KF_PROCESS_NOISE"
validate_float kf_measure_noise "$KF_MEASURE_NOISE"
validate_float kf_init_pos_var "$KF_INIT_POS_VAR"
validate_float kf_init_vel_var "$KF_INIT_VEL_VAR"
validate_integer sel_max_candidates "$SEL_MAX_CANDIDATES" 1 32
validate_integer sel_confirm_frames "$SEL_CONFIRM_FRAMES" 1 1000
validate_integer sel_lost_frames "$SEL_LOST_FRAMES" 1 1000
validate_integer uart_baud "$UART_BAUD" 1200 4000000
validate_integer uart_rate_hz "$UART_RATE_HZ" 1 200
case "$UART_DEVICE" in /dev/*) ;; *) config_error 'uart_device must start with /dev/';; esac
# 串口开着但跟踪关着：不会发目标角，但收发本身是合法的（只收不发、或纯打印电控帧）。
# 只提示，不拒绝 —— 之前这里是硬错误，导致"只想看电控数据"必须连跟踪一起开。
if [ "$UART_ENABLE" = "true" ] && [ "$TRACK_ENABLE" != "true" ]; then
    echo "CONFIG_WARN: uart_enable=true 但 track_enable=false —— 串口只收/只打印，不会发目标角。" >&2
fi
# ---- 飞行数据记录 ----
case "$UART_TX_ENABLE" in true|false) ;; *) config_error 'uart_tx_enable must be true or false';; esac
case "$LOG_ENABLE" in true|false) ;; *) config_error 'log_enable must be true or false';; esac
case "$LOG_MODE" in trigger|continuous) ;; *) config_error 'log_mode must be trigger or continuous';; esac

# ---- record_mode：唯一录像开关，推导出内部的 LOG_ENABLE/LOG_MODE/RECORDING ----
# off        不录像
# trigger    起飞才录（依赖电控串口边沿）
# continuous 开机连续记录，按 log_max_seconds 分段
# avi        老式连续 AVI 大文件
case "$RECORD_MODE" in
    off)        LOG_ENABLE=false; LOG_MODE=trigger;    FORCE_RECORDING=0 ;;
    trigger)    LOG_ENABLE=true;  LOG_MODE=trigger;    FORCE_RECORDING=1 ;;
    continuous) LOG_ENABLE=true;  LOG_MODE=continuous; FORCE_RECORDING=1 ;;
    avi)        LOG_ENABLE=false; LOG_MODE=trigger;    FORCE_RECORDING=1 ;;
    *) config_error 'record_mode must be off|trigger|continuous|avi' ;;
esac
# 兼容旧配置：老 system.yaml 里若还有 record_enable=true，按 avi 处理（并提示迁移）
if [ "${RECORD_ENABLE:-false}" = 'true' ]; then
    echo "CONFIG_WARN: record_enable 已废弃，等价于 record_mode=avi。请改用 record.yaml 的 record_mode。" >&2
    RECORD_MODE=avi; LOG_ENABLE=false; LOG_MODE=trigger; FORCE_RECORDING=1
fi
validate_integer log_preroll_ms "$LOG_PREROLL_MS" 0 10000
validate_integer video_preroll_ms "$VIDEO_PREROLL_MS" 0 10000
validate_integer log_postroll_ms "$LOG_POSTROLL_MS" 0 10000
validate_integer log_max_seconds "$LOG_MAX_SECONDS" 1 300
validate_integer log_retrigger_guard_ms "$LOG_RETRIGGER_GUARD_MS" 0 60000
validate_integer log_max_sessions "$LOG_MAX_SESSIONS" 0 10000
validate_integer log_max_record_mb "$LOG_MAX_RECORD_MB" 0 30000
case "$LOG_MCU_STREAM" in true|false) ;; *) config_error 'log_mcu_stream must be true or false';; esac
case "$EXIT_AFTER_LAND" in true|false) ;; *) config_error 'exit_after_land must be true or false';; esac
case "$AUTO_RESTART" in true|false) ;; *) config_error 'auto_restart must be true or false';; esac
validate_integer auto_restart_max "$AUTO_RESTART_MAX" 0 1000
validate_integer auto_restart_delay_s "$AUTO_RESTART_DELAY_S" 0 60
validate_integer auto_restart_cool_millic "$AUTO_RESTART_COOL_MILLIC" 0 90000
case "$AUTO_RESTART_ON_TIMEOUT" in true|false) ;; *) config_error 'auto_restart_on_timeout must be true or false';; esac
validate_integer auto_restart_min_run_s "$AUTO_RESTART_MIN_RUN_S" 0 600
validate_integer auto_restart_max_short "$AUTO_RESTART_MAX_SHORT" 0 100
validate_integer auto_restart_wait_session_s "$AUTO_RESTART_WAIT_SESSION_S" 0 600
# trigger 模式靠电控 STATE 边沿触发；没有串口就永远不会有边沿，直接拒绝而不是静默空记
[ "$LOG_ENABLE" = "true" ] && [ "$LOG_MODE" = "trigger" ] && [ "$UART_ENABLE" != "true" ] && \
    config_error 'record_mode=trigger requires uart_enable=true (use record_mode=continuous to record without the MCU link)'
if [ -n "$LOG_DIR" ]; then
    case "$LOG_DIR" in /*) ;; *) config_error 'log_dir must be an absolute path';; esac
fi
# ---- 诊断开关 ----
for _k in print_enable print_boot print_isp print_target print_perf print_uart print_mcu print_log print_avi; do
    eval "_v=\${$(echo "$_k" | tr 'a-z' 'A-Z')}"
    case "$_v" in true|false) ;; *) config_error "$_k must be true or false";; esac
done
if [ -n "$STATE_DIR" ]; then
    case "$STATE_DIR" in /*) ;; *) config_error 'state_dir must be an absolute path';; esac
fi
validate_integer manual_exposure_us "$MANUAL_EXP_US" 100 10000
validate_integer manual_analog_gain_x1024 "$MANUAL_AGAIN" 1024 16384
validate_integer manual_digital_gain_x1024 "$MANUAL_DGAIN" 1024 4096
validate_integer manual_isp_gain_x1024 "$MANUAL_ISPGAIN" 1024 4096
validate_integer auto_exposure_max_us "$AUTO_EXP_MAX_US" 0 10000
validate_auto_gain auto_analog_gain_max_x1024 "$AUTO_AGAIN_MAX" 16384
validate_auto_gain auto_digital_gain_max_x1024 "$AUTO_DGAIN_MAX" 4096
validate_auto_gain auto_isp_gain_max_x1024 "$AUTO_ISPGAIN_MAX" 4096
validate_integer black_level_r "$BLC_R" 0 4095
validate_integer black_level_gr "$BLC_GR" 0 4095
validate_integer black_level_gb "$BLC_GB" 0 4095
validate_integer black_level_b "$BLC_B" 0 4095
# JPEG 质量下限 50：单核板上编码+检测超出 80fps 预算，降质量是少数能减负的手段。
# 上限 90 不变（再高体积暴涨、编码更慢）。默认 85 保持不变。
validate_integer jpeg_quality "$JPEG_QUALITY" 50 90
validate_integer cam_crop_width "$CAM_CROP_WIDTH" 0 1280
[ "$RUN_SECONDS" -eq 0 ] || validate_integer run_seconds "$RUN_SECONDS" 20 300

DURATION=${1:-$RUN_SECONDS}
if [ "$DURATION" = '--check-config' ]; then
    echo "CONFIG_OK path=$CONFIG exposure_mode=$EXPOSURE_MODE manual_exp_us=$MANUAL_EXP_US gains=$MANUAL_AGAIN,$MANUAL_DGAIN,$MANUAL_ISPGAIN auto_limits=$AUTO_EXP_MAX_US,$AUTO_AGAIN_MAX,$AUTO_DGAIN_MAX,$AUTO_ISPGAIN_MAX blc=$BLC_MODE:$BLC_R,$BLC_GR,$BLC_GB,$BLC_B jpeg=$JPEG_QUALITY run_seconds=$RUN_SECONDS record_mode=$RECORD_MODE display_enable=$DISPLAY_ENABLE"
echo "CONFIG_TRACK track=$TRACK_ENABLE calib=$CAM_FX,$CAM_FY,$CAM_CX,$CAM_CY optical=$OPTICAL_YAW_DEG,$OPTICAL_PITCH_DEG invert=$CAM_INVERT_YAW,$CAM_INVERT_PITCH dia=$TARGET_DIAMETER_M aimup=$TARGET_UP_OFFSET_FACTOR sel=w$SEL_CONF_WEIGHT,a$SEL_MAX_ASPECT,c$SEL_CONFIRM_FRAMES,l$SEL_LOST_FRAMES,n$SEL_MAX_CANDIDATES kf=q$KF_PROCESS_NOISE,r$KF_MEASURE_NOISE uart=$UART_ENABLE,$UART_DEVICE@$UART_BAUD,$UART_RATE_HZ,fmt=$UART_FORMAT,rx=$UART_RX_PRINT@$UART_RX_PRINT_HZ,tx=$UART_TX_ENABLE osd=$OSD_ENABLE@x$OSD_SCALE"
echo "CONFIG_LOG enable=$LOG_ENABLE mode=$LOG_MODE dir=${LOG_DIR:-<root>/logs} preroll=$LOG_PREROLL_MS video_preroll=$VIDEO_PREROLL_MS postroll=$LOG_POSTROLL_MS max=$LOG_MAX_SECONDS"
echo "CONFIG_DIAG state_dir=${STATE_DIR:-<root>/state} print=$PRINT_ENABLE boot=$PRINT_BOOT isp=$PRINT_ISP target=$PRINT_TARGET perf=$PRINT_PERF uart=$PRINT_UART mcu=$PRINT_MCU log=$PRINT_LOG avi=$PRINT_AVI"
    exit 0
fi
if [ "$DURATION" = '--recoding' ] || [ "$DURATION" = '--recording' ]; then
    RECORDING=1
    DURATION=${2:-$RUN_SECONDS}
fi
# record_mode 推导出的 AVI 开关（avi 模式才走 camera 内部连续录像）
if [ "${FORCE_RECORDING:-0}" = '1' ]; then
    RECORDING=1
fi
[ "$DURATION" -eq 0 ] || validate_integer duration "$DURATION" 20 300

# Exactly the values validated above are passed to the C++ ISP/VENC controls.
export RECORD80_EXPOSURE_MODE="$EXPOSURE_MODE"
export RECORD80_MANUAL_EXP_US="$MANUAL_EXP_US"
export RECORD80_MANUAL_AGAIN="$MANUAL_AGAIN"
export RECORD80_MANUAL_DGAIN="$MANUAL_DGAIN"
export RECORD80_MANUAL_ISPGAIN="$MANUAL_ISPGAIN"
export RECORD80_AUTO_EXP_MAX_US="$AUTO_EXP_MAX_US"
export RECORD80_AUTO_AGAIN_MAX="$AUTO_AGAIN_MAX"
export RECORD80_AUTO_DGAIN_MAX="$AUTO_DGAIN_MAX"
export RECORD80_AUTO_ISPGAIN_MAX="$AUTO_ISPGAIN_MAX"
export RECORD80_BLC_MODE="$BLC_MODE"
export RECORD80_BLC_R="$BLC_R"
export RECORD80_BLC_GR="$BLC_GR"
export RECORD80_BLC_GB="$BLC_GB"
export RECORD80_BLC_B="$BLC_B"
export RECORD80_JPEG_QUALITY="$JPEG_QUALITY"
export CAM_CROP_WIDTH="$CAM_CROP_WIDTH"
echo "RUN_CONFIG mode=$EXPOSURE_MODE exposure_us=$MANUAL_EXP_US gain=$MANUAL_AGAIN,$MANUAL_DGAIN,$MANUAL_ISPGAIN blc=$BLC_MODE jpeg=$JPEG_QUALITY crop_w=$CAM_CROP_WIDTH duration=$DURATION record_mode=$RECORD_MODE recording=$RECORDING display_enable=$DISPLAY_ENABLE http_enable=$HTTP_ENABLE record_fps=$RECORD_FPS_LIMIT preview_fps=$PREVIEW_FPS_LIMIT"
REG=0x030028c4
ORIG=0x00200001
TARGET=0x00210001
LOCK=/code/fly_LicheeRV/.camera.lock
# ---- 进程互斥：用 flock 独占锁，而不是靠旧 PID 猜 ----
# 为什么换掉旧方案：旧方案读 .camera.lock/supervisor.pid 里的数字，再判断
# 「这个 PID 还活着吗」——但 PID 会被系统复用，重启后那个号很可能属于别的进程，
# 于是出现「以为相机在跑、其实没有」的偶发启动失败（实测踩过：
# 锁里记着 493，而 /proc/493 早就不是本项目的东西了）。
#
# flock 的语义天然正确：
#   - 锁随持有进程的 fd 关闭自动释放（正常退出、被 kill、崩溃都算）
#   - 锁文件放 /run（tmpfs），重启一定清空，不可能残留上一次开机的状态
#   - 不依赖任何 PID 判断，也就不存在 PID 复用问题
# 下面的 .camera.lock/*.pid 仍然写，但只作为「诊断记录」，不再作为启动判据。
RUN_LOCK=/run/fly_licheeRV_preview.lock
LOCK=/code/fly_LicheeRV/.camera.lock
LOG=/tmp/fly_licheerv_capture.log
CAM_PID=''
GUARD_PID=''
OWN_LOCK=0
CHANGED=0
FLOCK_FD=0
clock() { devmem "$REG" 32; }
finish() {
    code=$?
    trap - EXIT INT TERM HUP
    if [ -n "$CAM_PID" ]; then
        kill -TERM "$CAM_PID" 2>/dev/null || :
        wait "$CAM_PID" 2>/dev/null || :
    fi
    # 时钟恢复：不再只看 CHANGED。
    # 实测死锁：进程在 devmem TARGET 之后、CHANGED=1 之前被干掉，
    # 恢复分支没执行，寄存器永久停在 TARGET，下次启动直接 CLOCK_NOT_ORIGINAL
    # 退出且不重启 —— 整块板子起不来。现在只要发现是 TARGET 就恢复。
    if [ "$OWN_LOCK" -eq 1 ]; then
        current=$(clock || echo ERROR)
        if [ "$current" = "$TARGET" ]; then
            devmem "$REG" 32 "$ORIG" || echo CLOCK_RESTORE_FAILED
        elif [ "$current" != "$ORIG" ]; then
            echo "UNEXPECTED_CLOCK=$current, manual inspection required"
        fi
    fi
    if [ -n "$GUARD_PID" ]; then kill "$GUARD_PID" 2>/dev/null || :; fi
    # 清 PID 记录（诊断用）与目录。flock 不需要手动释放：
    # fd 9 会随进程退出被内核关闭，锁自动释放。
    if [ "$OWN_LOCK" -eq 1 ]; then
        rm -f "$LOCK/supervisor.pid" "$LOCK/camera.pid" "$LOCK/guard.pid" 2>/dev/null || :
        rmdir "$LOCK" 2>/dev/null || :
    fi
    if [ "$OWN_LOCK" -eq 1 ]; then
        echo "FINAL_CLOCK=$(clock)"
        echo "LOG=$LOG"
    else
        echo 'NO_CAMERA_TOUCHED: existing session was left running'
    fi
    exit "$code"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
[ -x "$ROOT/camera" ] || { echo 'Missing /code/fly_LicheeRV/camera'; exit 3; }
# 内核必须是 5.10.4-tag 系列。
# ⚠ 不能用精确相等：不同批次镜像的版本后缀不同，实测见过
#   5.10.4-tag-（无后缀）和 5.10.4-tag-20261109 两种，精确比较会把正常的板子
#   判成 WRONG_KERNEL 直接拒绝启动。这里只校验前缀，并打印实际版本便于核对。
_KREL=$(uname -r)
case "$_KREL" in
    5.10.4-tag*) : ;;
    *) echo "WRONG_KERNEL=$_KREL (expect 5.10.4-tag*)"; exit 3 ;;
esac
echo "KERNEL_OK=$_KREL"

# ---------------------------------------------------------------------------
# 1) 先抢 flock 独占锁：这是「能否启动」的唯一判据
# ---------------------------------------------------------------------------
# -n = 非阻塞：抢不到就说明确实有另一个本项目的实例正在跑，直接退出。
# 注意 fd 9 必须一直开着（脚本生命周期内），锁才持有；进程一死内核自动释放。
exec 9>"$RUN_LOCK"
if ! flock -n 9; then
    echo 'CAMERA_ALREADY_RUNNING (flock held by another instance)'
    echo 'CAMERA_IN_USE; to stop it: sh /code/fly_LicheeRV/stop.sh'
    echo 'NO_CAMERA_TOUCHED: existing session was left running'
    exit 3
fi
echo "LOCK_ACQUIRED flock=$RUN_LOCK"

# ---------------------------------------------------------------------------
# 2) flock 拿到了，说明没有本项目实例在跑。
#    这时如果 .camera.lock 还在，只可能是上一次异常退出留下的残留（或断电）。
#    残留的 PID 一律不信，直接清掉；但只清我们认识的三个文件名。
# ---------------------------------------------------------------------------
if [ -e "$LOCK" ]; then
    echo 'CLEARING_STALE_LOCK'
    for f in "$LOCK/supervisor.pid" "$LOCK/camera.pid" "$LOCK/guard.pid"; do
        [ -e "$f" ] && rm -f -- "$f"
    done
    rmdir "$LOCK" 2>/dev/null || echo 'LOCK_DIR_NOT_EMPTY (left as-is)'
fi

# 3) 相机设备真被别人占用时仍要拒绝（别的项目/残留进程），这条与 PID 无关
if pidof camera camera_pure80 camera_36record camera_capture_first_320 camera_http80 camera_preview80 camera_live80 sample_vio >/dev/null 2>&1; then
    echo 'CAMERA_IN_USE; to stop: sh /code/fly_LicheeRV/stop.sh'
    exit 3
fi
TEMP=$(cat /sys/class/thermal/thermal_zone0/temp)
[ "$TEMP" -lt 70000 ] || { echo "TOO_HOT_TO_START=$TEMP"; exit 4; }
# ---------------------------------------------------------------------------
# 时钟寄存器自愈
# ---------------------------------------------------------------------------
# 正常情况下这里必须是 ORIG（原始值）。但实测踩过一个死锁：
# 上一轮进程在 devmem TARGET 之后、CHANGED=1 之前被干掉，finish() 的恢复分支
# 就没执行，寄存器永久停在 TARGET。之后每次启动都在这里 CLOCK_NOT_ORIGINAL
# 直接 exit 4，而 exit 4 不走 maybe_restart —— 整块板子再也起不来，
# 只能手动 devmem 恢复（开机自启也一起失效）。
#
# 现在改成：发现自己独占锁（说明没有别的实例在跑）且寄存器停在 TARGET，
# 就主动恢复成 ORIG 再继续启动。只有「不认识的值」才拒绝，那才可能真有问题。
_CUR_CLOCK=$(clock)
if [ "$_CUR_CLOCK" = "$TARGET" ]; then
    echo "CLOCK_STUCK_AT_TARGET 检测到上一轮残留，自动恢复为原始值"
    devmem "$REG" 32 "$ORIG" || { echo CLOCK_RESTORE_FAILED; exit 4; }
    sleep 1
    _CUR_CLOCK=$(clock)
fi
[ "$_CUR_CLOCK" = "$ORIG" ] || { echo "CLOCK_NOT_ORIGINAL=$_CUR_CLOCK"; exit 4; }
PARENT=$(cat /sys/kernel/debug/clk/clk_cam0pll/clk_rate)
[ "$PARENT" -gt 1187000000 ] && [ "$PARENT" -lt 1189000000 ] || { echo WRONG_PARENT_CLOCK; exit 4; }
mkdir "$LOCK"
OWN_LOCK=1
# 这两个 PID 文件只用于诊断（ps 之外想知道谁在跑时看这里），
# 启动判据已经改为 flock，不再读取它们做判断。
printf '%s\n' "$$" > "$LOCK/supervisor.pid"
export LD_LIBRARY_PATH=/mnt/system/usr/lib:/mnt/system/usr/lib/3rd:/usr/bin/lib
# 预览只走 USB NCM（10.133.124.1）。Wi-Fi 链路已移除，不再探测 wlan0。
# 绑定 0.0.0.0 = 所有本机地址（含 USB 的 10.133.124.1 与 10.133.125.1），
# 这样浏览器无论走哪个 USB 网卡都能打开；没有其它网卡时等价于只服务 USB。
export WEB_IP_BIND=auto
WEB_IP=10.133.124.1
export DISPLAY_ENABLE="$DISPLAY_ENABLE"
export HTTP_ENABLE="$HTTP_ENABLE"
export PREVIEW_FPS_LIMIT="$PREVIEW_FPS_LIMIT"
export RECORD_FPS_LIMIT="$RECORD_FPS_LIMIT"
export DETECT_SAMPLE_STEPS="$DETECT_SAMPLE_STEPS"
export DETECT_STRIDE="$DETECT_STRIDE"
export DETECT_ENABLE="$DETECT_ENABLE"
export OSD_ENABLE="$OSD_ENABLE"
export OSD_SCALE="$OSD_SCALE"
# ---- 阶段1：目标跟踪 / 标定 / 串口（camera.cpp 里严格校验范围）----
export TRACK_ENABLE="$TRACK_ENABLE"
export CAM_FX="$CAM_FX"
export CAM_FY="$CAM_FY"
export CAM_CX="$CAM_CX"
export CAM_CY="$CAM_CY"
export OPTICAL_YAW_DEG="$OPTICAL_YAW_DEG"
export OPTICAL_PITCH_DEG="$OPTICAL_PITCH_DEG"
export CAM_INVERT_YAW="$CAM_INVERT_YAW"
export CAM_INVERT_PITCH="$CAM_INVERT_PITCH"
export TARGET_DIAMETER_M="$TARGET_DIAMETER_M"
export TARGET_UP_OFFSET_FACTOR="$TARGET_UP_OFFSET_FACTOR"
export SEL_CONF_WEIGHT="$SEL_CONF_WEIGHT"
export SEL_MAX_ASPECT="$SEL_MAX_ASPECT"
export SEL_MAX_DIST_DEG="$SEL_MAX_DIST_DEG"
export SEL_MAX_CANDIDATES="$SEL_MAX_CANDIDATES"
export SEL_CONFIRM_FRAMES="$SEL_CONFIRM_FRAMES"
export SEL_LOST_FRAMES="$SEL_LOST_FRAMES"
export KF_PROCESS_NOISE="$KF_PROCESS_NOISE"
export KF_MEASURE_NOISE="$KF_MEASURE_NOISE"
export KF_INIT_POS_VAR="$KF_INIT_POS_VAR"
export KF_INIT_VEL_VAR="$KF_INIT_VEL_VAR"
export UART_ENABLE="$UART_ENABLE"
export UART_DEVICE="$UART_DEVICE"
export UART_BAUD="$UART_BAUD"
export UART_RATE_HZ="$UART_RATE_HZ"
export UART_FORMAT="$UART_FORMAT"
export UART_RX_PRINT="$UART_RX_PRINT"
export UART_RX_PRINT_HZ="$UART_RX_PRINT_HZ"
export UART_TX_ENABLE="$UART_TX_ENABLE"
# 记录目录：配置里留空就用 $ROOT/logs（跟二进制/配置在一起，便于 scp 取回）
# 一次飞行 = record/ 下的一个文件夹（视频 + CSV + meta 都在一起）
[ -n "$LOG_DIR" ] || LOG_DIR="$ROOT/record"
[ "$LOG_ENABLE" = "true" ] && mkdir -p "$LOG_DIR"
export LOG_ENABLE="$LOG_ENABLE"
export LOG_MODE="$LOG_MODE"
export LOG_DIR="$LOG_DIR"
export LOG_PREROLL_MS="$LOG_PREROLL_MS"
export VIDEO_PREROLL_MS="$VIDEO_PREROLL_MS"
export LOG_POSTROLL_MS="$LOG_POSTROLL_MS"
export LOG_MAX_SECONDS="$LOG_MAX_SECONDS"
export LOG_RETRIGGER_GUARD_MS="$LOG_RETRIGGER_GUARD_MS"
# 单位换算成字节传给 camera：0 表示不限
if [ "$LOG_MAX_RECORD_MB" -gt 0 ]; then
    export LOG_MAX_RECORD_BYTES=$((LOG_MAX_RECORD_MB * 1024 * 1024))
else
    export LOG_MAX_RECORD_BYTES=0
fi
export LOG_MAX_SESSIONS="$LOG_MAX_SESSIONS"
export LOG_MCU_STREAM="$LOG_MCU_STREAM"
export EXIT_AFTER_LAND="$EXIT_AFTER_LAND"

# ---- 运行状态历史（自启动时唯一的事后可见通道）----
# 与 camera 进程写同一个文件：一行一件事，跨重启保留（>256KB 由 camera 自己轮转）
[ -n "$STATE_DIR" ] || STATE_DIR="$ROOT/state"
mkdir -p "$STATE_DIR" 2>/dev/null || STATE_DIR=""
CAM_STARTED=0
EXIT_REASON=normal
note() {
    # note <tag> <message>
    [ -n "$STATE_DIR" ] || return 0
    _t=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
    _w=$(date -u +%Y-%m-%dT%H:%M:%S 2>/dev/null || echo unknown)
    printf 't=%ss wall=%s pid=%s tag=%s %s\n' "$_t" "$_w" "$$" "$1" "$2" >>"$STATE_DIR/run_history.log" 2>/dev/null || true
    return 0
}
on_exit() {
    _rc=$?
    [ "$CAM_STARTED" = "1" ] || return 0
    note supervisor_exit "reason=$EXIT_REASON rc=$_rc duration=${DURATION:-?}"
    return 0
}
trap on_exit EXIT
# ssh 断开/被 kill 时也要留下"我是怎么没的"——不然历史上只剩一条 supervisor_start
trap 'EXIT_REASON=hangup; exit 129' HUP
trap 'EXIT_REASON=terminated; exit 143' TERM
trap 'EXIT_REASON=interrupted; exit 130' INT
export STATE_DIR
export PRINT_ENABLE PRINT_BOOT PRINT_ISP PRINT_TARGET PRINT_PERF PRINT_UART PRINT_MCU PRINT_LOG PRINT_AVI
note supervisor_start "config=$CONFIG duration=${DURATION:-?} display=$DISPLAY_ENABLE record=$RECORDING uart=$UART_ENABLE/$UART_TX_ENABLE log=$LOG_ENABLE/$LOG_MODE print=$PRINT_ENABLE"

# ---- UART1 引脚复用 -------------------------------------------------------
# Sipeed 官方文档：UART1/UART2 的引脚默认给蓝牙用。
#   默认态：A28=UART1_TX   A29=UART1_RX   A18=UART1_CTS  A19=UART1_RTS
# 我们接线在 A18/A19（板上标的就是这两根），所以每次启动都要把数据脚改过来：
#   A18 → UART1 RX、A19 → UART1 TX（写 0x6）；此时 A28/A29 变成 UART2，不影响我们。
# 这两个是易失寄存器，断电即恢复默认值，所以必须每次启动都写。
# 参考：https://wiki.sipeed.com/hardware/zh/lichee/RV_Nano/5_peripheral.html（UART 一节）
if [ "$UART_ENABLE" = "true" ] && [ "$UART_DEVICE" = "/dev/ttyS1" ]; then
    A18_REG=0x03001068   # GPIOA18：4=UART1_CTS（默认）→ 6=UART1_RX
    A19_REG=0x03001064   # GPIOA19：4=UART1_RTS（默认）→ 6=UART1_TX
    V18=$(devmem "$A18_REG" 32 2>/dev/null)
    V19=$(devmem "$A19_REG" 32 2>/dev/null)
    if [ "$V18" != "0x00000006" ] || [ "$V19" != "0x00000006" ]; then
        devmem "$A18_REG" 32 0x6 >/dev/null 2>&1
        devmem "$A19_REG" 32 0x6 >/dev/null 2>&1
        NEW18=$(devmem "$A18_REG" 32 2>/dev/null)
        NEW19=$(devmem "$A19_REG" 32 2>/dev/null)
        echo "UART1_PINMUX A18:$V18->$NEW18 A19:$V19->$NEW19 (6=UART1 RX/TX)"
        note ready "uart1_pinmux A18=$NEW18 A19=$NEW19"
    fi
fi

# ---------------------------------------------------------------------------
# 日志大小保护
# ---------------------------------------------------------------------------
# LOG 在 /tmp，而 /tmp 是只有 64MB 的 tmpfs（内存盘）。相机每 5 秒打几行统计，
# 长时间运行会把 /tmp 写满；一旦写满，连 start.sh 自己的 echo 都失败，
# 表现为「启动即退出、日志全空」——实测踩过，非常难查。
# 这里在启动前检查：超过阈值就把旧日志截断（保留末尾一小段便于回溯）。
LOG_MAX_BYTES=${LOG_MAX_BYTES:-8388608}    # 8MB 上限
if [ -f "$LOG" ]; then
    _sz=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    if [ "$_sz" -gt "$LOG_MAX_BYTES" ]; then
        tail -c 262144 "$LOG" > "$LOG.trim" 2>/dev/null && mv "$LOG.trim" "$LOG" 2>/dev/null || :
        echo "LOG_TRUNCATED was=${_sz}B keep=256KB (tmpfs 只有 64MB，防止写满导致启动失败)"
    fi
fi
# /tmp 剩余空间兜底：低于 8MB 就清理本项目的临时残留
_tmp_avail=$(df -k /tmp 2>/dev/null | awk 'NR==2{print $4}')
if [ -n "${_tmp_avail:-}" ] && [ "$_tmp_avail" -lt 8192 ]; then
    echo "TMP_LOW_SPACE avail=${_tmp_avail}KB，清理本项目临时文件"
    rm -f /tmp/fly_licheerv_capture.log.trim /tmp/*.log.trim 2>/dev/null || :
    # 只删本项目自己的临时残留，不碰别人的文件
    rm -rf /tmp/old_sess_backup 2>/dev/null || :
fi

if [ "$RECORDING" -eq 1 ]; then
    RECORD_DIR="$ROOT/record"
    mkdir -p "$RECORD_DIR"
    "$ROOT/camera" "$WEB_IP" "$RECORD_DIR" 80 --recording-internal >"$LOG" 2>&1 &
else
    "$ROOT/camera" "$WEB_IP" /tmp 80 >"$LOG" 2>&1 &
fi
CAM_PID=$!
printf '%s\n' "$CAM_PID" > "$LOCK/camera.pid"

# 判断相机子进程是否还活着。
# ⚠️ 不能用 `kill -0` 单判：子进程退出后如果父进程（本脚本）没 wait 过，
# 它会变成僵尸（stat 第 3 字段 = Z），而 kill -0 对僵尸依然返回成功。
# 早期版本就是这么写的，导致「相机崩了/正常收工」都检测不到，
# 只能等 duration 到点 —— 崩溃检测实际是失效的。
cam_alive() {
    [ -d "/proc/$1" ] || return 1
    [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != "Z" ]
}

# 等相机就绪：轮询日志里的就绪标记，最长 10 秒。
# 原来是死等 7 秒（sleep 7）—— 相机通常 2~3 秒就 ready 了，白等 4~5 秒；
# 有了 auto_restart（落地后自动重启）以后这个浪费会落到每一轮上，所以改成轮询：
# 一就绪就走，慢的时候也不会比以前更差（以前 7 秒就往下走，可能其实还没好）。
cam_ready() {
    grep -q '^CAMERA_READY' "$LOG" 2>/dev/null || return 1
    if [ "$EXPOSURE_MODE" = manual ]; then
        grep -q "^EXPOSURE_SET us=$MANUAL_EXP_US .*rc=0$" "$LOG" 2>/dev/null || return 1
    else
        grep -q '^RECORD80_AE_AUTO_LIMIT .*rc=0x0$' "$LOG" 2>/dev/null || return 1
    fi
    return 0
}
READY_WAIT=0
while [ "$READY_WAIT" -lt 10 ]; do
    cam_alive "$CAM_PID" || { echo CAMERA_EXITED_EARLY; tail -15 "$LOG"; exit 5; }
    cam_ready && break
    sleep 1
    READY_WAIT=$((READY_WAIT + 1))
done
cam_alive "$CAM_PID" || { echo CAMERA_EXITED_EARLY; tail -15 "$LOG"; exit 5; }
if ! cam_ready; then
    if [ "$EXPOSURE_MODE" = manual ]; then
        grep -q '^CAMERA_READY' "$LOG" || { echo CAMERA_NOT_READY; tail -15 "$LOG"; exit 5; }
        echo EXPOSURE_NOT_APPLIED; tail -15 "$LOG"; exit 5
    else
        grep -q '^CAMERA_READY' "$LOG" || { echo CAMERA_NOT_READY; tail -15 "$LOG"; exit 5; }
        echo AUTO_EXPOSURE_NOT_APPLIED; tail -15 "$LOG"; exit 5
    fi
fi
echo "CAMERA_READY_WAIT=${READY_WAIT}s"
# MIPI 错误计数器基线。
# /proc/mipi-rx 的 EccErr/CrcErr/HdrErr/WcErr 是**累计计数**，不是当前故障标志。
# 偶发的单比特 CRC 错误在正常信号完整性抖动下很常见（实测空转几分钟就会出现 1 次），
# 旧逻辑「只要和启动时快照不等就杀进程」会误杀完全正常的相机（73fps 跑得好好的被 exit 9）。
# 现在改为：只在**错误显著增长**（超过阈值）时才判定链路真的坏了。
MIPI_SNAP() { awk '/^[ ]*0[ ]+[0-9]+[ ]+[0-9]+[ ]+[0-9]+/{print $2,$3,$4,$5,$6;exit}' /proc/mipi-rx 2>/dev/null; }
# 各类错误的容忍增量（单次采样窗口内）。超过才认为链路故障。
# CrcErr 给到 50：偶发抖动远小于这个数；真正的排线松动/信号劣化会迅速上百。
MIPI_TOL_ECC=10
MIPI_TOL_CRC=50
MIPI_TOL_HDR=10
MIPI_TOL_WC=10
MIPI_TOL_FIFO=10
ERROR_BEFORE=$(MIPI_SNAP)
MIPI_LOGGED=''
# If the supervisor is forcibly killed, recover its camera and clock at the deadline.
# Ownership checks prevent an old guard from killing a new session or touching its clock.
# With run_seconds=0 (always-on) there is no deadline, so no guard is spawned.
if [ "$DURATION" -gt 0 ]; then
(
    sleep $((DURATION + 20))
    if [ -r "$LOCK/supervisor.pid" ] && [ "$(cat "$LOCK/supervisor.pid")" = "$$" ] &&
       [ -r "$LOCK/camera.pid" ] && [ "$(cat "$LOCK/camera.pid")" = "$CAM_PID" ]; then
        if [ -r "/proc/$CAM_PID/cmdline" ] &&
           [ "$(tr '\000' '\n' < "/proc/$CAM_PID/cmdline" | head -n 1)" = "$ROOT/camera" ]; then
            kill -TERM "$CAM_PID" 2>/dev/null || :
            sleep 3
        fi
        if ! kill -0 "$CAM_PID" 2>/dev/null &&
           ! pidof camera camera_pure80 camera_36record camera_capture_first_320 camera_http80 camera_preview80 camera_live80 sample_vio >/dev/null 2>&1; then
            [ "$(clock)" != "$TARGET" ] || devmem "$REG" 32 "$ORIG" >/dev/null 2>&1 || :
            rm -f "$LOCK/supervisor.pid" "$LOCK/camera.pid" "$LOCK/guard.pid"
            rmdir "$LOCK" 2>/dev/null || :
        fi
    fi
) &
GUARD_PID=$!
printf '%s\n' "$GUARD_PID" > "$LOCK/guard.pid"
fi
CHANGED=1
devmem "$REG" 32 "$TARGET"
[ "$(clock)" = "$TARGET" ] || { echo CLOCK_SWITCH_FAILED; exit 5; }
echo "CAMERA_RUNNING fps_target=80 exposure_mode=$EXPOSURE_MODE manual_exposure_us=$MANUAL_EXP_US jpeg_quality=$JPEG_QUALITY duration=${DURATION}s"
# 这里只说「武装/关闭」，不要说「正在录」：trigger 模式下真正开录要等电控起飞边沿
# 注意：RECORD_DIR 只在 avi 模式（RECORDING=1）时才定义，其余模式用 ${VAR:-默认} 兜底，
# 否则 set -u 会在这里直接退出（实测踩过：日志打到这行就 rc=1 死掉）。
_OUT_DIR=${RECORD_DIR:-${LOG_DIR:-$ROOT/logs}}
case "$RECORD_MODE" in
    trigger)
        echo "RECORDING_ARMED mode=trigger output_dir=$_OUT_DIR (等待起飞边沿才写文件，预录 ${LOG_PREROLL_MS}ms 在内存)" ;;
    continuous)
        echo "RECORDING_ARMED mode=continuous output_dir=$_OUT_DIR (开机即录，每 ${LOG_MAX_SECONDS}s 切一段)" ;;
    avi)
        echo "RECORDING_ARMED mode=avi output_dir=$_OUT_DIR (连续 AVI 单文件)" ;;
    *)
        echo "RECORDING_OFF (record_mode=$RECORD_MODE)" ;;
esac
if [ "$HTTP_ENABLE" = "true" ] && [ "$DISPLAY_ENABLE" = "true" ]; then
    echo "WEB_READY http://$WEB_IP:8081/"
else
    echo "WEB_DISABLED (http_enable=$HTTP_ENABLE display_enable=$DISPLAY_ENABLE)"
fi
CAM_STARTED=1
note ready "web=$([ "$HTTP_ENABLE" = "true" ] && [ "$DISPLAY_ENABLE" = "true" ] && echo "$WEB_IP" || echo off) cam_pid=$CAM_PID fps_target=80"

# ---------------------------------------------------------------------------
# 落地归档后自动重启：不断电做第二次起飞
# ---------------------------------------------------------------------------
# 为什么需要它：exit_after_land=true 时，落地后相机进程退出、本脚本也随之退出，
# 想再飞一次就得重新 ssh / 敲命令 —— 赛场不现实。
# 但也不能简单地改成"永不退出"：那样落地后相机一直 80fps 全速跑，白烧电、白发热
# （74.5°C 就会被动停机），而且赛事间隔里根本不需要视觉。
#
# 所以做法是：落地 → 归档 → 相机退出（释放 VI/ISP/VENC，开始降温）
#           → 等 auto_restart_delay_s 秒 → exec 重新执行本脚本 → 干净的下一轮待命。
# 用 exec 而不是 fork：进程号不变、不会累积，每一轮都是全新初始化的相机。
# 代价是一段"盲区"（重启 + 相机初始化约 2~4 秒），装填飞镖远不止这么久，可以接受。
#
# 触发 auto_restart 的退出原因（其余一律不重启）
restart_wanted() {
    case "${1:-}" in
        landed_exit)
            # 方案 A 的核心：落地归档完才重启，这是用户要的语义
            return 0 ;;
        temp_limit|camera_crash)
            # 过热/崩溃属可恢复，重启比停着强
            return 0 ;;
        test_completed|run_ended)
            # 超时退出默认不重启：否则不飞的时候也会每 run_seconds 空转重启一轮
            [ "$AUTO_RESTART_ON_TIMEOUT" = true ] && return 0
            return 1 ;;
        *) return 1 ;;
    esac
}

# 有没有「还没收尾的会话」：靠日志里 OPEN/CLOSE 计数判断，不需要改相机
session_open_now() {
    [ -r "$LOG" ] || return 1
    _o=$(grep -c 'LOG_SESSION_OPEN' "$LOG" 2>/dev/null || true)
    _c=$(grep -c 'LOG_SESSION_CLOSE' "$LOG" 2>/dev/null || true)
    [ "${_o:-0}" -gt "${_c:-0}" ]
}

# 优雅停相机：SIGTERM 让它把 AVI 索引和 meta 收尾，等不到才 KILL。
# ⚠ 程序正常结束（run_seconds 到点）时相机是「留着让 guard 20 秒后杀」的，
#   auto_restart 若直接 exec，旧相机会和新相机抢 VI/ISP，新的一定起不来。
stop_camera_gracefully() {
    [ -n "${CAM_PID:-}" ] || return 0
    cam_alive "$CAM_PID" || return 0
    kill -TERM "$CAM_PID" 2>/dev/null || true
    _n=0
    while cam_alive "$CAM_PID" && [ "$_n" -lt 20 ]; do
        sleep 1
        _n=$((_n + 1))
    done
    if cam_alive "$CAM_PID"; then
        echo "AUTO_RESTART_KILL 相机 ${_n}s 未退出，强制结束"
        kill -KILL "$CAM_PID" 2>/dev/null || true
        sleep 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 自动重启：程序因「可恢复原因」结束后，把自己重新拉起来
# ---------------------------------------------------------------------------
# auto_restart=true 覆盖：landed_exit / test_completed / run_ended / temp_limit / camera_crash
# 不重启：terminated、interrupted、hangup（用户主动 stop）、clock_changed、mipi_changed
#        —— 那些是真问题，自动重启只会把故障藏起来。
# 用 exec 而不是 fork：进程号不变、不累积，每一轮都是全新初始化的相机。
maybe_restart() {
    if [ "$AUTO_RESTART" != true ]; then
        echo "AUTO_RESTART_DISABLED (auto_restart=false，按配置结束)"
        return 0
    fi
    if ! restart_wanted "${EXIT_REASON:-normal}"; then
        echo "AUTO_RESTART_SKIP reason=${EXIT_REASON:-normal}（这类退出不自动重启）"
        return 0
    fi

    ROUND=$(( ${AUTO_RESTART_ROUND:-1} + 1 ))
    if [ "$AUTO_RESTART_MAX" -gt 0 ] && [ "$ROUND" -gt "$AUTO_RESTART_MAX" ]; then
        echo "AUTO_RESTART_STOP round=$ROUND max=$AUTO_RESTART_MAX (已达上限)"
        note supervisor_exit "reason=auto_restart_limit round=$ROUND"
        return 0
    fi

    # 连续快速失败守卫：崩溃后无脑重启会形成死循环，把故障藏起来
    _now=$(date +%s)
    RAN=$(( _now - ${START:-$_now} ))
    SHORT_FILE="${STATE_DIR:-/tmp}/restart_short"
    SHORT=0
    if [ -r "$SHORT_FILE" ]; then
        SHORT=$(cat "$SHORT_FILE" 2>/dev/null || true)
        case "$SHORT" in ''|*[!0-9]*) SHORT=0 ;; esac
    fi
    if [ "$RAN" -lt "$AUTO_RESTART_MIN_RUN_S" ]; then
        SHORT=$((SHORT + 1))
    else
        SHORT=0
    fi
    if [ -n "${STATE_DIR:-}" ]; then
        printf '%s\n' "$SHORT" >"$SHORT_FILE" 2>/dev/null || true
    fi
    if [ "$SHORT" -gt "$AUTO_RESTART_MAX_SHORT" ]; then
        echo "AUTO_RESTART_GIVEUP 连续 $SHORT 次运行不足 ${AUTO_RESTART_MIN_RUN_S}s，停止重启"
        note supervisor_exit "reason=auto_restart_giveup short=$SHORT"
        return 0
    fi

    # 会话还没收尾就先等它落地：否则 run_seconds 到点会把一次飞行从中间切断
    if session_open_now; then
        echo "AUTO_RESTART_WAIT_SESSION 等会话收尾（最多 ${AUTO_RESTART_WAIT_SESSION_S}s）"
        _w=0
        while session_open_now && [ "$_w" -lt "$AUTO_RESTART_WAIT_SESSION_S" ]; do
            sleep 1
            _w=$((_w + 1))
        done
        echo "AUTO_RESTART_SESSION_WAITED ${_w}s"
    fi

    stop_camera_gracefully

    # 重启前先等温度降下来：刚落地的板子最热，热着拉起来很快又撞 74.5°C
    T=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
    if [ "$T" -ge "$AUTO_RESTART_COOL_MILLIC" ]; then
        echo "AUTO_RESTART_COOLDOWN temp_millic=$T 等降到 $AUTO_RESTART_COOL_MILLIC 以下"
        _n=0
        while [ "$T" -ge "$AUTO_RESTART_COOL_MILLIC" ] && [ "$_n" -lt 150 ]; do
            sleep 2
            _n=$((_n + 1))
            T=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
        done
        echo "AUTO_RESTART_COOLDOWN_DONE temp_millic=$T waited=$((_n * 2))s"
    fi

    echo "AUTO_RESTART round=$ROUND reason=${EXIT_REASON:-normal} ran=${RAN}s delay=${AUTO_RESTART_DELAY_S}s"
    note supervisor_exit "reason=auto_restart round=$ROUND why=${EXIT_REASON:-normal} ran=$RAN"

    # -----------------------------------------------------------------------
    # 重启前必须确认「旧进程已退出 + 设备已恢复到预期初始状态」
    # -----------------------------------------------------------------------
    # exec 会用新进程替换当前 shell，**旧 shell 的 EXIT trap 不会再执行**，
    # 所以清理只能在这里显式做，不能指望 finish()。
    # 而且清理失败时绝不能继续 exec：那会让新一轮在脏设备上启动，
    # 把真正的故障（设备状态不对）伪装成"又一次随机崩溃"。
    # 正确做法：核验失败就报错退出，让问题暴露出来。
    _restart_ok=1

    # (a) 相机子进程必须已经退出（不能带着旧 VI 句柄重启）
    if [ -n "${CAM_PID:-}" ]; then
        _w=0
        while cam_alive "$CAM_PID" && [ "$_w" -lt 15 ]; do
            sleep 1
            _w=$((_w + 1))
        done
        if cam_alive "$CAM_PID"; then
            echo "AUTO_RESTART_ABORT camera_still_alive pid=$CAM_PID waited=${_w}s"
            _restart_ok=0
        fi
    fi

    # (b) 时钟寄存器必须回到 ORIG（否则新一轮必然 CLOCK_NOT_ORIGINAL）
    _cur=$(clock 2>/dev/null || echo ERROR)
    if [ "$_cur" = "$TARGET" ]; then
        echo "AUTO_RESTART_CLOCK_DIRTY 显式恢复时钟 $TARGET -> $ORIG"
        devmem "$REG" 32 "$ORIG" >/dev/null 2>&1 || :
        sleep 1
        _cur=$(clock 2>/dev/null || echo ERROR)
    fi
    if [ "$_cur" != "$ORIG" ]; then
        echo "AUTO_RESTART_ABORT clock_not_restored current=$_cur expected=$ORIG"
        _restart_ok=0
    fi

    # (c) 父时钟必须还是预期值（被改过说明有人动过时钟树）
    _parent=$(cat /sys/kernel/debug/clk/clk_cam0pll/clk_rate 2>/dev/null || echo 0)
    if [ "$_parent" -le 1187000000 ] || [ "$_parent" -ge 1189000000 ]; then
        echo "AUTO_RESTART_ABORT parent_clock_unexpected rate=$_parent"
        _restart_ok=0
    fi

    # (d) 温度不能过高
    _t=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
    if [ "$_t" -ge 74500 ]; then
        echo "AUTO_RESTART_ABORT too_hot temp_millic=$_t"
        _restart_ok=0
    fi

    if [ "$_restart_ok" -ne 1 ]; then
        echo "AUTO_RESTART_STOPPED 清理核验失败，不重启（避免在脏设备上启动把故障藏起来）"
        note supervisor_exit "reason=auto_restart_verify_failed round=$ROUND"
        # 交还锁：让运维/下次开机还能重新拉起
        rm -f "$LOCK/supervisor.pid" "$LOCK/camera.pid" 2>/dev/null || :
        rmdir "$LOCK" 2>/dev/null || :
        return 0
    fi

    echo "AUTO_RESTART_VERIFIED clock=$_cur parent=$_parent temp_millic=$_t"

    # 先把锁交出去，避免上一轮的 guard 子进程在新一轮启动后误清理
    rm -f "$LOCK/supervisor.pid" "$LOCK/camera.pid"
    sleep "$AUTO_RESTART_DELAY_S"
    # 用 sh 启动自己而不是直接 exec 脚本：板上的 start.sh 是 0600（无 +x），
    # 直接 exec 会 Permission denied。
    AUTO_RESTART_ROUND=$ROUND exec sh "$SELF" $ORIG_ARGS
}

START=$(date +%s)
LAST_STATS=''
while [ "$DURATION" -eq 0 ] || [ $(( $(date +%s) - START )) -lt "$DURATION" ]; do
    sleep 3
    # 相机退出：区分「落地后正常收工」和「真的崩了」
    # exit_after_land=true 时会话归档完相机主动退出并打印 EXIT_AFTER_LAND，
    # 那不是崩溃，应该记成正常结束（reason=landed_exit）而不是 camera_crash。
    cam_alive "$CAM_PID" || {
        if grep -q 'EXIT_AFTER_LAND' "$LOG" 2>/dev/null; then
            EXIT_REASON=landed_exit
            echo "CAMERA_EXIT_AFTER_LAND (会话已归档)"
            note supervisor_exit "reason=landed_exit rc=0"
            maybe_restart
            exit 0
        fi
        # 相机是被信号停掉（stop_signal=N）而不是自己崩的：
        # 最典型的是本脚本自己被 SIGHUP 带走时，camera 的 PR_SET_PDEATHSIG
        # 给它发了 SIGTERM —— 日志里是 rc=0 reason=stopped_by_signal。
        # 这不是相机的问题，不该记成 camera_crash 触发 auto_restart 循环。
        if grep -qE 'reason=stopped_by_signal' "$LOG" 2>/dev/null; then
            EXIT_REASON=supervisor_signaled
            echo "CAMERA_STOPPED_BY_SIGNAL (监督进程被信号终止，非相机故障)"
            note supervisor_exit "reason=supervisor_signaled rc=0"
            # 监督进程若还活着说明是它主动停的，交给上面的正常流程；
            # 若我们自己也要退出了，就别再 auto_restart（否则无限重启）。
            exit 0
        fi
        EXIT_REASON=camera_crash; echo CAMERA_CRASH; tail -20 "$LOG"; maybe_restart; exit 6; }
    TEMP=$(cat /sys/class/thermal/thermal_zone0/temp)
    [ "$TEMP" -lt 74500 ] || { EXIT_REASON=temp_limit; note temp_limit "temp_millic=$TEMP limit_millic=74500"; echo "TEMP_LIMIT=$TEMP"; maybe_restart; exit 7; }
    [ "$(clock)" = "$TARGET" ] || { EXIT_REASON=clock_changed; echo CLOCK_CHANGED; exit 8; }
    # MIPI 链路健康：只报「显著增长」，容忍偶发抖动。
    # 旧逻辑是 [ "$ERROR_NOW" = "$ERROR_BEFORE" ] || exit 9 ——
    # 计数器只要动一格就杀进程，正常相机也会被误杀（实测：空转 ~90 秒必掉）。
    ERROR_NOW=$(MIPI_SNAP)
    if [ -n "$ERROR_NOW" ] && [ -n "$ERROR_BEFORE" ] && [ "$ERROR_NOW" != "$ERROR_BEFORE" ]; then
        # 逐项算增量，任一超过容忍阈值才算链路故障
        MIPI_BAD=0
        set -- $ERROR_BEFORE; e0=$1; c0=$2; h0=$3; w0=$4; f0=$5
        set -- $ERROR_NOW;    e1=$1; c1=$2; h1=$3; w1=$4; f1=$5
        de=$((e1-e0)); dc=$((c1-c0)); dh=$((h1-h0)); dw=$((w1-w0)); df=$((f1-f0))
        [ "$de" -le "$MIPI_TOL_ECC" ]  || MIPI_BAD=1
        [ "$dc" -le "$MIPI_TOL_CRC" ]  || MIPI_BAD=1
        [ "$dh" -le "$MIPI_TOL_HDR" ]  || MIPI_BAD=1
        [ "$dw" -le "$MIPI_TOL_WC" ]   || MIPI_BAD=1
        [ "$df" -le "$MIPI_TOL_FIFO" ] || MIPI_BAD=1
        if [ "$MIPI_BAD" -eq 1 ]; then
            EXIT_REASON=mipi_changed
            echo "MIPI_CHANGED before=$ERROR_BEFORE after=$ERROR_NOW delta=($de $dc $dh $dw $df)"
            exit 9
        fi
        # 增量在容忍范围内：只提示一次，不杀进程
        if [ "$MIPI_LOGGED" != "$ERROR_NOW" ]; then
            echo "MIPI_TOLERATED before=$ERROR_BEFORE after=$ERROR_NOW delta=($de $dc $dh $dw $df)"
            MIPI_LOGGED=$ERROR_NOW
        fi
        ERROR_BEFORE=$ERROR_NOW
    fi
    NEW_STATS=$(grep '^capture_frames=' "$LOG" | tail -n 1 || :)
    if [ -n "$NEW_STATS" ] && [ "$NEW_STATS" != "$LAST_STATS" ]; then
        echo "$NEW_STATS"
        LAST_STATS=$NEW_STATS
    fi
done
if [ "$DURATION" -eq 0 ]; then EXIT_REASON=run_ended; echo RUN_ENDED_UNEXPECTEDLY; else EXIT_REASON=test_completed; echo TEST_COMPLETED; fi
maybe_restart
