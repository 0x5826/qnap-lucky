<?php
header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-cache, no-store, must-revalidate');

// 确定 QPKG 根目录（兼容 lucky 与 lucky-wanji，以及安装态与源码态目录层级）
$web_dir = dirname(__FILE__);
$parent_dir = dirname($web_dir);
$candidate_root = (basename($parent_dir) === 'shared') ? dirname($parent_dir) : $parent_dir;

$qpkg_root = "";
if (file_exists('/sbin/getcfg')) {
    foreach (['lucky-wanji', 'lucky'] as $pkg_name) {
        $cfg_path = trim((string)shell_exec("/sbin/getcfg {$pkg_name} Install_Path -f /etc/config/qpkg.conf 2>/dev/null"));
        if (!empty($cfg_path) && $cfg_path === $candidate_root && is_dir($cfg_path)) {
            $qpkg_root = $cfg_path;
            break;
        }
    }
    if (empty($qpkg_root)) {
        foreach (['lucky', 'lucky-wanji'] as $pkg_name) {
            $cfg_path = trim((string)shell_exec("/sbin/getcfg {$pkg_name} Install_Path -f /etc/config/qpkg.conf 2>/dev/null"));
            if (!empty($cfg_path) && is_dir($cfg_path)) {
                $qpkg_root = $cfg_path;
                break;
            }
        }
    }
}
if (empty($qpkg_root) || !is_dir($qpkg_root)) {
    $qpkg_root = $candidate_root;
}

$core_bin = "$qpkg_root/lucky";
if (!file_exists($core_bin) && file_exists("$qpkg_root/lucky_wanji")) {
    $core_bin = "$qpkg_root/lucky_wanji";
}
$service_sh = "$qpkg_root/lucky.sh";
if (!file_exists($service_sh) && file_exists("$qpkg_root/shared/lucky.sh")) {
    $service_sh = "$qpkg_root/shared/lucky.sh";
}
$conf_dir = "$qpkg_root/conf";
$ctl_dir = "$conf_dir/.ctl";
$log_file = "$conf_dir/lucky.log";
$pid_file = "$qpkg_root/lucky.pid";

$action = isset($_GET['action']) ? $_GET['action'] : '';

function run_shell($cmd) {
    $output = [];
    $ret = 0;
    exec($cmd . " 2>&1", $output, $ret);
    return [
        'code' => $ret,
        'output' => implode("\n", $output)
    ];
}

function is_process_lucky($pid) {
    if (empty($pid) || !is_numeric($pid)) return false;
    if (!file_exists("/proc/$pid")) return false;
    $comm = trim(@file_get_contents("/proc/$pid/comm") ?: '');
    if ($comm !== 'lucky' && $comm !== 'lucky_wanji') return false;

    // 检查 cmdline，用空格包裹精确排除独立短命 CLI 选项（避免路径含 -h 或 -v 误判）
    $cmdline = ' ' . str_replace("\0", ' ', @file_get_contents("/proc/$pid/cmdline") ?: '') . ' ';
    if (preg_match('/\s-(baseConfInfo|info|rResetUser|rCancelSafeURL|rUnlock|rDisable2FA|h|help|v|version)\s/', $cmdline)) {
        return false;
    }
    return true;
}

function is_ctl_daemon_running() {
    $procs = @glob('/proc/[0-9]*');
    if (!is_array($procs)) return false;
    foreach ($procs as $proc_dir) {
        $cmdline = ' ' . str_replace("\0", ' ', @file_get_contents("$proc_dir/cmdline") ?: '') . ' ';
        if (strpos($cmdline, 'lucky.sh _ctl_daemon ') !== false) {
            return true;
        }
    }
    return false;
}

