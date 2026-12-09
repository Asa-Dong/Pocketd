#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ZIG_BIN="${ZIG_BIN:-$HOME/.local/bin/zig}"
EXT_UUID="pocketd@local"
EXT_DST="$HOME/.local/share/gnome-shell/extensions/$EXT_UUID"
BIN_DST="$HOME/.local/bin/pk"

uninstall() {
  echo "==> Uninstalling Pocketd..."
  if command -v gnome-extensions >/dev/null 2>&1; then
    gnome-extensions disable "$EXT_UUID" 2>/dev/null || true
  fi
  if [[ -L "$EXT_DST" || -d "$EXT_DST" ]]; then
    rm -rf "$EXT_DST"
    echo "  ✓ 已移除扩展: $EXT_DST"
  fi
  if [[ -f "$BIN_DST" || -L "$BIN_DST" ]]; then
    rm -f "$BIN_DST"
    echo "  ✓ 已移除二进制: $BIN_DST"
  fi
  echo ""
  echo "✓ Pocketd 卸载完成。"
  echo "  注意: 不会强制停止正在运行的后台服务。如仍有运行中的旧守护进程，可手动停止后退出。"
  echo "  日志目录 (${XDG_STATE_HOME:-$HOME/.local/state}/pocketd) 已保留，如需清理可手动删除。"
}

if [[ "${1:-}" == "--uninstall" ]]; then
  uninstall
  exit 0
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "用法: ./install.sh [--uninstall]"
  exit 0
fi

if [[ ! -x "$ZIG_BIN" ]]; then
  ZIG_BIN="$(command -v zig || true)"
fi
if [[ -z "$ZIG_BIN" ]]; then
  echo "Error: zig not found. Install zig to ~/.local/bin/zig first." >&2
  exit 1
fi

echo "==> Building Pocketd (pk) with $("$ZIG_BIN" version)..."
cd "$ROOT_DIR"
"$ZIG_BIN" build -Doptimize=ReleaseSafe

echo "==> Installing pk to $BIN_DST..."
mkdir -p "$HOME/.local/bin"
install -m 755 "$ROOT_DIR/zig-out/bin/pk" "$BIN_DST"

echo "==> Linking GNOME Shell extension to $EXT_DST..."
mkdir -p "$HOME/.local/share/gnome-shell/extensions"
rm -rf "$EXT_DST"
ln -s "$ROOT_DIR/extension/$EXT_UUID" "$EXT_DST"

echo "==> Enabling GNOME extension ($EXT_UUID)..."
if command -v gnome-extensions >/dev/null 2>&1; then
  gnome-extensions enable "$EXT_UUID" 2>/dev/null || true
fi

echo ""
echo "✓ Pocketd 安装完成!"
echo "  二进制: $BIN_DST ($("$BIN_DST" --version 2>/dev/null || echo unknown))"
echo "  扩展:   $EXT_DST"

# Check if ~/.local/bin is in PATH
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *)
    echo ""
    echo "⚠ 提示: $HOME/.local/bin 当前不在 \$PATH 中。"
    echo "  请在 ~/.bashrc 或 ~/.zshrc 中添加："
    echo "    export PATH=\"\$HOME/.local/bin:\$PATH\""
    ;;
esac

# Check if an older pk daemon is currently running (gentle notice, never force-kill user services)
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/pocketd-$(id -u)}"
if [[ -S "$RUNTIME_DIR/pocketd/pocketd.sock" || -S "$RUNTIME_DIR/pocketd.sock" ]]; then
  echo ""
  echo "ℹ 检测到当前会话已有正在运行的 Pocketd 守护进程。"
  echo "  为避免中断你正在运行的服务，安装脚本未强杀旧守护进程。"
  echo "  待方便时可执行以下步骤平滑升级："
  echo "    1. pk stop --all"
  echo "    2. 停止旧的 pk daemon（或注销重新登录以同时刷新 GNOME Shell 扩展）"
  echo "    3. 下次执行 pk <命令> 时会自动拉起新版守护进程。"
else
  echo ""
  echo "注意: Wayland 下首次安装或更新 GNOME 扩展需要注销并重新登录一次，任务栏图标才会生效。"
fi
