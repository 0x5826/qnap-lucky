#!/bin/sh
CONF="/etc/config/qpkg.conf"

# 定位当前脚本真实路径与候选安装根目录
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
SCRIPT_PATH="$SCRIPT_DIR/$(basename "$0")"
if [ "$(basename "$SCRIPT_DIR")" = "shared" ]; then
    CANDIDATE_ROOT=$(dirname "$SCRIPT_DIR")
else
    CANDIDATE_ROOT="$SCRIPT_DIR"
fi

# 自动识别 QPKG 名称与安装路径（精准兼容 lucky 与 lucky-wanji）
QPKG_NAME="lucky"
QPKG_ROOT=""
if [ -x "/sbin/getcfg" ]; then
    for name in lucky-wanji lucky; do
        cfg_path=$(/sbin/getcfg "$name" Install_Path -f "${CONF}" 2>/dev/null)
        if [ -n "$cfg_path" ] && [ "$cfg_path" = "$CANDIDATE_ROOT" ]; then
            QPKG_NAME="$name"
            QPKG_ROOT="$cfg_path"
            break
        fi
    done
    if [ -z "$QPKG_ROOT" ]; then
        for name in lucky lucky-wanji; do
            cfg_path=$(/sbin/getcfg "$name" Install_Path -f "${CONF}" 2>/dev/null)
            if [ -n "$cfg_path" ] && [ -d "$cfg_path" ]; then
                QPKG_NAME="$name"
                QPKG_ROOT="$cfg_path"
                break
            fi
        done
    fi
fi
if [ -z "$QPKG_ROOT" ] || [ ! -d "$QPKG_ROOT" ]; then
    QPKG_ROOT="$CANDIDATE_ROOT"
    case "$QPKG_ROOT" in
        *lucky-wanji*) QPKG_NAME="lucky-wanji" ;;
    esac
fi

CONF_DIR="$QPKG_ROOT/conf"
PID_FILE="$QPKG_ROOT/lucky.pid"
LOG_FILE="$CONF_DIR/lucky.log"
CTL_DIR="$CONF_DIR/.ctl"
CTL_PID_FILE="$QPKG_ROOT/lucky_ctl.pid"

DEF_SHARE_INFO="/etc/config/def_share.info"
DEF_WEB_NAME="Qweb"
if [ -f "$DEF_SHARE_INFO" ]; then
    DEF_WEB_NAME=$(/sbin/getcfg SHARE_DEF defWeb -d Qweb -f $DEF_SHARE_INFO 2>/dev/null)
fi
APACHE_ROOT="/share/$DEF_WEB_NAME"

detect_binary() {
    # 1. 优先使用根目录下已就绪的二进制
    if [ -x "$QPKG_ROOT/lucky" ]; then
        CORE_BIN="$QPKG_ROOT/lucky"
        return 0
    fi

    # 2. 根据硬件架构自动探测
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64|amd64)
            ARCH_DIR="$QPKG_ROOT/x86_64"
            ;;
        aarch64|arm64)
            ARCH_DIR="$QPKG_ROOT/arm_64"
            ;;
        *)
            ARCH_DIR="$QPKG_ROOT/x86_64"
            ;;
    esac

    # 兼容普通版与万吉版二进制文件名
    if [ -f "$ARCH_DIR/lucky" ]; then
        CORE_BIN="$ARCH_DIR/lucky"
    elif [ -f "$ARCH_DIR/lucky_wanji" ]; then
        CORE_BIN="$ARCH_DIR/lucky_wanji"
    elif [ -f "$QPKG_ROOT/lucky_wanji" ]; then
        CORE_BIN="$QPKG_ROOT/lucky_wanji"
    else
        return 1
    fi

    ln -sf "$CORE_BIN" "$QPKG_ROOT/lucky"
    chmod +x "$QPKG_ROOT/lucky" 2>/dev/null
    CORE_BIN="$QPKG_ROOT/lucky"
    return 0
}