function dispatch_via_ctl_daemon($cmd_key, $ctl_dir, $timeout_sec = 15) {
    if (!is_dir($ctl_dir) || !is_writable($ctl_dir) || !is_ctl_daemon_running()) {
        return [
            'ok' => false,
            'code' => 1,
            'output' => '当前 Web 服务为低权限运行且 Root 控制守护进程未启动。请在 QTS App Center 中重启一次 Lucky 插件以激活控制通道。'
        ];
    }

    $req_id = str_replace('.', '_', uniqid('web_', true)) . '_' . mt_rand(1000, 9999);
    $req_tmp = "$ctl_dir/.req_{$req_id}.tmp";
    $req_file = "$ctl_dir/req_{$req_id}.cmd";
    $res_out = "$ctl_dir/res_{$req_id}.out";
    $res_code = "$ctl_dir/res_{$req_id}.code";

    if (@file_put_contents($req_tmp, $cmd_key . "\n", LOCK_EX) === false) {
        return [
            'ok' => false,
            'code' => 1,
            'output' => '无法写入控制通道请求文件，请检查目录权限。'
        ];
    }
    @chmod($req_tmp, 0666);
    if (!@rename($req_tmp, $req_file)) {
        @unlink($req_tmp);
        return [
            'ok' => false,
            'code' => 1,
            'output' => '无法投递控制通道请求文件。'
        ];
    }

    $deadline = microtime(true) + $timeout_sec;
    while (microtime(true) < $deadline) {
        clearstatcache(true, $res_code);
        if (file_exists($res_code)) {
            $rc = intval(trim((string)@file_get_contents($res_code)));
            $out = file_exists($res_out) ? trim((string)@file_get_contents($res_out)) : '';
            @unlink($res_code);
            @unlink($res_out);
            return [
                'ok' => true,
                'code' => $rc,
                'output' => $out
            ];
        }
        usleep(200000);
    }

    @unlink($req_file);
    return [
        'ok' => false,
        'code' => 124,
        'output' => '等待 Root 控制守护进程响应超时，请稍后重试或检查服务日志。'
    ];
}

function atomic_write_file($file_path, $content, $perms = 0666) {
    $dir = dirname($file_path);
    if (!is_dir($dir)) {
        @mkdir($dir, 0755, true);
    }
    $tmp_file = $file_path . '.' . uniqid('tmp_', true);
    $written = @file_put_contents($tmp_file, $content, LOCK_EX);
    if ($written !== false) {
        @chmod($tmp_file, $perms);
        if (@rename($tmp_file, $file_path)) {
            return true;
        }
        @unlink($tmp_file);
    }
    return false;
}

