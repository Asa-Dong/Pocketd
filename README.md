# Pocketd (`pk`)

轻量级 Linux 开发服务任务栏托管工具：**Zig 单二进制（Daemon + CLI）+ GNOME Shell 48 原生任务栏扩展**。

![Pocketd CLI 与 GNOME Shell 任务栏弹窗预览](assets/screenshot.png)

## 特性

- **极简启动**：终端里在任意命令前加 `pk` 即可后台托管，关闭终端服务继续运行；自动注入 `PYTHONUNBUFFERED=1`，同步检测命令/目录错误绝不污染列表。
- **0Hz 纯事件待机**：守护进程基于 Linux `signalfd + poll` 无限等待，无定时空转；GNOME 扩展基于 `Gio.FileMonitor` 监听状态版本文件，弹窗关闭时零轮询、零 `/proc` 扫描、零 NVML 调用。
- **笔记本显卡休眠友好**：通过 `/sys/bus/pci/devices/*/power/runtime_status` 检测 NVIDIA 独显电源状态（仅 `suspended`/`suspending` 视为休眠，正确支持桌面卡 `unsupported`）；休眠时绝不触碰 NVML；活跃时按单卡去重+跨卡累加显存，并读取最新 SM% 样本后立即 `nvmlShutdown()` 释放句柄。
- **进程树级指标与端口探测**：$O(N)$ BFS 聚合整棵进程树的 **CPU % / 内存 (RAM) / GPU % / 显存 (VRAM) / 进程数**，并自动探测服务监听的 TCP 端口（弹窗内点击端口徽章直接在浏览器打开）。
- **安全可靠**：`flock` 单实例文件锁、`SO_PEERCRED` 同用户鉴权、目录 `0700` 与 socket/日志 `0600` 权限、日志持久化至 `$XDG_STATE_HOME/pocketd/logs`、全进程树并行停止与顽固子进程 `SIGKILL` 兜底。
- **GNOME 48 任务栏面板**：点击图标展开原地增量更新的服务卡片，支持 4 种状态视觉、崩溃桌面通知与错误摘要、二次确认防误触、多终端自动探测安全查看实时日志。

## 安装与卸载

```bash
chmod +x install.sh
./install.sh

# 卸载
./install.sh --uninstall
```

> **提示**：Wayland 下首次安装或更新 GNOME 扩展需要注销并重新登录一次以加载扩展；确保 `~/.local/bin` 已加入 `$PATH`。

## 使用方法

```bash
# 直接托管任意命令（自动根据目录和命令生成名称）
pk npm run dev
pk python3 -m http.server 8080

# 自定义名称 / 托管与子命令同名的命令
pk -n "API 服务" uvicorn main:app --port 8000
pk -- ls -la

# 终端管理命令
pk ls                             # 查看所有服务、状态、监听端口、CPU/内存/GPU/显存及崩溃摘要
pk ls --json                      # 输出完整 JSON
pk logs 1                         # 实时查看日志（支持 ID 或唯一名称）
pk logs -n 50 --no-follow 1       # 查看最后 50 行后退出（可接管道）
pk logs --path 1                  # 仅输出日志文件路径
pk restart 1 [2 ...]              # 重启一个或多个服务
pk stop 1 [2 ...]                 # 停止一个或多个服务（清理整棵进程树）
pk stop --all                     # 停止所有运行中的服务（等同 pk stop-all）
pk start 1 [2 ...]                # 重新启动已停止的服务
pk rm 1 [2 ...]                   # 移除服务记录并删除日志
pk clean                          # 清理所有已停止/已完成服务及日志
pk -v | --version                 # 查看版本号
```