# 真实进程指纹联合探测与 PID 自愈函数
get_actual_pids() {
    local matched_pids=""

    for proc_dir in /proc/[0-9]*; do
        [ ! -d "$proc_dir" ] && continue
        local p="${proc_dir##*/}"
        local comm=$(cat "$proc_dir/comm" 2>/dev/null)
        if [ "$comm" = "lucky" ] || [ "$comm" = "lucky_wanji" ]; then
            # 用前后空格包裹 cmdline，精确匹配独立 CLI 选项，避免路径中包含 -h 或 -v 误排除主进程
            local cmdline=" $(tr '\0' ' ' < "$proc_dir/cmdline" 2>/dev/null) "
            case "$cmdline" in
                *" -baseConfInfo "*|*" -info "*|*" -rResetUser "*|*" -rCancelSafeURL "*|*" -rUnlock "*|*" -rDisable2FA "*|*" -h "*|*" -help "*|*" --help "*|*" -v "*|*" -version "*)
                    continue
                    ;;
                *)
                    matched_pids="$matched_pids $p"
                    ;;
            esac
        fi
    done

    echo "$matched_pids" | awk '{$1=$1; print}' 2>/dev/null || echo "$matched_pids"
}

# 探测轻量 Root 控制守护进程 PID（供 Web 面板在低权限 httpdusr 下跨用户安全启停服务）
get_ctl_daemon_pids() {
    local matched_pids=""
    for proc_dir in /proc/[0-9]*; do
        [ ! -d "$proc_dir" ] && continue
        local p="${proc_dir##*/}"
        [ "$p" = "$$" ] && continue
        local cmdline=" $(tr '\0' ' ' < "$proc_dir/cmdline" 2>/dev/null) "
        case "$cmdline" in
            *"lucky.sh _ctl_daemon "*)
                local ppid=$(awk '/^PPid:/{print $2}' "$proc_dir/status" 2>/dev/null)
                [ "$ppid" = "$$" ] && continue
                matched_pids="$matched_pids $p"
                ;;
        esac
    done
    echo "$matched_pids" | awk '{$1=$1; print}' 2>/dev/null || echo "$matched_pids"
}

ensure_ctl_daemon() {
    # 仅在 root 权限下启动控制守护进程
    [ "$(id -u 2>/dev/null)" != "0" ] && return 0

    mkdir -p "$CTL_DIR" 2>/dev/null
    chmod 777 "$CTL_DIR" 2>/dev/null || true

    local daemon_pids=$(get_ctl_daemon_pids)
    if [ -n "$daemon_pids" ]; then
        local first_dpid=$(echo "$daemon_pids" | awk '{print $1}')
        echo "$first_dpid" > "$CTL_PID_FILE" 2>/dev/null || true
        return 0
    fi

    if which setsid >/dev/null 2>&1; then
        setsid /bin/sh "$SCRIPT_PATH" _ctl_daemon </dev/null >/dev/null 2>&1 &
    else
        /bin/sh "$SCRIPT_PATH" _ctl_daemon </dev/null >/dev/null 2>&1 &
    fi
}

stop_ctl_daemon() {
    local daemon_pids=$(get_ctl_daemon_pids)
    if [ -f "$CTL_PID_FILE" ]; then
        local saved_dpid=$(cat "$CTL_PID_FILE" 2>/dev/null)
        if [ -n "$saved_dpid" ] && [ -d "/proc/$saved_dpid" ]; then
            local saved_cmd=" $(tr '\0' ' ' < "/proc/$saved_dpid/cmdline" 2>/dev/null) "
            case "$saved_cmd" in
                *"lucky.sh _ctl_daemon "*)
                    daemon_pids="$daemon_pids $saved_dpid"
                    ;;
            esac
        fi
    fi

    daemon_pids=$(echo "$daemon_pids" | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ' | awk '{$1=$1; print}')
    if [ -n "$daemon_pids" ]; then
        for dp in $daemon_pids; do
            kill -15 "$dp" 2>/dev/null || true
        done
        sleep 0.5 2>/dev/null || sleep 1
        local rem_dpids=$(get_ctl_daemon_pids)
        if [ -n "$rem_dpids" ]; then
            for rdp in $rem_dpids; do
                kill -9 "$rdp" 2>/dev/null || true
            done
        fi
    fi
    rm -f "$CTL_PID_FILE" 2>/dev/null || true
}

