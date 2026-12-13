#!/bin/sh
# 安全停止本项目的相机预览。
#
# 设计原则（2026-12 重写）：
#   1. 只停「确认属于本项目」的进程，不靠命令行里有没有 "start.sh" 这种字样判断。
#      旧版 is_our_supervisor() 只匹配 *"start.sh"*，任何别的脚本只要带这三个字
#      就会被误认成本项目的守护进程（PID 复用/别的启动脚本都会踩到）。
#   2. 不在开机时无条件删锁。锁的仲裁交给 flock（见 start.sh）：
#      flock 随进程退出自动释放，重启后 /run 清空，不存在残留问题。
#      这里只负责「停进程 + 恢复时钟 + 清理诊断用的 PID 文件」。
#   3. 不认识的锁内容一律不删，避免误删别人的东西。
set -eu
ROOT=/code/fly_LicheeRV
LOCK=$ROOT/.camera.lock
RUN_LOCK=/run/fly_licheeRV_preview.lock
REG=0x030028c4
ORIG=0x00200001
TARGET=0x00210001
MODE=${1:-stop}
case "$MODE" in stop|--recover) ;; *) echo 'Usage: sh stop.sh [--recover]'; exit 2;; esac

# ---- 进程身份判定：必须是本项目路径下的可执行文件 ----
# /proc/PID/exe 是内核给出的真实可执行文件路径，比命令行字符串可靠得多
# （命令行可以被伪造/复用，exe 链接指向真实 inode）。
camera_pids() { pidof camera 2>/dev/null || :; }
other_cameras() { pidof camera_pure80 camera_36record camera_capture_first_320 camera_http80 camera_preview80 camera_live80 sample_vio 2>/dev/null || :; }

is_our_camera() {
    # 方式1：exe 精确匹配 $ROOT/camera
    if [ -r "/proc/$1/exe" ]; then
        exe=$(readlink "/proc/$1/exe" 2>/dev/null || :)
        [ "$exe" = "$ROOT/camera" ] && return 0
    fi
    # 方式2（兜底）：cmdline 第一个参数必须是绝对路径 $ROOT/camera
    [ -r "/proc/$1/cmdline" ] || return 1
    cmd=$(tr '\000' '\n' < "/proc/$1/cmdline" | head -n 1)
    [ "$cmd" = "$ROOT/camera" ]
}

is_our_supervisor() {
    # 守护进程是 `sh /code/fly_LicheeRV/start.sh`。
    # 必须同时满足：comm 是 sh/dash + cmdline 里出现本项目 start.sh 的绝对路径。
    # 只匹配 "start.sh" 字样是不够的（旧版的 bug）。
    [ -r "/proc/$1/cmdline" ] || return 1
    comm=$(cat "/proc/$1/comm" 2>/dev/null || :)
    case "$comm" in sh|dash|ash|bash) ;; *) return 1;; esac
    cmd=$(tr '\000' ' ' < "/proc/$1/cmdline" 2>/dev/null || :)
    case "$cmd" in
        *"$ROOT/start.sh"*) return 0 ;;
        *) return 1 ;;
    esac
}

# Check any 'camera' process belongs to this project; never touch another app.
for p in $(camera_pids); do
    if ! is_our_camera "$p"; then echo "FOREIGN_CAMERA_ACTIVE pid=$p; refusing"; exit 3; fi
done
[ -z "$(other_cameras)" ] || { echo 'OTHER_CAMERA_ACTIVE: refusing cleanup'; exit 3; }

# ---- 停守护进程（按身份，不按 PID 文件里的数字猜）----
found_sup=''
for p in $(ps w 2>/dev/null | awk 'NR>1{print $1}'); do
    if is_our_supervisor "$p"; then found_sup="$p"; break; fi
done

if [ -n "$found_sup" ]; then
    if [ "$MODE" = --recover ]; then
        echo "CAMERA_ALREADY_RUNNING supervisor=$found_sup (use sh stop.sh to stop)"
        exit 3
    fi
    echo "STOPPING supervisor=$found_sup"
    kill -TERM "$found_sup" 2>/dev/null || :
    i=0
    while [ "$i" -lt 12 ] && kill -0 "$found_sup" 2>/dev/null; do sleep 1; i=$((i+1)); done
fi

# 守护进程已停；把它留下的相机构进程也优雅停掉（只停本项目的）
for p in $(camera_pids); do
    if is_our_camera "$p"; then
        echo "STOP_ORPHAN_CAMERA pid=$p"
        kill -TERM "$p" 2>/dev/null || :
        i=0
        while [ "$i" -lt 10 ] && kill -0 "$p" 2>/dev/null; do sleep 1; i=$((i+1)); done
    fi
done
[ -z "$(camera_pids)" ] || { echo 'CAMERA_STILL_ACTIVE: no clock/lock cleanup'; exit 4; }
[ -z "$(other_cameras)" ] || { echo 'OTHER_CAMERA_ACTIVE: no clock/lock cleanup'; exit 4; }

# ---- 恢复时钟寄存器 ----
current=$(devmem "$REG" 32)
if [ "$current" = "$TARGET" ]; then
    echo 'RESTORE_CLOCK'
    devmem "$REG" 32 "$ORIG"
elif [ "$current" != "$ORIG" ]; then
    echo "UNKNOWN_CLOCK=$current; manual inspection required"
    exit 5
fi

# ---- 清理诊断用的 PID 文件 ----
# flock 不需要手动释放：进程退出后内核自动放锁，/run 重启也会清空。
# 这里只清 .camera.lock 里我们自己写的三个文件名，不认识的保留。
if [ -d "$LOCK" ]; then
    for file in "$LOCK"/* "$LOCK"/.[!.]* "$LOCK"/..?*; do
        [ -e "$file" ] || continue
        case "$file" in
            "$LOCK/supervisor.pid"|"$LOCK/camera.pid"|"$LOCK/guard.pid") rm -f -- "$file";;
            *) echo "UNKNOWN_LOCK_CONTENT=$file; cannot remove"; exit 6;;
        esac
    done
    rmdir "$LOCK" 2>/dev/null && echo STALE_LOCK_CLEARED
fi

[ "$(devmem "$REG" 32)" = "$ORIG" ] || exit 7
echo 'CAMERA_STOPPED clock=0x00200001 lock=free'