if ($action === 'get_status') {
    // 1. 检查运行状态与 PID
    $is_running = false;
    $current_pid = "";
    
    // 执行状态脚本自愈探测
    if (file_exists($service_sh)) {
        $status_res = run_shell("sh \"$service_sh\" status");
        if ($status_res['code'] === 0) {
            if (preg_match('/PID:\s*(\d+)/', $status_res['output'], $m)) {
                $candidate = $m[1];
                if (is_process_lucky($candidate)) {
                    $is_running = true;
                    $current_pid = $candidate;
                }
            }
        }
    }
    if (!$is_running && file_exists($pid_file)) {
        $saved_pid = trim(@file_get_contents($pid_file));
        if (!empty($saved_pid) && is_process_lucky($saved_pid)) {
            $is_running = true;
            $current_pid = $saved_pid;
        }
    }

    // 2. 获取 lucky -info (静态信息带本地轻量缓存，避免每次轮询都重复 fork 进程)
    $info_data = [];
    $info_cache_file = "$conf_dir/.info_cache.json";
    if (file_exists($info_cache_file) && file_exists($core_bin) && filemtime($info_cache_file) >= filemtime($core_bin)) {
        $cached_info = @json_decode(file_get_contents($info_cache_file), true);
        if (is_array($cached_info)) {
            $info_data = $cached_info;
        }
    }
    if (empty($info_data) && file_exists($core_bin)) {
        $info_raw = trim(shell_exec("\"$core_bin\" -info 2>/dev/null"));
        if (!empty($info_raw)) {
            $decoded = json_decode($info_raw, true);
            if (json_last_error() === JSON_ERROR_NONE) {
                $info_data = $decoded;
                if (is_dir($conf_dir) && is_writable($conf_dir)) {
                    atomic_write_file($info_cache_file, $info_raw, 0666);
                }
            }
        }
    }

    // 解析构建版本 (包含构建日期，对齐 EasyTier 规范：如 2.27.2-20260928)
    $build_ver_file = "$qpkg_root/build_version";
    if (!file_exists($build_ver_file) && file_exists("$qpkg_root/shared/build_version")) {
        $build_ver_file = "$qpkg_root/shared/build_version";
    }
    $build_version = "";
    if (file_exists($build_ver_file)) {
        $build_version = trim(file_get_contents($build_ver_file));
    }
    if (empty($build_version)) {
        $core_ver = !empty($info_data['Version']) ? $info_data['Version'] : '3.7.1';
        $build_version = $core_ver . '-20261107';
    }
    $info_data['BuildVersion'] = $build_version;

    // 3. 获取 lucky -baseConfInfo (多层兼容回退机制)
    $base_conf = [
        'AdminWebListenPort' => 16601,
        'SafeURL' => ''
    ];
    $base_cache_file = "$conf_dir/.base_conf.json";
    $conf_raw = "";
    if (file_exists($core_bin)) {
        // 优先带 -cd 读取，若失败则回退至不带 -cd 读取（兼容旧版或无 conf 目录布局）
        if (is_dir($conf_dir)) {
            $conf_raw = shell_exec("\"$core_bin\" -baseConfInfo -cd \"$conf_dir\" 2>/dev/null");
        }
        if (empty($conf_raw)) {
            $conf_raw = shell_exec("\"$core_bin\" -baseConfInfo 2>/dev/null");
        }
    }

    // 若命令行受权限拦截或二进制缺失，回退至本地固化的镜像缓存
    if (empty($conf_raw) && file_exists($base_cache_file)) {
        $conf_raw = @file_get_contents($base_cache_file);
    }

    if (!empty($conf_raw)) {
        // 提取第一行有效 JSON
        foreach (explode("\n", $conf_raw) as $line) {
            $line = trim($line);
            if (strpos($line, '{"BaseConfigure"') !== false) {
                $c_decoded = json_decode($line, true);
                if (isset($c_decoded['BaseConfigure'])) {
                    $base_conf = array_merge($base_conf, $c_decoded['BaseConfigure']);
                    // 尝试刷新本地缓存（具备目录权限时原子更新，否则直接写入已有文件）
                    if (is_writable($conf_dir)) {
                        atomic_write_file($base_cache_file, $conf_raw, 0666);
                    } elseif (file_exists($base_cache_file) && is_writable($base_cache_file)) {
                        @file_put_contents($base_cache_file, $conf_raw, LOCK_EX);
                    }
                }
                break;
            }
        }
    }

    // 4. 获取进程资源占用
    $cpu_usage = "0.0%";
    $mem_usage = "0.0 MB";
    $uptime = "--";
    if ($is_running && !empty($current_pid)) {
        // 优先读取 /proc/$pid/status (纯文件读取，零 fork 开销，兼容 BusyBox 嵌入式环境)
        if (file_exists("/proc/$current_pid/status")) {
            $status_txt = @file_get_contents("/proc/$current_pid/status");
            if (preg_match('/VmRSS:\s+(\d+)\s+kB/i', $status_txt, $vm)) {
                $mem_mb = round(intval($vm[1]) / 1024, 1);
                $mem_usage = $mem_mb . " MB";
            }
        }
        // 尝试解析 ps 输出
        $ps_out = shell_exec("ps -p $current_pid -o %cpu,%mem,etime 2>/dev/null | tail -n 1");
        if ($ps_out) {
            $parts = preg_split('/\s+/', trim($ps_out));
            if (count($parts) >= 3) {
                $cpu_usage = $parts[0] . "%";
                if ($mem_usage === "0.0 MB") {
                    $mem_usage = $parts[1] . "%";
                }
                $uptime = $parts[2];
            }
        }
    }

    // 5. 端口占用与冲突诊断
    $admin_port = intval($base_conf['AdminWebListenPort']);
    $port_status = 'free';       // free | normal | conflict
    $port_occupant = '';

    $fuser_raw = shell_exec("fuser $admin_port/tcp 2>/dev/null");
    $fuser_out = trim($fuser_raw !== null ? $fuser_raw : '');
    if (!empty($fuser_out)) {
        $occupied_pids = preg_split('/\s+/', $fuser_out);
        $first_occ = $occupied_pids[0];
        $p_name_raw = shell_exec("cat /proc/$first_occ/comm 2>/dev/null");
        $p_name = trim($p_name_raw !== null ? $p_name_raw : '');
        if (empty($p_name)) $p_name = "PID $first_occ";

        if ($is_running && !empty($current_pid) && ($first_occ == $current_pid || strpos($p_name, 'lucky') !== false)) {
            $port_status = 'normal';
            $port_occupant = "Lucky ($first_occ)";
        } else {
            $port_status = 'conflict';
            $port_occupant = "$p_name ($first_occ)";
        }
    } elseif ($is_running) {
        // 如果没有 fuser 命令，降级使用 netstat
        $ns_out = shell_exec("netstat -tuln 2>/dev/null | grep -E '[:\s]$admin_port\s'");
        if (!empty($ns_out)) {
            $port_status = 'normal';
            $port_occupant = "Lucky";
        }
    }

    // 获取开机自启配置 (对齐 EasyTier 架构：读取 qpkg_settings.json，默认为 1 开启)
    $settings_file = "$conf_dir/qpkg_settings.json";
    $autostart = 1;
    if (file_exists($settings_file)) {
        $s_data = @json_decode(file_get_contents($settings_file), true);
        if (is_array($s_data) && isset($s_data['autostart'])) {
            $autostart = intval($s_data['autostart']);
        }
    }

    echo json_encode([
        'status' => 'success',
        'is_running' => $is_running,
        'pid' => $current_pid,
        'cpu_usage' => $cpu_usage,
        'mem_usage' => $mem_usage,
        'uptime' => $uptime,
        'info' => $info_data,
        'config' => $base_conf,
        'autostart' => ($autostart !== 0),
        'port_diagnostic' => [
            'port' => $admin_port,
            'status' => $port_status,
            'occupant' => $port_occupant
        ]
    ]);
    exit;
}