run_ctl_daemon() {
    # 防止重复启动多个控制守护实例
    local existing=$(get_ctl_daemon_pids)
    if [ -n "$existing" ]; then
        exit 0
    fi

    mkdir -p "$CTL_DIR" 2>/dev/null
    chmod 777 "$CTL_DIR" 2>/dev/null || true
    echo "$$" > "$CTL_PID_FILE" 2>/dev/null || true
    chmod 644 "$CTL_PID_FILE" 2>/dev/null || true
    trap 'rm -f "$CTL_PID_FILE" 2>/dev/null; exit 0' INT TERM EXIT

    local tick=0
    while true; do
        for req_file in "$CTL_DIR"/req_*.cmd; do
            [ ! -f "$req_file" ] && continue

            local base_name=$(basename "$req_file")
            local req_id="${base_name#req_}"
            req_id="${req_id%.cmd}"
            # 严格校验请求 ID 字符集，防止路径穿越
            case "$req_id" in
                ""|*[!a-zA-Z0-9_-]*)
                    rm -f "$req_file" 2>/dev/null
                    continue
                    ;;
            esac

            local req_action=$(head -n 1 "$req_file" 2>/dev/null | tr -d '\r\n ')
            rm -f "$req_file" 2>/dev/null

            local res_out="$CTL_DIR/res_${req_id}.out"
            local res_code="$CTL_DIR/res_${req_id}.code"
            local tmp_out="${res_out}.tmp.$$"
            local tmp_code="${res_code}.tmp.$$"
            local rc=1

            # 严格白名单动作分发（严禁 eval 或执行任意命令）
            case "$req_action" in
                start)
                    /bin/sh "$SCRIPT_PATH" start force > "$tmp_out" 2>&1
                    rc=$?
                    ;;
                stop)
                    /bin/sh "$SCRIPT_PATH" stop_core > "$tmp_out" 2>&1
                    rc=$?
                    ;;
                restart)
                    /bin/sh "$SCRIPT_PATH" restart_core > "$tmp_out" 2>&1
                    rc=$?
                    ;;
                reset_user|cancel_safeurl|unlock|disable_2fa)
                    detect_binary
                    if [ -x "$CORE_BIN" ]; then
                        local cli_flag=""
                        case "$req_action" in
                            reset_user) cli_flag="-rResetUser" ;;
                            cancel_safeurl) cli_flag="-rCancelSafeURL" ;;
                            unlock) cli_flag="-rUnlock" ;;
                            disable_2fa) cli_flag="-rDisable2FA" ;;
                        esac
                        "$CORE_BIN" "$cli_flag" -cd "$CONF_DIR" > "$tmp_out" 2>&1
                        rc=$?
                    else
                        echo "Error: lucky binary not found or not executable." > "$tmp_out"
                        rc=1
                    fi
                    ;;
                *)
                    echo "Error: unsupported control action: $req_action" > "$tmp_out"
                    rc=1
                    ;;
            esac

            chmod 666 "$tmp_out" 2>/dev/null || true
            mv -f "$tmp_out" "$res_out" 2>/dev/null || true
            echo "$rc" > "$tmp_code" 2>/dev/null
            chmod 666 "$tmp_code" 2>/dev/null || true
            mv -f "$tmp_code" "$res_code" 2>/dev/null || true
        done

        tick=$((tick + 1))
        if [ "$tick" -ge 120 ]; then
            tick=0
            # 定期清理超过 1 分钟的遗留响应文件，防止垃圾堆积
            find "$CTL_DIR" -maxdepth 1 -type f -name 'res_*' -mmin +1 -delete 2>/dev/null || true
        fi

        sleep 0.5 2>/dev/null || sleep 1
    done
}

# 停止 Lucky 核心服务（两阶段优雅/强杀 + 进程组清理 + 最终存活校验）
stop_lucky_core() {
    echo "Stopping $QPKG_NAME..."

    local target_pids=$(get_actual_pids)
    if [ -f "$PID_FILE" ]; then
        local saved_pid=$(cat "$PID_FILE" 2>/dev/null)
        if [ -n "$saved_pid" ] && [ -d "/proc/$saved_pid" ]; then
            local saved_comm=$(cat "/proc/$saved_pid/comm" 2>/dev/null)
            if [ "$saved_comm" = "lucky" ] || [ "$saved_comm" = "lucky_wanji" ]; then
                target_pids="$target_pids $saved_pid"
            fi
        fi
    fi

    # 仅保留合法纯数字 PID 并去重，避免空串变成空格
    target_pids=$(echo "$target_pids" | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ' | awk '{$1=$1; print}')

    if [ -n "$target_pids" ]; then
        # 阶段一：优雅关闭 (SIGTERM)，同步通知 setsid 创建的进程组以清理子进程
        for p in $target_pids; do
            kill -15 "$p" 2>/dev/null || true
            local pgrp=$(awk '{print $5}' "/proc/$p/stat" 2>/dev/null)
            if [ "$pgrp" = "$p" ] && [ "$p" != "$$" ]; then
                kill -15 -- -"$p" 2>/dev/null || true
            fi
        done

        # 微循环等待优雅退出（最长 3 秒，退出即提前返回）
        for i in $(seq 1 10); do
            [ -z "$(get_actual_pids)" ] && break
            sleep 0.3 2>/dev/null || sleep 1
        done

        # 阶段二：检查残留并强杀 (SIGKILL)
        local remaining_pids=$(get_actual_pids)
        if [ -n "$remaining_pids" ]; then
            for rp in $remaining_pids; do
                kill -9 "$rp" 2>/dev/null || true
                local rpgrp=$(awk '{print $5}' "/proc/$rp/stat" 2>/dev/null)
                if [ "$rpgrp" = "$rp" ] && [ "$rp" != "$$" ]; then
                    kill -9 -- -"$rp" 2>/dev/null || true
                fi
            done
            for i in $(seq 1 10); do
                [ -z "$(get_actual_pids)" ] && break
                sleep 0.2 2>/dev/null || sleep 1
            done
        fi
    fi

    # 阶段三：多二进制名兜底强杀
    if [ -n "$(get_actual_pids)" ]; then
        killall -9 lucky lucky_wanji 2>/dev/null || true
        sleep 0.5 2>/dev/null || sleep 1
    fi

    # 阶段四：最终存活校验，绝不掩盖停止失败（例如权限不足 Operation not permitted）
    local still_alive=$(get_actual_pids)
    if [ -n "$still_alive" ]; then
        sync_pid_file
        echo "Error: Failed to stop $QPKG_NAME (remaining PID: $still_alive). Permission denied or process unkillable." >&2
        return 1
    fi

    rm -f "$PID_FILE" 2>/dev/null || true
    log_sys "Lucky 服务已停止"
    echo "$QPKG_NAME stopped."
    return 0
}

sync_pid_file() {
    local active_pids=$(get_actual_pids)
    if [ -n "$active_pids" ]; then
        local first_pid=$(echo "$active_pids" | awk '{print $1}')
        echo "$first_pid" > "$PID_FILE" 2>/dev/null || true
        chmod 666 "$PID_FILE" 2>/dev/null || true
        return 0
    else
        rm -f "$PID_FILE" 2>/dev/null || true
        return 1
    fi
}

log_sys() {
    if [ -x "/sbin/log_tool" ]; then
        /sbin/log_tool -t0 -uSystem -p127.0.0.1 -mlocalhost -a "[Lucky] $1" 2>/dev/null
    fi
}

ensure_web_symlinks() {
    local web_src="$QPKG_ROOT/web"
    [ ! -d "$web_src" ] && web_src="$QPKG_ROOT/shared/web"
    if [ -d "$web_src" ]; then
        for target_web in "$APACHE_ROOT" /share/Web /share/Qweb /share/CACHEDEV1_DATA/Web; do
            if [ -d "$target_web" ]; then
                if [ ! -L "$target_web/lucky" ] || [ "$(readlink "$target_web/lucky" 2>/dev/null)" != "$web_src" ]; then
                    # 采用原子临时链接替换，消除删除与新建之间的毫秒级时隙空窗
                    ln -sfn "$web_src" "$target_web/.lucky_tmp.$$" 2>/dev/null && \
                    mv -Tf "$target_web/.lucky_tmp.$$" "$target_web/lucky" 2>/dev/null || \
                    (rm -rf "$target_web/lucky" 2>/dev/null; ln -sf "$web_src" "$target_web/lucky" 2>/dev/null)
                fi
            fi
        done
    fi
}

ensure_system_icons() {
    local icon_src="$QPKG_ROOT/shared/icons"
    [ ! -d "$icon_src" ] && icon_src="$QPKG_ROOT/icons"
    if [ -d "$icon_src" ]; then
        if [ ! -f "/home/httpd/cgi-bin/images/lucky_100.gif" ] || [ ! -f "/home/httpd/RSS/images/lucky_100.gif" ] || [ ! -f "/home/httpd/v3_images/lucky_100.gif" ]; then
            for sys_icon_dir in /home/httpd/RSS/images /home/httpd/cgi-bin/images /home/httpd/v3_images; do
                if [ -d "$sys_icon_dir" ]; then
                    cp -f "$icon_src"/* "$sys_icon_dir/" 2>/dev/null
                fi
            done
            touch /etc/config/qpkg.conf 2>/dev/null
        fi
    fi
}

if [ "$1" != "_ctl_daemon" ] && [ "$1" != "status" ]; then
    ensure_web_symlinks
    ensure_system_icons
fi

case "$1" in
  _ctl_daemon)
    run_ctl_daemon
    ;;

  start)
    if [ -x "/sbin/getcfg" ]; then
        ENABLED=$(/sbin/getcfg $QPKG_NAME Enable -u -d TRUE -f $CONF 2>/dev/null)
        if [ "$ENABLED" = "FALSE" ]; then
            echo "$QPKG_NAME is disabled in App Center."
            exit 1
        fi
    fi

    # 无论是否立即拉起核心进程，只要以 root 运行就确保 Web 面板控制守护进程就绪
    ensure_ctl_daemon

    # 开机自启动偏好检查 (对齐 EasyTier 架构：独立开关 autostart，默认为 1)
    SETTINGS_FILE="$CONF_DIR/qpkg_settings.json"
    AUTOSTART="1"
    if [ -f "$SETTINGS_FILE" ]; then
        CONF_AUTOSTART=$(grep -o '"autostart"[[:space:]]*:[[:space:]]*[0-9]*' "$SETTINGS_FILE" 2>/dev/null | awk -F: '{print $2}' | tr -d ' ')
        [ -n "$CONF_AUTOSTART" ] && AUTOSTART="$CONF_AUTOSTART"
    fi

    # 只要不是手动传入 force 参数，且 autostart=0，则开机跳过拉起核心服务
    if [ "$AUTOSTART" = "0" ] && [ "$2" != "force" ]; then
        ensure_web_symlinks
        log_sys "开机自启动已设为禁用 (autostart: 0)，跳过拉起核心服务，保持 Web 控制台运行环境。"
        echo "$QPKG_NAME is skipped on boot by autostart setting (autostart: 0)."
        exit 0
    fi

    # 检查是否已有活跃实例
    ACTIVE_PIDS=$(get_actual_pids)
    if [ -n "$ACTIVE_PIDS" ]; then
        sync_pid_file
        echo "$QPKG_NAME is already running (PID: $ACTIVE_PIDS)."
        exit 0
    fi

    # 原子目录排他锁：杜绝并发触发导致重复拉起
    LOCK_DIR="$CONF_DIR/.start.lock"
    mkdir -p "$CONF_DIR" 2>/dev/null
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_AGE=0
        if which stat >/dev/null 2>&1; then
            LOCK_MTIME=$(stat -c %Y "$LOCK_DIR" 2>/dev/null || stat -f %m "$LOCK_DIR" 2>/dev/null || echo 0)
            NOW=$(date +%s)
            LOCK_AGE=$((NOW - LOCK_MTIME))
        fi
        if [ "$LOCK_AGE" -gt 15 ]; then
            rm -rf "$LOCK_DIR" 2>/dev/null
            mkdir "$LOCK_DIR" 2>/dev/null || exit 0
        else
            echo "$QPKG_NAME start is already in progress, skipping duplicate call."
            exit 0
        fi
    fi
    trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

    echo "Starting $QPKG_NAME..."

    detect_binary
    if [ ! -x "$CORE_BIN" ]; then
        echo "Error: lucky binary not found or not executable for $(uname -m)."
        exit 1
    fi

    chmod +x "$CORE_BIN" 2>/dev/null
    chmod -Rf 755 "$CONF_DIR" 2>/dev/null
    mkdir -p "$CTL_DIR" 2>/dev/null
    chmod 777 "$CTL_DIR" 2>/dev/null || true

    # 提取目标监听端口并做冲突预检
    ADMIN_PORT="16601"
    if [ -x "$CORE_BIN" ]; then
        CONF_PARAM=""
        [ -d "$CONF_DIR" ] && CONF_PARAM="-cd $CONF_DIR"
        CONF_PORT=$("$CORE_BIN" -baseConfInfo $CONF_PARAM 2>/dev/null | grep -o '"AdminWebListenPort":[0-9]*' | cut -d: -f2)
        [ -n "$CONF_PORT" ] && ADMIN_PORT="$CONF_PORT"
    fi

    # 检查端口是否被外部进程占用
    PORT_OCCUPIER=""
    if which fuser >/dev/null 2>&1; then
        PORT_PID=$(fuser "${ADMIN_PORT}/tcp" 2>/dev/null | xargs)
        if [ -n "$PORT_PID" ]; then
            P_NAME=$(cat "/proc/$PORT_PID/comm" 2>/dev/null || echo "PID $PORT_PID")
            PORT_OCCUPIER="$P_NAME ($PORT_PID)"
        fi
    elif which lsof >/dev/null 2>&1; then
        PORT_PID=$(lsof -t -i :${ADMIN_PORT} -sTCP:LISTEN 2>/dev/null | head -n1)
        if [ -n "$PORT_PID" ]; then
            P_NAME=$(cat "/proc/$PORT_PID/comm" 2>/dev/null || echo "PID $PORT_PID")
            PORT_OCCUPIER="$P_NAME ($PORT_PID)"
        fi
    fi

    if [ -n "$PORT_OCCUPIER" ]; then
        echo "Warning: Port $ADMIN_PORT is currently occupied by $PORT_OCCUPIER. Lucky may fail to bind or conflict."
        log_sys "警告：管理端口 $ADMIN_PORT 当前已被外部服务 [$PORT_OCCUPIER] 占用，请注意在控制台修改端口或释放占用。"
    fi

    # 建立系统级 CLI 智能分发包装器，自动识别配置目录并保持向下兼容
    deploy_cli_wrapper() {
        local target_link="$1"
        local target_dir=$(dirname "$target_link")
        [ ! -d "$target_dir" ] && return 0
        rm -f "$target_link" 2>/dev/null
        cat << 'EOF' > "$target_link"
#!/bin/sh
CONF="/etc/config/qpkg.conf"
QPKG_ROOT=$(/sbin/getcfg lucky Install_Path -f "$CONF" 2>/dev/null)
[ -z "$QPKG_ROOT" ] && QPKG_ROOT=$(/sbin/getcfg lucky-wanji Install_Path -f "$CONF" 2>/dev/null)
[ -z "$QPKG_ROOT" ] && QPKG_ROOT="/share/CACHEDEV1_DATA/.qpkg/lucky"

CORE_BIN="$QPKG_ROOT/lucky"
[ ! -x "$CORE_BIN" ] && CORE_BIN="$QPKG_ROOT/lucky_wanji"
[ ! -x "$CORE_BIN" ] && CORE_BIN="$QPKG_ROOT/x86_64/lucky"
[ ! -x "$CORE_BIN" ] && CORE_BIN="$QPKG_ROOT/x86_64/lucky_wanji"
[ ! -x "$CORE_BIN" ] && CORE_BIN="$QPKG_ROOT/arm_64/lucky"
[ ! -x "$CORE_BIN" ] && CORE_BIN="$QPKG_ROOT/arm_64/lucky_wanji"

if [ ! -x "$CORE_BIN" ]; then
    echo "Error: lucky binary not found or not executable in $QPKG_ROOT." >&2
    exit 1
fi

CONF_DIR="$QPKG_ROOT/conf"
[ ! -d "$CONF_DIR" ] && CONF_DIR="$QPKG_ROOT"

HAS_CD=0
for arg in "$@"; do
    case "$arg" in
        -cd|-cd=*|-c|-c=*)
            HAS_CD=1
            break
            ;;
    esac
done

if [ "$HAS_CD" -eq 0 ] && [ -d "$CONF_DIR" ]; then
    exec "$CORE_BIN" -cd "$CONF_DIR" "$@"
else
    exec "$CORE_BIN" "$@"
fi
EOF
        chmod +x "$target_link" 2>/dev/null
    }

    deploy_cli_wrapper /usr/bin/lucky
    deploy_cli_wrapper /usr/sbin/lucky
    deploy_cli_wrapper /usr/local/bin/lucky

    # 挂载 Web 管理面板软链接至 QTS Apache 根目录
    ensure_web_symlinks

    # 刷新 QTS 桌面与 App Center 图标库为高清无黑边图标
    ICON_SRC="$QPKG_ROOT/icons"
    [ ! -d "$ICON_SRC" ] && ICON_SRC="$QPKG_ROOT/shared/icons"
    if [ -d "$ICON_SRC" ]; then
        for sys_icon_dir in /home/httpd/RSS/images /home/httpd/cgi-bin/images /home/httpd/v3_images; do
            if [ -d "$sys_icon_dir" ]; then
                cp -f "$ICON_SRC"/* "$sys_icon_dir/" 2>/dev/null
            fi
        done
        touch /etc/config/qpkg.conf 2>/dev/null
    fi

    # 检测二进制是否支持 -pathBrowserRoot（确保与旧版 v2.x 向下兼容）
    EXTRA_ARGS=""
    if "$CORE_BIN" -h 2>&1 | grep -q -- "-pathBrowserRoot"; then
        EXTRA_ARGS="-pathBrowserRoot /share"
    fi

    # 启动 Lucky 核心进程（前台转后台，完全脱钩控制终端，指定持久化配置目录）
    if which setsid >/dev/null 2>&1; then
        setsid "$CORE_BIN" -cd "$CONF_DIR" $EXTRA_ARGS </dev/null >> "$LOG_FILE" 2>&1 &
    else
        "$CORE_BIN" -cd "$CONF_DIR" $EXTRA_ARGS </dev/null >> "$LOG_FILE" 2>&1 &
    fi

    # 弹性微循环探测进程就绪，杜绝固定 sleep 1 在低配 CPU 误判或快启动无谓阻塞
    STARTED=0
    for i in $(seq 1 10); do
        sleep 0.3
        if sync_pid_file; then
            STARTED=1
            break
        fi
    done
    chmod 666 "$LOG_FILE" 2>/dev/null || true

    if [ "$STARTED" -eq 1 ]; then
        CURRENT_PID=$(cat "$PID_FILE" 2>/dev/null)
        # 预先固化可读的基础配置镜像，并兼容同步 lucky_base.lkcf 读权限给 Web 面板
        if [ -x "$CORE_BIN" ] && [ -d "$CONF_DIR" ]; then
            "$CORE_BIN" -baseConfInfo -cd "$CONF_DIR" > "$CONF_DIR/.base_conf.json" 2>/dev/null || true
            chmod 666 "$CONF_DIR/.base_conf.json" 2>/dev/null || true
            chmod 644 "$CONF_DIR/lucky_base.lkcf" 2>/dev/null || true
        fi
        log_sys "Lucky 服务已成功启动 (PID: $CURRENT_PID)"
        echo "$QPKG_NAME started successfully (PID: $CURRENT_PID)."
    else
        echo "Error: Failed to start $QPKG_NAME within 3s. Check logs in $LOG_FILE"
        exit 1
    fi
    ;;

  stop)
    # 供 QTS App Center 停用或卸载调用：同时停止 Lucky 核心进程与控制守护进程
    stop_lucky_core
    STOP_RC=$?
    stop_ctl_daemon
    exit $STOP_RC
    ;;

  stop_core)
    # 供 Web 管理面板调用：仅停止 Lucky 核心进程，保留控制守护进程以便后续在面板重新启动
    stop_lucky_core
    exit $?
    ;;

  restart)
    stop_lucky_core || exit $?
    sleep 1
    /bin/sh "$SCRIPT_PATH" start force
    exit $?
    ;;

  restart_core)
    stop_lucky_core || exit $?
    sleep 1
    /bin/sh "$SCRIPT_PATH" start force
    exit $?
    ;;

  status)
    ACTIVE_PIDS=$(get_actual_pids)
    if [ -n "$ACTIVE_PIDS" ]; then
        sync_pid_file
        FIRST_PID=$(cat "$PID_FILE" 2>/dev/null)
        echo "$QPKG_NAME is running (PID: $FIRST_PID)."
        exit 0
    else
        rm -f "$PID_FILE" 2>/dev/null
        echo "$QPKG_NAME is stopped."
        exit 1
    fi
    ;;

  *)
    echo "Usage: $0 {start|stop|stop_core|restart|restart_core|status}"
    exit 1
    ;;
esac

exit 0