if ($action === 'set_autostart') {
    $raw = file_get_contents('php://input');
    $input = json_decode($raw, true);
    if (!is_array($input)) {
        $input = $_POST;
    }
    $target_val = (!empty($input['autostart']) && $input['autostart'] != '0' && $input['autostart'] !== false) ? 1 : 0;
    
    $settings_file = "$conf_dir/qpkg_settings.json";
    $settings_data = ['autostart' => $target_val];
    if (file_exists($settings_file)) {
        $existing = @json_decode(file_get_contents($settings_file), true);
        if (is_array($existing)) {
            $settings_data = array_merge($existing, $settings_data);
        }
    }
    $json_content = json_encode($settings_data, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
    atomic_write_file($settings_file, $json_content, 0666);

    $is_on = ($target_val === 1);
    echo json_encode([
        'status' => 'success',
        'autostart' => $is_on,
        'message' => $is_on ? '开机自启动已开启' : '开机自启动已关闭'
    ]);
    exit;
}

if ($action === 'get_listening_ports') {
    // 扫描 NAS 当前所有被监听的 TCP 端口
    $raw = shell_exec("netstat -tuln 2>/dev/null || ss -tuln 2>/dev/null");
    $ports = [];
    if (!empty($raw)) {
        foreach (explode("\n", $raw) as $line) {
            $line = trim($line);
            // 匹配 tcp/tcp6 的 LISTEN 端口
            if (preg_match('/tcp[46]?\s+\d+\s+\d+\s+([0-9a-fA-F\.\:]+):(\d+)\s+.*LISTEN/i', $line, $m)) {
                $p = intval($m[2]);
                if ($p > 0 && $p <= 65535) {
                    $ports[$p] = true;
                }
            }
        }
    }
    $sorted_ports = array_keys($ports);
    sort($sorted_ports, SORT_NUMERIC);

    echo json_encode([
        'status' => 'success',
        'total' => count($sorted_ports),
        'listening_ports' => $sorted_ports
    ]);
    exit;
}

if ($action === 'run_cmd') {
    $cmd_key = isset($_POST['cmd']) ? trim($_POST['cmd']) : '';

    $allowed_keys = ['reset_user', 'cancel_safeurl', 'unlock', 'disable_2fa', 'restart', 'start', 'stop'];
    if (!in_array($cmd_key, $allowed_keys, true)) {
        echo json_encode([
            'status' => 'error',
            'message' => '不支持的控制指令'
        ]);
        exit;
    }

    // 除 stop 外，其余指令需依赖核心二进制文件存在
    if ($cmd_key !== 'stop' && !file_exists($core_bin)) {
        echo json_encode([
            'status' => 'error',
            'message' => 'Lucky 核心二进制程序不存在'
        ]);
        exit;
    }

    // 精确检测当前 PHP 进程是否具备 root 权限或可用的免密 sudo
    $is_root = false;
    if (function_exists('posix_geteuid')) {
        $is_root = (posix_geteuid() === 0);
    } else {
        $uid_str = trim((string)@shell_exec('id -u 2>/dev/null'));
        $is_root = ($uid_str === '0');
    }

    $sudo_prefix = "";
    $has_priv = $is_root;
    if (!$is_root) {
        $sudo_check = run_shell('sudo -n true');
        if ($sudo_check['code'] === 0) {
            $sudo_prefix = "sudo -n ";
            $has_priv = true;
        }
    }

    // 若当前为低权限用户（如 QTS Apache httpdusr）且无免密 sudo，走 Root 控制守护通道
    if (!$has_priv) {
        $ctl_res = dispatch_via_ctl_daemon($cmd_key, $ctl_dir);
        echo json_encode([
            'status' => ($ctl_res['ok'] && $ctl_res['code'] === 0) ? 'success' : 'error',
            'command' => $cmd_key,
            'exit_code' => $ctl_res['code'],
            'output' => $ctl_res['output']
        ]);
        exit;
    }

    $cd_arg = is_dir($conf_dir) ? " -cd \"$conf_dir\"" : "";
    $allowed_commands = [
        'reset_user' => "{$sudo_prefix}\"$core_bin\" -rResetUser{$cd_arg}",
        'cancel_safeurl' => "{$sudo_prefix}\"$core_bin\" -rCancelSafeURL{$cd_arg}",
        'unlock' => "{$sudo_prefix}\"$core_bin\" -rUnlock{$cd_arg}",
        'disable_2fa' => "{$sudo_prefix}\"$core_bin\" -rDisable2FA{$cd_arg}",
        'restart' => "{$sudo_prefix}sh \"$service_sh\" restart_core",
        'start' => "{$sudo_prefix}sh \"$service_sh\" start force",
        'stop' => "{$sudo_prefix}sh \"$service_sh\" stop_core"
    ];

    $exec_cmd = $allowed_commands[$cmd_key];
    $res = run_shell($exec_cmd);

    echo json_encode([
        'status' => $res['code'] === 0 ? 'success' : 'error',
        'command' => $cmd_key,
        'exit_code' => $res['code'],
        'output' => $res['output']
    ]);
    exit;
}

if ($action === 'get_log') {
    $lines = isset($_GET['lines']) ? intval($_GET['lines']) : 50;
    if ($lines <= 0 || $lines > 500) $lines = 50;

    $log_content = "";
    if (file_exists($log_file)) {
        $log_content = shell_exec("tail -n $lines " . escapeshellarg($log_file) . " 2>/dev/null");
    } else {
        $log_content = "暂无日志文件 (等待服务写入...)";
    }

    echo json_encode([
        'status' => 'success',
        'log' => $log_content
    ]);
    exit;
}

echo json_encode([
    'status' => 'error',
    'message' => 'Invalid action'
]);
exit;
